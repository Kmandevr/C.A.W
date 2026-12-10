// The host's network side, a HostTransport: a TLS WebSocket server for one or more sessions that checks each
// device's signed join, holds invited newcomers as knocks until the owner admits or refuses them, and then carries
// the session messages to and from each session's HostCore.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../blobs.dart' show HostBacklog;
import '../host/host_core.dart';
import '../host/host_transport.dart';
import '../host/messages.dart';
import '../host/session.dart';
import '../host/versions.dart' show collabProtocol;
import '../limits.dart';
import 'address.dart';
import 'address_join.dart';
import 'certificate.dart';
import 'channel.dart';
import 'der.dart';
import 'device_key.dart';
import 'invite.dart' show InviteCandidate;
import 'join.dart';
import 'path_switch.dart';
import 'websocket.dart';

export 'address.dart';

/// A device waiting at the door: it holds a live invite but is not a member yet.
class Knock {
  Knock._(this.id, this.sessionId, this.member, this.address, this.at, this.inviteHash);

  /// The knock's id, for [NetHost.admit] and [NetHost.refuse].
  final String id;

  /// The session it wants to join.
  final String sessionId;

  /// The device's member id (from its key).
  final String member;

  /// The address it came from.
  final String address;

  /// When it knocked.
  final DateTime at;

  /// The hash of the invite secret it knocked with ([inviteSecretHash]), the key of the invite in the session.
  final String inviteHash;
}

/// Who the host takes connections from. Every policy still needs the pinned TLS handshake and a signed join;
/// the policy decides which addresses may start one, and what an off-network device must bring.
enum NetAdmission {
  /// Only this device and private networks ([isLanAddress]): any other connection, shared address space
  /// (100.64/10) included, is closed before TLS.
  lan,

  /// Private networks as [lan]; a device from anywhere else ([isOffNetwork]) gets in only with a live invite (it then knocks), as
  /// a member the session already knows, or into a private session that has a password (which the host core then
  /// asks for). Anything else is refused at the join ([NetRefusal.offNetwork]).
  internetInvited,

  /// Anyone who reaches the host, as the session's own lobby decides (a public session admits them). The owner's
  /// explicit choice, and the standalone host's (it relies on its `--bind` address).
  internetOpen,
}

/// Whether a connection from an address of class [from] may begin its TLS handshake under [policy].
bool netAdmitsConnection(NetAdmission policy, NetAddressClass from) =>
    policy != NetAdmission.lan || !isOffNetwork(from);

/// Whether a join that passed its signature check may go on under [policy]: [offNetwork] when the device's
/// address is off the host's network ([isOffNetwork]); [known] when it is the owner or a member the session admitted before;
/// [invite] when it brought a live invite; [passwordLobby] when the session is private with a password.
bool netAdmitsJoin(NetAdmission policy,
        {required bool offNetwork, required bool known, required bool invite, required bool passwordLobby}) =>
    policy != NetAdmission.internetInvited || !offNetwork || known || invite || passwordLobby;

/// A token bucket over new connections, all addresses together: [perSecond] on average, [burst] at once.
class NetRateLimit {
  NetRateLimit({required this.perSecond, required this.burst, int Function()? clock})
      : _clock = clock ?? _wall,
        _tokens = burst.toDouble() {
    _at = _clock();
  }

  final double perSecond;
  final int burst;
  final int Function() _clock;
  double _tokens;
  late int _at;

  static int _wall() => DateTime.now().millisecondsSinceEpoch;

  /// Takes one token; false when none is left.
  bool take() {
    final now = _clock();
    _tokens = (_tokens + (now - _at) * perSecond / 1000).clamp(0, burst.toDouble());
    _at = now;
    if (_tokens < 1) return false;
    _tokens -= 1;
    return true;
  }
}

enum _Stage { opening, knocking, admitted, admin }

/// A connection to the host's admin endpoint ([NetSettings.adminPath]), handed to [NetHost.onAdmin] once TLS and the
/// WebSocket upgrade are done. Until [authenticated] it is held to [NetHost.adminAuthTimeout], takes one of the few
/// unauthenticated admin slots ([NetHost.maxPreAuthAdmin], [NetHost.maxPreAuthAdminPerAddress]) and counts as an
/// unjoined connection; after, it takes one of [NetHost.maxAdminConnections] and stays while it pings within
/// [NetSettings.idleTimeout].
abstract interface class NetAdminLink {
  /// The peer's address.
  String get address;

  /// Whether it came from off the host's network.
  bool get offNetwork;

  /// The certificate fingerprint the host presented (what the peer pinned).
  String get fingerprint;

  void send(String text);
  void close([String reason = '']);
  set onMessage(void Function(String text)? f);

  /// Called once when the connection ends, whichever side ended it.
  set onClose(void Function()? f);

  /// The peer proved it is an admin (or just paired): lift the handshake deadline and the unjoined limits. False when
  /// every authenticated admin slot is taken: the connection is then closed.
  bool authenticated();
}

class _Peer {
  _Peer(this.id, this.address, this.group, {required this.offNetwork});
  final String id;
  final String address;

  /// It came from off the host's network ([isOffNetwork]): [NetAdmission.internetInvited] asks more of it.
  final bool offNetwork;

  /// What the per-address limits count against ([netAddressGroup]; an off-network IPv6 peer by
  /// [NetSettings.offNetworkIPv6GroupBits]).
  final String group;
  _Stage stage = _Stage.opening;
  String? session;
  HostCore? host;
  WsConnection? ws;
  ByteChannel? channel;
  RawSocket? raw;
  Timer? deadline;
  String? member;
  String? nonce;

  /// The invite secret of a knock the owner admitted, handed to the host core.
  String? invite;
  Future<void> chain = Future.value();
  int queued = 0;
  bool gone = false;

  /// The host core sent its welcome: the device is a member, not just let in by the transport.
  bool welcomed = false;

  /// Its first hello reached the host core.
  bool helloSeen = false;

  /// Its hello asked the host core to check a password (the transport's password budget counted it).
  bool passwordTried = false;

  /// An admin connection's end, for its handler.
  void Function()? adminClosed;
}

/// One address group's wrong passwords and lockout ([NetSettings.passwordFailuresBeforeLockout]).
class _Lockout {
  final fails = <int>[];
  int until = 0;
  int count = 0;
}

/// The network listener for one or more sessions' hosts. As a [HostTransport]: give each session's [HostCore]
/// its [outboxFor], [attach] the host, then [start] to listen (see [port]); members connect with
/// `NetClientLink`, naming their session in the WebSocket path ([NetSettings.pathFor]).
///
/// Admission, in order: a TLS 1.3 handshake with [certificate] (members pin its fingerprint), the WebSocket
/// upgrade, then a join signed by the device's key over this host's fresh nonce, the session id and the
/// certificate fingerprint. A device the session already knows (its member id is the owner or a member the host
/// core admitted before) goes straight to the host core. A device that sends an invite secret must hold a live
/// invite and then knocks: it waits in [knocks] until [admit] or [refuse] (or [NetSettings.knockTimeout]). A
/// device with neither is handed to the host core, whose lobby decides (a public session admits it; a private one
/// asks for its password). An invite counts only from the signed join, through a knock the owner admitted: a hello
/// carrying any other invite is refused. Every session message's hello must name the member id of the device that
/// signed the join. All of this must finish within [NetSettings.handshakeTimeout] (a knock stops that clock, with
/// [NetSettings.knockTimeout] of its own); the device's hello must then reach the host core within
/// [NetSettings.helloTimeout], and the host core's welcome follow within [NetSettings.admissionTimeout] (extended
/// while the host core is checking the hello's password: `HostCore.checkingPassword`); until it,
/// the device may send only hello-sized messages and the host queues little for it. A connection silent for [NetSettings.idleTimeout] is dropped (pings count only after the welcome).
///
/// Connection limits and the host core's admission limits count against the peer's address group
/// ([netAddressGroup]), not the device id, since a device id costs nothing to make. Connections that are neither
/// welcomed members nor knocks are held to [NetSettings.maxUnjoined] in all and [NetSettings.maxUnjoinedPerAddress]
/// per address group.
class NetHost implements HostTransport {
  /// A listener on [address] and [port] (0: any free one), presenting [certificate]; it listens from [start].
  /// With no [address] it listens on every interface, IPv6 and IPv4 together where the system allows (else IPv4
  /// only). [classify] places a peer's address (by default [netAddressClass] with this device's own unique local
  /// prefixes, [localUlaPrefixes], read at [start] and every 30 s); tests replace it. An address in
  /// [NetSettings.forwarders] is off the network whatever [classify] says.
  NetHost(
      {required this.certificate,
      this.address,
      this.requestedPort = 0,
      this.settings = const NetSettings(),
      this.admission = NetAdmission.internetOpen,
      NetAddressClass Function(InternetAddress address)? classify,
      Random? random})
      : _customClassify = classify,
        _forwarders = {
          for (final f in settings.forwarders)
            if (InternetAddress.tryParse(f) case final a?) netAddressText(a.address)
        },
        _random = random ?? Random.secure(),
        _accepts = NetRateLimit(perSecond: settings.newConnectionsPerSecond, burst: settings.newConnectionBurst),
        _lanAccepts = NetRateLimit(perSecond: settings.newLanConnectionsPerSecond, burst: settings.newLanConnectionBurst),
        _statusAnswers = NetRateLimit(perSecond: settings.statusAnswersPerSecond, burst: settings.statusAnswerBurst),
        _offPasswordTries = NetRateLimit(
            perSecond: settings.offNetworkPasswordTriesPerMinute / 60, burst: settings.offNetworkPasswordTriesPerMinute);

  final HostCertificate certificate;
  final NetSettings settings;

  /// The address given, or null for every interface ([boundAddress] says which one it got).
  final Object? address;
  final int requestedPort;

  /// Who may connect ([NetAdmission]). The in-app host listens on every interface, mobile data and VPNs included,
  /// and chooses [NetAdmission.lan] unless the owner chose otherwise; the standalone host keeps
  /// [NetAdmission.internetOpen] and relies on its `--bind` address.
  final NetAdmission admission;
  final NetAddressClass Function(InternetAddress address)? _customClassify;
  final Set<String> _forwarders;
  List<NetPrefix> _local = const [];
  Timer? _prefixes;

  /// Where a peer at [address] (as [netAddressText] writes it) is ([NetAddressClass]).
  NetAddressClass _classOf(String address) {
    final a = InternetAddress.tryParse(address);
    if (a == null || _forwarders.contains(address)) return NetAddressClass.public;
    return _customClassify?.call(a) ?? netAddressClass(a, local: _local);
  }

  Future<void> _readPrefixes() async {
    final p = await localUlaPrefixes();
    if (!_closed) _local = p;
  }
  final Random _random;
  /// New connections from off the network, and (an allowance of their own, so a flood from outside can't hold
  /// them back) from this device and private networks.
  final NetRateLimit _accepts, _lanAccepts;

  /// Status answers ([NetSettings.statusPath]), all askers together.
  final NetRateLimit _statusAnswers;
  final _statusGroups = <String, NetRateLimit>{};
  final _listings = <String, ({String? name, bool listed})>{};

  /// Password tries from off the network, all together, and each address group's lockout.
  final NetRateLimit _offPasswordTries;
  final _lockouts = <String, _Lockout>{};
  static const _maxTracked = 1024;
  RawServerSocket? _server;
  Timer? _sweeper;
  final _hosts = <String, HostCore>{};
  final _outboxes = <String, _Outbox>{};
  final _peers = <String, _Peer>{};
  // Each session's last announced candidates, sent again to each member it welcomes after (one that reconnected
  // or joined since would otherwise keep the old paths).
  final _announced = <String, String>{};
  final _knocks = <String, Knock>{};
  int _next = 0, _sending = 0;
  bool _closed = false;

  /// Called when a device knocks; answer with [admit] or [refuse].
  void Function(Knock knock)? onKnock;

  /// Called when a knock ends without an answer (the device left, or it timed out).
  void Function(Knock knock)? onKnockGone;

  /// Takes connections to [NetSettings.adminPath] (the standalone server's admin protocol); with none set they are
  /// refused.
  void Function(NetAdminLink link)? onAdmin;

  /// The most authenticated admin connections at once ([NetAdminLink.authenticated]).
  int maxAdminConnections = 4;

  /// The most admin connections not yet authenticated, from this device and private networks and (a pool of their
  /// own) from off the network, and from one address group ([netAddressGroup]) at once. Kept small, so strangers
  /// can't hold the admin endpoint; an admin's connection authenticates with its first request.
  int maxPreAuthAdmin = 4;
  int maxPreAuthAdminPerAddress = 1;

  /// How long an admin connection has, from its WebSocket upgrade, to pair or send a signed request. Room for a
  /// password check (600,000 PBKDF2 rounds took 0.7 s on a desktop CPU, 2026-12-08; assumption: a few seconds on a
  /// small ARM board).
  Duration adminAuthTimeout = const Duration(seconds: 6);

  /// The largest message an admin connection may send.
  int maxAdminMessageBytes = 64 * 1024;

  /// Whether [member] may not join [sessionId] now (the server's admin removed it for a while); checked after the
  /// join's signature, before anything else.
  bool Function(String sessionId, String member)? refuseMember;

  /// The port it listens on, once started.
  int get port => _server?.port ?? requestedPort;

  @override
  String get description => 'tls-websocket ${boundAddress ?? ''}:$port';

  /// The address it listens on, once started (`::` when it took IPv6 and IPv4 together); before that the one given.
  String? get boundAddress {
    final a = _server?.address ?? address;
    return a is InternetAddress ? a.address : a as String?;
  }

  @override
  HostOutbox outboxFor(String sessionId) => _outboxes.putIfAbsent(sessionId, () => _Outbox(this));

  @override
  void attach(String sessionId, HostCore? host) {
    if (host == null) {
      _hosts.remove(sessionId);
      _announced.remove(sessionId);
    } else {
      _hosts[sessionId] = host;
    }
    // Connections belong to the host they joined: a new or recovered host starts with none, as after a restart.
    for (final p in _peers.values.where((p) => p.session == sessionId && p.stage != _Stage.opening).toList()) {
      if (p.stage == _Stage.knocking) {
        _refuseJoin(p, NetRefusal.closing, 'The session\'s host restarted: join again.');
      } else if (!identical(p.host, host)) {
        p.ws?.close(WsClose.goingAway, 'host restarted');
        _drop(p, 'host restarted');
      }
    }
  }

  @override
  Future<void> start() async {
    if (_server != null || _closed) return;
    final RawServerSocket s;
    if (address != null) {
      s = await RawServerSocket.bind(address, requestedPort);
    } else {
      // One dual-stack socket takes IPv6 and IPv4 (as mapped addresses); a system without IPv6 gets IPv4 alone.
      RawServerSocket? dual;
      try {
        dual = await RawServerSocket.bind(InternetAddress.anyIPv6, requestedPort, v6Only: false);
      } on SocketException {
        dual = null;
      }
      s = dual ?? await RawServerSocket.bind(InternetAddress.anyIPv4, requestedPort);
    }
    if (_closed) {
      await s.close();
      return;
    }
    _server = s;
    if (_customClassify == null) {
      await _readPrefixes();
      _prefixes = Timer.periodic(const Duration(seconds: 30), (_) => unawaited(_readPrefixes()));
    }
    _sweeper = Timer.periodic(_sweepEvery, (_) => _sweep());
    s.listen(_accept, onError: (Object _) {});
  }

  @override
  Future<void> stop() => shutdown();

  /// The knocks waiting for the owner, oldest first.
  List<Knock> get knocks => List.unmodifiable(_knocks.values);

  /// How many connections are open (in any stage).
  int get connectionCount => _peers.length;

  Duration get _sweepEvery {
    final a = settings.pingInterval, b = settings.idleTimeout ~/ 4;
    final d = a < b ? a : b;
    return d < const Duration(milliseconds: 20) ? const Duration(milliseconds: 20) : d;
  }

  // -------------------------------------------------------------------------------------------------------------
  // Opening

  /// Not yet a welcomed member nor a knock: still opening, or let in by the transport and waiting for the host core.
  static bool _unjoined(_Peer p) =>
      p.stage == _Stage.opening || ((p.stage == _Stage.admitted || p.stage == _Stage.admin) && !p.welcomed);

  void _accept(RawSocket socket) {
    final address = netAddressText(_addressOf(socket));
    final cls = _classOf(address);
    final off = isOffNetwork(cls);
    final group = netAddressGroup(address, ipv6Bits: off ? settings.offNetworkIPv6GroupBits : 64);
    // Peers from off the network have pools of their own, so they can't take the slots of this device's and its
    // network's peers. The rate limit is taken last, so connections refused for other reasons don't use it up.
    final side = _peers.values.where((p) => p.offNetwork == off);
    if (_closed ||
        !netAdmitsConnection(admission, cls) || _peers.length >= settings.maxConnections ||
        (off && side.length >= settings.maxOffNetworkConnections) ||
        _peers.values.where((p) => p.group == group).length >= settings.maxConnectionsPerAddress ||
        side.where(_unjoined).length >= (off ? settings.maxUnjoinedOffNetwork : settings.maxUnjoined) ||
        _peers.values.where((p) => p.group == group && _unjoined(p)).length >= settings.maxUnjoinedPerAddress ||
        !(off ? _accepts : _lanAccepts).take()) {
      socket.close();
      return;
    }
    final p = _Peer('n${_next++}', address, group, offNetwork: off)..raw = socket;
    _peers[p.id] = p;
    p.deadline = Timer(settings.handshakeTimeout, () => _drop(p, 'the join took too long'));
    unawaited(_open(p, socket));
  }

  static String _addressOf(RawSocket s) {
    try {
      return s.remoteAddress.address;
    } catch (_) {
      return '';
    }
  }

  Future<void> _open(_Peer p, RawSocket socket) async {
    try {
      // Closing the RawSocket ([_drop]) aborts this handshake when the deadline passes.
      final secure = await _secureAfterFirstByte(p, socket);
      if (p.gone) {
        await secure.close();
        return;
      }
      p.raw = secure;
      final channel = p.channel = ByteChannel(secure)..maxQueued = settings.maxQueuedBytesBeforeWelcome;
      final ws = await WsConnection.accept(channel, maxMessageBytes: settings.maxJoinBytes, pathPrefix: NetSettings.pathPrefix);
      if (p.gone) return ws.destroy('dropped');
      p.ws = ws;
      ws.onClose = (code, reason) => _gone(p);
      if (ws.requestPath == NetSettings.statusPath) return _answerStatus(p);
      if (ws.requestPath == NetSettings.adminPath) return _openAdmin(p, ws);
      final session = ws.requestPath.substring(NetSettings.pathPrefix.length);
      final host = _hosts[session];
      if (host == null || host.state != HostState.running) {
        return _refuseJoin(p, NetRefusal.noSession, 'There is no such session here.');
      }
      p.session = session;
      p.host = host;
      p.nonce = b64u(List.generate(32, (_) => _random.nextInt(256)));
      ws.onMessage = (text) => _joinMessage(p, text);
      ws.send(jsonEncode(challengeMessage(session, p.nonce!)));
    } catch (_) {
      _drop(p, 'the handshake failed');
    }
  }

  /// Admin connections that authenticated ([NetAdminLink.authenticated]).
  int get _adminsIn => _peers.values.where((o) => o.stage == _Stage.admin && o.welcomed).length;

  void _openAdmin(_Peer p, WsConnection ws) {
    final handler = onAdmin;
    // Only authenticated connections count against [maxAdminConnections]; the rest wait in a small pool per side
    // with one slot per address group, so one address can't take every admin slot before it proves anything.
    final waiting = _peers.values.where((o) => o.stage == _Stage.admin && !o.welcomed);
    if (handler == null ||
        _adminsIn >= maxAdminConnections ||
        waiting.where((o) => o.offNetwork == p.offNetwork).length >= maxPreAuthAdmin ||
        waiting.where((o) => o.group == p.group).length >= maxPreAuthAdminPerAddress) {
      ws.send(jsonEncode(refusedMessage(handler == null ? NetRefusal.noSession : NetRefusal.busy,
          handler == null ? 'This host takes no admin connections.' : 'Too many admin connections: try again shortly.')));
      ws.close(WsClose.policy, 'admin');
      return _gone(p, answered: true);
    }
    p.stage = _Stage.admin;
    p.deadline?.cancel();
    p.deadline = Timer(adminAuthTimeout, () => _drop(p, 'the admin did not authenticate in time'));
    ws.maxMessageBytes = maxAdminMessageBytes;
    // Answers (a log page, the session list) are larger than a join; the client reads them at once.
    p.channel?.maxQueued = 4 * 1024 * 1024;
    handler(_AdminLink(this, p));
  }

  /// The TLS handshake, started once the peer's first bytes (its ClientHello) arrive; an off-network peer that
  /// sends nothing within [NetSettings.offNetworkFirstByteTimeout] is dropped. The bytes already read and the
  /// socket's subscription are handed to [RawSecureSocket.secureServer] in the same event, so nothing is lost.
  Future<RawSecureSocket> _secureAfterFirstByte(_Peer p, RawSocket socket) {
    final done = Completer<RawSecureSocket>();
    final early = p.offNetwork ? Timer(settings.offNetworkFirstByteTimeout, () => _drop(p, 'no TLS hello in time')) : null;
    var started = false;
    void fail(Object e) {
      early?.cancel();
      if (!done.isCompleted) done.completeError(e);
    }

    late final StreamSubscription<RawSocketEvent> sub;
    sub = socket.listen((e) {
      if (started) return;
      if (e == RawSocketEvent.read) {
        final data = socket.read();
        if (data == null || data.isEmpty) return;
        started = true;
        early?.cancel();
        done.complete(RawSecureSocket.secureServer(socket, certificate.serverContext(), subscription: sub, bufferedData: data));
      } else if (e == RawSocketEvent.readClosed || e == RawSocketEvent.closed) {
        fail(const SocketException('closed before the TLS hello'));
      }
    }, onError: fail, onDone: () => fail(const SocketException('closed before the TLS hello')));
    return done.future;
  }

  Future<void> _joinMessage(_Peer p, String text) async {
    final ws = p.ws!;
    ws.onMessage = (_) => _refuseJoin(p, NetRefusal.invalid, 'Send one join, then wait for an answer.');
    final m = decodeNetMessage(text, maxChars: settings.maxJoinBytes);
    final join = m == null ? null : parseJoin(m);
    if (join == null) return _refuseJoin(p, NetRefusal.invalid, 'The join is malformed.');
    final signed = joinSigningBytes(sessionId: p.session!, fingerprint: certificate.fingerprint, nonce: p.nonce!);
    if (!await DeviceKey.verify(join.publicKey, signed, join.signature)) {
      return _refuseJoin(p, NetRefusal.invalid, 'The join\'s signature does not check.');
    }
    if (p.gone) return;
    final host = p.host!;
    if (!identical(_hosts[p.session], host)) return _refuseJoin(p, NetRefusal.noSession, 'The session\'s host restarted: join again.');
    final member = join.member;
    p.member = member;
    if (refuseMember?.call(p.session!, member) ?? false) {
      return _refuseJoin(p, NetRefusal.kicked, 'The server\'s admin removed you from this session for a while.');
    }
    final known = member == host.config.owner || host.knownMembers.contains(member);
    if (!netAdmitsJoin(admission,
        offNetwork: p.offNetwork, known: known, invite: join.invite != null,
        passwordLobby: host.config.lobby == Lobby.private && host.config.password != null)) {
      return _refuseJoin(p, NetRefusal.offNetwork, 'This session takes people from outside its network only with an invite or its password.');
    }
    if (known || join.invite == null) return _admitPeer(p);
    if (!_liveInvite(host, join.invite!)) {
      return _refuseJoin(p, NetRefusal.badInvite, 'This invite is not valid: it is wrong, used up or expired.');
    }
    for (final other in _peers.values.where((o) => o != p && o.stage == _Stage.knocking && o.member == member).toList()) {
      _refuseJoin(other, NetRefusal.replaced, 'You knocked again from another connection.');
    }
    // One invite, or one address group, can't fill the door with fresh device keys.
    final waiting = _peers.values.where((o) => o != p && o.stage == _Stage.knocking).toList();
    if (_knocks.length >= settings.maxKnocks ||
        waiting.where((o) => o.invite == join.invite).length >= settings.maxKnocksPerInvite ||
        waiting.where((o) => o.group == p.group).length >= settings.maxKnocksPerAddress) {
      return _refuseJoin(p, NetRefusal.busy, 'Too many people are waiting to join: try again shortly.');
    }
    p.deadline?.cancel();
    p.deadline = Timer(settings.knockTimeout, () => _refuseJoin(p, NetRefusal.knockExpired, 'Nobody answered your knock.'));
    p.stage = _Stage.knocking;
    p.invite = join.invite;
    final k = Knock._(p.id, p.session!, member, p.address, DateTime.now(), inviteSecretHash(join.invite!));
    _knocks[p.id] = k;
    ws.send(jsonEncode(knockMessage()));
    onKnock?.call(k);
  }

  static bool _liveInvite(HostCore host, String secret) {
    final inv = host.config.invites[inviteSecretHash(secret)];
    return inv != null && (inv.expiresAt ?? 0) > host.clock() && inv.usesLeft > 0;
  }

  void _admitPeer(_Peer p) {
    final host = p.host;
    final ws = p.ws;
    if (host == null || ws == null || p.gone) return;
    if (!identical(_hosts[p.session], host) || host.state != HostState.running) {
      return _refuseJoin(p, NetRefusal.noSession, 'The session\'s host is not running: join again later.');
    }
    // Until the host core's welcome the device is still a stranger: a deadline, a hello-sized message cap and a
    // small send queue ([_send] lifts them).
    p.deadline?.cancel();
    final hello = settings.helloTimeout < settings.admissionTimeout ? settings.helloTimeout : settings.admissionTimeout;
    p.deadline = Timer(hello, () => _drop(p, 'no hello in time'));
    _knocks.remove(p.id);
    p.stage = _Stage.admitted;
    ws.maxMessageBytes = settings.maxHelloBytes;
    ws.onMessage = (text) => _sessionMessage(p, text);
    ws.send(jsonEncode(admittedMessage(p.member!)));
    host.connect(p.id, address: p.group, invitesChecked: true, invite: p.invite);
  }

  /// Lets the knocking device in; false when that knock is no longer waiting.
  bool admit(String knockId) {
    final p = _peers[knockId];
    if (p == null || p.stage != _Stage.knocking) return false;
    _admitPeer(p);
    return true;
  }

  /// Turns the knocking device away; false when that knock is no longer waiting.
  bool refuse(String knockId, {String message = 'The host did not let you in.'}) {
    final p = _peers[knockId];
    if (p == null || p.stage != _Stage.knocking) return false;
    _refuseJoin(p, NetRefusal.notAdmitted, message);
    return true;
  }

  void _refuseJoin(_Peer p, String reason, String message) {
    final ws = p.ws;
    if (ws != null && !ws.isClosed) {
      ws.send(jsonEncode(refusedMessage(reason, message)));
      ws.close(WsClose.policy, reason);
    }
    _gone(p, answered: true);
  }

  // -------------------------------------------------------------------------------------------------------------
  // Status and candidates (joining by address, path switching)

  /// What the status answer says of session [sessionId]: its [name] (cleaned by the caller) and whether it is
  /// [listed], which shows the name and member counts to askers from off this host's network (on it, they always
  /// show). Unlisted is the default (owner, 2026-12-08).
  void describe(String sessionId, {String? name, bool listed = false}) {
    final n = name == null ? null : (name.length > 64 ? name.substring(0, 64) : name);
    _listings[sessionId] = (name: n, listed: listed);
  }

  /// The unauthenticated status answer: per running session, what a join needs, its id only when no invite is
  /// needed, and its name and member counts as [describe] allows; never an invite, token, owner or member id.
  /// Rate-limited for all askers together ([NetSettings.statusAnswersPerSecond]).
  void _answerStatus(_Peer p) {
    final key = _passwordGroup(p);
    if (!_statusGroups.containsKey(key) && _statusGroups.length >= _maxTracked) _statusGroups.remove(_statusGroups.keys.first);
    final mine = _statusGroups.putIfAbsent(
        key, () => NetRateLimit(perSecond: settings.statusAnswersPerGroupPerSecond, burst: settings.statusAnswerGroupBurst));
    // The group's own bucket first, so one group's flood doesn't drain the global ceiling for everyone.
    if (!mine.take() || !_statusAnswers.take()) return _refuseJoin(p, NetRefusal.busy, 'Too many status queries: try again shortly.');
    final running = [for (final e in _hosts.entries) if (e.value.state == HostState.running) e];
    final first = running.isEmpty ? null : running.first.value;
    final text = jsonEncode(statusMessage(
        // The app version only helps a scanner fingerprint the device: off the network it is left out.
        appVersion: p.offNetwork ? '' : first?.config.hostApp ?? '',
        protocol: collabProtocol,
        fileVersion: first?.config.fileVersion ?? 0,
        schemaHash: first?.schema.hash ?? ('0' * 64),
        sessions: [for (final e in running.take(maxStatusSessions)) _sessionStatus(e.key, e.value, offNetwork: p.offNetwork)]));
    p.ws?.send(text);
    p.ws?.close(WsClose.normal, 'status');
    _gone(p, answered: true);
  }

  HostSessionStatus _sessionStatus(String id, HostCore h, {required bool offNetwork}) {
    final c = h.config;
    final access = c.lobby == Lobby.private && c.password != null
        ? HostAccess.password
        : c.lobby == Lobby.public &&
                netAdmitsJoin(admission, offNetwork: offNetwork, known: false, invite: false, passwordLobby: false)
            ? HostAccess.open
            : HostAccess.invite;
    final l = _listings[id];
    final show = !offNetwork || (l?.listed ?? false);
    // Off the network an unlisted session's id stays with its invites: without it, nobody outside can even start
    // guessing its password (security review, 2026-12-08).
    return HostSessionStatus(
        access: access,
        sessionId: access == HostAccess.invite || !show ? null : id,
        name: show ? l?.name : null,
        members: show ? h.connectedMembers.length : null,
        maxMembers: show ? h.settings.maxMembers : null);
  }

  /// Tells every welcomed member of [sessionId] the host's [candidates] (before its paths change, so members can
  /// move first); returns how many it reached.
  int announceCandidates(String sessionId, List<InviteCandidate> candidates) {
    if (candidates.isEmpty) return 0;
    final text = netCandidatesMessage(candidates);
    _announced[sessionId] = text;
    var n = 0;
    for (final p in _peers.values.toList()) {
      if (p.session != sessionId || p.stage != _Stage.admitted || !p.welcomed || p.gone) continue;
      p.ws?.send(text);
      n++;
    }
    return n;
  }

  // -------------------------------------------------------------------------------------------------------------
  // Password tries (security review, 2026-12-08)

  /// What password tries and status answers count against: an off-network IPv4 peer's /24 (one subscriber or
  /// scanner rarely has more), an off-network IPv6 peer's group (/56 by default), and a local peer's own group, so
  /// strangers can't lock out the host's own network.
  String _passwordGroup(_Peer p) {
    if (!p.offNetwork) return 'lan:${p.group}';
    final a = InternetAddress.tryParse(p.group);
    if (a != null && a.type == InternetAddressType.IPv4) return 'off:${a.rawAddress.take(3).join('.')}.0/24';
    return 'off:${p.group}';
  }

  int get _nowMs => DateTime.now().millisecondsSinceEpoch;

  /// Null when [p]'s password try may reach the host core, else why not: its address group is locked out, or (from
  /// off the network) the off-network budget is spent.
  String? _passwordGate(_Peer p) {
    final l = _lockouts[_passwordGroup(p)];
    if (l != null && l.until > _nowMs) return 'Too many wrong passwords from your network: wait and try again later.';
    if (p.offNetwork && !_offPasswordTries.take()) return 'Too many password tries: wait a minute and try again.';
    p.passwordTried = true;
    return null;
  }

  void _passwordFailed(_Peer p) {
    final now = _nowMs;
    if (_lockouts.length >= _maxTracked) _lockouts.removeWhere((_, l) => l.until <= now && l.fails.every((t) => now - t > settings.maxPasswordLockout.inMilliseconds));
    if (_lockouts.length >= _maxTracked) _lockouts.remove(_lockouts.keys.first);
    final l = _lockouts.putIfAbsent(_passwordGroup(p), _Lockout.new);
    final window = settings.passwordLockout.inMilliseconds;
    l.fails
      ..removeWhere((t) => now - t > window)
      ..add(now);
    if (l.fails.length >= settings.passwordFailuresBeforeLockout) {
      l.count++;
      final ms = (window * (1 << (l.count - 1).clamp(0, 20))).clamp(window, settings.maxPasswordLockout.inMilliseconds);
      l.until = now + ms;
      l.fails.clear();
    }
  }

  // -------------------------------------------------------------------------------------------------------------
  // The session

  void _sessionMessage(_Peer p, String text) {
    final host = p.host!;
    final ClientMessage m;
    try {
      m = decodeClientMessage(text, host.settings.limits);
    } on CollabDecodeError catch (e) {
      return _endSession(p, Refused.invalid, 'Unreadable message: ${e.message}');
    }
    if (m is Hello && m.member != p.member) {
      return _endSession(p, Refused.unauthorized, 'A hello must name the member id of the device that joined.');
    }
    if (m is Hello && !p.welcomed && !p.passwordTried && m.password != null && p.invite == null &&
        m.member != host.config.owner && !host.knownMembers.contains(m.member)) {
      final refusal = _passwordGate(p);
      if (refusal != null) return _endSession(p, Refused.rateLimited, refusal);
    }
    if (++p.queued > settings.maxQueuedMessages) return _endSession(p, Refused.rateLimited, 'Too many messages: reconnect shortly.');
    p.chain = p.chain.then((_) async {
      p.queued--;
      if (p.gone || !identical(_hosts[p.session], host)) return;
      if (m is Hello && !p.welcomed && !p.helloSeen) {
        // The hello reached the host core: from here the admission deadline runs instead of the hello one.
        p.helloSeen = true;
        _awaitWelcome(p, host);
      }
      try {
        await host.receive(p.id, m);
      } catch (_) {
        // A failed host is the owner's to recover; this connection can't go on with it.
        _drop(p, 'the host stopped');
      }
    });
  }

  /// From the hello reaching [host] to its welcome: [NetSettings.admissionTimeout], extended while the host core
  /// is still checking (or has queued) the hello's password, since a flood of other tries must not push an honest
  /// joiner out. The host core's own bounds (its password queue and tries per minute) bound that wait.
  void _awaitWelcome(_Peer p, HostCore host) {
    p.deadline?.cancel();
    p.deadline = Timer(settings.admissionTimeout, () {
      if (p.gone || p.welcomed) return;
      if (identical(_hosts[p.session], host) && host.checkingPassword(p.id)) return _awaitWelcome(p, host);
      _drop(p, 'no welcome from the host in time');
    });
  }

  void _endSession(_Peer p, String reason, String message) {
    final ws = p.ws;
    if (ws != null && !ws.isClosed) {
      ws.send(encodeMessage(Refused(epoch: p.host?.epoch ?? 0, reason: reason, message: message)));
      ws.close(WsClose.policy, reason);
    }
    _gone(p);
  }

  // What each session's outbox does; connection ids are unique across sessions.
  void _send(String connection, HostMessage message) {
    final p = _peers[connection];
    if (p == null || p.stage != _Stage.admitted) return;
    if (message is Refused && message.reason == Refused.wrongPassword && p.passwordTried) _passwordFailed(p);
    final welcome = message is Welcome && !p.welcomed;
    if (welcome) {
      p.welcomed = true;
      p.deadline?.cancel();
      p.deadline = null;
      p.ws?.maxMessageBytes = settings.maxHostInboundBytes;
      p.channel?.maxQueued = settings.maxQueuedBytesAfterWelcome;
    }
    // A send can drop the connection (its queue is full): [_gone] then tells the host core later, not from inside
    // the host core's own send.
    _sending++;
    try {
      p.ws?.send(encodeMessage(message));
      // After the welcome, a member hears the paths the host announced before it joined or reconnected.
      if (welcome && p.stage == _Stage.admitted && !p.gone) {
        if (_announced[p.session] case final text?) p.ws?.send(text);
      }
    } finally {
      _sending--;
    }
  }

  void _close(String connection, String reason) {
    final p = _peers[connection];
    if (p == null) return;
    p.ws?.close(WsClose.normal, reason);
    _gone(p);
  }

  // -------------------------------------------------------------------------------------------------------------
  // Ending

  void _sweep() {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final p in _peers.values.toList()) {
      final ws = p.ws;
      if (ws == null || p.stage == _Stage.opening) continue;
      // Before the welcome only whole messages count: pings alone don't hold a slot ([NetSettings.idleTimeout]).
      final heard = (p.stage == _Stage.admitted || p.stage == _Stage.admin) && !p.welcomed ? ws.lastData : ws.lastHeard;
      if (now - heard > settings.idleTimeout.inMilliseconds) _drop(p, 'idle');
    }
  }

  void _drop(_Peer p, String why) {
    if (p.gone) return;
    final ws = p.ws;
    if (ws != null) {
      ws.destroy(why);
    } else {
      p.raw?.close();
    }
    _gone(p);
  }

  void _gone(_Peer p, {bool answered = false}) {
    if (p.gone) return;
    p.gone = true;
    p.deadline?.cancel();
    _peers.remove(p.id);
    final k = _knocks.remove(p.id);
    if (k != null && !answered) onKnockGone?.call(k);
    final adminClosed = p.adminClosed;
    p.adminClosed = null;
    adminClosed?.call();
    final host = p.host;
    if (p.stage == _Stage.admitted && host != null && identical(_hosts[p.session], host)) {
      if (_sending == 0) {
        host.disconnect(p.id);
      } else {
        scheduleMicrotask(() {
          if (identical(_hosts[p.session], host)) host.disconnect(p.id);
        });
      }
    }
    if (p.ws == null) p.raw?.close();
  }

  /// Stops listening and ends every connection.
  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    _sweeper?.cancel();
    _prefixes?.cancel();
    await _server?.close();
    for (final p in _peers.values.toList()) {
      if (p.stage == _Stage.knocking) {
        _refuseJoin(p, NetRefusal.closing, 'The host is closing.');
      } else {
        p.ws?.close(WsClose.goingAway, 'closing');
        _drop(p, 'closing');
      }
    }
  }
}

class _AdminLink implements NetAdminLink {
  _AdminLink(this._net, this._p);
  final NetHost _net;
  final _Peer _p;

  @override
  String get address => _p.address;

  @override
  bool get offNetwork => _p.offNetwork;

  @override
  String get fingerprint => _net.certificate.fingerprint;

  @override
  void send(String text) {
    if (!_p.gone) _p.ws?.send(text);
  }

  @override
  void close([String reason = '']) {
    if (_p.gone) return;
    _p.ws?.close(WsClose.normal, reason);
    _net._gone(_p);
  }

  @override
  set onMessage(void Function(String text)? f) => _p.ws?.onMessage = f;

  @override
  set onClose(void Function()? f) {
    if (_p.gone) {
      f?.call();
    } else {
      _p.adminClosed = f;
    }
  }

  @override
  bool authenticated() {
    if (_p.gone) return false;
    if (_p.welcomed) return true;
    if (_net._adminsIn >= _net.maxAdminConnections) {
      _p.ws?.send(jsonEncode(refusedMessage(NetRefusal.busy, 'Too many admin connections: try again shortly.')));
      _p.ws?.close(WsClose.policy, 'admin');
      _net._gone(_p, answered: true);
      return false;
    }
    _p.welcomed = true;
    _p.deadline?.cancel();
    _p.deadline = null;
    return true;
  }
}

class _Outbox implements HostOutbox, HostBacklog {
  _Outbox(this._net);
  final NetHost _net;

  @override
  int queuedBytes(String connection) => _net._peers[connection]?.channel?.queued ?? 0;

  @override
  void send(String connection, HostMessage message) => _net._send(connection, message);

  @override
  void close(String connection, String reason) => _net._close(connection, reason);
}

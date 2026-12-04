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
import '../limits.dart';
import 'certificate.dart';
import 'channel.dart';
import 'der.dart';
import 'device_key.dart';
import 'join.dart';
import 'websocket.dart';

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

/// What a connection's address counts as for the per-address limits: an IPv4 address itself (an IPv4-mapped IPv6
/// address as that IPv4 address), and an IPv6 address's /64 network, since one device can hold a whole /64 and
/// pick a fresh address in it for each connection. Anything unparsable stays as it is.
String netAddressGroup(String address) {
  final a = InternetAddress.tryParse(address);
  if (a == null || a.type != InternetAddressType.IPv6) return address;
  final b = a.rawAddress;
  if (b.length != 16) return address;
  var mapped = b[10] == 0xff && b[11] == 0xff;
  for (var i = 0; i < 10 && mapped; i++) {
    mapped = b[i] == 0;
  }
  if (mapped) return b.sublist(12).join('.');
  return '${[for (var i = 0; i < 8; i += 2) ((b[i] << 8) | b[i + 1]).toRadixString(16)].join(':')}::/64';
}

/// Whether [a] is this device or on its local network: loopback (only with [loopback]), IPv4 private (10/8,
/// 172.16/12, 192.168/16) or link-local (169.254/16), IPv6 link-local (fe80::/10) or unique local (fc00::/7), and
/// an IPv4-mapped IPv6 address as its IPv4 address. Carrier-grade NAT space (100.64/10) is not: a carrier gives it
/// to many subscribers, so a phone on mobile data would be reachable from strangers' devices; nor are public,
/// multicast, broadcast or unspecified addresses.
bool isLanAddress(InternetAddress a, {bool loopback = true}) {
  var b = a.rawAddress;
  if (b.length == 16) {
    var mapped = b[10] == 0xff && b[11] == 0xff;
    for (var i = 0; i < 10 && mapped; i++) {
      mapped = b[i] == 0;
    }
    if (mapped) {
      b = b.sublist(12);
    } else {
      var isLoop = b[15] == 1;
      for (var i = 0; i < 15 && isLoop; i++) {
        isLoop = b[i] == 0;
      }
      if (isLoop) return loopback;
      if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return true;  // fe80::/10
      return (b[0] & 0xfe) == 0xfc;  // fc00::/7
    }
  }
  if (b.length != 4) return false;
  if (b[0] == 127) return loopback;
  if (b[0] == 10) return true;
  if (b[0] == 172 && (b[1] & 0xf0) == 16) return true;
  if (b[0] == 192 && b[1] == 168) return true;
  return b[0] == 169 && b[1] == 254;
}

enum _Stage { opening, knocking, admitted }

class _Peer {
  _Peer(this.id, this.address) : group = netAddressGroup(address);
  final String id;
  final String address;

  /// What the per-address limits count against ([netAddressGroup]).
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
  /// A listener on [address] (every IPv4 interface by default) and [port] (0: any free one), presenting
  /// [certificate]; it listens from [start].
  NetHost(
      {required this.certificate,
      Object? address,
      this.requestedPort = 0,
      this.settings = const NetSettings(),
      this.lanOnly = false,
      Random? random})
      : address = address ?? InternetAddress.anyIPv4,
        _random = random ?? Random.secure();

  final HostCertificate certificate;
  final NetSettings settings;
  final Object address;
  final int requestedPort;

  /// Takes connections only from this device and its local network ([isLanAddress]), closing any other before
  /// TLS: the in-app host listens on every interface, mobile data and VPNs included. The standalone host leaves
  /// it off and relies on its `--bind` address.
  final bool lanOnly;
  final Random _random;
  RawServerSocket? _server;
  Timer? _sweeper;
  final _hosts = <String, HostCore>{};
  final _outboxes = <String, _Outbox>{};
  final _peers = <String, _Peer>{};
  final _knocks = <String, Knock>{};
  int _next = 0, _sending = 0;
  bool _closed = false;

  /// Called when a device knocks; answer with [admit] or [refuse].
  void Function(Knock knock)? onKnock;

  /// Called when a knock ends without an answer (the device left, or it timed out).
  void Function(Knock knock)? onKnockGone;

  /// The port it listens on, once started.
  int get port => _server?.port ?? requestedPort;

  @override
  String get description => 'tls-websocket ${address is InternetAddress ? (address as InternetAddress).address : address}:$port';

  @override
  HostOutbox outboxFor(String sessionId) => _outboxes.putIfAbsent(sessionId, () => _Outbox(this));

  @override
  void attach(String sessionId, HostCore? host) {
    if (host == null) {
      _hosts.remove(sessionId);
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
    final s = _server = await RawServerSocket.bind(address, requestedPort);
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
  static bool _unjoined(_Peer p) => p.stage == _Stage.opening || (p.stage == _Stage.admitted && !p.welcomed);

  void _accept(RawSocket socket) {
    final address = _addressOf(socket);
    final group = netAddressGroup(address);
    final from = InternetAddress.tryParse(address);
    if (_closed ||
        (lanOnly && (from == null || !isLanAddress(from))) || _peers.length >= settings.maxConnections ||
        _peers.values.where((p) => p.group == group).length >= settings.maxConnectionsPerAddress ||
        _peers.values.where(_unjoined).length >= settings.maxUnjoined ||
        _peers.values.where((p) => p.group == group && _unjoined(p)).length >= settings.maxUnjoinedPerAddress) {
      socket.close();
      return;
    }
    final p = _Peer('n${_next++}', address)..raw = socket;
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
      final secure = await RawSecureSocket.secureServer(socket, certificate.serverContext());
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
    if (member == host.config.owner || host.knownMembers.contains(member) || join.invite == null) return _admitPeer(p);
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
    if (message is Welcome && !p.welcomed) {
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
      final heard = p.stage == _Stage.admitted && !p.welcomed ? ws.lastData : ws.lastHeard;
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

// Hosting a live-collaboration session from inside the app: the session's NetHost and HostCore run on a collab
// isolate of their own (sockets, TLS, the WAL), the platform's host service keeps the app alive with its
// notification while the session runs (lib/platform/session_host_service.dart), and LAN discovery advertises it
// with non-secret facts only (lib/platform/nsd.dart). Started only from the session sheet, behind the collaboration
// flag (live_link.dart).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/net/portmap/portmap.dart' show PortMapResult;

import '../../platform/nsd.dart';
import '../../platform/session_host_service.dart';
import 'cross_network.dart';
import 'network_settings.dart';
import 'reachability.dart';

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// What a hosted session starts with. [ownerToken] and the invite hashes stay on this device: they reach the
/// collab isolate and the session's storage only, never an advertisement.
class HostingRequest {
  HostingRequest({
    required this.sessionId,
    required this.owner,
    required this.ownerToken,
    required this.hostApp,
    required this.fileVersion,
    this.displayName,
    this.lobby = Lobby.private,
    this.password,
    this.invites = const {},
    this.port = 0,
    this.bindAddress,
    this.admission = NetAdmission.lan,
    this.advertise = true,
    this.listed = false,
    this.memberCopies = MemberCopies.byRole,
    this.terms,
    this.maxMembers = 8,
    this.defaultRole = Role.collaborator,
  }) {
    // The session id names the session's storage folder: checked before any path is made from it.
    if (!isValidSessionId(sessionId)) throw ArgumentError.value(sessionId, 'sessionId');
    if (!AuthorIds.isValid(owner)) throw ArgumentError.value(owner, 'owner');
    if (ownerToken.length < minProposedToken || ownerToken.length > 256) {
      throw ArgumentError('the owner token must be $minProposedToken to 256 characters');
    }
    if (maxMembers < 1 || maxMembers > 64) throw ArgumentError.value(maxMembers, 'maxMembers');
    if (terms != null && !isTermsWord(terms!)) throw ArgumentError.value(terms, 'terms');
  }

  final String sessionId;

  /// The project owner's member id.
  final String owner;

  /// The owner's secret token (at least 128 random bits), which the owner's own client sends in its hello.
  final String ownerToken;
  final String hostApp;
  final int fileVersion;

  /// The name shown in the notification and advertised on the network, when the host chose one; else
  /// [defaultSessionName], never the project's name by default.
  final String? displayName;
  final Lobby lobby;

  /// A private lobby's password hash, if any.
  final PasswordHash? password;

  /// Live invites by secret hash ([inviteSecretHash]), each with the role it grants.
  final Map<String, Role> invites;

  /// The port to listen on (0: any free one).
  final int port;

  /// The local address to listen on; null: with [NetAdmission.lan], the Wi-Fi or Ethernet address when the platform
  /// knows it ([LanDiscovery.lanAddress]), else every interface; with any other [admission], every interface (IPv6
  /// and IPv4 where the system allows), mobile data included.
  final String? bindAddress;

  /// Who may connect (`NetHost.admission`). [NetAdmission.lan] (the default) takes only peers on this device or its
  /// local network, and on Android refuses to host without Wi-Fi or Ethernet.
  final NetAdmission admission;

  /// Whether to advertise the session on the local network.
  final bool advertise;

  /// Whether the host's status answer shows the session's name and member count to askers from off its network
  /// (`NetHost.describe`; default off, owner 2026-12-08).
  final bool listed;

  /// Which members get the copy grant (`render_export`) when they are admitted ([HostSettings.memberCopies]).
  final MemberCopies memberCopies;

  /// The session's contribution terms word, sent in every welcome ([HostSettings.terms]).
  final String? terms;

  /// The most members connected at once ([HostSettings.maxMembers]).
  final int maxMembers;

  /// The role a member who joins without an invite gets (a public lobby, or the password) ([HostSettings.defaultRole]).
  final Role defaultRole;
}

/// One member of the hosted session as the collab isolate reports it: its id, whether it is connected and its grants.
class HostingMember {
  const HostingMember(this.id, {required this.connected, required this.grants});
  final String id;
  final bool connected;
  final List<Grant> grants;
}

/// The host could not start.
class HostingError implements Exception {
  HostingError(this.message);
  final String message;
  @override
  String toString() => 'HostingError: $message';
}

/// A device waiting to be let in, as the collab isolate reports it.
class HostingKnock {
  const HostingKnock(this.id, this.member, this.address);
  final String id;
  final String member;
  final String address;
}

enum HostingState { idle, starting, running, stopping }

/// The in-app host: one session at a time.
class SessionHosting {
  SessionHosting(
      {required this.service,
      required this.discovery,
      required this.dataDir,
      NetSettings? netSettings,
      bool? allowAnyInterface,
      CrossNetworkSettings? crossNetwork,
      this.mappingStorePath,
      this.crossEnv})
      : netSettings = netSettings ?? const NetSettings(),
        crossNetwork = crossNetwork ?? CrossNetworkSettings(),
        allowAnyInterface = allowAnyInterface ?? !Platform.isAndroid;

  /// The settings for hosting across networks, read at each [start] (router port opening, STUN, candidate kinds,
  /// self-test).
  CrossNetworkSettings crossNetwork;

  /// Where the router mapping record is kept (in the app's support folder), so the next start removes a mapping a
  /// killed run left behind; null keeps it in memory.
  final String? mappingStorePath;

  /// The platform parts [CrossNetworkHost] uses (tests replace them).
  final CrossNetworkEnv? crossEnv;

  final SessionHostService service;
  final LanDiscovery discovery;

  /// Where hosted sessions keep their storage (one folder per session id).
  final Directory dataDir;
  final NetSettings netSettings;

  /// Whether the host may listen on every IPv4 interface when the platform knows no Wi-Fi or Ethernet address
  /// (desktop and tests). Off on Android: there, without one the phone is on mobile data, a VPN or its own hotspot,
  /// where peers in private ranges are a carrier's or a VPN's, not the user's own network, so it does not host.
  final bool allowAnyInterface;

  /// Counts a started session for anonymous telemetry (nothing else leaves the host isolate yet); null: nowhere.
  CollabDiagnostics? diagnostics;

  HostingState _state = HostingState.idle;
  HostingRequest? _request;
  Isolate? _isolate;
  SendPort? _commands;
  ReceivePort? _events, _exit;
  Completer<void>? _stopped;
  StreamSubscription<void>? _stopButton;
  int? _port;
  String? _bound;
  int _members = 0;
  bool _serviceRunning = false, _advertised = false;
  final _knocks = <String, HostingKnock>{};
  var _roster = const <HostingMember>[];

  // Invites added live, by session id: kept over later recoveries and restarts as if the request named them.
  final _added = <String, Map<String, Role>>{};
  final _changes = StreamController<void>.broadcast();
  final _candidateChanges = StreamController<List<InviteCandidate>>.broadcast();
  CrossNetworkHost? _cross;
  StreamSubscription<void>? _crossSub;
  Future<void>? _outside;

  HostingState get state => _state;

  /// The port the session listens on, while running.
  int? get port => _port;

  /// The local address the session listens on, while running ('0.0.0.0': every interface, IPv6 too where the
  /// system allows).
  String? get bindAddress => _bound;

  /// How many members are connected.
  int get members => _members;

  /// Whether the platform's host service is up (false where there is none, or Android refused it).
  bool get serviceRunning => _serviceRunning;

  /// Whether the session is advertised on the local network.
  bool get advertised => _advertised;

  /// Every member the session knows (removed ones have no grants), as the collab isolate last reported them.
  List<HostingMember> get roster => _roster;

  /// The knocks waiting for an answer, oldest first.
  List<HostingKnock> get knocks => List.unmodifiable(_knocks.values);

  /// Each change of state, members, knocks, candidates or reachability.
  Stream<void> get changes => _changes.stream;

  /// Where invites point while running ([CrossNetworkHost.candidates]): empty when not running.
  List<InviteCandidate> get candidates => _cross?.candidates ?? const [];

  /// Each new list of [candidates] after the first (members were told before this fires).
  Stream<List<InviteCandidate>> get candidateChanges => _candidateChanges.stream;

  /// How the session can be reached from other networks; null when not running.
  ReachabilityReport? get reachability => _cross?.report;

  /// The router mapping's latest outcome, when a mapper runs (only under a non-LAN policy with port opening on).
  PortMapResult? get mapping => _cross?.mapping;

  /// Whether a screen should ask the user about STUN now ([answerStun]).
  bool get needsStunConsent => _cross?.needsStunConsent ?? false;

  /// Completes when the router, STUN and the self-test have had their first go (at once under the LAN policy).
  Future<void> get outsideReady => _outside ?? Future.value();

  /// The user's STUN answer for the running session; the caller saves it in the settings too.
  Future<void> answerStun(bool allow) async {
    crossNetwork = crossNetwork.copyWith(stun: allow ? StunMode.on : StunMode.off);
    await _cross?.answerStun(allow);
  }

  /// The user confirmed the guessed router.
  Future<void> confirmGateway() async => _cross?.confirmGateway();

  /// Tries the outside addresses from this device again.
  Future<void> selfTest() async => _cross?.selfTest();

  /// The platform reports another network (Wi-Fi changed, mobile data): addresses are read again.
  Future<void> networkChanged() async => _cross?.networkChanged();

  /// Starts hosting [request] with [certificate]: the collab isolate first (throws [HostingError] when it can't
  /// listen or the session can't be opened), then the host service, then the advertisement.
  Future<void> start(HostingRequest request, HostCertificate certificate) async {
    if (_state != HostingState.idle) throw StateError('already hosting');
    _state = HostingState.starting;
    _request = request;
    _changed();
    final started = Completer<int>();
    final events = _events = ReceivePort();
    final exit = _exit = ReceivePort();
    _stopped = Completer<void>();
    events.listen((m) => _onEvent(m, started));
    exit.listen((_) => _onExit(started));
    try {
      final any = InternetAddress.anyIPv4.address;
      // Off the local network a host may run on mobile data, so only the LAN policy needs Wi-Fi or Ethernet.
      final lan = request.admission == NetAdmission.lan;
      final bind = request.bindAddress ?? (lan ? await discovery.lanAddress() ?? (allowAnyInterface ? any : null) : any);
      if (bind == null || (lan && bind == any && !allowAnyInterface)) {
        throw HostingError('Hosting needs Wi-Fi or Ethernet: connect to your local network and try again.');
      }
      final a = InternetAddress.tryParse(bind);
      if (a == null || (lan && bind != any && !isLanAddress(a))) {
        throw HostingError('$bind is not an address on this device\'s local network');
      }
      _bound = bind;
      _isolate = await Isolate.spawn(_hostMain, _spec(request, certificate, events.sendPort, bind),
          onExit: exit.sendPort, debugName: 'collab host');
      _port = await started.future;
    } on Object catch (e) {
      await _teardown();
      throw e is HostingError ? e : HostingError('the host could not start: $e');
    }
    _state = HostingState.running;
    final cross = _cross = CrossNetworkHost(
        port: _port!,
        admission: request.admission,
        settings: crossNetwork,
        fingerprint: certificate.fingerprint,
        boundAddress: _bound == InternetAddress.anyIPv4.address ? null : _bound,
        onLocalNetwork: await discovery.lanAddress() != null,
        mappingStorePath: mappingStorePath,
        env: crossEnv);
    // Members hear of new paths over their live links before invites change; then the screens.
    cross.onCandidates = (c) {
      _commands?.send({'op': 'candidates', 'c': [for (final x in c) x.encode()]});
      if (!_candidateChanges.isClosed) _candidateChanges.add(c);
    };
    _crossSub = cross.changes.listen((_) => _changed());
    await cross.gather();
    // Under a non-LAN policy the router mapping, STUN and the self-test take seconds: they report as they finish.
    _outside = cross.startOutside();
    _stopButton = service.stopRequests.listen((_) => unawaited(stop()));
    _serviceRunning = await service.show(name: _displayName, members: 0);
    if (request.advertise && _state == HostingState.running) {
      _advertised = await discovery.register(
          SessionAdvert(displayName: request.displayName, port: _port!));
    }
    _changed();
  }

  String get _displayName => cleanSessionName(_request?.displayName ?? '') ?? defaultSessionName;

  Map<String, Object?> _spec(HostingRequest r, HostCertificate cert, SendPort reply, String bind) => {
        'reply': reply,
        // Every interface ('0.0.0.0' here) becomes the collab isolate's dual-stack listener.
        'bind': bind == InternetAddress.anyIPv4.address ? null : bind,
        'admission': r.admission.name,
        'dir': '${dataDir.path}${Platform.pathSeparator}${r.sessionId}',
        'certificate': cert.toJson(),
        'sessionId': r.sessionId,
        'owner': r.owner,
        'ownerToken': r.ownerToken,
        'hostApp': r.hostApp,
        'fileVersion': r.fileVersion,
        'lobby': r.lobby.name,
        'password': r.password?.encoded,
        'invites': {for (final e in r.invites.entries) e.key: e.value.wire},
        // Added live before: a recovery keeps those still stored; a new session never starts with them.
        'added': [...?_added[r.sessionId]?.keys],
        'port': r.port,
        'name': cleanSessionName(r.displayName ?? '') ?? defaultSessionName,
        'listed': r.listed,
        'net': _netSpec(crossNetwork.toNetSettings(netSettings)),
        'host': {'copies': r.memberCopies.wire, 'terms': r.terms, 'maxMembers': r.maxMembers, 'role': r.defaultRole.wire},
      };

  void _onEvent(Object? m, Completer<int> started) {
    if (m is! Map) return;
    switch (m['ev']) {
      case 'ready':
        _commands = m['commands'] as SendPort?;
      case 'started':
        if (!started.isCompleted) {
          started.complete(m['port'] as int);
          notifyDiagnostics(diagnostics, (d) => d.sessionHosted());
        }
      case 'failed':
        if (!started.isCompleted) started.completeError(HostingError(m['error'] as String? ?? 'unknown'));
      case 'knock':
        final k = HostingKnock(m['id'] as String, m['member'] as String, m['address'] as String);
        _knocks[k.id] = k;
        _changed();
      case 'knockGone':
        if (_knocks.remove(m['id']) != null) _changed();
      case 'members':
        final n = m['count'] as int;
        if (n != _members) {
          _members = n;
          if (_serviceRunning && _state == HostingState.running) {
            unawaited(service.show(name: _displayName, members: n));
          }
          _changed();
        }
      case 'roster':
        final list = m['members'];
        if (list is! List) return;
        _roster = List.unmodifiable([
          for (final e in list)
            if (e is Map && e['id'] is String)
              HostingMember(e['id'] as String, connected: e['on'] == true, grants: [
                for (final g in (e['grants'] as List? ?? const []))
                  if (g is List && g.length == 2 && Capability.byWire('${g[0]}') != null) Grant(Capability.byWire('${g[0]}')!, '${g[1]}'),
              ]),
        ]);
        _changed();
      case 'stopped':
        _stopped?.complete();
    }
  }

  void _onExit(Completer<int> started) {
    if (!started.isCompleted) started.completeError(HostingError('the host stopped while starting'));
    if (!(_stopped?.isCompleted ?? true)) _stopped!.complete();
    // The isolate ended without being asked (a crash): the service and the advertisement go with it.
    if (_state == HostingState.running) unawaited(stop());
  }

  /// Lets a knocking device in.
  void admit(String knockId) {
    if (_knocks.remove(knockId) == null) return;
    _commands?.send({'op': 'admit', 'id': knockId});
    _changed();
  }

  /// Turns a knocking device away.
  void refuse(String knockId) {
    if (_knocks.remove(knockId) == null) return;
    _commands?.send({'op': 'refuse', 'id': knockId});
    _changed();
  }

  /// The invites [addInvite] added to session [sessionId] while this controller ran it. A restart through this
  /// controller keeps them as if its request named them; a restart after the app itself restarts keeps them only
  /// when its request names them (pass these). Either way only one still stored and unused stays live.
  Map<String, Role> addedInvites(String sessionId) => Map.unmodifiable(_added[sessionId] ?? const {});

  /// Adds a live invite by its secret's hash ([inviteSecretHash]) to the running session; false when it is not
  /// running, the invite table is full or the hash is already there.
  Future<bool> addInvite(String secretHash, {Role role = Role.collaborator, int uses = 1}) async {
    final c = _commands;
    if (_state != HostingState.running || c == null || !_hex64.hasMatch(secretHash) || uses < 1) return false;
    final reply = ReceivePort();
    final session = _request!.sessionId;
    c.send({'op': 'invite', 'hash': secretHash, 'role': role.wire, 'uses': uses, 'reply': reply.sendPort});
    try {
      final ok = await reply.first.timeout(const Duration(seconds: 5)) == true;
      if (ok) (_added[session] ??= {})[secretHash] = role;
      return ok;
    } on TimeoutException {
      return false;
    } finally {
      reply.close();
    }
  }

  /// Revokes the live invite whose secret hashes to [secretHash] (unused, or with uses left), and refuses the knocks
  /// waiting with it; false when it is not running or no such invite is live.
  Future<bool> revokeInvite(String secretHash) async {
    final c = _commands;
    if (_state != HostingState.running || c == null || !_hex64.hasMatch(secretHash)) return false;
    final reply = ReceivePort();
    _added[_request!.sessionId]?.remove(secretHash);
    c.send({'op': 'revoke', 'hash': secretHash, 'reply': reply.sendPort});
    try {
      return await reply.first.timeout(const Duration(seconds: 5)) == true;
    } on TimeoutException {
      return false;
    } finally {
      reply.close();
    }
  }

  /// Stops hosting: the advertisement goes, then the host (every connection closed, the log synced), then the
  /// service and its notification. Safe to call at any time.
  Future<void> stop() async {
    if (_state == HostingState.idle || _state == HostingState.stopping) return;
    _state = HostingState.stopping;
    _changed();
    await _teardown();
  }

  Future<void> _teardown() async {
    await _stopButton?.cancel();
    _stopButton = null;
    // The router mapping goes first: nothing outside points at a port that is about to close.
    final cross = _cross;
    _cross = null;
    await _crossSub?.cancel();
    _crossSub = null;
    await cross?.stop();
    _outside = null;
    if (_advertised) await discovery.unregister();
    _advertised = false;
    final isolate = _isolate;
    if (isolate != null) {
      _commands?.send({'op': 'stop'});
      try {
        await _stopped!.future.timeout(const Duration(seconds: 5));
      } on TimeoutException {
        isolate.kill(priority: Isolate.immediate);
      }
    }
    if (_serviceRunning) await service.hide();
    _serviceRunning = false;
    _events?.close();
    _exit?.close();
    _events = _exit = null;
    _isolate = null;
    _commands = null;
    _port = null;
    _bound = null;
    _members = 0;
    _roster = const [];
    _knocks.clear();
    _request = null;
    _state = HostingState.idle;
    _changed();
  }

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }
}

Map<String, Object?> _netSpec(NetSettings s) => {
      'handshakeMs': s.handshakeTimeout.inMilliseconds,
      'idleMs': s.idleTimeout.inMilliseconds,
      'pingMs': s.pingInterval.inMilliseconds,
      'knockMs': s.knockTimeout.inMilliseconds,
      'newPerSecond': s.newConnectionsPerSecond,
      'newBurst': s.newConnectionBurst,
      'newLanPerSecond': s.newLanConnectionsPerSecond,
      'newLanBurst': s.newLanConnectionBurst,
      'attemptMs': s.attemptDelay.inMilliseconds,
      'connectMs': s.connectTimeout.inMilliseconds,
      'maxConn': s.maxConnections,
      'maxPerAddress': s.maxConnectionsPerAddress,
      'statusPerSecond': s.statusAnswersPerSecond,
      'statusBurst': s.statusAnswerBurst,
      'statusGroupPerSecond': s.statusAnswersPerGroupPerSecond,
      'statusGroupBurst': s.statusAnswerGroupBurst,
      'offPasswordPerMinute': s.offNetworkPasswordTriesPerMinute,
      'failsBeforeLockout': s.passwordFailuresBeforeLockout,
      'lockoutMs': s.passwordLockout.inMilliseconds,
      'maxLockoutMs': s.maxPasswordLockout.inMilliseconds,
      'maxOff': s.maxOffNetworkConnections,
      'maxUnjoinedOff': s.maxUnjoinedOffNetwork,
      'offV6Bits': s.offNetworkIPv6GroupBits,
      'offFirstByteMs': s.offNetworkFirstByteTimeout.inMilliseconds,
      'forwarders': [...s.forwarders],
    };

NetSettings _netFrom(Map spec) => NetSettings(
      handshakeTimeout: Duration(milliseconds: spec['handshakeMs'] as int),
      idleTimeout: Duration(milliseconds: spec['idleMs'] as int),
      pingInterval: Duration(milliseconds: spec['pingMs'] as int),
      knockTimeout: Duration(milliseconds: spec['knockMs'] as int),
      newConnectionsPerSecond: spec['newPerSecond'] as double,
      newConnectionBurst: spec['newBurst'] as int,
      newLanConnectionsPerSecond: spec['newLanPerSecond'] as double,
      newLanConnectionBurst: spec['newLanBurst'] as int,
      attemptDelay: Duration(milliseconds: spec['attemptMs'] as int),
      connectTimeout: Duration(milliseconds: spec['connectMs'] as int),
      maxConnections: spec['maxConn'] as int,
      maxConnectionsPerAddress: spec['maxPerAddress'] as int,
      statusAnswersPerSecond: spec['statusPerSecond'] as double,
      statusAnswerBurst: spec['statusBurst'] as int,
      statusAnswersPerGroupPerSecond: spec['statusGroupPerSecond'] as double,
      statusAnswerGroupBurst: spec['statusGroupBurst'] as int,
      offNetworkPasswordTriesPerMinute: spec['offPasswordPerMinute'] as int,
      passwordFailuresBeforeLockout: spec['failsBeforeLockout'] as int,
      passwordLockout: Duration(milliseconds: spec['lockoutMs'] as int),
      maxPasswordLockout: Duration(milliseconds: spec['maxLockoutMs'] as int),
      maxOffNetworkConnections: spec['maxOff'] as int,
      maxUnjoinedOffNetwork: spec['maxUnjoinedOff'] as int,
      offNetworkIPv6GroupBits: spec['offV6Bits'] as int,
      offNetworkFirstByteTimeout: Duration(milliseconds: spec['offFirstByteMs'] as int),
      forwarders: (spec['forwarders'] as List).cast<String>(),
    );

// ---------------------------------------------------------------------------------------------------------------
// The collab isolate

/// How often the collab isolate reports the member count, and every how many reports it runs the session's
/// housekeeping ([HostCore.tick]; the standalone host ticks every 10 s).
const _reportEvery = Duration(seconds: 2);
const _ticksPerReport = 5;

Future<void> _hostMain(Map<String, Object?> spec) async {
  final reply = spec['reply'] as SendPort;
  final commands = ReceivePort();
  reply.send({'ev': 'ready', 'commands': commands.sendPort});
  final NetHost net;
  final FileHostStorage storage;
  HostCore host;
  final sessionId = spec['sessionId'] as String;
  try {
    final cert = HostCertificate.fromJson(spec['certificate']);
    net = NetHost(
        certificate: cert,
        address: spec['bind'] == null ? null : InternetAddress(spec['bind'] as String),
        requestedPort: spec['port'] as int,
        settings: _netFrom(spec['net'] as Map),
        admission: NetAdmission.values.byName(spec['admission'] as String));
    storage = FileHostStorage(Directory(spec['dir'] as String));
    host = _openSession(spec, storage, net.outboxFor(sessionId));
    net.attach(sessionId, host);
    net.describe(sessionId, name: spec['name'] as String?, listed: spec['listed'] == true);
    await net.start();
  } on Object catch (e) {
    reply.send({'ev': 'failed', 'error': e is StateError ? e.message : e is ArgumentError ? '${e.message}' : '$e'});
    commands.close();
    return;
  }
  net.onKnock = (k) => reply.send({'ev': 'knock', 'id': k.id, 'member': k.member, 'address': k.address});
  net.onKnockGone = (k) => reply.send({'ev': 'knockGone', 'id': k.id});
  reply.send({'ev': 'started', 'port': net.port});

  var reports = 0, lastCount = -1;
  String? lastRoster;
  final timer = Timer.periodic(_reportEvery, (_) {
    if (++reports % _ticksPerReport == 0) {
      try {
        if (host.state == HostState.failed) {
          net.attach(sessionId, null);
          host = HostCore.recover(
              schema: projectSchema, storage: storage, outbox: net.outboxFor(sessionId), hostApp: spec['hostApp'] as String,
              settings: _hostSettings(spec));
          _applyAccess(host, spec);
          net.attach(sessionId, host);
        } else {
          host.tick();
        }
      } on Object {
        // The next round tries again; a session that can't recover stays failed and refuses joins.
      }
    }
    final connected = host.connectedMembers;
    final n = connected.length;
    if (n != lastCount) {
      lastCount = n;
      reply.send({'ev': 'members', 'count': n});
    }
    final roster = [
      for (final e in host.permissions.all.entries)
        {
          'id': e.key,
          'on': connected.contains(e.key),
          'grants': [for (final g in e.value) [g.capability.wire, g.scope]],
        },
    ];
    final said = jsonEncode(roster);
    if (said != lastRoster) {
      lastRoster = said;
      reply.send({'ev': 'roster', 'members': roster});
    }
  });

  await for (final m in commands) {
    if (m is! Map) continue;
    switch (m['op']) {
      case 'admit':
        net.admit(m['id'] as String);
      case 'refuse':
        net.refuse(m['id'] as String);
      case 'invite':
        final role = Role.values.firstWhere((r) => r.wire == m['role'], orElse: () => Role.viewer);
        final ok = host.addInvite(m['hash'] as String, role: role, uses: m['uses'] as int);
        // Kept over a rebuild of a failed host ([_applyAccess] keeps what the spec names).
        if (ok) (spec['added'] as List).add(m['hash']);
        (m['reply'] as SendPort).send(ok);
      case 'revoke':
        final hash = m['hash'] as String;
        final live = host.config.invites.containsKey(hash);
        if (live) host.revokeInvitesExcept({...host.config.invites.keys}..remove(hash));
        // Whoever is still waiting at the door with it is turned away: a revoked invite lets no one in.
        for (final k in net.knocks.where((k) => k.inviteHash == hash).toList()) {
          if (net.refuse(k.id, message: 'The invite was revoked.')) reply.send({'ev': 'knockGone', 'id': k.id});
        }
        (spec['added'] as List).remove(hash);
        (m['reply'] as SendPort).send(live);
      case 'candidates':
        final list = [
          for (final e in (m['c'] as List))
            if (InviteCandidate.tryParse(e as String) case final InviteCandidate c) c,
        ];
        net.announceCandidates(sessionId, list);
      case 'stop':
        timer.cancel();
        await net.shutdown();
        try {
          storage.wal.sync();
          storage.wal.close();
        } on Object {
          // Every acked op is already synced.
        }
        reply.send({'ev': 'stopped'});
        commands.close();
    }
  }
}

/// The request's lobby, password and invites over a recovered session: what the host asks for now wins. Stored
/// invites that neither the request nor [SessionHosting.addInvite] named are revoked; one named that is not stored
/// (new, or already used up) is not added, since a used-up invite must not come back (a new one is added with
/// [SessionHosting.addInvite]).
void _applyAccess(HostCore h, Map<String, Object?> spec) {
  final pw = spec['password'];
  final lobby = Lobby.values.byName(spec['lobby'] as String);
  if (h.config.lobby != lobby || h.config.password?.encoded != pw) {
    h.setLobby(lobby, password: pw == null ? null : PasswordHash.parse(pw as String));
  }
  h.revokeInvitesExcept({...(spec['invites'] as Map).keys.cast<String>(), ...(spec['added'] as List).cast<String>()});
}

HostCore _openSession(Map<String, Object?> spec, FileHostStorage storage, HostOutbox outbox) {
  final hostApp = spec['hostApp'] as String;
  final pw = spec['password'];
  final password = pw == null ? null : PasswordHash.parse(pw as String);
  if (pw != null && password == null) throw StateError('the password hash is malformed or too weak');
  final invites = (spec['invites'] as Map).map((k, v) => MapEntry(k as String, Invite(role: Role.values.firstWhere((r) => r.wire == v))));
  if (!storage.isEmpty) {
    final h = HostCore.recover(schema: projectSchema, storage: storage, outbox: outbox, hostApp: hostApp, settings: _hostSettings(spec));
    if (h.config.owner != spec['owner']) {
      storage.wal.close();
      throw StateError('the stored session has another owner');
    }
    _applyAccess(h, spec);
    return h;
  }
  return HostCore.create(
      config: SessionConfig(
          sessionId: spec['sessionId'] as String,
          owner: spec['owner'] as String,
          hostApp: hostApp,
          fileVersion: spec['fileVersion'] as int,
          lobby: Lobby.values.byName(spec['lobby'] as String),
          password: password,
          invites: invites),
      schema: projectSchema,
      storage: storage,
      outbox: outbox,
      settings: _hostSettings(spec),
      ownerToken: spec['ownerToken'] as String);
}

/// The request's host settings (the rest at their defaults).
HostSettings _hostSettings(Map<String, Object?> spec) {
  final h = spec['host'] as Map;
  return HostSettings(
      memberCopies: MemberCopies.byWire(h['copies'] as String) ?? MemberCopies.none,
      terms: h['terms'] as String?,
      maxMembers: h['maxMembers'] as int,
      defaultRole: Role.byWire(h['role'] as String) ?? Role.viewer);
}

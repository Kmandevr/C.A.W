// caw-server's one-command mode: the data folder (settings, admins, sessions list, identity, log, port mappings, the
// AI connector's token), the sessions over a NetHost, the admin protocol on the same listener, the router port
// mapping, the AI connector, pairing codes printed with a QR code, and the ServerControl the admin protocol drives.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart' show mcpLinkPath, mcpPath;
import 'package:caw_collab/net/portmap/portmap.dart';
import 'package:caw_collab/server.dart';

import 'config.dart';
import 'identity.dart';
import 'mcp_host.dart';
import 'server.dart';

/// This program's version (the caw_collab package's).
const serverVersion = '0.1.0';

/// The most bytes the settings and sessions files may hold.
const maxDataFileBytes = 64 * 1024;

/// How often the server refreshes its addresses, re-issues an expired first-start pairing code and saves its
/// sessions list.
const housekeepingEvery = Duration(seconds: 30);

/// The running one-command server.
class CawServer implements ServerControl {
  CawServer._(this.inv, this.host, this.net, this._settings, this.log, this.err, this.store, this.passwordCheck);

  final ServerInvocation inv;
  final CawHost host;
  final NetHost net;
  ServerSettings _settings;
  final HostLog log;
  final StringSink err;
  final AdminStore store;
  final PasswordCheck passwordCheck;
  final codes = PairingCodes();
  late final AdminService admin;
  late final ServerMcp mcp;
  final DateTime startedAt = DateTime.now();
  final _bans = <String, int>{};
  final _restart = Completer<String>();
  PortMapper? _mapper;
  StreamSubscription<PortMapResult>? _mapperChanges;
  List<InviteCandidate> _candidates = const [];
  Timer? _housekeeping;
  bool _closed = false;

  /// Completes with 'restart' when an admin asked for a restart.
  Future<String> get restartRequested => _restart.future;

  @override
  ServerSettings get settings => _settings;

  /// Opens the data folder (made when missing), its settings (with the flags' changes saved), admins and sessions,
  /// and the listener (not started). Throws [ConfigError] for a problem the operator can fix.
  static Future<CawServer> open(ServerInvocation inv, HostLog log, StringSink err,
      {PasswordCheck passwordCheck = isolatePasswordCheck, int passwordIterations = PasswordHash.defaultIterations}) async {
    try {
      Directory(inv.dataDir).createSync(recursive: true);
    } on FileSystemException catch (e) {
      throw ConfigError('the data folder ${inv.dataDir} can\'t be created: ${e.osError?.message ?? e.message}');
    }
    final settingsFile = inv.file('settings.json');
    final fresh = !File(settingsFile).existsSync();
    var settings = fresh ? ServerSettings.defaults() : _readSettings(settingsFile);
    try {
      settings = settings.patched(inv.patch);
    } on SettingsError catch (e) {
      throw ConfigError(e.message);
    }
    final AdminStore store;
    try {
      store = AdminStore.load(inv.file('admins.json'));
    } on FormatException catch (e) {
      throw ConfigError('${inv.file('admins.json')}: ${e.message}; fix or remove it (removing it unclaims the server)');
    }
    final specs = _readSessions(inv.file('sessions.json'));
    final options = HostOptions(
      dataDir: inv.dataDir,
      port: settings.port,
      bind: settings.bind,
      appVersion: settings.appVersion,
      sessions: specs,
      settings: settings.host,
      identityFile: inv.identityFile ?? inv.file('host_identity.json'),
      check: inv.check,
    );
    final net = NetHost(
      certificate: loadOrCreateIdentity(options.identityFile),
      address: settings.bind == '::' ? null : settings.bind,
      requestedPort: settings.port,
      settings: settings.net,
      admission: settings.admission,
    );
    log
      ..keep = settings.logKeep
      ..toSink = settings.logStdout;
    final host = await CawHost.open(options, net, log, passwordCheck: passwordCheck);
    // The data folder is locked now: the settings are ours to write.
    final s = CawServer._(inv, host, net, settings, log, err, store, passwordCheck);
    try {
      if (fresh || inv.patch.isNotEmpty) _writeJson(settingsFile, settings.toJson());
      if (settings.logFile) log.openFile(inv.file('logs${Platform.pathSeparator}caw-server.log'), settings.logFileMaxBytes);
      if (inv.adminPasswordFile case final f?) {
        final pw = readSecretFile(f, 'admin password');
        if (pw.length < AdminService.minPasswordChars || pw.length > 256) {
          throw ConfigError('the admin password in $f must be ${AdminService.minPasswordChars} to 256 characters');
        }
        store.setPassword(await isolatePasswordCreate(pw, passwordIterations));
        log.event('admin_password_set', const {});
      }
      s._saveSessions();
    } on Object {
      await host.shutdown();
      rethrow;
    }
    s.admin = AdminService(
        store: store, codes: s.codes, control: s, passwordCheck: passwordCheck, passwordIterations: passwordIterations,
        pairFromAnywhere: inv.pairFromAnywhere, onEvent: log.event);
    s.mcp = ServerMcp(file: inv.file('mcp.json'), settings: () => s._settings, session: s._mcpSession, version: serverVersion);
    net
      ..onAdmin = s.admin.accept
      ..maxAdminConnections = settings.maxAdminConnections
      ..refuseMember = s._banned
      ..onKnock = (k) {
        // An invite an admin made (no member made it) lets its holder in at once: the admin chose to give it.
        if (host.sessions[k.sessionId]?.config.invites[k.inviteHash]?.createdBy == null) net.admit(k.id);
      };
    return s;
  }

  static ServerSettings _readSettings(String path) {
    final f = File(path);
    if (f.lengthSync() > maxDataFileBytes) throw ConfigError('the settings file $path is over $maxDataFileBytes bytes');
    try {
      return ServerSettings.fromJson(parseJsonLimited(f.readAsStringSync(), maxChars: maxDataFileBytes, maxDepth: 4));
    } on CollabDecodeError catch (e) {
      throw ConfigError('the settings file $path is not valid JSON: ${e.message}');
    } on SettingsError catch (e) {
      throw ConfigError('the settings file $path: ${e.message}');
    } on FileSystemException {
      throw ConfigError('the settings file $path can\'t be read as UTF-8 text');
    }
  }

  static List<SessionSpec> _readSessions(String path) {
    final f = File(path);
    if (!f.existsSync()) return const [];
    if (f.lengthSync() > maxDataFileBytes) throw ConfigError('the sessions file $path is over $maxDataFileBytes bytes');
    final Object? j;
    try {
      j = parseJsonLimited(f.readAsStringSync(), maxChars: maxDataFileBytes, maxDepth: 4);
    } on CollabDecodeError catch (e) {
      throw ConfigError('the sessions file $path is not valid JSON: ${e.message}');
    }
    final list = j is Map && j['v'] == 1 ? j['sessions'] : null;
    if (list is! List || list.length > maxSessions) throw ConfigError('the sessions file $path is malformed');
    final out = <SessionSpec>[];
    for (final e in list) {
      final id = e is Map ? e['id'] : null, owner = e is Map ? e['owner'] : null;
      final fv = e is Map ? e['fileVersion'] : null, lobby = e is Map ? e['lobby'] : null;
      final l = Lobby.values.where((x) => x.name == lobby).firstOrNull;
      if (id is! String || !isValidSessionId(id) || owner is! String || !AuthorIds.isValid(owner) || fv is! int || fv < 1 || l == null ||
          out.any((s) => s.id == id)) {
        throw ConfigError('a session in the sessions file $path is malformed');
      }
      out.add(SessionSpec(id: id, owner: owner, fileVersion: fv, lobby: l, stored: true));
    }
    return out;
  }

  static void _writeJson(String path, Object json) {
    writePrivateFile(path, const JsonEncoder.withIndent('  ').convert(json));
  }

  /// Starts the listener, the router mapping, the AI connector and the pairing prompt.
  Future<void> start({bool firstRun = true}) async {
    await host.start();
    await _refreshCandidates();
    _startMapping();
    await _startMcp();
    if (!store.claimed || (inv.pair && firstRun)) _issueAndPrint();
    if (store.claimed && !(inv.pair && firstRun) && firstRun) {
      err.writeln('caw-server: claimed by ${store.admins.length} admin device(s); manage it from the C.A.W app. '
          'Run with --pair to add a device from here.');
    }
    _housekeeping = Timer.periodic(housekeepingEvery, (_) => unawaited(_tick()));
  }

  Future<void> _tick() async {
    if (_closed) return;
    await _refreshCandidates();
    if (!store.claimed && !codes.pending) _issueAndPrint();
    try {
      _saveSessions();
    } on FileSystemException catch (x) {
      // The data dir went away or filled up: say so and keep serving; the next tick tries again.
      log.event('sessions_not_saved', {'error': x.osError?.message ?? x.message});
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    _bans.removeWhere((_, until) => until <= now);
  }

  void _issueAndPrint() {
    final code = codes.issue(lifetime: _settings.pairingCodeLifetime);
    log.event('pairing_code_issued', {'expiresAt': code.expiresAt});
    final link = pairLink(code.code).encode();
    err
      ..writeln()
      ..writeln('caw-server: pair the C.A.W app with this server to manage it. In C.A.W, add a server and scan this')
      ..writeln('code, or enter the pairing code. It works once, for ${_settings.pairingCodeLifetime.inMinutes} minutes'
          '${store.claimed || inv.pairFromAnywhere ? '' : ', from this machine or its private network only (see --pair-from-anywhere)'}.')
      ..writeln('  Pairing code: ${code.code}')
      ..writeln('  Server fingerprint: ${net.certificate.fingerprint}')
      ..writeln('  Link: $link');
    if (inv.qr) {
      try {
        err.write(QrCode.encode(link).toTerminal(lightOnDark: inv.qrLightOnDark));
      } on ArgumentError {
        err.writeln('  (the link is too long for a QR code: enter the pairing code instead)');
      }
    }
    err.writeln();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Addresses and the router

  /// Where devices can reach the server: the advertised addresses, the router's mapped address, then this
  /// machine's own addresses (local network first, then global IPv6); the bind address alone when it is one.
  Future<void> _refreshCandidates() async {
    final port = net.port;
    final out = <InviteCandidate>[];
    void add(InviteCandidate c) {
      if (!out.any((o) => o.host == c.host && o.port == c.port)) out.add(c);
    }

    for (final a in _settings.advertise) {
      add(InviteCandidate.inferred(a, port));
    }
    final m = _mapper?.current;
    if (m != null && m.isMapped && m.mapping != null) {
      add(InviteCandidate(InviteCandidateKind.ext, m.mapping!.externalAddress.address, m.mapping!.externalPort));
    }
    final bind = _settings.bind;
    if (bind != '::' && bind != '0.0.0.0') {
      if (isValidInviteAddress(bind)) add(InviteCandidate.inferred(bind, port));
    } else {
      final lan = <InviteCandidate>[], v6 = <InviteCandidate>[];
      try {
        for (final i in await NetworkInterface.list(includeLoopback: false, includeLinkLocal: false)) {
          for (final a in i.addresses) {
            final cls = netAddressClass(a);
            if (bind == '0.0.0.0' && a.type == InternetAddressType.IPv6) continue;
            if (cls == NetAddressClass.private) {
              lan.add(InviteCandidate(InviteCandidateKind.lan, a.address, port));
            } else if (cls == NetAddressClass.public && a.type == InternetAddressType.IPv6) {
              v6.add(InviteCandidate(InviteCandidateKind.v6, a.address, port));
            } else if (cls == NetAddressClass.public) {
              lan.add(InviteCandidate(InviteCandidateKind.ext, a.address, port));
            }
          }
        }
      } on SocketException {
        // No interfaces to read: the advertised and mapped addresses stay.
      }
      lan.forEach(add);
      v6.forEach(add);
    }
    if (out.isEmpty) add(InviteCandidate(InviteCandidateKind.lan, '127.0.0.1', port));
    _candidates = List.unmodifiable(out.take(InviteLink.maxCandidates));
  }

  void _startMapping() {
    if (!_settings.portMapping || _settings.admission == NetAdmission.lan || _mapper != null || _closed) return;
    final mapper = _mapper = PortMapper(internalPort: net.port, store: FileMappingStore(inv.file('port_mappings.json')));
    _mapperChanges = mapper.changes.listen(_mapped);
    unawaited(mapper.start().then(_mapped));
  }

  void _mapped(PortMapResult r) {
    log.event('port_mapping', {
      'status': r.status.name,
      if (r.mapping != null) 'externalPort': r.mapping!.externalPort,
      if (r.method != null) 'method': r.method!.name,
      if (r.detail.isNotEmpty) 'detail': r.detail,
    });
    unawaited(_refreshCandidates());
  }

  Future<void> _stopMapping() async {
    final m = _mapper;
    _mapper = null;
    await _mapperChanges?.cancel();
    _mapperChanges = null;
    await m?.stop();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // The AI connector

  HostCore? _mcpSession() {
    final id = _settings.mcpSession;
    final sessions = host.sessions;
    if (id != null) return sessions[id];
    return sessions.length == 1 ? sessions.values.single : null;
  }

  Future<void> _startMcp({bool restart = false}) async {
    try {
      final port = restart ? await mcp.restart() : await mcp.start();
      if (port != null) log.event('mcp_started', {'port': port, 'bind': _settings.mcpBind});
    } on Object catch (e) {
      log.event('mcp_failed', {'error': e is SocketException ? 'the port is taken or can\'t be bound' : e.runtimeType.toString()});
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // ServerControl

  @override
  Map<String, Object?> status() {
    final m = _mapper?.current;
    return {
      'server': 'caw-server',
      'version': serverVersion,
      'sessionProtocol': '$collabProtocol',
      'adminProtocol': adminProtocolVersion,
      'startedAt': startedAt.toUtc().toIso8601String(),
      'uptimeSeconds': DateTime.now().difference(startedAt).inSeconds,
      'listen': {'address': net.boundAddress, 'port': net.port, 'admission': _settings.admission.name},
      'fingerprint': net.certificate.fingerprint,
      'listed': _settings.listed,
      'sessions': host.sessions.length,
      'connections': net.connectionCount,
      'reachability': {
        'candidates': [for (final c in _candidates) c.encode()],
        'portMapping': {
          'enabled': _settings.portMapping && _settings.admission != NetAdmission.lan,
          'status': m?.status.name ?? 'off',
          if (m?.mapping != null) 'externalAddress': m!.mapping!.externalAddress.address,
          if (m?.mapping != null) 'externalPort': m!.mapping!.externalPort,
          if (m?.method != null) 'method': m!.method!.name,
          if (m != null && m.detail.isNotEmpty) 'detail': m.detail,
        },
        'note': 'Addresses and the mapping say where devices may reach the server; nothing here has tested a join '
            'from another network.',
      },
      'mcp': {
        'enabled': _settings.mcpEnabled,
        'running': mcp.http.running,
        'port': mcp.http.port,
        'bind': _settings.mcpBind,
        'linkAccess': _settings.mcpLinkAccess,
      },
      'storage': {'maxDataBytes': _settings.maxDataBytes},
    };
  }

  @override
  Future<List<String>> applySettings(ServerSettings next) async {
    final changed = next.changesFrom(_settings);
    final restart = ServerSettings.needingRestart(changed);
    _writeJson(inv.file('settings.json'), next.toJson());
    _settings = next;
    log.event('settings_changed', {'changed': changed, 'restartNeeded': restart});
    log
      ..keep = next.logKeep
      ..toSink = next.logStdout;
    if (changed.any((c) => c.startsWith('logs.file'))) {
      log.closeFile();
      if (next.logFile) log.openFile(inv.file('logs${Platform.pathSeparator}caw-server.log'), next.logFileMaxBytes);
    }
    net.maxAdminConnections = next.maxAdminConnections;
    if (changed.contains('portMapping')) {
      await _stopMapping();
      _startMapping();
    }
    if (changed.any((c) => c.startsWith('mcp.'))) await _startMcp(restart: true);
    if (changed.contains('advertise')) await _refreshCandidates();
    return restart;
  }

  @override
  void restart() => Timer(const Duration(milliseconds: 100), () {
        if (!_restart.isCompleted) _restart.complete('restart');
      });

  @override
  List<Map<String, Object?>> sessions() => [
        for (final e in host.sessions.entries)
          () {
            final h = e.value, online = h.connectedMembers;
            final members = {h.config.owner, ...h.knownMembers};
            return {
              'id': e.key,
              'state': h.state.name,
              'lobby': h.config.lobby.name,
              'password': h.config.password != null,
              'owner': h.config.owner,
              'seq': h.seq,
              'invites': h.config.invites.length,
              'members': [
                for (final m in members)
                  {
                    'id': m,
                    'owner': m == h.config.owner,
                    'online': online.contains(m),
                    'capabilities': {for (final g in h.permissions.grantsOf(m)) g.capability.wire}.toList()..sort(),
                  }
              ],
            };
          }()
      ];

  @override
  Future<Map<String, Object?>> openSession(SessionRequest r) async {
    if (host.sessions.containsKey(r.id)) throw const AdminError(AdminErrors.badArgs, 'A session with that id is running.');
    if (host.sessions.length >= _settings.maxSessions) {
      throw AdminError(AdminErrors.full, 'The server runs ${_settings.maxSessions} sessions already (limits.maxSessions).');
    }
    if (_settings.maxDataBytes > 0 && _dataBytes() >= _settings.maxDataBytes) {
      throw const AdminError(AdminErrors.full, 'The data folder is over its quota (storage.maxDataBytes).');
    }
    if (r.ownerToken.length < minProposedToken) {
      throw const AdminError(AdminErrors.badArgs, 'ownerToken must be at least $minProposedToken characters');
    }
    final iterations = _settings.host.passwordIterations;
    final pw = r.password;
    final hash = pw == null ? null : await isolatePasswordCreate(pw, iterations);
    try {
      final h = host.openSession(
          SessionSpec(id: r.id, owner: r.owner, fileVersion: r.fileVersion, lobby: r.private ? Lobby.private : Lobby.public, stored: true),
          ownerToken: r.ownerToken, password: hash);
      _saveSessions();
      return {'id': r.id, 'state': h.state.name};
    } on ConfigError catch (e) {
      throw AdminError(AdminErrors.failed, e.message);
    }
  }

  @override
  void endSession(String id) {
    final h = _session(id);
    if (h.state != HostState.running) throw const AdminError(AdminErrors.badArgs, 'The session is not running.');
    h.end();
    log.event('session_ended', {'session': id});
  }

  @override
  void kick(String session, String member, Duration ban) {
    final h = _session(session);
    if (member == h.config.owner) throw const AdminError(AdminErrors.badArgs, 'The session\'s owner can\'t be kicked.');
    if (ban > Duration.zero) _bans['$session/$member'] = DateTime.now().add(ban).millisecondsSinceEpoch;
    final n = h.disconnectMember(member);
    log.event('member_kicked', {'session': session, 'member': member, 'connections': n, 'banMinutes': ban.inMinutes});
  }

  bool _banned(String session, String member) {
    final until = _bans['$session/$member'];
    return until != null && until > DateTime.now().millisecondsSinceEpoch;
  }

  @override
  List<Map<String, Object?>> invites(String session) {
    final h = _session(session);
    final now = h.clock();
    return [
      for (final e in h.config.invites.entries)
        if ((e.value.expiresAt ?? 0) > now && e.value.usesLeft > 0)
          {
            'id': e.key,
            'role': e.value.role.wire,
            'usesLeft': e.value.usesLeft,
            'expiresAt': e.value.expiresAt,
            'madeBy': e.value.createdBy ?? 'admin',
          }
    ];
  }

  @override
  Map<String, Object?> createInvite(String session, {Role? role, int uses = 1, Duration? lifetime}) {
    final h = _session(session);
    final link = InviteLink.create(candidates: _candidates, sessionId: session, fingerprint: net.certificate.fingerprint);
    if (!h.addInvite(link.secretHash, role: role, uses: uses, ttlMs: lifetime?.inMilliseconds)) {
      throw const AdminError(AdminErrors.full, 'The session has as many invites as it may keep: delete one first.');
    }
    final inv = h.config.invites[link.secretHash]!;
    log.event('invite_created', {'session': session, 'role': inv.role.wire, 'uses': inv.usesLeft});
    return {'id': link.secretHash, 'link': link.encode(), 'role': inv.role.wire, 'usesLeft': inv.usesLeft, 'expiresAt': inv.expiresAt};
  }

  @override
  void deleteInvite(String session, String id) {
    final h = _session(session);
    if (!h.config.invites.containsKey(id)) throw const AdminError(AdminErrors.notFound, 'No such invite.');
    h.revokeInvitesExcept(h.config.invites.keys.where((k) => k != id).toSet());
    log.event('invite_deleted', {'session': session});
  }

  @override
  List<Map<String, Object?>> logs(int limit) => log.recent(limit);

  @override
  LiveProjects get projects => const NoLiveProjects();

  @override
  Map<String, Object?> mcpInfo({bool regenerateToken = false, bool regenerateLink = false}) {
    if (regenerateToken) {
      mcp.regenerateToken();
      log.event('mcp_token_regenerated', const {});
    }
    if (regenerateLink) {
      mcp.regenerateLinkSecret();
      log.event('mcp_link_regenerated', const {});
    }
    final lan = _settings.mcpBind == 'lan';
    final hostName = lan ? (_candidates.where((c) => c.kind == InviteCandidateKind.lan).firstOrNull?.host ?? '127.0.0.1') : '127.0.0.1';
    final h = hostName.contains(':') ? '[$hostName]' : hostName;
    return {
      'enabled': _settings.mcpEnabled,
      'running': mcp.http.running,
      'url': '${lan ? 'https' : 'http'}://$h:${mcp.http.port ?? _settings.mcpPort}$mcpPath',
      'token': mcp.connector.token,
      if (mcp.http.certificateFingerprint != null) 'fingerprint': mcp.http.certificateFingerprint,
      'linkAccess': _settings.mcpLinkAccess,
      // The path only: the server doesn't know the public HTTPS address its admin puts in front of it.
      if (mcp.http.linkActive) 'linkPath': mcpLinkPath(mcp.connector.linkSecret),
      if (_settings.mcpLinkAccess && !mcp.http.linkActive)
        'linkProblem': 'The secret link works only with mcp.bind localhost, behind your own HTTPS proxy or tunnel.',
    };
  }

  @override
  PairLink pairLink(String code) =>
      PairLink(candidates: _candidates.take(PairLink.maxCandidates).toList(), fingerprint: net.certificate.fingerprint, code: code);

  HostCore _session(String id) => host.sessions[id] ?? (throw const AdminError(AdminErrors.notFound, 'No such session.'));

  void _saveSessions() {
    final specs = [
      for (final spec in [...host.options.sessions, ...host.addedSessions])
        if (host.sessions.containsKey(spec.id)) spec.toJson()
    ];
    final json = {'v': 1, 'sessions': specs};
    final path = inv.file('sessions.json');
    final f = File(path);
    final text = jsonEncode(json);
    if (f.existsSync() && f.readAsStringSync() == text) return;
    writePrivateFile(path, text);
  }

  int _dataBytes() {
    var total = 0;
    try {
      for (final e in Directory(inv.dataDir).listSync(recursive: true, followLinks: false)) {
        if (e is File) total += e.lengthSync();
      }
    } on FileSystemException {
      // Count what could be read.
    }
    return total;
  }

  /// Stops the AI connector, removes the router mapping and shuts the sessions down. Safe to call twice.
  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    _housekeeping?.cancel();
    try {
      await mcp.stop();
    } on Object {
      // Already stopped.
    }
    await _stopMapping();
    _saveSessions();
    await host.shutdown();
    log.closeFile();
  }
}

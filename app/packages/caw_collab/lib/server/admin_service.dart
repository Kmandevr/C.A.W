// The server side of the admin protocol: greets each admin connection with a nonce, pairs devices (a one-time code or
// the admin password), checks every request's signature, nonce and sequence number, bounds tries and request rates,
// checks the arguments and carries the request out through the server's [ServerControl].
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../codec.dart' show parseJsonLimited;
import '../host/host_core.dart' show PasswordCheck, isolatePasswordCheck, isolatePasswordCreate;
import '../host/password.dart';
import '../host/permissions.dart';
import '../host/session.dart' show isValidSessionId;
import '../ids.dart' show AuthorIds;
import '../limits.dart' show CollabDecodeError;
import '../net/der.dart';
import '../net/device_key.dart';
import '../net/net_host.dart' show NetAdminLink, netAddressGroup;
import 'admin_protocol.dart';
import 'pairing.dart';
import 'server_settings.dart';

/// A session the admin asks the server to start ([AdminOps.sessionsOpen]).
class SessionRequest {
  const SessionRequest(
      {required this.id, required this.owner, required this.ownerToken, required this.fileVersion, required this.private, this.password});
  final String id, owner, ownerToken;
  final int fileVersion;
  final bool private;
  final String? password;
}

/// Projects the server holds and keeps live. Storing projects on the server comes later; until then
/// [NoLiveProjects] answers that it can't.
abstract interface class LiveProjects {
  /// Each project: `{id, name, owner, live}`.
  Future<List<Map<String, Object?>>> list();

  /// Marks [project] live (joinable while its owner is offline) or not. Throws [AdminError].
  Future<void> setLive(String project, bool live);
}

/// The live projects before the server stores projects: nothing to list, and nothing can be marked.
class NoLiveProjects implements LiveProjects {
  const NoLiveProjects();

  @override
  Future<List<Map<String, Object?>>> list() async => const [];

  @override
  Future<void> setLive(String project, bool live) async =>
      throw const AdminError(AdminErrors.unavailable, 'This server does not store projects yet, so none can be live.');
}

/// What the admin protocol does to the running server. Methods throw [AdminError] for a request it can't carry out.
abstract interface class ServerControl {
  ServerSettings get settings;

  /// Version, uptime, listening address and port, admission, reachability and port mapping, the AI connector.
  Map<String, Object?> status();

  /// Saves [next] and applies what can change at once; returns the changed fields that wait for a restart.
  Future<List<String>> applySettings(ServerSettings next);

  /// Restarts the listener and sessions with the saved settings, soon (after the answer goes out).
  void restart();

  /// Each session: `{id, state, lobby, seq, members: [{id, role, online}]}`.
  List<Map<String, Object?>> sessions();
  Future<Map<String, Object?>> openSession(SessionRequest request);
  void endSession(String id);

  /// Disconnects [member] from [session] and refuses its joins for [ban].
  void kick(String session, String member, Duration ban);

  /// Each live invite of [session]: `{id, role, usesLeft, expiresAt}` (never its secret).
  List<Map<String, Object?>> invites(String session);

  /// A new invite to [session]: `{id, link, role, usesLeft, expiresAt}`.
  Map<String, Object?> createInvite(String session, {Role? role, int uses = 1, Duration? lifetime});
  void deleteInvite(String session, String id);

  /// The [limit] most recent log lines, oldest first.
  List<Map<String, Object?>> logs(int limit);
  LiveProjects get projects;

  /// The AI connector's `{enabled, running, url, token, fingerprint, linkAccess, linkPath | linkProblem}`, with a
  /// new token when [regenerateToken] and a new link secret when [regenerateLink].
  Map<String, Object?> mcpInfo({bool regenerateToken = false, bool regenerateLink = false});

  /// The link that pairs a device with [code].
  PairLink pairLink(String code);
}

/// Serves admin connections ([accept]) for one running server.
class AdminService {
  AdminService({
    required this.store,
    required this.codes,
    required this.control,
    this.passwordCheck = isolatePasswordCheck,
    this.passwordIterations = PasswordHash.defaultIterations,
    this.pairFromAnywhere = false,
    this.onEvent,
    int Function()? clock,
    Random? random,
  })  : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch),
        _random = random ?? Random.secure();

  final AdminStore store;
  final PairingCodes codes;
  final ServerControl control;
  final PasswordCheck passwordCheck;

  /// The PBKDF2 iterations a new admin password is hashed with.
  final int passwordIterations;

  /// Whether an unclaimed server takes pairing codes from off its network ([NetAdminLink.offNetwork]: public and
  /// shared addresses, 100.64/10 and other networks' unique local IPv6 included). Off by default: until a device
  /// has claimed it, only this machine and its private network may pair with a code (caw-server's
  /// `--pair-from-anywhere` turns it on). A claimed server's codes come from an admin and work from anywhere.
  final bool pairFromAnywhere;

  /// Notes for the server's log: events and their fields, never a code, password, token or key.
  final void Function(String event, Map<String, Object?> fields)? onEvent;
  final int Function() _clock;
  final Random _random;
  final _passwordTries = <String, _PasswordTries>{};

  /// The most requests one connection may have waiting.
  static const maxQueued = 16;

  /// The most pairing tries one connection may make before it is closed.
  static const maxPairTriesPerConnection = 3;

  /// The shortest admin password.
  static const minPasswordChars = 12;

  /// The longest wait between password tries after failures, and how long an address's failures are remembered
  /// after its last try.
  static const maxPasswordBackoff = Duration(minutes: 15);
  static const passwordFailureMemory = Duration(hours: 1);

  /// The most addresses whose password tries are remembered; past it the least recently seen is forgotten.
  static const maxPasswordTracked = 4096;

  /// Starts the admin conversation on [link].
  void accept(NetAdminLink link) => _Conn(this, link).start();

  /// How long an address must wait after [failures] wrong passwords in a row: the first is free (a typo), then 1 s,
  /// 2 s, 4 s and so on, at most [maxPasswordBackoff].
  static Duration passwordBackoff(int failures) {
    if (failures < 2) return Duration.zero;
    final ms = 1000 * (1 << (failures - 2).clamp(0, 20));
    return ms >= maxPasswordBackoff.inMilliseconds ? maxPasswordBackoff : Duration(milliseconds: ms);
  }

  /// Takes a password try for [address] ([netAddressGroup]): null when it may try now, else how long it must wait.
  /// Each address has [ServerSettings.adminPasswordTriesPerMinute] tries a minute, and waits [passwordBackoff] after
  /// failures; one address's tries never hold back another's.
  Duration? _passwordTry(String address) {
    final now = _clock();
    final group = netAddressGroup(address);
    var t = _passwordTries[group];
    if (t != null && now - t.last >= passwordFailureMemory.inMilliseconds) {
      _passwordTries.remove(group);
      t = null;
    }
    if (t == null) {
      if (_passwordTries.length >= maxPasswordTracked) {
        _passwordTries.remove(_passwordTries.entries.reduce((a, b) => a.value.last <= b.value.last ? a : b).key);
      }
      t = _passwordTries[group] = _PasswordTries(now);
    }
    t.recent.removeWhere((at) => now - at >= 60000);
    final open = t.lastFailure + passwordBackoff(t.failures).inMilliseconds;
    if (now < open) return Duration(milliseconds: open - now);
    if (t.recent.length >= control.settings.adminPasswordTriesPerMinute) return Duration(milliseconds: 60000 - (now - t.recent.first));
    t.recent.add(now);
    t.last = now;
    return null;
  }

  void _passwordResult(String address, {required bool ok}) {
    final t = _passwordTries[netAddressGroup(address)];
    if (t == null) return;
    if (ok) {
      // A success ends the backoff; its tries still count toward the minute's.
      t.failures = 0;
      return;
    }
    t.failures++;
    t.lastFailure = t.last = _clock();
  }
}

/// One address's admin password tries: when it tried in the last minute, and its failures in a row.
class _PasswordTries {
  _PasswordTries(this.last);
  final recent = <int>[];
  int failures = 0, lastFailure = 0, last;
}

class _Conn {
  _Conn(this.svc, this.link) : nonce = b64u(List.generate(32, (_) => svc._random.nextInt(256)));
  final AdminService svc;
  final NetAdminLink link;
  final String nonce;
  int _lastSeq = 0, _queued = 0, _pairTries = 0;
  Future<void> _chain = Future.value();
  bool _closed = false;
  final _requests = <int>[];

  void start() {
    link.onClose = () => _closed = true;
    link.onMessage = _message;
    _send({
      't': 'admin-hello',
      'nonce': nonce,
      'fingerprint': link.fingerprint,
      'server': 'caw-server',
      'claimed': svc.store.claimed,
    });
  }

  void _send(Map<String, Object?> m) {
    if (!_closed) link.send(jsonEncode({'v': adminProtocolVersion, ...m}));
  }

  void _fail(String code, String message) {
    _send({'t': 'error', 'error': AdminError(code, message).toJson()});
    _closed = true;
    link.close(code);
  }

  void _message(String text) {
    if (_closed) return;
    final m = decodeAdminMessage(text, maxChars: maxAdminRequestChars);
    if (m == null) return _fail(AdminErrors.invalid, 'The message is malformed.');
    if (++_queued > AdminService.maxQueued) return _fail(AdminErrors.rateLimited, 'Too many requests waiting: send fewer at once.');
    _chain = _chain.then((_) async {
      _queued--;
      if (_closed) return;
      try {
        switch (m['t']) {
          case 'pair':
            await _pair(m);
          case 'req':
            await _request(m);
          default:
            _fail(AdminErrors.invalid, 'Unknown message.');
        }
      } on Object catch (e) {
        svc.onEvent?.call('admin_error', {'error': e.runtimeType.toString()});
        _fail(AdminErrors.failed, 'The server failed to answer.');
      }
    });
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Pairing

  Future<void> _pair(Map<String, Object?> m) async {
    Future<void> refuse(String code, String message) async {
      _send({'t': 'pair-refused', 'error': AdminError(code, message).toJson()});
      svc.onEvent?.call('admin_pair_refused', {'reason': code, 'address': link.address});
      if (++_pairTries >= AdminService.maxPairTriesPerConnection) {
        _closed = true;
        link.close('too many tries');
      }
    }

    final key = m['key'] is String ? fromB64u(m['key'] as String) : null;
    final sig = m['sig'] is String ? fromB64u(m['sig'] as String) : null;
    final name = m['name'], code = m['code'], password = m['password'];
    if (key == null || key.length != 32 || sig == null || sig.length != 64 || name is! String || name.length > 256 ||
        (code == null) == (password == null) || (code != null && (code is! String || code.length > 32)) ||
        (password != null && (password is! String || password.length > 256))) {
      return refuse(AdminErrors.invalid, 'The pairing request is malformed.');
    }
    if (!await DeviceKey.verify(key, adminPairSigningBytes(fingerprint: link.fingerprint, nonce: nonce, name: name), sig)) {
      return refuse(AdminErrors.unauthorized, 'The pairing request\'s signature does not check.');
    }
    final String via;
    if (code is String) {
      if (!svc.store.claimed && link.offNetwork && !svc.pairFromAnywhere) {
        return refuse(AdminErrors.notFromHere,
            'Until a device has claimed it, this server takes pairing codes only from its own network. Pair from there, '
            'or start the server with --pair-from-anywhere.');
      }
      switch (svc.codes.check(code, from: link.address, tries: svc.control.settings.pairingAttempts)) {
        case PairCheck.none:
          return refuse(AdminErrors.noCode, 'No pairing code is waiting: ask an admin for a new one, or restart the server.');
        case PairCheck.limited:
          return refuse(AdminErrors.rateLimited, 'Too many wrong pairing codes from your address: wait an hour.');
        case PairCheck.wrong:
          return refuse(AdminErrors.badCode, 'That pairing code is wrong.');
        case PairCheck.ok:
          via = 'code';
      }
    } else {
      final hash = svc.store.password;
      if (hash == null) return refuse(AdminErrors.noPassword, 'This server has no admin password set.');
      if (svc._passwordTry(link.address) case final wait?) {
        return refuse(AdminErrors.rateLimited, 'Too many password tries: wait ${(wait.inMilliseconds / 1000).ceil()} s.');
      }
      final ok = await svc.passwordCheck(hash, password as String);
      svc._passwordResult(link.address, ok: ok);
      if (!ok) return refuse(AdminErrors.badPassword, 'That admin password is wrong.');
      via = 'password';
    }
    if (_closed) return;
    final AdminRecord r;
    try {
      r = svc.store.add(key, name, now: svc._clock());
    } on StateError catch (e) {
      return refuse(AdminErrors.full, e.message);
    }
    svc.onEvent?.call('admin_paired', {'admin': r.id, 'via': via, 'address': link.address});
    _send({'t': 'paired', 'admin': r.id, 'name': r.name});
    // The device is an admin now; with every admin slot taken the link closes, and it connects again later.
    if (!link.authenticated()) _closed = true;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Requests

  Future<void> _request(Map<String, Object?> m) async {
    final admin = m['admin'], body = m['body'], sigText = m['sig'];
    final sig = sigText is String ? fromB64u(sigText) : null;
    if (admin is! String || body is! String || sig == null || sig.length != 64) {
      return _fail(AdminErrors.unauthorized, 'Requests must be signed by an admin\'s device key.');
    }
    final record = svc.store.byId(admin);
    if (record == null) return _fail(AdminErrors.unauthorized, 'This device is not an admin of this server.');
    if (!await DeviceKey.verify(record.publicKey, adminRequestSigningBytes(fingerprint: link.fingerprint, body: body), sig)) {
      return _fail(AdminErrors.unauthorized, 'The request\'s signature does not check.');
    }
    final Object? parsed;
    try {
      parsed = parseJsonLimited(body, maxChars: maxAdminRequestChars, maxDepth: 8);
    } on CollabDecodeError {
      return _fail(AdminErrors.invalid, 'The request body is malformed.');
    }
    if (parsed is! Map) return _fail(AdminErrors.invalid, 'The request body is malformed.');
    final seq = parsed['seq'], op = parsed['op'], args = parsed['args'] ?? const {};
    if (parsed['nonce'] != nonce) return _fail(AdminErrors.replay, 'The request was made for another connection.');
    if (seq is! int || seq <= _lastSeq) return _fail(AdminErrors.replay, 'The request\'s sequence number did not rise.');
    if (op is! String || args is! Map) return _fail(AdminErrors.invalid, 'The request body is malformed.');
    _lastSeq = seq;
    if (!link.authenticated()) {
      _closed = true;
      return;
    }
    final now = svc._clock();
    _requests.removeWhere((t) => now - t >= 60000);
    if (_requests.length >= svc.control.settings.adminRequestsPerMinute) {
      return _reply(seq, error: const AdminError(AdminErrors.rateLimited, 'Too many requests: wait a minute.'));
    }
    _requests.add(now);
    try {
      final data = await _do(op, _Args(args.cast<String, Object?>()), record);
      _reply(seq, data: data);
      svc.onEvent?.call('admin_request', {'admin': record.id, 'op': AdminOps.all.contains(op) ? op : 'unknown', 'ok': true});
    } on AdminError catch (e) {
      _reply(seq, error: e);
      svc.onEvent?.call('admin_request', {'admin': record.id, 'op': AdminOps.all.contains(op) ? op : 'unknown', 'ok': false, 'reason': e.code});
    }
  }

  void _reply(int seq, {Map<String, Object?>? data, AdminError? error}) =>
      _send({'t': 'res', 'seq': seq, 'ok': error == null, if (error == null) 'data': data ?? const {} else 'error': error.toJson()});

  Future<Map<String, Object?>> _do(String op, _Args a, AdminRecord self) async {
    final c = svc.control;
    switch (op) {
      case AdminOps.status:
        return {...c.status(), 'admins': svc.store.admins.length, 'adminPassword': svc.store.password != null};
      case AdminOps.settingsGet:
        return {'settings': c.settings.toJson()};
      case AdminOps.settingsSet:
        final patch = a.map('patch');
        final ServerSettings next;
        try {
          next = c.settings.patched(patch);
        } on SettingsError catch (e) {
          throw AdminError(AdminErrors.badArgs, e.message);
        }
        final changed = next.changesFrom(c.settings);
        final restart = await c.applySettings(next);
        return {'settings': next.toJson(), 'changed': changed, 'restartNeeded': restart};
      case AdminOps.restart:
        c.restart();
        return const {};
      case AdminOps.sessionsList:
        return {'sessions': c.sessions()};
      case AdminOps.sessionsOpen:
        final lobby = a.optText('lobby', 16) ?? 'public';
        if (lobby != 'public' && lobby != 'private') throw const AdminError(AdminErrors.badArgs, 'lobby must be public or private');
        final owner = a.text('owner', 256);
        if (!AuthorIds.isValid(owner)) throw const AdminError(AdminErrors.badArgs, 'owner is not a member id');
        final token = a.text('ownerToken', 256);
        final password = a.optText('password', 256);
        if (lobby == 'private' && password == null) throw const AdminError(AdminErrors.badArgs, 'a private session needs a password');
        return c.openSession(SessionRequest(
            id: a.sessionId('id'), owner: owner, ownerToken: token, fileVersion: a.integer('fileVersion', 1, 1 << 20),
            private: lobby == 'private', password: password));
      case AdminOps.sessionsEnd:
        c.endSession(a.sessionId('session'));
        return const {};
      case AdminOps.membersKick:
        final member = a.text('member', 256);
        if (!AuthorIds.isValid(member)) throw const AdminError(AdminErrors.badArgs, 'member is not a member id');
        c.kick(a.sessionId('session'), member, Duration(minutes: a.optInteger('minutes', 0, 1440) ?? 10));
        return const {};
      case AdminOps.invitesList:
        return {'invites': c.invites(a.sessionId('session'))};
      case AdminOps.invitesCreate:
        final roleName = a.optText('role', 16);
        final role = roleName == null ? null : Role.byWire(roleName);
        if (roleName != null && (role == null || role == Role.owner)) {
          throw const AdminError(AdminErrors.badArgs, 'role must be viewer, worker or collaborator');
        }
        final minutes = a.optInteger('minutes', 1, 30 * 24 * 60);
        return c.createInvite(a.sessionId('session'),
            role: role, uses: a.optInteger('uses', 1, 10000) ?? 1, lifetime: minutes == null ? null : Duration(minutes: minutes));
      case AdminOps.invitesDelete:
        c.deleteInvite(a.sessionId('session'), a.text('id', 64));
        return const {};
      case AdminOps.logsRead:
        return {'lines': c.logs(a.optInteger('limit', 1, 1000) ?? 200)};
      case AdminOps.adminsList:
        return {
          'admins': [for (final r in svc.store.admins) {'id': r.id, 'name': r.name, 'added': r.added, 'self': r.id == self.id}]
        };
      case AdminOps.adminsRemove:
        try {
          if (!svc.store.remove(a.text('id', 64))) throw const AdminError(AdminErrors.notFound, 'No such admin.');
        } on StateError catch (e) {
          throw AdminError(AdminErrors.badArgs, e.message);
        }
        return const {};
      case AdminOps.adminsPairingCode:
        final s = c.settings;
        final code = svc.codes.issue(lifetime: s.pairingCodeLifetime);
        return {'code': code.code, 'expiresAt': code.expiresAt, 'link': c.pairLink(code.code).encode()};
      case AdminOps.adminsSetPassword:
        final pw = a.optText('password', 256);
        if (pw != null && pw.length < AdminService.minPasswordChars) {
          throw const AdminError(AdminErrors.badArgs, 'the admin password must be ${AdminService.minPasswordChars} to 256 characters');
        }
        final iterations = svc.passwordIterations;
        svc.store.setPassword(pw == null ? null : await isolatePasswordCreate(pw, iterations));
        return const {};
      case AdminOps.projectsList:
        return {'projects': await c.projects.list()};
      case AdminOps.projectsSetLive:
        await c.projects.setLive(a.text('project', 128), a.boolean('live'));
        return const {};
      case AdminOps.mcpInfo:
        return c.mcpInfo(
            regenerateToken: a.optBoolean('regenerateToken') ?? false, regenerateLink: a.optBoolean('regenerateLink') ?? false);
      default:
        throw const AdminError(AdminErrors.unknownOp, 'Unknown operation.');
    }
  }
}

/// A request's arguments, read with checks; every problem is an [AdminError] naming the argument.
class _Args {
  _Args(this.m);
  final Map<String, Object?> m;

  Never _bad(String k, String why) => throw AdminError(AdminErrors.badArgs, '$k $why');

  String text(String k, int max) => optText(k, max) ?? _bad(k, 'is missing');
  String? optText(String k, int max) {
    final v = m[k];
    if (v == null) return null;
    if (v is! String || v.isEmpty || v.length > max) _bad(k, 'must be text of 1-$max characters');
    return v;
  }

  String sessionId(String k) {
    final v = text(k, 64);
    if (!isValidSessionId(v)) _bad(k, 'is not a session id');
    return v;
  }

  int integer(String k, int min, int max) => optInteger(k, min, max) ?? _bad(k, 'is missing');
  int? optInteger(String k, int min, int max) {
    final v = m[k];
    if (v == null) return null;
    if (v is! int || v < min || v > max) _bad(k, 'must be a whole number from $min to $max');
    return v;
  }

  bool boolean(String k) => optBoolean(k) ?? _bad(k, 'is missing');
  bool? optBoolean(String k) {
    final v = m[k];
    if (v == null) return null;
    if (v is! bool) _bad(k, 'must be true or false');
    return v;
  }

  Map<String, Object?> map(String k) {
    final v = m[k];
    if (v is! Map) _bad(k, 'must be an object');
    return v.cast<String, Object?>();
  }
}

// The standalone host's running part: one HostCore per configured session over file storage in the data dir,
// carried by a HostTransport, with housekeeping ticks, a JSON log line per session event (never a secret) and a
// shutdown that syncs and closes every session's log.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';

import 'config.dart';

/// Writes one JSON object per line: the time, the event and its fields. Callers pass no secrets.
class HostLog {
  HostLog(this.sink, {DateTime Function()? now}) : _now = now ?? DateTime.now;
  final StringSink sink;
  final DateTime Function() _now;

  void event(String event, [Map<String, Object?> fields = const {}]) =>
      sink.writeln(jsonEncode({'time': _now().toUtc().toIso8601String(), 'event': event, ...fields}));
}

/// How often the host runs each session's housekeeping ([HostCore.tick]).
const tickEvery = Duration(seconds: 10);

/// A running host: its sessions by id, the transport that carries them and the lock on its data dir.
class CawHost {
  CawHost._(this.options, this.transport, this.log, this._lock, this._passwordCheck);

  final HostOptions options;
  final HostTransport transport;
  final HostLog log;
  final RandomAccessFile _lock;
  final PasswordCheck _passwordCheck;
  final _hosts = <String, HostCore>{};
  final _storages = <String, FileHostStorage>{};
  Timer? _ticker;
  bool _closed = false;

  /// The sessions running now, by id.
  Map<String, HostCore> get sessions => Map.unmodifiable(_hosts);

  Directory get _sessionsRoot => Directory('${options.dataDir}${Platform.pathSeparator}sessions');

  /// Locks the data dir, drops session caches past the resume window, then creates or recovers every configured
  /// session. Throws [ConfigError] for a problem the operator can fix, and closes what it opened.
  static Future<CawHost> open(HostOptions options, HostTransport transport, HostLog log,
      {PasswordCheck passwordCheck = isolatePasswordCheck}) async {
    final dir = Directory(options.dataDir);
    try {
      dir.createSync(recursive: true);
    } on FileSystemException catch (e) {
      throw ConfigError('the data dir ${options.dataDir} can\'t be created: ${e.osError?.message ?? e.message}');
    }
    final lockFile = File('${dir.path}${Platform.pathSeparator}caw_host.lock');
    final RandomAccessFile lock;
    try {
      lock = lockFile.openSync(mode: FileMode.append);
    } on FileSystemException catch (e) {
      throw ConfigError('the data dir ${options.dataDir} is not writable: ${e.osError?.message ?? e.message}');
    }
    try {
      lock.lockSync(FileLock.exclusive);
    } on FileSystemException {
      lock.closeSync();
      throw ConfigError('another caw_host is using the data dir ${options.dataDir}');
    }
    final h = CawHost._(options, transport, log, lock, passwordCheck);
    try {
      for (final id in FileHostStorage.purgeExpired(h._sessionsRoot, options.settings.resumeWindowMs, DateTime.now())) {
        log.event('session_expired', {'session': id});
      }
      for (final spec in options.sessions) {
        h._openSession(spec);
      }
    } on Object {
      h._closeStorage();
      h._unlock();
      rethrow;
    }
    return h;
  }

  void _openSession(SessionSpec spec) {
    final s = options.settings;
    final storage = FileHostStorage(Directory('${_sessionsRoot.path}${Platform.pathSeparator}${spec.id}'),
        maxBlobBytes: s.maxBlobBytes, quotaBytes: s.blobQuotaBytes);
    _storages[spec.id] = storage;
    final outbox = _LoggedOutbox(transport.outboxFor(spec.id), log, spec.id);
    final HostCore host;
    if (storage.isEmpty) {
      host = _create(spec, storage, outbox);
      log.event('session_created', {'session': spec.id, 'lobby': spec.lobby.name, 'fileVersion': spec.fileVersion});
    } else {
      try {
        host = HostCore.recover(
            schema: projectSchema, storage: storage, outbox: outbox, settings: s, hostApp: options.appVersion,
            passwordCheck: _passwordCheck);
      } on StateError catch (e) {
        throw ConfigError('session ${spec.id} can\'t be recovered from ${storage.dir.path}: ${e.message}');
      }
      if (host.config.owner != spec.owner) {
        storage.wal.close();
        throw ConfigError('session ${spec.id} is stored with another owner than the config names');
      }
      final kept = host.config.lobby != spec.lobby || host.config.fileVersion != spec.fileVersion;
      log.event('session_recovered', {
        'session': spec.id, 'state': host.state.name, 'epoch': host.epoch, 'seq': host.seq,
        'lobby': host.config.lobby.name, 'fileVersion': host.config.fileVersion,
        if (kept) 'note': 'the stored lobby and project format are kept over the config',
      });
    }
    _hosts[spec.id] = host;
    transport.attach(spec.id, host);
  }

  HostCore _create(SessionSpec spec, FileHostStorage storage, HostOutbox outbox) {
    final s = options.settings;
    final tokenFile = spec.ownerTokenFile;
    if (tokenFile == null) throw ConfigError('session ${spec.id} is new and needs "ownerTokenFile"');
    final token = readSecretFile(tokenFile, 'owner token');
    if (token.length < minProposedToken || token.length > 256) {
      throw ConfigError('the owner token in $tokenFile must be $minProposedToken to 256 characters');
    }
    PasswordHash? password;
    final pwFile = spec.passwordFile;
    if (pwFile != null) {
      final pw = readSecretFile(pwFile, 'password');
      if (pw.length > 256) throw ConfigError('the password in $pwFile is over 256 characters');
      password = PasswordHash.create(pw, iterations: s.passwordIterations);
    }
    if (spec.lobby == Lobby.private && password == null) {
      throw ConfigError('session ${spec.id} is private and new, so it needs "passwordFile"');
    }
    try {
      return HostCore.create(
          config: SessionConfig(
              sessionId: spec.id, owner: spec.owner, hostApp: options.appVersion, fileVersion: spec.fileVersion,
              lobby: spec.lobby, password: password),
          schema: projectSchema, storage: storage, outbox: outbox, ownerToken: token, settings: s,
          passwordCheck: _passwordCheck);
    } on ArgumentError catch (e) {
      storage.purge();
      throw ConfigError('session ${spec.id} can\'t start: ${e.message}');
    }
  }

  /// Starts the transport and the housekeeping ticks.
  Future<void> start() async {
    await transport.start();
    _ticker = Timer.periodic(tickEvery, (_) => tick());
    log.event('host_started', {
      'transport': transport.description, 'bind': options.bind, 'port': options.port,
      'identity': options.identityFile, 'sessions': _hosts.length,
    });
  }

  /// One round of housekeeping: each session's [HostCore.tick], dropping a session whose cache expired, and
  /// rebuilding one whose storage failed from what it synced.
  void tick() {
    for (final e in _hosts.entries.toList()) {
      final id = e.key, host = e.value;
      try {
        if (host.state == HostState.failed) {
          log.event('session_failed', {'session': id, 'seq': host.seq});
          transport.attach(id, null);
          final r = HostCore.recover(
              schema: projectSchema, storage: _storages[id]!, outbox: _LoggedOutbox(transport.outboxFor(id), log, id),
              settings: options.settings, hostApp: options.appVersion, passwordCheck: _passwordCheck);
          _hosts[id] = r;
          transport.attach(id, r);
          log.event('session_recovered', {'session': id, 'state': r.state.name, 'epoch': r.epoch, 'seq': r.seq});
        } else if (host.tick()) {
          _hosts.remove(id);
          _storages.remove(id);
          transport.attach(id, null);
          log.event('session_expired', {'session': id});
        }
      } on Object catch (err) {
        log.event('session_error', {'session': id, 'error': err.runtimeType.toString()});
      }
    }
  }

  /// Stops the transport, then syncs and closes every session's log and releases the data dir. Safe to call twice.
  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    _ticker?.cancel();
    try {
      await transport.stop();
    } on Object catch (err) {
      log.event('transport_error', {'error': err.runtimeType.toString()});
    }
    _closeStorage();
    _unlock();
    log.event('host_stopped', {'sessions': {for (final e in _hosts.entries) e.key: e.value.seq}});
  }

  void _closeStorage() {
    for (final e in _storages.entries) {
      try {
        // Every acked op is already synced; this flushes any meta record still buffered.
        e.value.wal.sync();
        e.value.wal.close();
      } on Object catch (err) {
        log.event('session_error', {'session': e.key, 'error': err.runtimeType.toString()});
      }
    }
  }

  void _unlock() {
    try {
      _lock.unlockSync();
    } on FileSystemException {
      // Closing the file releases the lock too.
    }
    _lock.closeSync();
  }
}

/// Passes a session's messages on to its transport, logging the session events among them: a member welcomed,
/// a connection refused or closed, an op rejected. It logs reasons and sequence numbers only: never a token, a
/// password or a message's text.
class _LoggedOutbox implements HostOutbox {
  _LoggedOutbox(this.inner, this.log, this.session);
  final HostOutbox inner;
  final HostLog log;
  final String session;

  @override
  void send(String connection, HostMessage message) {
    switch (message) {
      case Welcome w:
        log.event('member_joined', {'session': session, 'conn': connection, 'epoch': w.epoch, 'seq': w.seq, 'grants': w.grants.length});
      case Refused r:
        log.event('refused', {'session': session, 'conn': connection, 'reason': r.reason});
      case Reject r:
        log.event('op_rejected', {'session': session, 'conn': connection, 'clientSeq': r.clientSeq, 'reason': r.reason});
      default:
    }
    inner.send(connection, message);
  }

  @override
  void close(String connection, String reason) {
    log.event('closed', {'session': session, 'conn': connection, 'reason': reason});
    inner.close(connection, reason);
  }
}

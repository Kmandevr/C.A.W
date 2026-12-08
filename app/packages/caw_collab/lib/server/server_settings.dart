// The dedicated server's settings (caw-server): where it listens, who it admits, whether it is listed, its limits,
// router port opening, the session settings, storage quotas, the AI connector, logs and pairing. One checked JSON form
// read strictly with a range per field; the admin protocol changes it with [ServerSettings.patched], which says which
// changes apply at once and which wait for a restart.
import 'dart:io' show InternetAddress;

import '../host/permissions.dart';
import '../host/settings.dart';
import '../host/session.dart' show isValidSessionId;
import '../net/invite.dart' show isValidInviteAddress;
import '../net/join.dart';
import '../net/net_host.dart' show NetAdmission;

/// A settings file or change that can't be used; [message] names the field and why.
class SettingsError implements Exception {
  const SettingsError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The port caw-server listens on unless told otherwise.
///
/// Assumption: no protocol names a port; 7420 is this program's own choice (the earlier `caw_host` used it too).
const int defaultServerPort = 7420;

enum _Kind { integer, boolean, text, texts, optionalText }

class _Field {
  const _Field(this.section, this.key, this.kind, this.fallback,
      {this.min = 0, this.max = 0, this.choices, this.restart = false, this.check});
  final String? section;
  final String key;
  final _Kind kind;
  final Object? fallback;
  final int min, max;
  final List<String>? choices;

  /// Whether a change takes effect only after a restart (it changes the listener or the sessions' cores).
  final bool restart;

  /// A further check on a text value: null when fine, else why not.
  final String? Function(String value)? check;

  String get path => section == null ? key : '$section.$key';
}

String? _bindProblem(String v) =>
    v == '::' || v == '0.0.0.0' || InternetAddress.tryParse(v) != null || RegExp(r'^[A-Za-z0-9.-]{1,253}$').hasMatch(v)
        ? null
        : 'is neither an IP address nor a host name';
String? _addressProblem(String v) => isValidInviteAddress(v) ? null : 'is neither an IP address nor a host name';
String? _versionProblem(String v) => RegExp(r'^[0-9A-Za-z.+-]{1,64}$').hasMatch(v) ? null : 'is not a version such as 1.1.4';
String? _sessionProblem(String v) => isValidSessionId(v) ? null : 'is not a session id';

/// The C.A.W version a new server speaks for: the build's (`dart compile exe -DCAW_APP_VERSION=...`, as CI builds it
/// from app/pubspec.yaml), else this package's guess.
const String defaultAppVersion = String.fromEnvironment('CAW_APP_VERSION', defaultValue: '1.1.4');

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

/// Every setting: its section (null: top level), key, type, default and range.
const List<_Field> _fields = [
  _Field(null, 'port', _Kind.integer, defaultServerPort, min: 1, max: 65535, restart: true),
  _Field(null, 'bind', _Kind.text, '::', restart: true, check: _bindProblem),
  _Field(null, 'advertise', _Kind.texts, <String>[], max: 4, check: _addressProblem),
  _Field(null, 'admission', _Kind.text, 'internetInvited', choices: ['lan', 'internetInvited', 'internetOpen'], restart: true),
  _Field(null, 'listed', _Kind.boolean, false),
  _Field(null, 'portMapping', _Kind.boolean, true),
  _Field(null, 'appVersion', _Kind.text, defaultAppVersion, restart: true, check: _versionProblem),
  _Field('limits', 'maxSessions', _Kind.integer, 16, min: 1, max: 64),
  _Field('limits', 'maxConnections', _Kind.integer, 64, min: 2, max: 1024, restart: true),
  _Field('limits', 'maxConnectionsPerAddress', _Kind.integer, 4, min: 1, max: 64, restart: true),
  _Field('limits', 'newConnectionsPerSecond', _Kind.integer, 10, min: 1, max: 1000, restart: true),
  _Field('limits', 'newConnectionBurst', _Kind.integer, 32, min: 1, max: 10000, restart: true),
  _Field('limits', 'maxAdminConnections', _Kind.integer, 4, min: 1, max: 16),
  _Field('limits', 'adminRequestsPerMinute', _Kind.integer, 120, min: 10, max: 1200),
  _Field('session', 'maxMembers', _Kind.integer, 16, min: 1, max: 256, restart: true),
  _Field('session', 'maxKnownMembers', _Kind.integer, 256, min: 1, max: 4096, restart: true),
  _Field('session', 'opsPerSecond', _Kind.integer, 60, min: 1, max: 10000, restart: true),
  _Field('session', 'opBurst', _Kind.integer, 600, min: 1, max: 100000, restart: true),
  _Field('session', 'messagesPerSecond', _Kind.integer, 50, min: 1, max: 10000, restart: true),
  _Field('session', 'messageBurst', _Kind.integer, 200, min: 1, max: 100000, restart: true),
  _Field('session', 'inviteTtlMinutes', _Kind.integer, 24 * 60, min: 1, max: 30 * 24 * 60, restart: true),
  _Field('session', 'maxInviteUses', _Kind.integer, 100, min: 1, max: 10000, restart: true),
  _Field('session', 'maxInvites', _Kind.integer, 64, min: 1, max: 1024, restart: true),
  _Field('session', 'resumeWindowHours', _Kind.integer, 24, min: 1, max: 24 * 30, restart: true),
  _Field('session', 'defaultRole', _Kind.text, 'collaborator', choices: ['viewer', 'worker', 'collaborator'], restart: true),
  _Field('session', 'whoMayHost', _Kind.text, 'editors', choices: ['anyone', 'editors', 'managers'], restart: true),
  _Field('session', 'migration', _Kind.boolean, true, restart: true),
  _Field('session', 'passwordTriesPerMinute', _Kind.integer, 5, min: 1, max: 60, restart: true),
  _Field('storage', 'maxTreeBytes', _Kind.integer, 64 * _mib, min: _mib, max: 128 * _mib, restart: true),
  _Field('storage', 'maxBlobBytes', _Kind.integer, _gib, min: _mib, max: 4 * _gib, restart: true),
  _Field('storage', 'blobQuotaBytes', _Kind.integer, 4 * _gib, min: _mib, max: 1024 * _gib, restart: true),
  _Field('storage', 'maxDataBytes', _Kind.integer, 0, min: 0, max: 1 << 50),
  _Field('mcp', 'enabled', _Kind.boolean, false),
  _Field('mcp', 'port', _Kind.integer, 47615, min: 1024, max: 65535),
  _Field('mcp', 'bind', _Kind.text, 'localhost', choices: ['localhost', 'lan']),
  _Field('mcp', 'session', _Kind.optionalText, null, check: _sessionProblem),
  _Field('mcp', 'requestsPerMinute', _Kind.integer, 120, min: 10, max: 600),
  _Field('mcp', 'legacyClients', _Kind.boolean, true),
  _Field('mcp', 'activityLog', _Kind.boolean, true),
  _Field('mcp', 'linkAccess', _Kind.boolean, false),
  _Field('logs', 'stdout', _Kind.boolean, true),
  _Field('logs', 'file', _Kind.boolean, true),
  _Field('logs', 'fileMaxBytes', _Kind.integer, 4 * _mib, min: 64 * 1024, max: 256 * _mib),
  _Field('logs', 'keep', _Kind.integer, 1000, min: 100, max: 10000),
  _Field('pairing', 'codeMinutes', _Kind.integer, 15, min: 1, max: 24 * 60),
  _Field('pairing', 'attempts', _Kind.integer, 5, min: 1, max: 20),
  _Field('pairing', 'passwordTriesPerMinute', _Kind.integer, 5, min: 1, max: 60),
];

const _sections = {'limits', 'session', 'storage', 'mcp', 'logs', 'pairing'};

/// The server's settings: every field checked against its range. Immutable; [patched] makes a changed copy.
class ServerSettings {
  ServerSettings._(this._values);

  /// Every field at its default.
  factory ServerSettings.defaults() => ServerSettings._({for (final f in _fields) f.path: _copy(f.fallback)});

  final Map<String, Object?> _values;

  /// The settings file's format version.
  static const formatVersion = 1;

  /// The most characters a settings file or change may hold.
  static const maxChars = 32 * 1024;

  static Object? _copy(Object? v) => v is List ? List<String>.unmodifiable(v.cast<String>()) : v;

  int _int(String p) => _values[p] as int;
  bool _bool(String p) => _values[p] as bool;
  String _text(String p) => _values[p] as String;

  int get port => _int('port');

  /// The address to listen on: `::` (every interface, IPv6 and IPv4 where the system allows) by default.
  String get bind => _text('bind');

  /// Addresses or names put in invites and the pairing link before the ones the server finds itself.
  List<String> get advertise => _values['advertise'] as List<String>;
  NetAdmission get admission => NetAdmission.values.byName(_text('admission'));

  /// Whether the server's sessions may be listed to devices that ask it (off: you need the address and an invite or
  /// password, "like Minecraft"). Nothing answers a listing query yet; the choice is kept for when one does.
  bool get listed => _bool('listed');

  /// Whether to open the port on the router (PCP, NAT-PMP or UPnP) when the admission isn't `lan`.
  bool get portMapping => _bool('portMapping');

  /// The C.A.W version the sessions speak for, named in version refusals.
  String get appVersion => _text('appVersion');
  int get maxSessions => _int('limits.maxSessions');
  int get maxAdminConnections => _int('limits.maxAdminConnections');
  int get adminRequestsPerMinute => _int('limits.adminRequestsPerMinute');

  /// The total bytes the data folder may hold before new sessions are refused (0: no limit).
  int get maxDataBytes => _int('storage.maxDataBytes');
  bool get mcpEnabled => _bool('mcp.enabled');
  int get mcpPort => _int('mcp.port');

  /// `localhost` (plain HTTP on 127.0.0.1) or `lan` (TLS on every IPv4 interface).
  String get mcpBind => _text('mcp.bind');

  /// The session the AI connector reads (null: the only session, when there is one).
  String? get mcpSession => _values['mcp.session'] as String?;
  int get mcpRequestsPerMinute => _int('mcp.requestsPerMinute');
  bool get mcpLegacyClients => _bool('mcp.legacyClients');
  bool get mcpActivityLog => _bool('mcp.activityLog');

  /// Whether the AI connector also answers at its secret link, `/mcp/<link secret>`, with no header (for ChatGPT's
  /// custom MCP servers); served only with `mcp.bind` localhost, behind the admin's own HTTPS proxy or tunnel.
  bool get mcpLinkAccess => _bool('mcp.linkAccess');
  bool get logStdout => _bool('logs.stdout');
  bool get logFile => _bool('logs.file');
  int get logFileMaxBytes => _int('logs.fileMaxBytes');

  /// How many recent log lines the server keeps for the admin protocol's log reading.
  int get logKeep => _int('logs.keep');
  Duration get pairingCodeLifetime => Duration(minutes: _int('pairing.codeMinutes'));
  int get pairingAttempts => _int('pairing.attempts');
  int get adminPasswordTriesPerMinute => _int('pairing.passwordTriesPerMinute');

  /// The transport's settings: the defaults with the limits above.
  NetSettings get net => NetSettings(
        maxConnections: _int('limits.maxConnections'),
        maxOffNetworkConnections: (_int('limits.maxConnections') * 3) ~/ 4 < 1 ? 1 : (_int('limits.maxConnections') * 3) ~/ 4,
        maxConnectionsPerAddress: _int('limits.maxConnectionsPerAddress'),
        newConnectionsPerSecond: _int('limits.newConnectionsPerSecond').toDouble(),
        newConnectionBurst: _int('limits.newConnectionBurst'),
      );

  /// Each session's host core settings: the defaults with the session and storage settings above.
  HostSettings get host => HostSettings(
        maxMembers: _int('session.maxMembers'),
        maxKnownMembers: _int('session.maxKnownMembers'),
        opsPerSecond: _int('session.opsPerSecond'),
        opBurst: _int('session.opBurst'),
        messagesPerSecond: _int('session.messagesPerSecond'),
        messageBurst: _int('session.messageBurst'),
        inviteTtlMs: _int('session.inviteTtlMinutes') * 60000,
        maxInviteUses: _int('session.maxInviteUses'),
        maxInvites: _int('session.maxInvites'),
        resumeWindowMs: _int('session.resumeWindowHours') * 3600000,
        defaultRole: Role.byWire(_text('session.defaultRole'))!,
        whoMayHost: HostEligibility.values.byName(_text('session.whoMayHost')),
        migration: _bool('session.migration'),
        passwordTriesPerMinute: _int('session.passwordTriesPerMinute'),
        maxTreeBytes: _int('storage.maxTreeBytes'),
        maxBlobBytes: _int('storage.maxBlobBytes'),
        blobQuotaBytes: _int('storage.blobQuotaBytes'),
      );

  /// The settings as JSON: every field, grouped by section.
  Map<String, Object?> toJson() {
    final out = <String, Object?>{'version': formatVersion};
    for (final f in _fields) {
      final v = _values[f.path];
      final value = v is List ? List<String>.of(v.cast<String>()) : v;
      if (f.section == null) {
        out[f.key] = value;
      } else {
        (out.putIfAbsent(f.section!, () => <String, Object?>{}) as Map<String, Object?>)[f.key] = value;
      }
    }
    return out;
  }

  /// Reads settings from untrusted [json]: every key must be known and every value in range; a field left out
  /// takes its default. Throws [SettingsError] naming the first problem.
  factory ServerSettings.fromJson(Object? json) => _read(json, ServerSettings.defaults()._values);

  /// These settings with [patch] (the same shape as [toJson], only the fields to change) applied, checked as a
  /// whole. Throws [SettingsError].
  ServerSettings patched(Object? patch) => _read(patch, _values);

  /// The fields (`section.key`) whose values differ between this and [other].
  List<String> changesFrom(ServerSettings other) => [
        for (final f in _fields)
          if (!_same(_values[f.path], other._values[f.path])) f.path
      ];

  /// Which of [changed] (from [changesFrom]) take effect only after a restart.
  static List<String> needingRestart(Iterable<String> changed) =>
      [for (final p in changed) if (_fields.any((f) => f.path == p && f.restart)) p];

  static bool _same(Object? a, Object? b) {
    if (a is List && b is List) return a.length == b.length && [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((x) => x);
    return a == b;
  }

  static ServerSettings _read(Object? json, Map<String, Object?> base) {
    if (json is! Map) throw const SettingsError('the settings must be a JSON object');
    final values = Map<String, Object?>.of(base);
    for (final e in json.entries) {
      final k = e.key;
      if (k is! String) throw const SettingsError('a settings key is not text');
      if (k == 'version') {
        if (e.value != formatVersion) throw SettingsError('version must be $formatVersion');
        continue;
      }
      if (_sections.contains(k)) {
        final section = e.value;
        if (section is! Map) throw SettingsError('$k must be an object');
        for (final s in section.entries) {
          final f = _fields.where((f) => f.section == k && f.key == s.key).firstOrNull;
          if (f == null) throw SettingsError('$k has an unknown key "${_clip('${s.key}')}"');
          values[f.path] = _value(f, s.value);
        }
        continue;
      }
      final f = _fields.where((f) => f.section == null && f.key == k).firstOrNull;
      if (f == null) throw SettingsError('unknown setting "${_clip(k)}"');
      values[f.path] = _value(f, e.value);
    }
    final s = ServerSettings._(values);
    if (s._int('session.maxKnownMembers') < s._int('session.maxMembers')) {
      throw const SettingsError('session.maxKnownMembers must be at least session.maxMembers');
    }
    if (s._int('storage.maxBlobBytes') > s._int('storage.blobQuotaBytes')) {
      throw const SettingsError('storage.maxBlobBytes must not be over storage.blobQuotaBytes');
    }
    if (s.mcpPort == s.port) throw const SettingsError('mcp.port must differ from port');
    final p = s.host.problem;
    if (p != null) throw SettingsError('the session settings can\'t work: $p');
    return s;
  }

  static Object? _value(_Field f, Object? v) {
    Never bad(String why) => throw SettingsError('${f.path} $why');
    switch (f.kind) {
      case _Kind.integer:
        if (v is! int) bad('must be a whole number');
        if (v < f.min || v > f.max) bad('must be ${f.min} to ${f.max}');
        return v;
      case _Kind.boolean:
        if (v is! bool) bad('must be true or false');
        return v;
      case _Kind.optionalText:
        if (v == null) return null;
        return _checkedText(f, v, bad);
      case _Kind.text:
        return _checkedText(f, v, bad);
      case _Kind.texts:
        if (v is! List) bad('must be a list');
        if (v.length > f.max) bad('holds over ${f.max} entries');
        final out = <String>[];
        for (final item in v) {
          if (item is! String || item.isEmpty || item.length > 253) bad('entries must be text of 1-253 characters');
          final why = f.check?.call(item);
          if (why != null) bad('entry "${_clip(item)}" $why');
          if (!out.contains(item)) out.add(item);
        }
        return List<String>.unmodifiable(out);
    }
  }

  static String _checkedText(_Field f, Object? v, Never Function(String) bad) {
    if (v is! String || v.isEmpty || v.length > 253) bad('must be text of 1-253 characters');
    if (f.choices != null && !f.choices!.contains(v)) bad('must be one of ${f.choices!.join(', ')}');
    final why = f.check?.call(v);
    if (why != null) bad(why);
    return v;
  }

  static String _clip(String s) => s.length <= 40 ? s : '${s.substring(0, 40)}...';
}

// caw-server's command line: the one-command server (a data folder holding its settings file, which the flags
// change) and the older --config mode (sessions from a JSON config file and flags), each read with size limits and
// checked in full before anything starts, with one clear message for the first problem found.
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/server.dart';

/// A config or flag the host can't start with; [message] says which and why.
class ConfigError implements Exception {
  const ConfigError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The most bytes the config file, and each secret file it names, may hold.
const maxConfigBytes = 64 * 1024;
const maxSecretFileBytes = 1024;

/// The most sessions one host process runs.
const maxSessions = 64;

/// The port when neither the config nor a flag names one.
///
/// Assumption: the protocol names no port; 7420 is this program's own choice.
const defaultPort = 7420;

/// One session the config asks the host to run. The secrets are read from files only when the session is
/// created; a stored session keeps its own owner token hash, lobby and password.
class SessionSpec {
  const SessionSpec({
    required this.id,
    required this.owner,
    required this.fileVersion,
    required this.lobby,
    this.ownerTokenFile,
    this.passwordFile,
    this.stored = false,
  });
  final String id;
  final String owner;
  final int fileVersion;
  final Lobby lobby;
  final String? ownerTokenFile;
  final String? passwordFile;

  /// A session the server started through its admin protocol (listed in the data folder's sessions file): when its
  /// storage is gone (it ended and its cache expired) it is dropped, not created again.
  final bool stored;

  Map<String, Object?> toJson() => {'id': id, 'owner': owner, 'fileVersion': fileVersion, 'lobby': lobby.name};
}

/// Everything the host starts with.
class HostOptions {
  const HostOptions({
    required this.dataDir,
    required this.port,
    required this.bind,
    required this.appVersion,
    required this.sessions,
    this.settings = const HostSettings(),
    required this.identityFile,
    this.advertise,
    this.invite = false,
    this.check = false,
  });
  final String dataDir;
  final int port;
  final String bind;

  /// The C.A.W version this host speaks for, named in version refusals.
  final String appVersion;
  final List<SessionSpec> sessions;
  final HostSettings settings;

  /// The host's identity file (a [HostCertificate] as JSON, holding its private key): made on first run, reused
  /// after, and it is what members pin. Default `<dataDir>/host_identity.json`.
  final String identityFile;

  /// The address or name put in invite links; null uses [bind] (which must then not be a wildcard).
  final String? advertise;

  /// Print one fresh invite link per session after starting.
  final bool invite;

  /// Only check the config and the data dir, then exit.
  final bool check;
}

/// What the command line asked for: [help], [version], a server run ([server]) or an older --config run
/// ([options]).
class Invocation {
  const Invocation({this.help = false, this.version = false, this.options, this.server});
  final bool help;
  final bool version;
  final HostOptions? options;
  final ServerInvocation? server;
}

/// A one-command server run: its data folder and what the flags change.
class ServerInvocation {
  const ServerInvocation({
    required this.dataDir,
    this.patch = const {},
    this.identityFile,
    this.adminPasswordFile,
    this.pair = false,
    this.pairFromAnywhere = false,
    this.qr = true,
    this.qrLightOnDark = true,
    this.check = false,
  });
  final String dataDir;

  /// The settings the flags set (saved to the settings file).
  final Map<String, Object?> patch;
  final String? identityFile;

  /// A file holding a new admin password (one line), hashed into the admin file at start.
  final String? adminPasswordFile;

  /// Print a pairing code even when the server is claimed.
  final bool pair;

  /// Take pairing codes from off the server's network while it is unclaimed ([AdminService.pairFromAnywhere]).
  final bool pairFromAnywhere;
  final bool qr;
  final bool qrLightOnDark;
  final bool check;

  String file(String name) => '$dataDir${Platform.pathSeparator}$name';
}

/// Where caw-server keeps its data when --data names no folder: the platform's folder for an application's data.
String defaultDataDir({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final sep = Platform.pathSeparator;
  if (Platform.isWindows) {
    final base = env['LOCALAPPDATA'] ?? env['APPDATA'];
    if (base != null && base.isNotEmpty) return '$base${sep}caw-server';
  } else if (Platform.isMacOS) {
    final home = env['HOME'];
    if (home != null && home.isNotEmpty) return '$home/Library/Application Support/caw-server';
  } else {
    final xdg = env['XDG_DATA_HOME'];
    if (xdg != null && xdg.startsWith('/')) return '$xdg/caw-server';
    final home = env['HOME'];
    if (home != null && home.isNotEmpty && home != '/') return '$home/.local/share/caw-server';
  }
  return '${Directory.current.path}${sep}caw-server-data';
}

const usage = '''
Usage: caw-server [options]

Runs C.A.W's dedicated server: collaboration sessions, managed from the C.A.W app, and optionally the AI connector.
With no options it keeps its data in the platform's application data folder, listens on every interface on port
$defaultServerPort, opens that port on the router where it can, and prints a pairing code and QR code: pair the C.A.W
app with it to manage it. Flags change the saved settings (<data>/settings.json).

  --data <dir>               The data folder (default: the platform's, see below).
  --port <n>                 The port to listen on, 1-65535 (default $defaultServerPort).
  --bind <address>           The address to listen on (default ::, every interface, IPv6 and IPv4).
  --admission <policy>       Who may connect: lan (this network only), invited (from elsewhere only with an
                             invite or a session password; the default) or open.
  --advertise <address>      An address or name to put first in invites and the pairing link.
  --no-portmap / --portmap   Don't (or do) open the port on the router.
  --admin-password-file <f>  Set the admin password (the backup way to pair) from a file of one line.
  --pair                     Print a new pairing code even when a device has claimed the server.
  --pair-from-anywhere       While no device has claimed the server, take its pairing code from any network, not
                             only this machine and its private network (shared 100.64/10 and overlay VPN
                             addresses count as other networks).
  --no-qr                    Print the pairing link without a QR code.
  --qr-light                 Draw the QR code for dark text on a light background.
  --identity <file>          The server's TLS identity (default <data>/host_identity.json).
  --check                    Check the settings and open every session, then exit.
  --version                  Print the version and exit.
  --help                     Print this help and exit.

Default data folder: \$XDG_DATA_HOME/caw-server or ~/.local/share/caw-server on Linux, %LOCALAPPDATA%\\caw-server
on Windows, ~/Library/Application Support/caw-server on macOS.

The older form, kept as before (it neither pairs nor takes admin requests):

Usage: caw-server --config <file> [options]

Runs C.A.W collaboration sessions from a JSON config file. Flags override the config.

  --config <file>     The JSON config file.
  --data-dir <dir>    Where sessions are stored (config "dataDir").
  --port <n>          The port to listen on, 1-65535 (config "port"; default $defaultPort).
  --bind <address>    The address to listen on (config "bind"; default 127.0.0.1).
  --identity <file>   The host's TLS identity, JSON with its private key (config "identity"; default
                      <dataDir>/host_identity.json). Made on first run, reused after; members pin it.
  --advertise <addr>  The address or name invite links carry (config "advertise"; default --bind).
  --invite            Print a fresh invite link for each session to stderr once serving.
  --check             Check the config and open every session, then exit.
  --version           Print the version and exit.
  --help              Print this help and exit.

Config file:
  {
    "dataDir": "/var/lib/caw-host",
    "appVersion": "1.1.6",
    "sessions": [
      {"id": "band", "owner": "<owner member id>", "fileVersion": 8, "lobby": "private",
       "ownerTokenFile": "/etc/caw-host/band.owner", "passwordFile": "/etc/caw-host/band.password"}
    ],
    "settings": {"maxMembers": 8}
  }

Secrets are never put in the config: the owner token (32-256 characters) and the password are read from the
files it names, once, when a session is first created. The host never logs them.''';

const _flagsWithValue = {
  '--config', '--data-dir', '--port', '--bind', '--identity', '--advertise', '--data', '--admission', '--admin-password-file',
};
const _switches = {
  '--check', '--invite', '--help', '--version', '-h', '--no-portmap', '--portmap', '--pair', '--pair-from-anywhere', '--no-qr',
  '--qr-light',
};
const _serverOnly = {
  '--data', '--admission', '--admin-password-file', '--no-portmap', '--portmap', '--pair', '--pair-from-anywhere', '--no-qr',
  '--qr-light',
};

/// Reads the command line, and the config file it names; throws [ConfigError] on the first problem.
Invocation parseInvocation(List<String> args) {
  final values = <String, String>{};
  final switches = <String>{};
  for (var i = 0; i < args.length; i++) {
    var a = args[i];
    String? inline;
    final eq = a.indexOf('=');
    if (a.startsWith('--') && eq > 0) {
      inline = a.substring(eq + 1);
      a = a.substring(0, eq);
    }
    if (_switches.contains(a) && inline == null) {
      switches.add(a == '-h' ? '--help' : a);
    } else if (_flagsWithValue.contains(a)) {
      final v = inline ?? (i + 1 < args.length ? args[++i] : null);
      if (v == null || v.isEmpty) throw ConfigError('$a needs a value');
      if (values.containsKey(a)) throw ConfigError('$a is given twice');
      values[a] = v;
    } else {
      throw ConfigError('unknown option "${_clip(args[i])}" (see --help)');
    }
  }
  if (switches.contains('--help')) return const Invocation(help: true);
  if (switches.contains('--version')) return const Invocation(version: true);
  final path = values['--config'];
  if (path == null) return Invocation(server: _serverInvocation(values, switches));
  for (final f in [...values.keys, ...switches]) {
    if (_serverOnly.contains(f)) throw ConfigError('$f is not for --config runs (see --help)');
  }
  return Invocation(options: readOptions(path, values, check: switches.contains('--check'), invite: switches.contains('--invite')));
}

ServerInvocation _serverInvocation(Map<String, String> values, Set<String> switches) {
  if (switches.contains('--invite')) throw const ConfigError('--invite is for --config runs: make invites from the C.A.W app');
  if (values.containsKey('--data') && values.containsKey('--data-dir')) throw const ConfigError('give --data or --data-dir, not both');
  if (switches.contains('--portmap') && switches.contains('--no-portmap')) throw const ConfigError('give --portmap or --no-portmap, not both');
  final dataDir = values['--data'] ?? values['--data-dir'] ?? defaultDataDir();
  final patch = <String, Object?>{};
  final portText = values['--port'];
  if (portText != null) {
    final p = int.tryParse(portText);
    if (p == null || p < 1 || p > 65535) throw ConfigError('--port "${_clip(portText)}" is not a port from 1 to 65535');
    patch['port'] = p;
  }
  if (values['--bind'] case final b?) patch['bind'] = b;
  if (values['--advertise'] case final a?) patch['advertise'] = [a];
  if (values['--admission'] case final a?) {
    patch['admission'] = switch (a) {
      'lan' => 'lan',
      'invited' || 'internetInvited' => 'internetInvited',
      'open' || 'internetOpen' => 'internetOpen',
      _ => throw ConfigError('--admission must be lan, invited or open, not "${_clip(a)}"'),
    };
  }
  if (switches.contains('--no-portmap')) patch['portMapping'] = false;
  if (switches.contains('--portmap')) patch['portMapping'] = true;
  try {
    ServerSettings.defaults().patched(patch);
  } on SettingsError catch (e) {
    throw ConfigError(e.message);
  }
  return ServerInvocation(
    dataDir: dataDir,
    patch: patch,
    identityFile: values['--identity'],
    adminPasswordFile: values['--admin-password-file'],
    pair: switches.contains('--pair'),
    pairFromAnywhere: switches.contains('--pair-from-anywhere'),
    qr: !switches.contains('--no-qr'),
    qrLightOnDark: !switches.contains('--qr-light'),
    check: switches.contains('--check'),
  );
}

/// Reads the config file at [path], with [flags] (by flag name) overriding it.
HostOptions readOptions(String path, Map<String, String> flags, {bool check = false, bool invite = false}) {
  final json = _readJsonFile(path);
  final o = _Obj(json, 'config');
  o.only({'dataDir', 'port', 'bind', 'appVersion', 'identity', 'advertise', 'sessions', 'settings'});
  final dataDir = flags['--data-dir'] ?? o.str('dataDir', max: 4096);
  if (dataDir == null) throw const ConfigError('no data dir: set "dataDir" or --data-dir');
  final portText = flags['--port'];
  final int port;
  if (portText != null) {
    final p = int.tryParse(portText);
    if (p == null) throw ConfigError('--port "${_clip(portText)}" is not a number');
    port = p;
  } else {
    port = o.integer('port') ?? defaultPort;
  }
  if (port < 1 || port > 65535) throw ConfigError('the port $port is outside 1-65535');
  final bind = flags['--bind'] ?? o.str('bind', max: 255) ?? '127.0.0.1';
  if (InternetAddress.tryParse(bind) == null && !RegExp(r'^[A-Za-z0-9.-]{1,253}$').hasMatch(bind)) {
    throw ConfigError('the bind address "${_clip(bind)}" is neither an IP address nor a host name');
  }
  final appVersion = o.str('appVersion', max: 64);
  if (appVersion == null || !RegExp(r'^[0-9A-Za-z.+-]{1,64}$').hasMatch(appVersion)) {
    throw const ConfigError('"appVersion" must be the C.A.W version this host speaks for, such as "1.1.6"');
  }
  final identity = flags['--identity'] ?? o.str('identity', max: 4096) ?? '$dataDir${Platform.pathSeparator}host_identity.json';
  final advertise = flags['--advertise'] ?? o.str('advertise', max: 253);
  if (advertise != null && !isValidInviteAddress(advertise)) {
    throw ConfigError('the advertised address "${_clip(advertise)}" is neither an IP address nor a host name');
  }
  if (advertise == null && invite && (bind == '0.0.0.0' || bind == '::')) {
    throw const ConfigError('--invite needs --advertise <address> when --bind is a wildcard');
  }
  if (advertise == null && invite && !isValidInviteAddress(bind)) {
    throw const ConfigError('--invite needs --advertise <address> when --bind is not an address links can carry');
  }
  final settings = _settings(o.obj('settings'));
  final list = o.list('sessions');
  if (list == null || list.isEmpty) throw const ConfigError('"sessions" must list at least one session');
  if (list.length > maxSessions) throw ConfigError('"sessions" lists over $maxSessions sessions');
  final sessions = <SessionSpec>[];
  final ids = <String>{};
  for (var i = 0; i < list.length; i++) {
    final s = _Obj(list[i], 'sessions[$i]');
    s.only({'id', 'owner', 'fileVersion', 'lobby', 'ownerTokenFile', 'passwordFile'});
    final id = s.str('id', max: 64);
    if (id == null || !isValidSessionId(id)) throw ConfigError('sessions[$i].id must be 1-64 characters of A-Z, a-z, 0-9, _ and -');
    if (!ids.add(id)) throw ConfigError('the session id "$id" is listed twice');
    final owner = s.str('owner', max: 256);
    if (owner == null || !AuthorIds.isValid(owner)) throw ConfigError('sessions[$i].owner is not a member id');
    final fv = s.integer('fileVersion');
    if (fv == null || fv < 1 || fv > 1 << 20) throw ConfigError('sessions[$i].fileVersion must be the project format, a positive number');
    final lobbyName = s.str('lobby', max: 16) ?? 'public';
    final lobby = Lobby.values.where((l) => l.name == lobbyName).firstOrNull;
    if (lobby == null) throw ConfigError('sessions[$i].lobby must be "public" or "private"');
    final tokenFile = s.str('ownerTokenFile', max: 4096);
    final passwordFile = s.str('passwordFile', max: 4096);
    sessions.add(SessionSpec(
        id: id, owner: owner, fileVersion: fv, lobby: lobby, ownerTokenFile: tokenFile, passwordFile: passwordFile));
  }
  return HostOptions(
      dataDir: dataDir, port: port, bind: bind, appVersion: appVersion, sessions: sessions, settings: settings,
      identityFile: identity, advertise: advertise, invite: invite, check: check);
}

/// Reads a secret from [path]: at most [maxSecretFileBytes], one line, its line ending dropped. The message of
/// any error names the file, never its content.
String readSecretFile(String path, String what) {
  final f = File(path);
  if (!f.existsSync()) throw ConfigError('the $what file $path does not exist');
  final len = f.lengthSync();
  if (len > maxSecretFileBytes) throw ConfigError('the $what file $path is over $maxSecretFileBytes bytes');
  final String text;
  try {
    text = f.readAsStringSync();
  } on FileSystemException {
    throw ConfigError('the $what file $path can\'t be read as UTF-8 text');
  }
  final v = text.endsWith('\r\n') ? text.substring(0, text.length - 2) : text.endsWith('\n') ? text.substring(0, text.length - 1) : text;
  if (v.isEmpty || v.contains('\n') || v.contains('\r')) throw ConfigError('the $what file $path must hold one non-empty line');
  return v;
}

Object? _readJsonFile(String path) {
  final f = File(path);
  if (!f.existsSync()) throw ConfigError('the config file $path does not exist');
  if (f.lengthSync() > maxConfigBytes) throw ConfigError('the config file $path is over $maxConfigBytes bytes');
  try {
    return parseJsonLimited(f.readAsStringSync(), maxChars: maxConfigBytes, maxDepth: 8);
  } on CollabDecodeError catch (e) {
    throw ConfigError('the config file $path is not valid JSON: ${e.message}');
  } on FileSystemException {
    throw ConfigError('the config file $path can\'t be read as UTF-8 text');
  }
}

HostSettings _settings(_Obj? o) {
  if (o == null) return const HostSettings();
  const d = HostSettings();
  o.only(_settingKeys);
  int n(String k, int def) {
    final v = o.integer(k);
    if (v == null) return def;
    if (v < 0) throw ConfigError('settings.$k must not be negative');
    return v;
  }

  final who = o.str('whoMayHost', max: 16);
  final whoMayHost = who == null ? d.whoMayHost : HostEligibility.values.where((e) => e.name == who).firstOrNull;
  if (whoMayHost == null) throw const ConfigError('settings.whoMayHost must be "anyone", "editors" or "managers"');
  final role = o.str('defaultRole', max: 16);
  final defaultRole = role == null ? d.defaultRole : Role.byWire(role);
  if (defaultRole == null || defaultRole == Role.owner) {
    throw const ConfigError('settings.defaultRole must be "viewer", "worker" or "collaborator"');
  }
  final s = HostSettings(
    maxMembers: n('maxMembers', d.maxMembers),
    maxKnownMembers: n('maxKnownMembers', d.maxKnownMembers),
    opsPerSecond: n('opsPerSecond', d.opsPerSecond),
    opBurst: n('opBurst', d.opBurst),
    messagesPerSecond: n('messagesPerSecond', d.messagesPerSecond),
    messageBurst: n('messageBurst', d.messageBurst),
    snapshotEveryOps: n('snapshotEveryOps', d.snapshotEveryOps),
    snapshotEveryMs: n('snapshotEveryMs', d.snapshotEveryMs),
    resumeWindowMs: n('resumeWindowMs', d.resumeWindowMs),
    inviteTtlMs: n('inviteTtlMs', d.inviteTtlMs),
    maxInviteUses: n('maxInviteUses', d.maxInviteUses),
    maxInvites: n('maxInvites', d.maxInvites),
    maxTreeBytes: n('maxTreeBytes', d.maxTreeBytes),
    maxBlobBytes: n('maxBlobBytes', d.maxBlobBytes),
    blobQuotaBytes: n('blobQuotaBytes', d.blobQuotaBytes),
    migration: o.boolean('migration') ?? d.migration,
    whoMayHost: whoMayHost,
    defaultRole: defaultRole,
  );
  final p = s.problem;
  if (p != null) throw ConfigError('the settings can\'t work: $p');
  return s;
}

const _settingKeys = {
  'maxMembers', 'maxKnownMembers', 'opsPerSecond', 'opBurst', 'messagesPerSecond', 'messageBurst',
  'snapshotEveryOps', 'snapshotEveryMs', 'resumeWindowMs', 'inviteTtlMs', 'maxInviteUses', 'maxInvites',
  'maxTreeBytes', 'maxBlobBytes', 'blobQuotaBytes', 'migration', 'whoMayHost', 'defaultRole',
};

String _clip(String s) => s.length <= 40 ? s : '${s.substring(0, 40)}...';

/// A JSON object read with the path to it, for messages.
class _Obj {
  _Obj(Object? v, this.path) : m = v is Map ? v : throw ConfigError('$path must be a JSON object');
  final Map m;
  final String path;

  void only(Set<String> keys) {
    for (final k in m.keys) {
      if (!keys.contains(k)) throw ConfigError('$path has an unknown key "${_clip('$k')}"');
    }
  }

  String? str(String k, {required int max}) {
    final v = m[k];
    if (v == null) return null;
    if (v is! String || v.isEmpty || v.length > max) throw ConfigError('$path.$k must be text of 1-$max characters');
    return v;
  }

  int? integer(String k) {
    final v = m[k];
    if (v == null) return null;
    if (v is! int) throw ConfigError('$path.$k must be a whole number');
    return v;
  }

  bool? boolean(String k) {
    final v = m[k];
    if (v == null) return null;
    if (v is! bool) throw ConfigError('$path.$k must be true or false');
    return v;
  }

  _Obj? obj(String k) => m[k] == null ? null : _Obj(m[k], '$path.$k');

  List? list(String k) {
    final v = m[k];
    if (v == null) return null;
    if (v is! List) throw ConfigError('$path.$k must be a list');
    return v;
  }
}

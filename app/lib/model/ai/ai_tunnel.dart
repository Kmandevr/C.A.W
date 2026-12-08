// The AI connector's opt-in public tunnel: runs the bundled cloudflared as a Cloudflare Quick Tunnel to the connector
// on 127.0.0.1, reads the https://<name>.trycloudflare.com address from its log, and says whether it is starting,
// ready, failed or stopped, so a cloud AI (a claude.ai custom connector) can reach the connector on this device.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../platform/tunnel_binary.dart';

/// What the screen that turns the tunnel on shows once, before the first start.
const String tunnelWarning = 'The public tunnel puts the AI connector on the internet through Cloudflare. Anyone '
    'with its address and the token can use the connector as the AI would. Cloudflare carries the traffic and can '
    'see it. The tunnel is meant for testing: it has no uptime promise, and its address changes every time it '
    'starts, so the AI client has to be given the new address (in claude.ai, remove the connector and add it again). '
    'Each start and stop makes a new token.';

enum TunnelPhase { stopped, starting, ready, failed }

/// Where the tunnel is. [url] is set only while [phase] is [TunnelPhase.ready]; [reason] only when it failed.
@immutable
class TunnelStatus {
  const TunnelStatus._(this.phase) : url = null, reason = null;
  static const stopped = TunnelStatus._(TunnelPhase.stopped);
  static const starting = TunnelStatus._(TunnelPhase.starting);
  const TunnelStatus.ready(String this.url) : phase = TunnelPhase.ready, reason = null;
  const TunnelStatus.failed(String this.reason) : phase = TunnelPhase.failed, url = null;

  final TunnelPhase phase;

  /// The tunnel's public origin (`https://<name>.trycloudflare.com`, no path).
  final String? url;

  /// One line for the screen.
  final String? reason;

  /// The MCP endpoint an AI client uses: [url] plus `/mcp`.
  String? get endpoint => url == null ? null : '$url/mcp';

  @override
  bool operator ==(Object other) =>
      other is TunnelStatus && other.phase == phase && other.url == url && other.reason == reason;

  @override
  int get hashCode => Object.hash(phase, url, reason);

  @override
  String toString() => 'TunnelStatus(${phase.name}${url == null ? '' : ', $url'}${reason == null ? '' : ', $reason'})';
}

/// A running tunnel process: its output a line at a time (stdout and stderr together), its exit, and a way to end it.
abstract interface class TunnelProcess {
  Stream<String> get lines;
  Future<int> get exitCode;

  /// Asks it to stop ([force]: at once).
  void kill({bool force = false});
}

/// Starts [executable] with [arguments] and exactly [environment].
typedef TunnelSpawner = Future<TunnelProcess> Function(
    String executable, List<String> arguments, Map<String, String> environment);

/// Reads cloudflared's log (its console format, `<time> INF <message>`, from the pinned release; see
/// docs/ai-connector.md). The address is taken only from the line after "Your quick Tunnel has been created!" and
/// only in the exact shape Cloudflare hands out; the tunnel counts as ready once an edge connection is registered.
class CloudflaredLog {
  static final _created = RegExp(r'\bYour quick Tunnel has been created!');
  static final _url = RegExp(r'(?<![A-Za-z0-9.\-/:@])(https://[a-z0-9]+(?:-[a-z0-9]+)*\.trycloudflare\.com)(?![A-Za-z0-9.\-/:@?#])');
  static final _registered = RegExp(r'\bRegistered tunnel connection\b');
  static final _error = RegExp(r'^\S+ (?:ERR|FTL) (.+)$');

  int _linesAfterCreated = -1;

  /// The tunnel's address, once read.
  String? url;

  /// Whether an edge connection has been registered.
  bool registered = false;

  /// The latest error line's message, for a failure's reason.
  String? lastError;

  /// Takes one line.
  void add(String line) {
    final error = _error.firstMatch(line);
    if (error != null) lastError = _oneLine(error.group(1)!);
    if (_registered.hasMatch(line)) registered = true;
    if (url == null && _linesAfterCreated >= 0 && _linesAfterCreated < 3) {
      final m = _url.firstMatch(line);
      if (m != null && m.group(1)!.length <= 120) url = m.group(1);
    }
    if (_created.hasMatch(line)) {
      _linesAfterCreated = 0;
    } else if (_linesAfterCreated >= 0) {
      _linesAfterCreated++;
    }
  }

  static String _oneLine(String s) {
    final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t.length > 200 ? '${t.substring(0, 200)}…' : t;
  }
}

/// Runs the tunnel. Not tied to the connector's settings: [AiConnector] starts and stops it with them.
class AiTunnel {
  AiTunnel({
    required this.home,
    TunnelBinary? binary,
    TunnelSpawner? spawn,
    this.startTimeout = const Duration(seconds: 60),
    this.stopTimeout = const Duration(seconds: 4),
  })  : _binary = binary ?? TunnelBinary.current,
        _spawn = spawn ?? _ioSpawn;

  /// An app-private directory given to cloudflared as its home, so it reads no one's config but its own (none).
  final Directory? home;
  final TunnelBinary _binary;
  final TunnelSpawner _spawn;
  final Duration startTimeout;
  final Duration stopTimeout;

  final _status = ValueNotifier<TunnelStatus>(TunnelStatus.stopped);

  /// Where the tunnel is; the screen listens to it.
  ValueListenable<TunnelStatus> get status => _status;

  TunnelProcess? _process;
  StreamSubscription<String>? _lines;
  Timer? _timeout;
  int _run = 0;

  /// Whether a tunnel process is running (starting or ready).
  bool get active => _process != null;

  /// Starts a tunnel to `http://127.0.0.1:<port>`. A running one is stopped first.
  Future<void> start(int port) async {
    await stop();
    final run = ++_run;
    _status.value = TunnelStatus.starting;
    final exe = await _binary.path();
    if (run != _run) return;
    if (exe == null) {
      _status.value = const TunnelStatus.failed('This build of C.A.W has no tunnel (cloudflared is not bundled)');
      return;
    }
    final TunnelProcess p;
    try {
      p = await _spawn(exe, cloudflaredArguments(port), await _environment());
    } on Object catch (e) {
      if (run == _run) _status.value = TunnelStatus.failed('The tunnel could not start: ${_describe(e)}');
      return;
    }
    if (run != _run) {
      p.kill(force: true);
      return;
    }
    _process = p;
    final log = CloudflaredLog();
    _lines = p.lines.listen((line) {
      if (run != _run) return;
      log.add(line.length > 4096 ? line.substring(0, 4096) : line);
      final url = log.url;
      if (url != null && log.registered && _status.value.phase == TunnelPhase.starting) {
        _timeout?.cancel();
        _status.value = TunnelStatus.ready(url);
      }
    }, onError: (Object _) {});
    _timeout = Timer(startTimeout, () {
      if (run != _run || _status.value.phase != TunnelPhase.starting) return;
      _fail(run, 'The tunnel did not come up within ${startTimeout.inSeconds} s'
          '${log.lastError == null ? '' : ': ${log.lastError}'}');
    });
    unawaited(p.exitCode.then((code) {
      if (run != _run) return;
      final wasReady = _status.value.phase == TunnelPhase.ready;
      _cleanUp();
      final why = log.lastError == null ? 'exit code $code' : log.lastError!;
      _status.value = TunnelStatus.failed(wasReady ? 'The tunnel stopped ($why)' : 'The tunnel could not start ($why)');
    }));
  }

  /// Stops the tunnel; its address stops working. Waits for the process to end ([stopTimeout], then it is killed).
  Future<void> stop() async {
    _run++;
    final p = _process;
    _cleanUp();
    if (p != null) {
      p.kill();
      try {
        await p.exitCode.timeout(stopTimeout);
      } on TimeoutException {
        p.kill(force: true);
      }
    }
    _status.value = TunnelStatus.stopped;
  }

  /// Stops any tunnel and says why none runs (the connector's settings rule it out).
  Future<void> refuse(String reason) async {
    await stop();
    _status.value = TunnelStatus.failed(reason);
  }

  void _fail(int run, String reason) {
    final p = _process;
    _run++;
    _cleanUp();
    p?.kill(force: true);
    _status.value = TunnelStatus.failed(reason);
  }

  void _cleanUp() {
    _timeout?.cancel();
    _timeout = null;
    unawaited(_lines?.cancel());
    _lines = null;
    _process = null;
  }

  /// cloudflared's command line (flags checked against the pinned release's source): a Quick Tunnel to the
  /// connector, the Host header rewritten to 127.0.0.1 so the connector's DNS-rebinding check passes, no
  /// self-update, metrics on loopback only, and a short drain on stop.
  static List<String> cloudflaredArguments(int port) => [
        'tunnel',
        '--no-autoupdate',
        '--metrics', '127.0.0.1:0',
        '--grace-period', '2s',
        '--loglevel', 'info',
        '--url', 'http://127.0.0.1:$port',
        '--http-host-header', '127.0.0.1',
      ];

  /// The child's environment: this process's, without cloudflared's own settings (TUNNEL_*, which could name another
  /// tunnel or origin), and with [home] as its home directory.
  Future<Map<String, String>> _environment() async {
    final env = <String, String>{
      for (final e in Platform.environment.entries)
        if (!e.key.toUpperCase().startsWith('TUNNEL_') && !e.key.toUpperCase().startsWith('CLOUDFLARED_')) e.key: e.value,
    };
    final h = home;
    if (h != null) {
      try {
        await h.create(recursive: true);
      } on FileSystemException {
        // cloudflared then runs with the home it inherits.
      }
      env['HOME'] = h.path;
      if (Platform.isWindows) env['USERPROFILE'] = h.path;
    }
    return env;
  }

  static String _describe(Object e) => e is ProcessException ? e.message : e.toString().split('\n').first;

  /// The text the user pastes into the AI client (claude.ai: Settings › Connectors › Add custom connector): the
  /// endpoint, and the header the connector wants. The token goes only in the header, never in the address.
  static String connectorText({required String endpoint, required String token}) => 'Remote MCP server URL: $endpoint\n'
      'Header: Authorization: Bearer $token\n'
      '(In claude.ai, put the token under the API key / "Authorization: Bearer" option.)';

  void dispose() {
    unawaited(stop());
  }
}

Future<TunnelProcess> _ioSpawn(String executable, List<String> arguments, Map<String, String> environment) async {
  final p = await Process.start(executable, arguments, environment: environment, includeParentEnvironment: false);
  return _IoTunnelProcess(p);
}

class _IoTunnelProcess implements TunnelProcess {
  _IoTunnelProcess(this._p) {
    unawaited(_p.stdin.close());
    var open = 2;
    void done() {
      if (--open == 0) unawaited(_out.close());
    }

    for (final s in [_p.stdout, _p.stderr]) {
      s.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen(
            _out.add,
            onDone: done,
            onError: (Object _) {},
            cancelOnError: false,
          );
    }
  }

  final Process _p;
  final _out = StreamController<String>.broadcast();

  @override
  Stream<String> get lines => _out.stream;

  @override
  Future<int> get exitCode => _p.exitCode;

  @override
  void kill({bool force = false}) => _p.kill(force ? ProcessSignal.sigkill : ProcessSignal.sigterm);
}

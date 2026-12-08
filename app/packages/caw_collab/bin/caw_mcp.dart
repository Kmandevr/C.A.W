// caw-mcp: a stdio bridge to C.A.W's AI connector, for AI apps that only launch MCP servers as programs. It reads
// MCP messages from stdin (one JSON-RPC message per line), POSTs each to a C.A.W MCP endpoint (the app's or
// caw-server's) with the bearer token and the headers MCP asks for, and writes each answer to stdout as one line.
// TLS is pinned to the endpoint's certificate fingerprint when one is given. Diagnostics go to stderr only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw_collab/caw_collab.dart' show certificateMatches, parseJsonLimited, CollabDecodeError;
import 'package:caw_collab/mcp.dart' show isAgentToken;

const bridgeVersion = '0.1.0';

/// Exit codes: done (stdin closed), a failure while running, and a bad command line.
const exitOk = 0, exitFailed = 1, exitBadArgs = 2;

/// The longest line read from stdin and the largest answer read from the endpoint.
const maxLineBytes = 8 * 1024 * 1024;
const maxAnswerBytes = 16 * 1024 * 1024;

/// How many requests are forwarded at once (the connector itself serves 8).
const maxInFlight = 4;

const usage = '''
Usage: caw-mcp --url <endpoint> [--token-file <file>] [--fingerprint <sha256>]

Bridges an AI app that launches MCP servers over stdio to C.A.W's AI connector over HTTP. Configure your AI app to
run this program; it forwards every message to the connector and passes the answers back.

  --url <endpoint>        The connector's address, e.g. http://127.0.0.1:47615/mcp (env CAW_MCP_URL).
  --token-file <file>     A file holding the connector's token (or env CAW_MCP_TOKEN). There is no --token: other
                          programs on this machine can read a command line.
  --fingerprint <sha256>  The connector's certificate fingerprint (64 hex digits) for an https address: only that
                          certificate is accepted (env CAW_MCP_FINGERPRINT). Plain http is allowed to this
                          machine only.
  --version, --help

C.A.W shows the address, token and fingerprint in its AI connector settings; caw-server's admin gives them too.''';

/// Runs the bridge until [input] ends; returns the exit code. [input], [output], [err] and [environment] default to
/// the process's own.
Future<int> run(List<String> args,
    {Stream<List<int>>? input, StringSink? output, StringSink? err, Map<String, String>? environment}) async {
  final out = output ?? stdout, e = err ?? stderr, env = environment ?? Platform.environment;
  final _Config c;
  try {
    final parsed = _parse(args, env);
    if (parsed == null) {
      out.writeln(usage);
      return exitOk;
    }
    if (parsed is String) {
      out.writeln(parsed);
      return exitOk;
    }
    c = parsed as _Config;
  } on FormatException catch (x) {
    e.writeln('caw-mcp: ${x.message}');
    return exitBadArgs;
  }
  final bridge = _Bridge(c, out, e);
  try {
    await bridge.pump(input ?? stdin);
    return exitOk;
  } on Object catch (x) {
    e.writeln('caw-mcp: stopped: ${x.runtimeType}');
    return exitFailed;
  } finally {
    bridge.close();
  }
}

Future<void> main(List<String> args) async => exit(await run(args));

class _Config {
  _Config(this.url, this.token, this.fingerprint);
  final Uri url;
  final String token;
  final String? fingerprint;
}

/// The configuration, null for --help, a version line for --version; throws [FormatException].
Object? _parse(List<String> args, Map<String, String> env) {
  final values = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '--help' || a == '-h') return null;
    if (a == '--version') return 'caw-mcp $bridgeVersion';
    if (a == '--token') {
      throw const FormatException('--token is not taken (other programs can read a command line): use --token-file or CAW_MCP_TOKEN');
    }
    if (!const {'--url', '--token-file', '--fingerprint'}.contains(a)) {
      throw FormatException('unknown option "${a.length > 40 ? '${a.substring(0, 40)}...' : a}" (see --help)');
    }
    if (i + 1 >= args.length || args[i + 1].isEmpty) throw FormatException('$a needs a value');
    if (values.containsKey(a)) throw FormatException('$a is given twice');
    values[a] = args[++i];
  }
  final urlText = values['--url'] ?? env['CAW_MCP_URL'];
  if (urlText == null) throw const FormatException('the connector\'s address is missing: --url or CAW_MCP_URL (see --help)');
  final url = Uri.tryParse(urlText);
  if (url == null || !(url.scheme == 'http' || url.scheme == 'https') || url.host.isEmpty || url.userInfo.isNotEmpty) {
    throw const FormatException('--url must be an http or https address');
  }
  String? token;
  if (values['--token-file'] case final f?) {
    final file = File(f);
    if (!file.existsSync() || file.lengthSync() > 1024) throw FormatException('the token file $f is missing or too large');
    token = file.readAsStringSync().trim();
  }
  token ??= env['CAW_MCP_TOKEN']?.trim();
  if (token == null || token.isEmpty) throw const FormatException('the token is missing: --token-file or CAW_MCP_TOKEN (see --help)');
  if (!isAgentToken(token)) throw const FormatException('the token is not a C.A.W connector token (caw_mcp_...)');
  var fp = values['--fingerprint'] ?? env['CAW_MCP_FINGERPRINT'];
  if (fp != null) {
    fp = fp.replaceAll(':', '').toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(fp)) throw const FormatException('the fingerprint must be 64 hex digits');
    if (url.scheme != 'https') throw const FormatException('a fingerprint needs an https address');
  }
  if (url.scheme == 'http' && !const {'127.0.0.1', 'localhost', '::1'}.contains(url.host)) {
    throw const FormatException('plain http is allowed to this machine only: use the https address and its fingerprint');
  }
  return _Config(url, token, fp);
}

class _Bridge {
  _Bridge(this.c, this.out, this.err) {
    final fp = c.fingerprint;
    client = fp == null ? HttpClient() : HttpClient(context: SecurityContext(withTrustedRoots: false));
    if (fp != null) client.badCertificateCallback = (cert, host, port) => certificateMatches(cert, fp);
    client
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 30)
      ..findProxy = (_) => 'DIRECT';
  }

  final _Config c;
  final StringSink out, err;
  late final HttpClient client;

  /// The protocol version an earlier-revision client agreed in `initialize`, sent as a header afterwards.
  String? _legacyVersion;
  int _inFlight = 0;
  final _slots = <Completer<void>>[];
  final _pending = <Future<void>>{};

  /// Reads [input] line by line, forwarding each message, until it ends and every answer is out.
  Future<void> pump(Stream<List<int>> input) async {
    final line = BytesBuilder(copy: false);
    var skipping = false;
    await for (final chunk in input) {
      var start = 0;
      for (var i = 0; i < chunk.length; i++) {
        if (chunk[i] != 0x0A) continue;
        if (!skipping) {
          line.add(chunk.sublist(start, i));
          _line(line.takeBytes());
        } else {
          skipping = false;
          line.clear();
        }
        start = i + 1;
      }
      if (start < chunk.length && !skipping) {
        line.add(chunk.sublist(start));
        if (line.length > maxLineBytes) {
          err.writeln('caw-mcp: a message over $maxLineBytes bytes was dropped');
          line.clear();
          skipping = true;
        }
      }
    }
    if (line.isNotEmpty && !skipping) _line(line.takeBytes());
    while (_pending.isNotEmpty) {
      await Future.wait(_pending.toList());
    }
  }

  void _line(List<int> bytes) {
    final String text;
    try {
      text = utf8.decode(bytes).trim();
    } on FormatException {
      return _write({'jsonrpc': '2.0', 'id': null, 'error': {'code': -32700, 'message': 'Parse error: not UTF-8'}});
    }
    if (text.isEmpty) return;
    final f = _forward(text);
    _pending.add(f);
    f.whenComplete(() => _pending.remove(f));
  }

  Future<void> _forward(String text) async {
    final Object? msg;
    try {
      msg = parseJsonLimited(text, maxChars: text.length, maxDepth: 64);
    } on CollabDecodeError {
      return _write({'jsonrpc': '2.0', 'id': null, 'error': {'code': -32700, 'message': 'Parse error'}});
    }
    final id = msg is Map ? msg['id'] : null;
    final method = msg is Map ? msg['method'] : null;
    final params = msg is Map && msg['params'] is Map ? msg['params'] as Map : const {};
    await _acquire();
    try {
      final req = await client.postUrl(c.url);
      req.headers
        ..set(HttpHeaders.contentTypeHeader, 'application/json')
        ..set(HttpHeaders.acceptHeader, 'application/json, text/event-stream')
        ..set(HttpHeaders.authorizationHeader, 'Bearer ${c.token}');
      final meta = params['_meta'];
      final version = meta is Map ? meta['io.modelcontextprotocol/protocolVersion'] : null;
      final headerVersion = version is String ? version : (method == 'initialize' ? null : _legacyVersion);
      if (headerVersion != null) req.headers.set('MCP-Protocol-Version', _headerValue(headerVersion));
      if (method is String) req.headers.set('Mcp-Method', _headerValue(method));
      final name = method == 'resources/read' ? params['uri'] : params['name'];
      if ((method == 'tools/call' || method == 'prompts/get' || method == 'resources/read') && name is String) {
        req.headers.set('Mcp-Name', _headerValue(name));
      }
      final body = utf8.encode(text);
      req.contentLength = body.length;
      req.add(body);
      final res = await req.close();
      final bytes = await _read(res);
      if (bytes == null) return _fail(id, 'The connector\'s answer is over $maxAnswerBytes bytes.');
      final type = res.headers.contentType?.mimeType;
      if (res.statusCode == 202 || res.statusCode == 204 || bytes.isEmpty) {
        if (id != null && res.statusCode >= 400) _fail(id, 'The connector answered HTTP ${res.statusCode}.');
        return;
      }
      if (type == 'text/event-stream') {
        for (final data in _events(utf8.decode(bytes, allowMalformed: true))) {
          _answer(data, id, method);
        }
        return;
      }
      _answer(utf8.decode(bytes, allowMalformed: true), id, method, status: res.statusCode);
    } on HandshakeException {
      _fail(id, 'The connector\'s certificate is not the one whose fingerprint was given: not connecting.');
    } on Object catch (x) {
      err.writeln('caw-mcp: could not reach the connector: ${x.runtimeType}');
      _fail(id, 'caw-mcp could not reach C.A.W\'s AI connector: is C.A.W (or caw-server) running with the connector on?');
    } finally {
      _release();
    }
  }

  /// Passes on one answer as a line: JSON the connector sent (an error without an id gets the request's), or an
  /// error naming the HTTP status when the body is not JSON.
  void _answer(String text, Object? id, Object? method, {int status = 200}) {
    Object? a;
    try {
      a = parseJsonLimited(text, maxChars: maxAnswerBytes, maxDepth: 64);
    } on CollabDecodeError {
      a = null;
    }
    if (a is! Map) return _fail(id, 'The connector answered HTTP $status without JSON.');
    final m = Map<String, Object?>.from(a);
    if (m['id'] == null && id != null && m.containsKey('error')) m['id'] = id;
    if (method == 'initialize' && m['result'] is Map) {
      final v = (m['result'] as Map)['protocolVersion'];
      if (v is String && v.length <= 32) _legacyVersion = v;
    }
    _write(m);
  }

  void _fail(Object? id, String message) {
    if (id == null) {
      err.writeln('caw-mcp: $message');
      return;
    }
    _write({'jsonrpc': '2.0', 'id': id, 'error': {'code': -32000, 'message': message}});
  }

  void _write(Map<String, Object?> m) => out.writeln(jsonEncode(m));

  /// [value] as a header value: itself when it is visible ASCII, else MCP's `=?base64?...?=` form.
  static String _headerValue(String value) =>
      RegExp(r'^[\x20-\x7e]*$').hasMatch(value) && value.trim() == value ? value : '=?base64?${base64.encode(utf8.encode(value))}?=';

  static Future<List<int>?> _read(HttpClientResponse res) async {
    final b = BytesBuilder(copy: false);
    await for (final chunk in res) {
      if (b.length + chunk.length > maxAnswerBytes) return null;
      b.add(chunk);
    }
    return b.takeBytes();
  }

  /// The `data` of each event in a text/event-stream body.
  static Iterable<String> _events(String body) sync* {
    final data = <String>[];
    for (final line in const LineSplitter().convert(body)) {
      if (line.isEmpty) {
        if (data.isNotEmpty) yield data.join('\n');
        data.clear();
      } else if (line.startsWith('data:')) {
        data.add(line.substring(5).startsWith(' ') ? line.substring(6) : line.substring(5));
      }
    }
    if (data.isNotEmpty) yield data.join('\n');
  }

  Future<void> _acquire() async {
    if (_inFlight < maxInFlight) {
      _inFlight++;
      return;
    }
    final c = Completer<void>();
    _slots.add(c);
    await c.future;
  }

  void _release() {
    if (_slots.isNotEmpty) {
      _slots.removeAt(0).complete();
    } else {
      _inFlight--;
    }
  }

  void close() => client.close(force: true);
}

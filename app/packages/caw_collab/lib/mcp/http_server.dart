// The connector's Streamable HTTP listener: POST /mcp only, answered with application/json (never SSE, no GET stream),
// after the Host and Origin checks, the bearer token (or, opted into, the secret link /mcp/<link secret>), rate and
// size limits. Binds 127.0.0.1 over plain HTTP unless the
// user opts into the local network, which is served over TLS with the connector's own certificate.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show BytesBuilder;

import '../net/certificate.dart';
import 'rpc.dart';
import 'server_core.dart';
import 'settings.dart';
import 'token.dart';

/// The path of the MCP endpoint.
const String mcpPath = '/mcp';

/// The path of the secret link: [mcpPath], a slash and the link secret ([ConnectorSettings.linkAccess]).
String mcpLinkPath(String linkSecret) => '$mcpPath/$linkSecret';

/// Requests over these come back with 503 or 429. In-flight is far under the cap of 200 of the Cloudflare Quick Tunnel
/// the app can put in front ([Fact] coordinator's check, 2026-12-08). Through it every request arrives from loopback
/// with Host 127.0.0.1 (cloudflared's --http-host-header), so the Host check below holds and the token is the gate.
abstract final class HttpLimits {
  static const maxInFlight = 8;

  /// Failed token checks and wrong paths per minute before every unauthenticated request is answered 429 for the
  /// rest of it.
  static const failedAuthPerMinute = 30;

  /// How long a request body may take to arrive.
  static const bodyTimeout = Duration(seconds: 15);
}

/// A fixed one-minute window counter.
class _Window {
  _Window(this.now);
  final DateTime Function() now;
  DateTime _start = DateTime.fromMillisecondsSinceEpoch(0);
  int _count = 0;

  /// Counts one more and says whether it is within [limit]; also the seconds left in the window.
  (bool, int) hit(int limit) {
    final t = now();
    if (t.difference(_start) >= const Duration(minutes: 1)) {
      _start = t;
      _count = 0;
    }
    _count++;
    final left = 60 - t.difference(_start).inSeconds;
    return (_count <= limit, left < 1 ? 1 : left);
  }

  bool over(int limit) {
    final t = now();
    return t.difference(_start) < const Duration(minutes: 1) && _count >= limit;
  }
}

/// Serves an [McpServer] over HTTP. [settings] is read per request (token, limits, origins), so a change, a new
/// token included, applies to the next request; a change of port or bind needs [stop] and [start].
class McpHttpServer {
  McpHttpServer({required this.core, required this.settings, bool Function()? linkReachable, DateTime Function()? clock})
      : _linkReachable = linkReachable ?? _never,
        _clock = clock ?? DateTime.now;

  final McpServer core;
  final ConnectorSettings Function() settings;
  final DateTime Function() _clock;

  /// Whether the host puts this listener on the internet: in the app, while its public tunnel is ready; on a server
  /// with a stable address, always. Gates the secret link and a cloud AI's foreign Origin. Read per request.
  final bool Function() _linkReachable;
  static bool _never() => false;

  /// Compared against when the secret link is off, so a wrong path takes the same time either way.
  final String _decoy = mcpLinkPath(newLinkSecret());

  /// Whether the secret link answers now: [ConnectorSettings.linkAccess] is on, the listener is bound to this device
  /// (never the local network) and [linkReachable] says it is reachable.
  bool get linkActive => _linkActive(settings());

  bool _linkActive(ConnectorSettings s) => s.linkAccess && s.bind == ConnectorBind.localhost && _linkReachable();

  /// Whether a cloud AI can be reaching this listener now: bound to this device and reachable from the internet, with
  /// the secret link or the public tunnel on. Only then can a foreign Origin be let through (with valid credentials).
  bool _cloudReachable(ConnectorSettings s) =>
      s.bind == ConnectorBind.localhost && _linkReachable() && (s.linkAccess || s.publicTunnel);

  /// The app's public tunnel is on and up (never on a server, which ignores the setting): a bearer request may then
  /// come from a cloud AI.
  bool _tunnelUp(ConnectorSettings s) => s.publicTunnel && s.bind == ConnectorBind.localhost && _linkReachable();

  HttpServer? _server;
  int _inFlight = 0;
  late final _Window _requests = _Window(_clock), _failedAuth = _Window(_clock);

  bool get running => _server != null;

  /// The port bound, or null when stopped.
  int? get port => _server?.port;

  /// The address bound (127.0.0.1, or 0.0.0.0 for the local network), or null when stopped.
  InternetAddress? get address => _server?.address;

  /// The LAN listener's certificate fingerprint (SHA-256 of its DER, hex), or null when serving plain HTTP.
  String? get certificateFingerprint => _certificate?.fingerprint;

  /// The LAN listener's certificate as PEM, for an AI client to trust, or null when serving plain HTTP.
  String? get certificatePem => _certificate?.certificatePem;
  HostCertificate? _certificate;

  /// `https` on the local network, `http` on this device.
  String get scheme => _certificate == null ? 'http' : 'https';

  /// Binds per [settings] and starts serving; returns the port. Bound to the local network it serves TLS with
  /// [ConnectorSettings.tlsIdentity] (the caller makes one first; [StateError] without it). Throws
  /// [SocketException] when the port is taken.
  Future<int> start() async {
    if (_server != null) return _server!.port;
    final s = settings();
    final HttpServer server;
    if (s.bind == ConnectorBind.lan) {
      final id = s.tlsIdentity;
      if (id == null) throw StateError('The local-network listener needs a TLS identity');
      final cert = HostCertificate.fromJson(id);
      server = await HttpServer.bindSecure(InternetAddress.anyIPv4, s.port, cert.serverContext());
      _certificate = cert;
    } else {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, s.port);
      _certificate = null;
    }
    server
      ..autoCompress = false
      ..idleTimeout = const Duration(seconds: 30)
      ..serverHeader = null;
    server.defaultResponseHeaders.clear();
    _server = server;
    server.listen((r) => unawaited(_serve(r).catchError((Object _) {})), onError: (Object _) {});
    return server.port;
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    _certificate = null;
    await s?.close(force: true);
  }

  Future<void> _serve(HttpRequest req) async {
    final res = req.response;
    final s = settings();
    try {
      if (!_hostAllowed(req, s)) return await _send(res, 403, _noIdError('Forbidden host'));
      final origin = req.headers.value('origin');
      final originOk = origin == null || s.allowedOrigins.contains(origin);
      // A cloud AI (ChatGPT, claude.ai) may send an Origin no one listed. Such a request is let through only when it
      // came the cloud's way and proves it below: the secret link, or the bearer token while the public tunnel is up.
      // Everything else with a foreign Origin is refused here, as before, and gets no CORS headers either way.
      if (!originOk && !_cloudReachable(s)) return await _send(res, 403, _noIdError('Forbidden origin'));
      if (origin != null && originOk) {
        res.headers
          ..set('Access-Control-Allow-Origin', origin)
          ..set('Vary', 'Origin');
      }
      // The path: /mcp (bearer token), the secret link (no header), or nothing. A wrong path counts as a failed
      // attempt; it is compared in constant time against the link, or a decoy of its length while the link is off.
      final path = req.uri.path;
      var viaLink = false;
      if (path != mcpPath) {
        final active = _linkActive(s);
        viaLink = tokensEqual(path, active ? mcpLinkPath(s.linkSecret) : _decoy) && active;
        if (!viaLink) {
          if (_failedAuth.over(HttpLimits.failedAuthPerMinute)) {
            res.headers.set('Retry-After', '60');
            return await _send(res, 429, _noIdError('Too many failed attempts'));
          }
          _failedAuth.hit(HttpLimits.failedAuthPerMinute);
          if (!originOk) return await _send(res, 403, _noIdError('Forbidden origin'));
          return await _send(res, 404, null);
        }
      }
      if (!originOk && !viaLink && !(_tunnelUp(s) && _authorized(req, s))) {
        return await _send(res, 403, _noIdError('Forbidden origin'));
      }
      if (req.method == 'OPTIONS' && origin != null && originOk) {
        res.headers
          ..set('Access-Control-Allow-Methods', 'POST')
          ..set('Access-Control-Allow-Headers',
              'Authorization, Content-Type, Accept, MCP-Protocol-Version, Mcp-Method, Mcp-Name')
          ..set('Access-Control-Max-Age', '600');
        return await _send(res, 204, null);
      }
      if (req.method != 'POST') {
        // No GET stream and no sessions to DELETE (MCP 2026-07-28 removed both).
        res.headers.set('Allow', 'POST');
        return await _send(res, 405, null);
      }
      final authorized = viaLink || _authorized(req, s);
      if (_failedAuth.over(HttpLimits.failedAuthPerMinute) && !authorized) {
        res.headers.set('Retry-After', '60');
        return await _send(res, 429, _noIdError('Too many failed attempts'));
      }
      if (!authorized) {
        _failedAuth.hit(HttpLimits.failedAuthPerMinute);
        res.headers.set('WWW-Authenticate', 'Bearer realm="C.A.W", error="invalid_token"');
        return await _send(res, 401, _noIdError('Missing or wrong token'));
      }
      final (ok, retry) = _requests.hit(s.requestsPerMinute);
      if (!ok) {
        res.headers.set('Retry-After', '$retry');
        return await _send(res, 429, _noIdError('Too many requests'));
      }
      if (_inFlight >= HttpLimits.maxInFlight) {
        res.headers.set('Retry-After', '1');
        return await _send(res, 503, _noIdError('Busy'));
      }
      final type = req.headers.contentType;
      if (type == null || type.mimeType != 'application/json') {
        return await _send(res, 415, _noIdError('Content-Type must be application/json'));
      }
      final accept = req.headers.value('accept');
      if (accept != null && !_acceptsJson(accept)) {
        return await _send(res, 406, _noIdError('This server answers with application/json'));
      }
      if (req.contentLength > s.maxRequestBytes) return await _send(res, 413, _noIdError('Request too large'));
      _inFlight++;
      try {
        final bytes = await _readBody(req, s.maxRequestBytes);
        if (bytes == null) return await _send(res, 413, _noIdError('Request too large'));
        final String text;
        try {
          text = utf8.decode(bytes);
        } on FormatException {
          return await _send(res, 400, _noIdError('Parse error: not UTF-8', RpcCodes.parseError));
        }
        final reply = await core.handle(text, McpRequestMeta.fromHeaders(req.headers.value));
        reply.headers.forEach(res.headers.set);
        return await _send(res, reply.status, reply.body);
      } on TimeoutException {
        return await _send(res, 408, _noIdError('The request body took too long'));
      } finally {
        _inFlight--;
      }
    } on Object {
      try {
        return await _send(res, 500, _noIdError('Internal error', RpcCodes.internalError));
      } on Object {
        // The connection is gone.
      }
    }
  }

  /// DNS-rebinding defence on top of the Origin check: bound to 127.0.0.1, the Host must name this machine.
  bool _hostAllowed(HttpRequest req, ConnectorSettings s) {
    if (s.bind == ConnectorBind.lan) return true;
    final host = req.headers.host;
    return host == '127.0.0.1' || host == 'localhost' || host == '[::1]' || host == '::1';
  }

  bool _authorized(HttpRequest req, ConnectorSettings s) {
    final auth = req.headers.value('authorization');
    if (auth == null || !auth.startsWith('Bearer ')) return false;
    return tokensEqual(auth.substring(7).trim(), s.token);
  }

  static bool _acceptsJson(String accept) {
    for (final part in accept.split(',')) {
      final t = part.split(';').first.trim().toLowerCase();
      if (t == 'application/json' || t == 'application/*' || t == '*/*') return true;
    }
    return false;
  }

  Future<List<int>?> _readBody(HttpRequest req, int max) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in req.timeout(HttpLimits.bodyTimeout)) {
      if (out.length + chunk.length > max) return null;
      out.add(chunk);
    }
    return out.takeBytes();
  }

  static const _encodeOffThreadAt = 32 << 10;

  static Future<List<int>> _encodeOffThread(Map<String, Object?> body) async {
    try {
      return await Isolate.run(() => utf8.encode(jsonEncode(body)));
    } on Object {
      return utf8.encode(jsonEncode(body));  // something in it can't cross to a worker: here, then
    }
  }

  /// About how big [body] is as JSON, from a tool result's text (its structured content is the same data again).
  static int _bodySize(Map<String, Object?> body) {
    final result = body['result'];
    final content = result is Map ? result['content'] : null;
    if (content is! List) return 0;
    var n = 0;
    for (final c in content) {
      final text = c is Map ? c['text'] : null;
      if (text is String) n += text.length;
    }
    return n;
  }

  static Map<String, Object?> _noIdError(String message, [int code = RpcCodes.invalidRequest]) => {
        'jsonrpc': '2.0',
        'error': {'code': code, 'message': message},
      };

  Future<void> _send(HttpResponse res, int status, Map<String, Object?>? body) async {
    res.statusCode = status;
    res.headers.set('Cache-Control', 'no-store');
    if (body != null) {
      // A big result (a song's context, a pattern's notes: hundreds of KB) is encoded on a worker, so the app's
      // frames keep coming meanwhile; a small one costs less than the hop.
      final bytes = _bodySize(body) > _encodeOffThreadAt ? await _encodeOffThread(body) : utf8.encode(jsonEncode(body));
      res.headers.contentType = ContentType('application', 'json');
      res.contentLength = bytes.length;
      res.add(bytes);
    } else {
      res.contentLength = 0;
    }
    await res.close();
  }
}

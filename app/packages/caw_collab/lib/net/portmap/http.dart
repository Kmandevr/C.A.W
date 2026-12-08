// A minimal HTTP/1.1 client for UPnP over a plain socket: one request with `Connection: close`, a cap on the whole
// answer, headers and chunks, and one deadline over connect, send and receive. Gateways are untrusted.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const _maxHeaderBytes = 8192;

/// An answer, or [error] when there is none.
class HttpReply {
  const HttpReply(this.status, this.headers, this.body) : error = null;
  const HttpReply.none(this.error)
      : status = 0,
        headers = const {},
        body = null;

  final int status;

  /// Header names lower-cased.
  final Map<String, String> headers;
  final Uint8List? body;
  final String? error;
  bool get ok => error == null;
}

/// Sends [method] [path] to [host]:[port] and reads the answer, at most [maxBytes] in all, within [timeout].
/// Never throws.
Future<HttpReply> httpRequest({
  required InternetAddress host,
  required int port,
  required String method,
  required String path,
  Map<String, String> headers = const {},
  List<int>? body,
  int maxBytes = 64 * 1024,
  required Duration timeout,
}) async {
  final clock = Stopwatch()..start();
  Socket socket;
  try {
    socket = await Socket.connect(host, port, timeout: timeout);
  } catch (e) {
    return HttpReply.none('cannot connect to ${host.address}:$port: ${e is SocketException ? e.message : e}');
  }
  final hostHeader = host.type == InternetAddressType.IPv6 ? '[${host.address}]:$port' : '${host.address}:$port';
  final head = StringBuffer('$method $path HTTP/1.1\r\nHost: $hostHeader\r\nConnection: close\r\n');
  headers.forEach((k, v) => head.write('$k: $v\r\n'));
  if (body != null) head.write('Content-Length: ${body.length}\r\n');
  head.write('\r\n');

  final buf = BytesBuilder(copy: false);
  final done = Completer<String?>();
  final left = timeout - clock.elapsed;
  final timer = Timer(left.isNegative ? Duration.zero : left, () {
    if (!done.isCompleted) done.complete('no answer within $timeout');
  });
  final sub = socket.listen((chunk) {
    if (done.isCompleted) return;
    if (buf.length + chunk.length > maxBytes) {
      done.complete('answer over $maxBytes bytes');
      return;
    }
    buf.add(chunk);
  }, onError: (Object e) {
    if (!done.isCompleted) done.complete('read failed: $e');
  }, onDone: () {
    if (!done.isCompleted) done.complete(null);
  }, cancelOnError: true);
  try {
    socket.add(latin1.encode(head.toString()));
    if (body != null) socket.add(body);
    unawaited(socket.flush().catchError((_) => socket));
  } catch (e) {
    if (!done.isCompleted) done.complete('write failed: $e');
  }
  final error = await done.future;
  timer.cancel();
  await sub.cancel();
  socket.destroy();
  if (error != null) return HttpReply.none(error);
  return parseHttpReply(buf.takeBytes(), maxBytes: maxBytes);
}

/// Parses a whole HTTP/1.x answer read to the end of the connection. Exposed for tests.
HttpReply parseHttpReply(Uint8List bytes, {int maxBytes = 64 * 1024}) {
  var end = -1;
  for (var i = 0; i + 3 < bytes.length && i < _maxHeaderBytes; i++) {
    if (bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10) {
      end = i;
      break;
    }
  }
  if (end < 0) return const HttpReply.none('no end of headers within 8 KiB');
  final lines = latin1.decode(bytes.sublist(0, end)).split('\r\n');
  final status = RegExp(r'^HTTP/1\.[01] (\d{3})(?: |$)').firstMatch(lines.first);
  if (status == null) return const HttpReply.none('not an HTTP answer');
  final headers = <String, String>{};
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon <= 0) return const HttpReply.none('bad header line');
    headers[line.substring(0, colon).trim().toLowerCase()] = line.substring(colon + 1).trim();
  }
  var body = Uint8List.sublistView(bytes, end + 4);
  if ((headers['transfer-encoding'] ?? '').toLowerCase().contains('chunked')) {
    final decoded = _dechunk(body, maxBytes);
    if (decoded == null) return const HttpReply.none('bad chunked body');
    body = decoded;
  } else if (headers['content-length'] case final cl?) {
    final n = int.tryParse(cl);
    if (n == null || n < 0 || n > body.length) return const HttpReply.none('body shorter than its Content-Length');
    body = Uint8List.sublistView(body, 0, n);
  }
  return HttpReply(int.parse(status[1]!), headers, Uint8List.fromList(body));
}

Uint8List? _dechunk(Uint8List b, int maxBytes) {
  final out = BytesBuilder(copy: false);
  var i = 0;
  while (true) {
    var lineEnd = -1;
    for (var j = i; j + 1 < b.length && j < i + 64; j++) {
      if (b[j] == 13 && b[j + 1] == 10) {
        lineEnd = j;
        break;
      }
    }
    if (lineEnd < 0) return null;
    final sizeText = latin1.decode(b.sublist(i, lineEnd)).split(';').first.trim();
    final size = int.tryParse(sizeText, radix: 16);
    if (size == null || size < 0 || size > maxBytes) return null;
    i = lineEnd + 2;
    if (size == 0) return out.takeBytes();
    if (i + size > b.length || out.length + size > maxBytes) return null;
    out.add(Uint8List.sublistView(b, i, i + size));
    i += size + 2;
    if (i > b.length) return null;
  }
}

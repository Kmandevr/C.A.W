// A minimal RFC 6455 WebSocket over an already secured byte channel: the opening handshake on both sides and text
// frames, with a cap on every message (fragments included) checked before its bytes are buffered.
//
// Fact (read in the Dart 3.13.5 SDK, lib/_http/websocket_impl.dart, 2026-12-03): dart:io's WebSocket caps one
// frame's payload but not a message built from many fragments, and dart:io's HttpServer has no deadline for a
// request's headers; this framing gives the transport both bounds itself.
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha1.dart';

import 'channel.dart';

/// Close codes (RFC 6455 section 7.4.1).
abstract final class WsClose {
  static const normal = 1000;
  static const goingAway = 1001;
  static const protocol = 1002;
  static const unsupported = 1003;
  static const badData = 1007;
  static const policy = 1008;
  static const tooBig = 1009;
}

const _guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const _maxHeaderBytes = 8192;

/// A ping is not answered while more than this many bytes wait to go out: a peer that pings and never reads
/// would otherwise make the queue grow by a pong each time.
const maxPongBacklog = 64 * 1024;

/// Pings in a row that arrive while the queue is over [maxPongBacklog] before the connection is dropped (a live
/// member pings every few seconds; a flood sends many at once).
const maxUnansweredPings = 32;

String _acceptFor(String key) => base64.encode(SHA1Digest().process(Uint8List.fromList(ascii.encode('$key$_guid'))));

/// Why a connection failed during its opening handshake.
class WsHandshakeError implements Exception {
  const WsHandshakeError(this.message);
  final String message;
  @override
  String toString() => 'WsHandshakeError: $message';
}

// A growable byte queue: appended at the end, consumed from the front.
class _Bytes {
  Uint8List _b = Uint8List(4096);
  int _start = 0, _end = 0;
  int get length => _end - _start;
  int operator [](int i) => _b[_start + i];

  void add(List<int> data) {
    if (_end + data.length > _b.length) {
      final need = length + data.length;
      final n = need <= _b.length ? _b : Uint8List(max(need, _b.length * 2));
      n.setRange(0, length, _b, _start);
      _end = length;
      _start = 0;
      _b = n;
    }
    _b.setRange(_end, _end + data.length, data);
    _end += data.length;
  }

  Uint8List take(int n) {
    final out = Uint8List.fromList(Uint8List.sublistView(_b, _start, _start + n));
    _start += n;
    if (_start == _end) _start = _end = 0;
    return out;
  }

  /// The index of the first CRLFCRLF, or -1.
  int headerEnd() {
    for (var i = 3; i < length; i++) {
      if (this[i - 3] == 13 && this[i - 2] == 10 && this[i - 1] == 13 && this[i] == 10) return i + 1;
    }
    return -1;
  }
}

/// One WebSocket connection. Made by [WsConnection.accept] (server side) or [WsConnection.open] (client side);
/// once open, every whole text message goes to [onMessage] and the end to [onClose], once.
class WsConnection {
  WsConnection._(this._socket, this._client, this.maxMessageBytes, Random? random) : _random = random ?? Random.secure();

  final ByteChannel _socket;
  final bool _client;
  final Random _random;
  final _in = _Bytes();
  bool _opened = false, _closed = false, _closeSent = false;
  Completer<void>? _handshake;
  String? _key;
  String _path = '/';

  /// The largest message accepted, in bytes (raise it once a peer is trusted further).
  int maxMessageBytes;

  /// Milliseconds since the epoch when the last bytes arrived (pings and pongs included).
  int lastHeard = DateTime.now().millisecondsSinceEpoch;

  /// Milliseconds since the epoch when the last data frame (text or binary, not a ping or pong) arrived.
  int lastData = DateTime.now().millisecondsSinceEpoch;

  int _unansweredPings = 0;

  /// Called when a pong arrives (a client times its own ping with it).
  void Function()? onPong;

  void Function(String text)? _onMessage;
  void Function(int code, String reason)? _onClose;
  final _early = <String>[];
  (int, String)? _ended;

  /// Gets every whole text message; those that arrived before it was set are handed over at once.
  set onMessage(void Function(String text)? f) {
    _onMessage = f;
    while (f != null && _early.isNotEmpty && identical(_onMessage, f)) {
      f(_early.removeAt(0));
    }
  }

  /// Called once when the connection ends, with the close code and reason (from the peer or this side); at once
  /// when it has already ended.
  set onClose(void Function(int code, String reason)? f) {
    _onClose = f;
    final e = _ended;
    if (f != null && e != null) {
      _ended = null;
      f(e.$1, e.$2);
    }
  }

  int? _messageOpcode;
  final _message = BytesBuilder(copy: false);

  /// The peer's address as text.
  String get remoteAddress {
    return _socket.remoteAddress;
  }

  bool get isClosed => _closed;

  /// The path the client asked for (server side), once open.
  String requestPath = '';

  /// Waits for a client's opening handshake on [socket] for a path under [pathPrefix] and answers it. The caller
  /// bounds the wait.
  static Future<WsConnection> accept(ByteChannel socket, {required int maxMessageBytes, String pathPrefix = '/'}) {
    final c = WsConnection._(socket, false, maxMessageBytes, null);
    c._path = pathPrefix;
    return c._start();
  }

  /// Sends the opening handshake on [socket] and waits for the server's answer. The caller bounds the wait.
  static Future<WsConnection> open(ByteChannel socket, {required String host, required int maxMessageBytes, String path = '/', Random? random}) {
    final c = WsConnection._(socket, true, maxMessageBytes, random);
    final key = base64.encode(List.generate(16, (_) => c._random.nextInt(256)));
    c._key = key;
    final h = host.contains(':') ? '[$host]' : host;
    socket.add(ascii.encode('GET $path HTTP/1.1\r\nHost: $h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
        'Sec-WebSocket-Key: $key\r\nSec-WebSocket-Version: 13\r\n\r\n'));
    return c._start();
  }

  Future<WsConnection> _start() {
    final done = _handshake = Completer<void>();
    _socket
      ..onData = _data
      ..onDone = () => _end(WsClose.goingAway, 'connection lost');
    if (_socket.isDone) _end(WsClose.goingAway, 'connection lost');
    return done.future.then((_) => this);
  }

  bool _draining = false;

  void _data(Uint8List data) {
    if (_closed || _draining) return;
    lastHeard = DateTime.now().millisecondsSinceEpoch;
    _in.add(data);
    if (!_opened) {
      final end = _in.headerEnd();
      if (end < 0) {
        if (_in.length > _maxHeaderBytes) _fail('the handshake is too long');
        return;
      }
      if (end > _maxHeaderBytes) return _fail('the handshake is too long');
      final String head;
      try {
        head = ascii.decode(_in.take(end));
      } on FormatException {
        return _fail('the handshake is not ASCII');
      }
      final problem = _client ? _checkResponse(head) : _checkRequest(head);
      if (problem != null) return _fail(problem);
      _opened = true;
      _handshake!.complete();
    }
    _frames();
  }

  Map<String, String>? _headers(List<String> lines) {
    final h = <String, String>{};
    for (final l in lines.skip(1)) {
      if (l.isEmpty) continue;
      final i = l.indexOf(':');
      if (i <= 0) return null;
      final k = l.substring(0, i).trim().toLowerCase();
      if (h.containsKey(k) || h.length >= 32) return null;
      h[k] = l.substring(i + 1).trim();
    }
    return h;
  }

  String? _checkRequest(String head) {
    final lines = head.split('\r\n');
    final m = RegExp(r'^GET (/[A-Za-z0-9/_-]{0,255}) HTTP/1\.1$').firstMatch(lines.first);
    if (m == null || !m.group(1)!.startsWith(_path)) {
      _socket.add(ascii.encode('HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'));
      return 'not a WebSocket request for this path';
    }
    final h = _headers(lines);
    final key = h?['sec-websocket-key'];
    if (h == null ||
        h['upgrade']?.toLowerCase() != 'websocket' ||
        !(h['connection']?.toLowerCase().split(',').map((s) => s.trim()).contains('upgrade') ?? false) ||
        h['sec-websocket-version'] != '13' ||
        key == null ||
        !RegExp(r'^[A-Za-z0-9+/]{22}==$').hasMatch(key)) {
      _socket.add(ascii.encode('HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'));
      return 'a malformed WebSocket request';
    }
    requestPath = m.group(1)!;
    _socket.add(ascii.encode('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
        'Sec-WebSocket-Accept: ${_acceptFor(key)}\r\n\r\n'));
    return null;
  }

  String? _checkResponse(String head) {
    final lines = head.split('\r\n');
    if (!lines.first.startsWith('HTTP/1.1 101 ')) return 'the server refused the WebSocket upgrade';
    final h = _headers(lines);
    if (h == null || h['upgrade']?.toLowerCase() != 'websocket' || h['sec-websocket-accept'] != _acceptFor(_key!)) {
      return 'a malformed WebSocket answer';
    }
    if (h.containsKey('sec-websocket-extensions')) return 'an unasked-for extension';
    return null;
  }

  void _frames() {
    while (!_closed) {
      if (_in.length < 2) return;
      final b0 = _in[0], b1 = _in[1];
      final fin = b0 & 0x80 != 0, op = b0 & 0x0f, masked = b1 & 0x80 != 0;
      if (b0 & 0x70 != 0) return _fail('reserved bits set', WsClose.protocol);
      if (masked == _client) return _fail(_client ? 'a masked frame from the server' : 'an unmasked frame from a client', WsClose.protocol);
      var len = b1 & 0x7f, at = 2;
      if (len == 126) {
        if (_in.length < 4) return;
        len = (_in[2] << 8) | _in[3];
        at = 4;
      } else if (len == 127) {
        if (_in.length < 10) return;
        if (_in[2] & 0x80 != 0) return _fail('a negative length', WsClose.protocol);
        // Anything past 2^53 is far beyond any cap: the top bytes only need to be zero.
        if (_in[2] != 0 || _in[3] != 0) return _fail('a message over the limit', WsClose.tooBig);
        len = 0;
        for (var i = 4; i < 10; i++) {
          len = len * 256 + _in[i];
        }
        at = 10;
      }
      final control = op & 0x08 != 0;
      if (control) {
        if (!fin || len > 125) return _fail('a malformed control frame', WsClose.protocol);
        if (op != 0x8 && op != 0x9 && op != 0xa) return _fail('an unknown opcode', WsClose.protocol);
      } else {
        if (op == 0) {
          if (_messageOpcode == null) return _fail('a continuation with nothing to continue', WsClose.protocol);
        } else if (op == 1 || op == 2) {
          if (_messageOpcode != null) return _fail('a new message inside another', WsClose.protocol);
        } else {
          return _fail('an unknown opcode', WsClose.protocol);
        }
        // The cap holds for the whole message, checked before its bytes are kept.
        if (_message.length + len > maxMessageBytes) return _fail('a message over the limit of $maxMessageBytes bytes', WsClose.tooBig);
      }
      final maskLen = masked ? 4 : 0;
      if (_in.length < at + maskLen + len) return;
      _in.take(at);
      final mask = masked ? _in.take(4) : null;
      final payload = _in.take(len);
      if (mask != null) {
        for (var i = 0; i < payload.length; i++) {
          payload[i] ^= mask[i & 3];
        }
      }
      if (control) {
        switch (op) {
          case 0x8:
            var code = WsClose.normal;
            var reason = '';
            if (payload.length >= 2) {
              code = (payload[0] << 8) | payload[1];
              reason = utf8.decode(payload.sublist(2), allowMalformed: true);
            }
            _sendClose(code, '');
            _end(code, reason);
            return;
          case 0x9:
            if (_socket.queued > maxPongBacklog) {
              if (++_unansweredPings > maxUnansweredPings) return destroy('pings while the peer does not read');
            } else {
              _unansweredPings = 0;
              _sendFrame(0xa, payload);
            }
          case 0xa:
            onPong?.call();
          default:
            break;
        }
        continue;
      }
      lastData = DateTime.now().millisecondsSinceEpoch;
      if (op != 0) _messageOpcode = op;
      _message.add(payload);
      if (!fin) continue;
      final kind = _messageOpcode;
      _messageOpcode = null;
      final bytes = _message.takeBytes();
      if (kind != 1) return _fail('a binary message where text was expected', WsClose.unsupported);
      final String text;
      try {
        text = utf8.decode(bytes);
      } on FormatException {
        return _fail('a message that is not UTF-8', WsClose.badData);
      }
      final f = _onMessage;
      if (f == null) {
        _early.add(text);
      } else {
        f(text);
      }
    }
  }

  void _sendFrame(int op, List<int> payload) {
    if (_closeSent) return;
    final head = BytesBuilder()..addByte(0x80 | op);
    final m = _client ? 0x80 : 0;
    final n = payload.length;
    if (n < 126) {
      head.addByte(m | n);
    } else if (n < 65536) {
      head
        ..addByte(m | 126)
        ..add([n >> 8, n & 0xff]);
    } else {
      head.addByte(m | 127);
      for (var i = 7; i >= 0; i--) {
        head.addByte((n >> (8 * i)) & 0xff);
      }
    }
    Uint8List body;
    if (_client) {
      final mask = List.generate(4, (_) => _random.nextInt(256));
      head.add(mask);
      body = Uint8List.fromList(payload);
      for (var i = 0; i < body.length; i++) {
        body[i] ^= mask[i & 3];
      }
    } else {
      body = payload is Uint8List ? payload : Uint8List.fromList(payload);
    }
    _socket
      ..add(head.takeBytes())
      ..add(body);
  }

  /// Sends one text message.
  void send(String text) {
    if (_closed || !_opened) return;
    _sendFrame(0x1, utf8.encode(text));
  }

  /// Sends a ping; the peer's pong counts as activity ([lastHeard]).
  void ping() {
    if (!_closed && _opened) _sendFrame(0x9, const []);
  }

  void _sendClose(int code, String reason) {
    if (_closeSent || !_opened) return;
    var r = utf8.encode(reason);
    if (r.length > 123) r = r.sublist(0, 123);
    _sendFrame(0x8, [code >> 8, code & 0xff, ...r]);
    _closeSent = true;
  }

  /// Ends the connection with [code] and [reason] (at most 123 bytes are sent).
  void close([int code = WsClose.normal, String reason = '']) {
    if (_closed) return;
    _sendClose(code, reason);
    _end(code, reason);
  }

  void _fail(String why, [int code = WsClose.protocol]) {
    if (_closed) return;
    _sendClose(code, why);
    _end(code, why);
  }

  void _end(int code, String reason) {
    if (_closed) return;
    _closed = true;
    _message.clear();
    final h = _handshake;
    if (h != null && !h.isCompleted) h.completeError(WsHandshakeError(reason));
    // Let the close frame leave, then close the sending side and drain what the peer still sends (unread bytes
    // would make the close a reset, which can discard the close frame at the peer) for at most 2 s.
    _draining = true;
    if (!_socket.isDone) {
      final linger = Timer(const Duration(seconds: 2), _socket.destroy);
      _socket.onDone = linger.cancel;
      _socket.closeWrite();
    }
    if (!_opened) return;
    final f = _onClose;
    if (f == null) {
      _ended = (code, reason);
    } else {
      f(code, reason);
    }
  }

  /// Drops the socket at once, without a close frame (a deadline passed).
  void destroy(String reason) {
    _closeSent = true;
    _end(WsClose.goingAway, reason);
    _socket.destroy();
  }
}

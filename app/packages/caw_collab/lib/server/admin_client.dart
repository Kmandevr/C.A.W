// The device side of the server admin protocol, for the C.A.W app (and tests): connects to a caw-server's admin
// endpoint over TLS pinned to the server's certificate, pairs with a code or the admin password, and sends requests
// signed by the device's key, each with the connection's nonce and a rising sequence number.
import 'dart:async';
import 'dart:convert';

import '../net/channel.dart';
import '../net/der.dart';
import '../net/device_key.dart';
import '../net/invite.dart';
import '../net/join.dart';
import '../net/net_client.dart';
import '../net/websocket.dart';
import 'admin_protocol.dart';
import 'pairing.dart';

/// One admin connection to a server.
class AdminClient {
  AdminClient._(this._ws, this.key, this.fingerprint, this.nonce, this.claimed, this.settings) {
    _ws.onMessage = _message;
    _ws.onClose = (code, reason) => _end(AdminError(AdminErrors.failed, 'The server closed the connection ($reason).'));
    _ping = Timer.periodic(settings.pingInterval, (_) => _ws.ping());
  }

  final WsConnection _ws;
  final DeviceKey key;

  /// The server's certificate fingerprint, pinned.
  final String fingerprint;

  /// This connection's nonce, from the server's greeting.
  final String nonce;

  /// Whether a device had claimed the server when this connection opened.
  final bool claimed;
  final NetSettings settings;
  late final Timer _ping;
  int _seq = 0;
  final _waiting = <int, Completer<Map<String, Object?>>>{};
  Completer<Map<String, Object?>>? _pairing;
  bool _closed = false;

  /// How long a request may wait for its answer.
  static const answerTimeout = Duration(seconds: 30);

  bool get isClosed => _closed;

  /// Connects to the server at [candidates] (raced as a member's join), accepting only the certificate whose SHA-256
  /// is [fingerprint], and waits for its greeting. Throws [AdminError] or `NetJoinError`.
  static Future<AdminClient> connect(
      {required List<InviteCandidate> candidates, required String fingerprint, required DeviceKey key, NetSettings settings = const NetSettings()}) async {
    final won = await NetClientLink.connectPinned(candidates, fingerprint, settings: settings);
    final WsConnection ws;
    try {
      ws = await WsConnection.open(ByteChannel(won.socket), host: won.via.host, maxMessageBytes: maxAdminReplyChars, path: NetSettings.adminPath)
          .timeout(settings.handshakeTimeout);
    } on Object {
      await won.socket.close();
      throw const AdminError(AdminErrors.failed, 'The server did not open its admin endpoint.');
    }
    final first = Completer<String>();
    ws.onMessage = (t) {
      if (!first.isCompleted) first.complete(t);
    };
    ws.onClose = (code, reason) {
      if (!first.isCompleted) first.completeError(AdminError(AdminErrors.failed, 'The server closed the connection ($reason).'));
    };
    final String text;
    try {
      text = await first.future.timeout(settings.handshakeTimeout);
    } on TimeoutException {
      ws.destroy('timeout');
      throw const AdminError(AdminErrors.failed, 'The server did not greet in time.');
    }
    final m = decodeAdminMessage(text, maxChars: maxAdminReplyChars);
    final nonce = m?['nonce'];
    if (m == null || m['t'] != 'admin-hello' || nonce is! String || fromB64u(nonce)?.length != 32 || m['fingerprint'] != fingerprint) {
      if (m?['t'] == 'refused') {
        ws.destroy('refused');
        throw AdminError(AdminErrors.failed, '${m!['message'] ?? 'The server refused the admin connection.'}');
      }
      ws.destroy('protocol');
      throw const AdminError(AdminErrors.invalid, 'The server\'s greeting is malformed.');
    }
    return AdminClient._(ws, key, fingerprint, nonce, m['claimed'] == true, settings);
  }

  /// Connects with what a pairing [link] carries.
  static Future<AdminClient> connectLink(PairLink link, DeviceKey key, {NetSettings settings = const NetSettings()}) =>
      connect(candidates: link.candidates, fingerprint: link.fingerprint, key: key, settings: settings);

  /// Becomes an admin with a pairing [code]; returns this device's admin id. Throws [AdminError].
  Future<String> pairWithCode(String code, {String name = 'C.A.W device'}) => _pair(name, {'code': code});

  /// Becomes an admin with the admin [password]; returns this device's admin id. Throws [AdminError].
  Future<String> pairWithPassword(String password, {String name = 'C.A.W device'}) => _pair(name, {'password': password});

  Future<String> _pair(String name, Map<String, Object?> secret) async {
    if (_closed) throw const AdminError(AdminErrors.failed, 'The connection is closed.');
    if (_pairing != null) throw StateError('one pairing at a time');
    final sig = await key.sign(adminPairSigningBytes(fingerprint: fingerprint, nonce: nonce, name: name));
    final done = _pairing = Completer<Map<String, Object?>>();
    _send({'t': 'pair', 'key': b64u(key.publicKey), 'name': name, ...secret, 'sig': b64u(sig)});
    try {
      final m = await done.future.timeout(answerTimeout);
      return m['admin'] as String;
    } finally {
      _pairing = null;
    }
  }

  /// Sends [op] with [args], signed; returns the answer's data or throws [AdminError].
  Future<Map<String, Object?>> request(String op, [Map<String, Object?> args = const {}]) async {
    final message = await signedRequest(op, args);
    return send(message);
  }

  /// The message [request] would send for [op] (the next sequence number, signed), without sending it.
  Future<Map<String, Object?>> signedRequest(String op, [Map<String, Object?> args = const {}]) async {
    final body = adminRequestBody(nonce: nonce, seq: ++_seq, op: op, args: args);
    final sig = await key.sign(adminRequestSigningBytes(fingerprint: fingerprint, body: body));
    return {'t': 'req', 'admin': key.memberId, 'body': body, 'sig': b64u(sig)};
  }

  /// Sends a request message as given (from [signedRequest], or one made by hand) and waits for its answer.
  Future<Map<String, Object?>> send(Map<String, Object?> message) async {
    if (_closed) throw const AdminError(AdminErrors.failed, 'The connection is closed.');
    final body = message['body'];
    final seq = body is String ? (jsonDecode(body) as Map)['seq'] : null;
    final done = Completer<Map<String, Object?>>();
    if (seq is int) _waiting[seq] = done;
    _send(message);
    if (seq is! int) _orphan = done;
    return done.future.timeout(answerTimeout);
  }

  /// A request that names no sequence number: answered only by the server's closing error.
  Completer<Map<String, Object?>>? _orphan;

  void _send(Map<String, Object?> m) => _ws.send(jsonEncode({'v': adminProtocolVersion, ...m}));

  void _message(String text) {
    final m = decodeAdminMessage(text, maxChars: maxAdminReplyChars, maxDepth: 32);
    if (m == null) return _ws.destroy('malformed');
    switch (m['t']) {
      case 'res':
        final c = _waiting.remove(m['seq']);
        if (c == null) return;
        if (m['ok'] == true) {
          final data = m['data'];
          c.complete(data is Map ? data.cast<String, Object?>() : const {});
        } else {
          c.completeError(_error(m['error']));
        }
      case 'paired':
        _pairing?.complete(m);
      case 'pair-refused':
        _pairing?.completeError(_error(m['error']));
      case 'error':
        _end(_error(m['error']));
    }
  }

  static AdminError _error(Object? e) {
    if (e is Map && e['code'] is String && e['message'] is String) return AdminError(e['code'] as String, e['message'] as String);
    return const AdminError(AdminErrors.failed, 'The server refused.');
  }

  void _end(AdminError why) {
    if (_closed) return;
    _closed = true;
    _ping.cancel();
    for (final c in [..._waiting.values, ?_pairing, ?_orphan]) {
      if (!c.isCompleted) c.completeError(why);
    }
    _waiting.clear();
    _ws.close(WsClose.normal, 'done');
  }

  /// Closes the connection.
  Future<void> close() async => _end(const AdminError(AdminErrors.failed, 'The connection was closed.'));
}


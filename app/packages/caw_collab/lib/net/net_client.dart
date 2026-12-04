// A member's connection to a NetHost: TLS that accepts only the pinned host certificate, the WebSocket upgrade,
// the signed join (and a knock's wait), then the session messages for a SyncClient, with pings and an idle limit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../client/sync_client.dart';
import '../host/messages.dart';
import '../host/password.dart' show constantTimeEquals;
import 'certificate.dart';
import 'channel.dart';
import 'device_key.dart';
import 'invite.dart';
import 'join.dart';
import '../diagnostics.dart';
import 'websocket.dart';

/// Why a connection could not be made, with a stable [reason]: one of this class's constants or the host's
/// refusal reason ([NetRefusal], [Refused]).
class NetJoinError implements Exception {
  const NetJoinError(this.reason, this.message);
  final String reason;
  final String message;

  /// The host presented a certificate other than the pinned one: nothing was sent to it.
  static const pinMismatch = 'pin_mismatch';

  /// No address answered.
  static const unreachable = 'unreachable';

  /// The host did not finish the join in time.
  static const timeout = 'timeout';

  /// The host broke the transport's protocol.
  static const protocol = 'protocol';

  /// The host serves another session than the one asked for.
  static const wrongSession = 'wrong_session';

  /// This device gave up the join (its `cancel` completed): the connection is closed, whatever stage it reached.
  static const cancelled = 'cancelled';

  @override
  String toString() => 'NetJoinError($reason): $message';
}

/// A pinned TLS check: true only for a certificate whose SHA-256 is [fingerprint].
bool certificateMatches(X509Certificate cert, String fingerprint) =>
    constantTimeEquals(utf8.encode(certificateFingerprint(cert.der)), utf8.encode(fingerprint));

/// One member connection, open once [connect] returns. It is the [SyncClient]'s transport: the client's hello goes
/// out as soon as it is open, the host's messages reach the client as untrusted text, and the end reaches
/// [SyncClient.closed].
class NetClientLink implements ClientTransport {
  NetClientLink._(this._ws, this.client, this.settings, this.address) {
    _ws.maxMessageBytes = settings.maxClientInboundBytes;
    _ws.onMessage = (text) => client.receiveText(text, this);
    _ws.onClose = (code, reason) {
      _timer?.cancel();
      client.closed(this, reason);
    };
    _ws.onPong = () {
      final sent = _pingSentAt;
      if (sent == null) return;
      _pingSentAt = null;
      final ms = DateTime.now().millisecondsSinceEpoch - sent;
      notifyDiagnostics(client.diagnostics, (d) => d.latency(ms));
    };
    _timer = Timer.periodic(settings.pingInterval, (_) {
      if (DateTime.now().millisecondsSinceEpoch - _ws.lastHeard > settings.idleTimeout.inMilliseconds) {
        _ws.destroy('the host went quiet');
      } else {
        _pingSentAt = DateTime.now().millisecondsSinceEpoch;
        _ws.ping();
      }
    });
  }

  final WsConnection _ws;
  final SyncClient client;
  final NetSettings settings;
  Timer? _timer;
  int? _pingSentAt;

  /// The address that answered.
  final String address;

  bool get isClosed => _ws.isClosed;

  /// Connects [client] to the host at [addresses] (tried in order) and [port], accepting only the certificate
  /// whose SHA-256 is [fingerprint], signs the join with [key] (whose member id must be the client's), and waits
  /// for admission; with [inviteSecret] a newcomer knocks first and [onKnocking] is called while it waits. When
  /// [cancel] completes first the connection closes at once and the join throws [NetJoinError.cancelled].
  /// Throws [NetJoinError].
  static Future<NetClientLink> connect({
    required List<String> addresses,
    required int port,
    required String sessionId,
    required String fingerprint,
    required DeviceKey key,
    required SyncClient client,
    String? inviteSecret,
    NetSettings settings = const NetSettings(),
    void Function()? onKnocking,
    Future<void>? cancel,
  }) async {
    if (client.member != key.memberId) throw ArgumentError('the client\'s member id is not the device key\'s');
    NetJoinError? last;
    for (final a in addresses) {
      try {
        return await _connectOne(a, port, sessionId, fingerprint, key, client, inviteSecret, settings, onKnocking, cancel);
      } on NetJoinError catch (e) {
        if (e.reason == NetJoinError.cancelled) rethrow;
        // Only an address that could not be reached is worth trying the next for; anything else is the host's answer.
        if (e.reason != NetJoinError.unreachable) {
          notifyDiagnostics(client.diagnostics, (d) => d.joinFailed(_failureCode(e.reason)));
          rethrow;
        }
        last = e;
      }
    }
    notifyDiagnostics(client.diagnostics, (d) => d.joinFailed(NetJoinError.unreachable));
    throw last ?? const NetJoinError(NetJoinError.unreachable, 'No address to try.');
  }

  /// Only this class's own reasons are reported; any other is a host refusal, which can carry a host-chosen string.
  static String _failureCode(String reason) => const {
        NetJoinError.pinMismatch, NetJoinError.unreachable, NetJoinError.timeout, NetJoinError.protocol, NetJoinError.wrongSession,
      }.contains(reason)
          ? reason
          : CollabCodes.refused;

  /// [connect] with an invite's address, port, session, fingerprint and secret.
  static Future<NetClientLink> join(InviteLink invite,
          {required DeviceKey key, required SyncClient client, NetSettings settings = const NetSettings(), void Function()? onKnocking,
          Future<void>? cancel}) =>
      connect(
          addresses: invite.addresses, port: invite.port, sessionId: invite.sessionId, fingerprint: invite.fingerprint, key: key,
          client: client, inviteSecret: invite.secret, settings: settings, onKnocking: onKnocking, cancel: cancel);

  static Future<NetClientLink> _connectOne(String address, int port, String sessionId, String fingerprint, DeviceKey key,
      SyncClient client, String? invite, NetSettings settings, void Function()? onKnocking, Future<void>? cancel) async {
    var cancelled = false;
    const gaveUp = NetJoinError(NetJoinError.cancelled, 'The join was cancelled.');
    final RawSocket socket;
    try {
      socket = await RawSocket.connect(address, port, timeout: settings.handshakeTimeout);
    } on Object catch (_) {
      throw NetJoinError(NetJoinError.unreachable, 'Could not reach $address:$port.');
    }
    // Closing the RawSocket aborts the TLS handshake too, so the deadline holds at every step.
    RawSocket current = socket;
    WsConnection? ws;
    var timedOut = false;
    var deadline = Timer(settings.handshakeTimeout, () {
      timedOut = true;
      ws != null ? ws.destroy('timeout') : current.close();
    });
    var mismatch = false;
    var done = false;
    unawaited(cancel?.then((_) {
      if (done) return;
      cancelled = true;
      ws != null ? ws.destroy('cancelled') : current.close();
    }));
    try {
      if (cancelled) throw gaveUp;
      final RawSecureSocket secure;
      try {
        final ctx = SecurityContext(withTrustedRoots: false)..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
        secure = await RawSecureSocket.secure(socket, host: address, context: ctx, onBadCertificate: (cert) {
          final ok = certificateMatches(cert, fingerprint);
          if (!ok) mismatch = true;
          return ok;
        });
      } on Object catch (_) {
        if (mismatch) throw const NetJoinError(NetJoinError.pinMismatch, 'The host\'s certificate is not the invite\'s: not connecting.');
        rethrow;
      }
      current = secure;
      // The callback runs only when verification fails; with no trusted roots it always should, but the pin is
      // checked again here so no path skips it.
      final cert = secure.peerCertificate;
      if (cert == null || !certificateMatches(cert, fingerprint)) {
        throw const NetJoinError(NetJoinError.pinMismatch, 'The host\'s certificate is not the invite\'s: not connecting.');
      }
      ws = await WsConnection.open(ByteChannel(secure), host: address, maxMessageBytes: settings.maxJoinBytes, path: NetSettings.pathFor(sessionId));
      final w = ws;
      final answers = StreamController<String>();
      w.onMessage = answers.add;
      w.onClose = (code, reason) => answers.close();
      final it = StreamIterator(answers.stream);

      Future<Map<String, Object?>> next() async {
        if (!await it.moveNext()) {
          throw NetJoinError(timedOut ? NetJoinError.timeout : NetJoinError.protocol, 'The host closed the connection during the join.');
        }
        final m = decodeNetMessage(it.current, maxChars: settings.maxJoinBytes);
        if (m == null) throw const NetJoinError(NetJoinError.protocol, 'The host sent a malformed join message.');
        if (m['t'] == 'refused') {
          final r = m['reason'], msg = m['message'];
          throw NetJoinError(r is String ? r : NetJoinError.protocol, msg is String ? msg : 'The host refused the join.');
        }
        return m;
      }

      final ch = parseChallenge(await next());
      if (ch == null) throw const NetJoinError(NetJoinError.protocol, 'The host\'s challenge is malformed.');
      if (ch.session != sessionId) throw const NetJoinError(NetJoinError.wrongSession, 'This host serves another session.');
      final sig = await key.sign(joinSigningBytes(sessionId: sessionId, fingerprint: fingerprint, nonce: ch.nonce));
      w.send(jsonEncode(joinMessage(publicKey: key.publicKey, signature: sig, invite: invite)));
      var m = await next();
      if (m['t'] == 'knock') {
        deadline.cancel();
        deadline = Timer(settings.knockTimeout + settings.handshakeTimeout, () {
          timedOut = true;
          w.destroy('timeout');
        });
        final pinger = Timer.periodic(settings.pingInterval, (_) => w.ping());
        onKnocking?.call();
        try {
          m = await next();
        } finally {
          pinger.cancel();
        }
      }
      if (m['t'] != 'admitted' || m['member'] != key.memberId) {
        throw const NetJoinError(NetJoinError.protocol, 'The host\'s answer to the join is malformed.');
      }
      deadline.cancel();
      if (cancelled) throw gaveUp;
      done = true;
      unawaited(it.cancel());
      final link = NetClientLink._(w, client, settings, address);
      client.connect(link);
      return link;
    } on NetJoinError {
      done = true;
      deadline.cancel();
      ws != null ? ws.close(WsClose.normal) : unawaited(current.close());
      if (cancelled) throw gaveUp;
      rethrow;
    } on Object catch (e) {
      done = true;
      deadline.cancel();
      ws != null ? ws.destroy('failed') : unawaited(current.close());
      if (cancelled) throw gaveUp;
      if (timedOut) throw const NetJoinError(NetJoinError.timeout, 'The host did not finish the join in time.');
      throw NetJoinError(NetJoinError.unreachable, 'The connection to $address failed (${e.runtimeType}).');
    }
  }

  @override
  void send(ClientMessage message) => _ws.send(encodeMessage(message));

  @override
  void close() {
    _timer?.cancel();
    _ws.close(WsClose.normal, 'bye');
  }
}

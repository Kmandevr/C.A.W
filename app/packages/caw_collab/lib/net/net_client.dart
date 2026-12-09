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
import 'path_switch.dart';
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
    _ws.onMessage = (text) {
      // The host's transport messages (its changed candidates) are the link's, never the session's.
      if (isNetCandidatesMessage(text)) {
        final c = parseNetCandidates(text);
        if (c == null) return;
        final f = _onCandidates;
        if (f != null) {
          f(c);
        } else {
          _heldCandidates = c;  // before the joiner listens (the host sends them right after its welcome)
        }
        return;
      }
      client.receiveText(text, this);
    };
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
      onRtt?.call(ms);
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

  /// Called with the host's candidates when it announces them (`path_switch.dart`): when they change, and right
  /// after its welcome. Candidates that came before a listener was set reach the first one set.
  void Function(List<InviteCandidate> candidates)? get onCandidates => _onCandidates;
  set onCandidates(void Function(List<InviteCandidate> candidates)? f) {
    _onCandidates = f;
    final held = _heldCandidates;
    if (f != null && held != null) {
      _heldCandidates = null;
      f(held);
    }
  }

  void Function(List<InviteCandidate> candidates)? _onCandidates;
  List<InviteCandidate>? _heldCandidates;

  /// Called with each ping's round trip in milliseconds.
  void Function(int ms)? onRtt;

  /// The address that answered ([via]'s host).
  final String address;

  /// The candidate that won the race.
  InviteCandidate get via => _via!;
  InviteCandidate? _via;

  bool get isClosed => _ws.isClosed;

  /// Connects [client] to the host at [candidates] (or, the older way, [addresses] on [port], whose kinds are
  /// inferred: [InviteCandidate.inferred]), accepting only the certificate whose SHA-256 is [fingerprint], signs
  /// the join with [key] (whose member id must be the client's), and waits for admission; with [inviteSecret] a
  /// newcomer knocks first and [onKnocking] is called while it waits. When [cancel] completes first the connection
  /// closes at once and the join throws [NetJoinError.cancelled]. Throws [NetJoinError].
  ///
  /// The candidates race (as "happy eyeballs", RFC 8305): local-network ones first, then IPv6, outside and relay
  /// ones, each kind in the order given; the next starts [NetSettings.attemptDelay] after the last, or at once when
  /// the last fails. The first to finish a TLS handshake with the pinned certificate wins and the rest are closed;
  /// nothing but the TLS handshake reaches any other. Past [NetSettings.connectTimeout] with no winner the join is
  /// [NetJoinError.unreachable] ([NetJoinError.pinMismatch] when every candidate that answered had another
  /// certificate).
  static Future<NetClientLink> connect({
    List<String> addresses = const [],
    int port = 0,
    List<InviteCandidate>? candidates,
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
    final List<InviteCandidate> targets;
    try {
      targets = netCandidateOrder(candidates ?? [for (final a in addresses) InviteCandidate.inferred(a, port)]);
    } on ArgumentError {
      notifyDiagnostics(client.diagnostics, (d) => d.joinFailed(NetJoinError.unreachable));
      throw const NetJoinError(NetJoinError.unreachable, 'An address to try is malformed.');
    }
    try {
      final won = await _race(targets, fingerprint, settings, cancel);
      final link = await _join(won.socket, won.via, sessionId, fingerprint, key, client, inviteSecret, settings, onKnocking, cancel);
      return link;
    } on NetJoinError catch (e) {
      if (e.reason != NetJoinError.cancelled) notifyDiagnostics(client.diagnostics, (d) => d.joinFailed(_failureCode(e.reason)));
      rethrow;
    }
  }

  /// Only this class's own reasons are reported; any other is a host refusal, which can carry a host-chosen string.
  static String _failureCode(String reason) => const {
        NetJoinError.pinMismatch, NetJoinError.unreachable, NetJoinError.timeout, NetJoinError.protocol, NetJoinError.wrongSession,
      }.contains(reason)
          ? reason
          : CollabCodes.refused;

  /// [connect] with an invite's candidates, session, fingerprint and secret.
  static Future<NetClientLink> join(InviteLink invite,
          {required DeviceKey key, required SyncClient client, NetSettings settings = const NetSettings(), void Function()? onKnocking,
          Future<void>? cancel}) =>
      connect(
          candidates: invite.candidates, sessionId: invite.sessionId, fingerprint: invite.fingerprint, key: key,
          client: client, inviteSecret: invite.secret, settings: settings, onKnocking: onKnocking, cancel: cancel);

  /// A TLS connection to the first of [candidates] that presents the certificate whose SHA-256 is [fingerprint],
  /// raced as [connect] races them, for another protocol on the same listener (the server's admin protocol).
  /// Throws [NetJoinError] ([NetJoinError.pinMismatch] or [NetJoinError.unreachable]).
  static Future<({RawSecureSocket socket, InviteCandidate via})> connectPinned(List<InviteCandidate> candidates, String fingerprint,
          {NetSettings settings = const NetSettings(), Future<void>? cancel}) =>
      _race(netCandidateOrder(candidates), fingerprint, settings, cancel);

  /// Races [targets] to a TLS session with the pinned certificate ([connect]).
  static Future<({RawSecureSocket socket, InviteCandidate via})> _race(
      List<InviteCandidate> targets, String fingerprint, NetSettings settings, Future<void>? cancel) {
    if (targets.isEmpty) return Future.error(const NetJoinError(NetJoinError.unreachable, 'No address to try.'));
    final done = Completer<({RawSecureSocket socket, InviteCandidate via})>();
    final running = <_Attempt>{};
    var next = 0, failed = 0, mismatched = 0;
    Timer? stagger, overall;

    void end(NetJoinError? error, [({RawSecureSocket socket, InviteCandidate via})? won]) {
      if (done.isCompleted) return;
      stagger?.cancel();
      overall?.cancel();
      for (final a in running.toList()) {
        a.stop();
      }
      running.clear();
      error != null ? done.completeError(error) : done.complete(won!);
    }

    late void Function() launch;
    launch = () {
      stagger?.cancel();
      if (done.isCompleted || next >= targets.length) return;
      final a = _Attempt(targets[next++], fingerprint, settings.handshakeTimeout);
      running.add(a);
      if (next < targets.length) stagger = Timer(settings.attemptDelay, launch);
      a.run().then((socket) {
        running.remove(a);
        if (done.isCompleted) {
          unawaited(socket.close());
        } else {
          end(null, (socket: socket, via: a.target));
        }
      }, onError: (Object e) {
        running.remove(a);
        if (done.isCompleted) return;
        failed++;
        if (e is _PinMismatch) mismatched++;
        if (failed == targets.length) {
          end(mismatched > 0 && mismatched == failed
              ? const NetJoinError(NetJoinError.pinMismatch, 'The host\'s certificate is not the invite\'s: not connecting.')
              : NetJoinError(NetJoinError.unreachable,
                  targets.length == 1 ? 'Could not reach ${targets.first.host}:${targets.first.port}.' : 'No address answered.'));
        } else {
          launch(); // A failure starts the next at once.
        }
      });
    };

    overall = Timer(settings.connectTimeout, () => end(const NetJoinError(NetJoinError.unreachable, 'No address answered in time.')));
    unawaited(cancel?.then((_) => end(const NetJoinError(NetJoinError.cancelled, 'The join was cancelled.'))));
    launch();
    return done.future;
  }

  /// The WebSocket upgrade, the signed join and a knock's wait on the [secure] connection that won the race.
  static Future<NetClientLink> _join(RawSecureSocket secure, InviteCandidate via, String sessionId, String fingerprint, DeviceKey key,
      SyncClient client, String? invite, NetSettings settings, void Function()? onKnocking, Future<void>? cancel) async {
    final address = via.host;
    var cancelled = false;
    const gaveUp = NetJoinError(NetJoinError.cancelled, 'The join was cancelled.');
    WsConnection? ws;
    var timedOut = false;
    var deadline = Timer(settings.handshakeTimeout, () {
      timedOut = true;
      ws != null ? ws.destroy('timeout') : secure.close();
    });
    var done = false;
    unawaited(cancel?.then((_) {
      if (done) return;
      cancelled = true;
      ws != null ? ws.destroy('cancelled') : secure.close();
    }));
    try {
      if (cancelled) throw gaveUp;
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
      final link = NetClientLink._(w, client, settings, address).._via = via;
      client.connect(link);
      return link;
    } on NetJoinError {
      done = true;
      deadline.cancel();
      ws != null ? ws.close(WsClose.normal) : unawaited(secure.close());
      if (cancelled) throw gaveUp;
      rethrow;
    } on Object catch (e) {
      done = true;
      deadline.cancel();
      ws != null ? ws.destroy('failed') : unawaited(secure.close());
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

/// [candidates] in the order a device tries them: by kind ([InviteCandidateKind]: local network, IPv6, outside,
/// relay), each kind in the order given.
List<InviteCandidate> netCandidateOrder(List<InviteCandidate> candidates) {
  final i = [for (var n = 0; n < candidates.length; n++) n];
  i.sort((a, b) {
    final k = candidates[a].kind.index.compareTo(candidates[b].kind.index);
    return k != 0 ? k : a.compareTo(b);
  });
  return [for (final n in i) candidates[n]];
}

class _PinMismatch implements Exception {
  const _PinMismatch();
}

/// One candidate's TCP connection and pinned TLS handshake, within its own deadline; [stop] ends it at any step.
class _Attempt {
  _Attempt(this.target, this.fingerprint, this.timeout);
  final InviteCandidate target;
  final String fingerprint;
  final Duration timeout;
  ConnectionTask<RawSocket>? _task;
  RawSocket? _socket;
  Timer? _timer;
  bool _stopped = false;

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _task?.cancel();
    _socket?.close();
  }

  Future<RawSecureSocket> run() async {
    _timer = Timer(timeout, stop);
    try {
      final task = _task = await RawSocket.startConnect(target.host, target.port);
      if (_stopped) {
        task.cancel();
        throw StateError('stopped');
      }
      final socket = _socket = await task.socket;
      if (_stopped) {
        socket.close();
        throw StateError('stopped');
      }
      var mismatch = false;
      final RawSecureSocket secure;
      try {
        final ctx = SecurityContext(withTrustedRoots: false)..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
        secure = await RawSecureSocket.secure(socket, host: target.host, context: ctx, onBadCertificate: (cert) {
          final ok = certificateMatches(cert, fingerprint);
          if (!ok) mismatch = true;
          return ok;
        });
      } on Object {
        if (mismatch) throw const _PinMismatch();
        rethrow;
      }
      _socket = secure;
      // The callback runs only when verification fails; with no trusted roots it always should, but the pin is
      // checked again here so no path skips it.
      final cert = secure.peerCertificate;
      if (cert == null || !certificateMatches(cert, fingerprint)) {
        await secure.close();
        throw const _PinMismatch();
      }
      if (_stopped) {
        await secure.close();
        throw StateError('stopped');
      }
      return secure;
    } finally {
      _timer?.cancel();
    }
  }
}

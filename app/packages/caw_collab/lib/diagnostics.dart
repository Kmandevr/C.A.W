// What the collaboration layer can tell telemetry, without ever naming anything: counts and fixed-list codes only
// (owner, 2026-12-03). No session, member or device id, address, name, message or song content passes through here.
// The default does nothing; the app plugs one in (lib/model/telemetry). A sink must be quick and must never throw
// into the collaboration code, which also guards every call.

/// Codes for [CollabDiagnostics.joinFailed]: [NetJoinError.reason] values plus [refused] for any host refusal.
abstract final class CollabCodes {
  static const refused = 'refused';

  /// [CollabDiagnostics.dropped]: the peer went quiet past the idle limit.
  static const idle = 'idle';

  /// [CollabDiagnostics.dropped]: the connection ended some other way than this side closing it.
  static const lost = 'lost';

  /// [CollabDiagnostics.syncFailed]: a host message was dropped as malformed.
  static const malformed = 'malformed';

  /// [CollabDiagnostics.syncFailed]: a confirmed op did not apply, so a whole snapshot was asked for.
  static const diverged = 'diverged';

  /// [CollabDiagnostics.syncFailed]: no welcome or state in time.
  static const joinTimeout = 'join_timeout';
}

class CollabDiagnostics {
  const CollabDiagnostics();

  /// This device started hosting a session.
  void sessionHosted() {}

  /// This device was welcomed into a session (once per client, not per reconnect).
  void sessionJoined() {}

  /// A connection that had been welcomed before was welcomed again.
  void reconnected() {}

  /// One ping round trip, in milliseconds.
  void latency(int ms) {}

  /// A join could not be made, with a [NetJoinError.reason] or [CollabCodes.refused].
  void joinFailed(String code) {}

  /// A connection ended without this side asking, with a [CollabCodes] code.
  void dropped(String code) {}

  /// A sync problem, with a [CollabCodes] code.
  void syncFailed(String code) {}
}

/// Calls [f] on [d] and swallows anything it throws: diagnostics never get in the way.
void notifyDiagnostics(CollabDiagnostics? d, void Function(CollabDiagnostics d) f) {
  if (d == null) return;
  try {
    f(d);
  } catch (_) {}
}

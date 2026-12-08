// The AI connector's settings: on or off, where it listens, the token, what an AI may do without asking, and the
// limits on what it may send. Pure data with a checked JSON form; the app keeps it in its own file.
import 'token.dart';

/// Where the connector listens.
enum ConnectorBind {
  /// 127.0.0.1 only: an AI client on this device (the default; MCP's advice for a local server).
  localhost('localhost'),

  /// Every IPv4 interface: an AI client on another machine of the local network can reach it (opt-in).
  lan('lan');

  const ConnectorBind(this.wire);
  final String wire;

  static ConnectorBind byWire(Object? wire, ConnectorBind fallback) {
    for (final b in values) {
      if (b.wire == wire) return b;
    }
    return fallback;
  }
}

/// What an AI may do with one category of change.
enum AgentPermission {
  /// Never: the tool refuses.
  blocked('blocked'),

  /// C.A.W shows the user an approval prompt; nothing changes until the user approves (the AI can't approve).
  ask('ask'),

  /// Applied at once, as one undoable edit.
  direct('direct');

  const AgentPermission(this.wire);
  final String wire;

  static AgentPermission byWire(Object? wire, AgentPermission fallback) {
    for (final p in values) {
      if (p.wire == wire) return p;
    }
    return fallback;
  }

  /// The stricter of this and [other].
  AgentPermission atMost(AgentPermission other) => index <= other.index ? this : other;
}

/// The connector's settings. Every number is kept inside its range ([ConnectorLimits]); [fromJson] clamps what it
/// reads, so a damaged or hand-edited file can't widen anything past them.
///
/// Reading is always allowed while the connector runs. Native code (building or loading a C++ component or a
/// plug-in) always asks unless the user's existing trust choice for that code allows it; no setting changes that.
class ConnectorSettings {
  ConnectorSettings({
    this.enabled = false,
    this.port = ConnectorLimits.defaultPort,
    this.bind = ConnectorBind.localhost,
    this.edits = AgentPermission.ask,
    this.destructive = AgentPermission.ask,
    String? token,
    this.requestsPerMinute = 120,
    this.maxOpsPerEdit = 200,
    this.maxRequestBytes = 1024 * 1024,
    this.approvalWaitSeconds = 60,
    this.pendingExpiryMinutes = 30,
    this.activityLog = true,
    this.legacyClients = true,
    this.publicTunnel = false,
    List<String> allowedOrigins = const [],
  })  : token = token ?? newAgentToken(),
        allowedOrigins = List.unmodifiable(allowedOrigins);

  /// Whether the connector runs (off by default).
  bool enabled;

  /// The TCP port (1024 to 65535).
  int port;

  ConnectorBind bind;

  /// Edits that add or change things (and an AI's undo of its own edit).
  AgentPermission edits;

  /// Edits that delete something. Never looser than [edits] in effect ([effectiveDestructive]).
  AgentPermission destructive;

  /// The bearer token an AI client sends (`Authorization: Bearer <token>`). Secret: kept only in app-private storage.
  String token;

  /// Requests per minute from authenticated clients; past it the connector answers 429.
  int requestsPerMinute;

  /// The most ops one edit may carry.
  int maxOpsPerEdit;

  /// The largest request body accepted, in bytes.
  int maxRequestBytes;

  /// How long an edit waiting for the user's approval holds the AI's call open before answering "pending" (0: answer
  /// "pending" at once; the AI then asks with `caw_edit_status`).
  int approvalWaitSeconds;

  /// How long an unanswered approval waits before it expires.
  int pendingExpiryMinutes;

  /// Whether the connector keeps a log of what AI clients did (in memory, shown to the user; never the token).
  bool activityLog;

  /// Whether clients of MCP revisions before 2026-07-28 (the `initialize` handshake) are served too.
  bool legacyClients;

  /// [Proposal] Whether to expose the connector to cloud AIs through an opt-in public tunnel (a Cloudflare Quick
  /// Tunnel is the plan). Off by default; nothing reads it yet: no tunnel is built.
  bool publicTunnel;

  /// Browser origins allowed to call (exact `scheme://host[:port]`); a request with any other `Origin` is refused.
  /// Empty by default: AI clients that aren't web pages send no `Origin`.
  final List<String> allowedOrigins;

  /// [destructive], never looser than [edits].
  AgentPermission get effectiveDestructive => destructive.atMost(edits);

  /// Replaces the token with a new one: every client using the old one is refused from then on.
  void regenerateToken() => token = newAgentToken();

  Map<String, Object?> toJson() => {
        'version': 1,
        'enabled': enabled,
        'port': port,
        'bind': bind.wire,
        'edits': edits.wire,
        'destructive': destructive.wire,
        'token': token,
        'requestsPerMinute': requestsPerMinute,
        'maxOpsPerEdit': maxOpsPerEdit,
        'maxRequestBytes': maxRequestBytes,
        'approvalWaitSeconds': approvalWaitSeconds,
        'pendingExpiryMinutes': pendingExpiryMinutes,
        'activityLog': activityLog,
        'legacyClients': legacyClients,
        'publicTunnel': publicTunnel,
        'allowedOrigins': allowedOrigins,
      };

  /// Reads [json] leniently: a missing or bad value takes its default, numbers are clamped to their ranges, a token
  /// of the wrong shape is replaced by a new one ([tokenReplaced] says so, so the caller saves it).
  factory ConnectorSettings.fromJson(Object? json) {
    final m = json is Map ? json : const {};
    final d = ConnectorSettings(token: '');
    int clampInt(Object? v, int fallback, int min, int max) {
      if (v is! num || !v.isFinite) return fallback;
      final i = v.toInt();
      return i < min ? min : (i > max ? max : i);
    }

    bool flag(Object? v, bool fallback) => v is bool ? v : fallback;
    final rawToken = m['token'];
    final tokenOk = rawToken is String && isAgentToken(rawToken);
    final origins = <String>[];
    final rawOrigins = m['allowedOrigins'];
    if (rawOrigins is List) {
      for (final o in rawOrigins) {
        if (origins.length >= ConnectorLimits.maxOrigins) break;
        if (o is String && isValidOrigin(o) && !origins.contains(o)) origins.add(o);
      }
    }
    return ConnectorSettings(
      enabled: flag(m['enabled'], d.enabled),
      port: clampInt(m['port'], d.port, ConnectorLimits.minPort, ConnectorLimits.maxPort),
      bind: ConnectorBind.byWire(m['bind'], d.bind),
      edits: AgentPermission.byWire(m['edits'], d.edits),
      destructive: AgentPermission.byWire(m['destructive'], d.destructive),
      token: tokenOk ? rawToken : null,
      requestsPerMinute: clampInt(m['requestsPerMinute'], d.requestsPerMinute, 10, 6000),
      maxOpsPerEdit: clampInt(m['maxOpsPerEdit'], d.maxOpsPerEdit, 1, ConnectorLimits.maxOpsPerEdit),
      maxRequestBytes: clampInt(m['maxRequestBytes'], d.maxRequestBytes, 16 * 1024, ConnectorLimits.maxRequestBytes),
      approvalWaitSeconds: clampInt(m['approvalWaitSeconds'], d.approvalWaitSeconds, 0, 300),
      pendingExpiryMinutes: clampInt(m['pendingExpiryMinutes'], d.pendingExpiryMinutes, 1, 24 * 60),
      activityLog: flag(m['activityLog'], d.activityLog),
      legacyClients: flag(m['legacyClients'], d.legacyClients),
      publicTunnel: flag(m['publicTunnel'], d.publicTunnel),
      allowedOrigins: origins,
    ).._tokenReplaced = !tokenOk;
  }

  bool _tokenReplaced = false;

  /// Whether [fromJson] made a new token because the stored one was missing or malformed.
  bool get tokenReplaced => _tokenReplaced;
}

/// The fixed bounds the settings stay inside.
abstract final class ConnectorLimits {
  /// [Assumption] An unassigned-looking port in the user range; nothing in C.A.W uses it. The user can change it.
  static const defaultPort = 47615;
  static const minPort = 1024, maxPort = 65535;
  static const maxOpsPerEdit = 2000;
  static const maxRequestBytes = 8 * 1024 * 1024;
  static const maxOrigins = 16;
}

final _origin = RegExp(r'^https?://[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$|^https?://\[[0-9A-Fa-f:.]{2,45}\](:[0-9]{1,5})?$');

/// Whether [origin] is a browser origin: `http` or `https`, a host, an optional port, nothing else.
bool isValidOrigin(String origin) => _origin.hasMatch(origin);

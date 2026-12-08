// The AI connector's settings: on or off, where it listens, the token and the opt-in secret link, what AI clients may do without asking (an
// auto-allow level and "Allow always" rules), and the limits on what they may send. Pure data with a checked JSON
// form; the app keeps it in its own file.
import 'dart:math';

import 'permissions.dart';
import 'token.dart';

/// Where the connector listens.
enum ConnectorBind {
  /// 127.0.0.1 only, plain HTTP: an AI client on this device (the default; MCP's advice for a local server).
  localhost('localhost'),

  /// Every IPv4 interface, over TLS with the connector's own self-signed certificate: an AI client on another
  /// machine of the local network (opt-in; see [lanWarning]).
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

/// What the settings say about the local-network option, for the screen that turns it on.
const String lanWarning = 'Other devices on this network can reach the connector. It uses TLS with its own '
    'certificate: the AI client must trust that certificate (check its fingerprint), and anyone with the token can '
    'act as the AI. Turning this off makes a new token.';

/// The connector's settings. Every number is kept inside its range; [fromJson] clamps what it reads, so a damaged
/// or hand-edited file can't widen anything past them.
class ConnectorSettings {
  ConnectorSettings({
    this.enabled = false,
    this.port = ConnectorLimits.defaultPort,
    this.bind = ConnectorBind.localhost,
    this.autoAllow = AutoAllow.edits,
    List<AllowRule> rules = const [],
    String? token,
    this.requestsPerMinute = 120,
    this.maxOpsPerEdit = 200,
    this.maxRequestBytes = 1024 * 1024,
    this.approvalWaitSeconds = 60,
    this.pendingExpiryMinutes = 30,
    this.activityLog = true,
    this.legacyClients = true,
    this.publicTunnel = false,
    this._linkAccess = false,
    String? linkSecret,
    this.tlsIdentity,
    List<String> allowedOrigins = const [],
  })  : token = token ?? newAgentToken(),
        linkSecret = linkSecret ?? newLinkSecret(),
        rules = List.of(rules),
        allowedOrigins = List.unmodifiable(allowedOrigins);

  /// Whether the connector runs (off by default).
  bool enabled;

  /// The TCP port (1024 to 65535).
  int port;

  ConnectorBind bind;

  /// What runs without asking (owner's default, 2026-12-08: edits; new tracks, deletes, renders and native code
  /// ask). Only the default changed from reads: a saved file keeps the level it names.
  AutoAllow autoAllow;

  /// The user's "Allow always" rules, oldest first; the settings screen lists and revokes them.
  final List<AllowRule> rules;

  /// The bearer token an AI client sends (`Authorization: Bearer <token>`). Secret: kept only in app-private storage.
  String token;

  /// Requests per minute from authenticated clients; past it the connector answers 429.
  int requestsPerMinute;

  /// The most ops one edit may carry.
  int maxOpsPerEdit;

  /// The largest request body accepted, in bytes.
  int maxRequestBytes;

  /// How long a call waiting for the user's answer is held open before it answers "pending" (0: at once).
  int approvalWaitSeconds;

  /// How long an unanswered approval waits before it expires.
  int pendingExpiryMinutes;

  /// Whether the connector keeps a log of what AI clients did and their edit history, also across restarts
  /// (bounded; never the token or arguments).
  bool activityLog;

  /// Whether clients of MCP revisions before 2026-07-28 (the `initialize` handshake) are served too.
  bool legacyClients;

  /// Whether the app puts the connector on the internet through a Cloudflare Quick Tunnel, so a cloud AI (a
  /// claude.ai custom connector) can reach it (off by default; the app's AiTunnel runs it while the connector is on
  /// and bound to this device). The dedicated server ignores it.
  bool publicTunnel;

  /// Whether the connector also answers at its secret link, `/mcp/<linkSecret>`, with no Authorization header (off by
  /// default): for an AI client that can't send a header, such as a ChatGPT custom MCP server, which allows only OAuth
  /// or no authentication ([Fact] OpenAI's docs, checked 2026-12-08). The listener serves it only while bound to this
  /// device and reachable from the internet the way the host says (the app's tunnel is ready; a server's own setting),
  /// never on the local network. Turning it off makes a new link secret, so an old link stays dead.
  bool get linkAccess => _linkAccess;
  set linkAccess(bool on) {
    if (_linkAccess && !on) regenerateLinkSecret();
    _linkAccess = on;
  }

  bool _linkAccess;

  /// The secret path segment of the link ([linkAccess]). Secret like [token], and never the token.
  String linkSecret;

  /// The LAN listener's key and certificate (`HostCertificate.toJson`), made when LAN is first used. Secret.
  Map<String, Object?>? tlsIdentity;

  /// Browser origins allowed to call (exact `scheme://host[:port]`); a request with any other `Origin` is refused.
  final List<String> allowedOrigins;

  /// Replaces the token with a new one: every client using the old one is refused from then on.
  void regenerateToken() => token = newAgentToken();

  /// Replaces the link secret: the old link answers 404 from then on.
  void regenerateLinkSecret() => linkSecret = newLinkSecret();

  /// Whether [category] through [tool] runs for [agent] without asking: the level, or a rule.
  bool allows(AgentCategory category, String tool, AgentIdentity agent) =>
      autoAllow.allows(category) || rules.any((r) => r.matches(category, tool, agent));

  /// Adds an "Allow always" rule (an identical one is kept once). Returns it.
  AllowRule addRule(AgentCategory category, AgentIdentity agent, {String? tool, Random? random, DateTime? now}) {
    for (final r in rules) {
      if (r.category == category && r.tool == tool && r.agent == agent.id) return r;
    }
    if (rules.length >= ConnectorLimits.maxRules) rules.removeAt(0);
    final r = AllowRule(id: AllowRule.newId(random), category: category, tool: tool, agent: agent.id, created: now ?? DateTime.now());
    rules.add(r);
    return r;
  }

  /// Revokes rule [id]; false when there is none.
  bool revokeRule(String id) {
    final before = rules.length;
    rules.removeWhere((r) => r.id == id);
    return rules.length != before;
  }

  Map<String, Object?> toJson() => {
        'version': 2,
        'enabled': enabled,
        'port': port,
        'bind': bind.wire,
        'autoAllow': autoAllow.wire,
        'rules': [for (final r in rules) r.toJson()],
        'token': token,
        'requestsPerMinute': requestsPerMinute,
        'maxOpsPerEdit': maxOpsPerEdit,
        'maxRequestBytes': maxRequestBytes,
        'approvalWaitSeconds': approvalWaitSeconds,
        'pendingExpiryMinutes': pendingExpiryMinutes,
        'activityLog': activityLog,
        'legacyClients': legacyClients,
        'publicTunnel': publicTunnel,
        'linkAccess': linkAccess,
        'linkSecret': linkSecret,
        if (tlsIdentity != null) 'tls': tlsIdentity,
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
    final rawLink = m['linkSecret'];
    final linkOk = rawLink is String && isLinkSecret(rawLink);
    final origins = <String>[];
    final rawOrigins = m['allowedOrigins'];
    if (rawOrigins is List) {
      for (final o in rawOrigins) {
        if (origins.length >= ConnectorLimits.maxOrigins) break;
        if (o is String && isValidOrigin(o) && !origins.contains(o)) origins.add(o);
      }
    }
    final rules = <AllowRule>[];
    final rawRules = m['rules'];
    if (rawRules is List) {
      for (final r in rawRules) {
        if (rules.length >= ConnectorLimits.maxRules) break;
        final rule = AllowRule.fromJson(r);
        if (rule != null && rules.every((x) => x.id != rule.id)) rules.add(rule);
      }
    }
    final tls = m['tls'];
    return ConnectorSettings(
      enabled: flag(m['enabled'], d.enabled),
      port: clampInt(m['port'], d.port, ConnectorLimits.minPort, ConnectorLimits.maxPort),
      bind: ConnectorBind.byWire(m['bind'], d.bind),
      autoAllow: AutoAllow.byWire(m['autoAllow'], d.autoAllow),
      rules: rules,
      token: tokenOk ? rawToken : null,
      requestsPerMinute: clampInt(m['requestsPerMinute'], d.requestsPerMinute, 10, ConnectorLimits.maxRequestsPerMinute),
      maxOpsPerEdit: clampInt(m['maxOpsPerEdit'], d.maxOpsPerEdit, 1, ConnectorLimits.maxOpsPerEdit),
      maxRequestBytes: clampInt(m['maxRequestBytes'], d.maxRequestBytes, 16 * 1024, ConnectorLimits.maxRequestBytes),
      approvalWaitSeconds: clampInt(m['approvalWaitSeconds'], d.approvalWaitSeconds, 0, 300),
      pendingExpiryMinutes: clampInt(m['pendingExpiryMinutes'], d.pendingExpiryMinutes, 1, 24 * 60),
      activityLog: flag(m['activityLog'], d.activityLog),
      legacyClients: flag(m['legacyClients'], d.legacyClients),
      publicTunnel: flag(m['publicTunnel'], d.publicTunnel),
      linkAccess: flag(m['linkAccess'], d.linkAccess),
      linkSecret: linkOk ? rawLink : null,
      tlsIdentity: tls is Map ? Map<String, Object?>.from(tls) : null,
      allowedOrigins: origins,
    ).._tokenReplaced = !tokenOk || !linkOk;
  }

  bool _tokenReplaced = false;

  /// Whether [fromJson] made a new token or link secret because the stored one was missing or malformed.
  bool get tokenReplaced => _tokenReplaced;
}

/// The fixed bounds the settings stay inside.
abstract final class ConnectorLimits {
  /// [Assumption] An unassigned-looking port in the user range; nothing in C.A.W uses it. The user can change it.
  static const defaultPort = 47615;
  static const minPort = 1024, maxPort = 65535;
  static const maxOpsPerEdit = 2000;
  static const maxRequestBytes = 8 * 1024 * 1024;

  /// Ten a second: more than an AI client's tool loop needs, little enough that a runaway one can't busy the phone.
  static const maxRequestsPerMinute = 600;
  static const maxOrigins = 16;
  static const maxRules = 64;
}

final _origin = RegExp(r'^https?://[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$|^https?://\[[0-9A-Fa-f:.]{2,45}\](:[0-9]{1,5})?$');

/// Whether [origin] is a browser origin: `http` or `https`, a host, an optional port, nothing else.
bool isValidOrigin(String origin) => _origin.hasMatch(origin);

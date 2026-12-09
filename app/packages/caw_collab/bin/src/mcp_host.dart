// caw-server's AI connector: the MCP core (package:caw_collab/mcp.dart) served from the server, reading one of its
// sessions through a read-only workspace. Edits, rendering and building wait for projects stored on the server; the
// token, the secret link's secret and the LAN listener's certificate are kept in <data>/mcp.json, readable by the
// server's user only.
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';
import 'package:caw_collab/server.dart';

/// The most bytes <data>/mcp.json may hold.
const maxMcpFileBytes = 16 * 1024;

/// What the AI connector reads on the server: the tree of the session the settings name (or the only session),
/// read-only. Every edit is refused with [readOnlyReason]: an AI edits through a C.A.W app's own connector for now.
class ServerWorkspace implements AgentWorkspace {
  ServerWorkspace(this._session);

  /// The session to read, or null when there is none to choose.
  final HostCore? Function() _session;

  static const readOnlyReason = 'The server\'s AI connector reads sessions only for now: make changes through the AI '
      'connector of a C.A.W app in the session, or ask a person in it.';

  @override
  CollabTree? readTree() {
    final h = _session();
    return h == null ? null : CollabTree.fromSnapshot(projectSchema, h.tree.snapshot());
  }

  @override
  String? get projectId => _session()?.config.sessionId;

  /// A session's tree, but read-only: nothing goes up as an AI member's ops from here.
  @override
  bool get liveSession => true;

  @override
  Map<String, Object?> status() {
    final h = _session();
    return {
      'host': 'caw-server',
      'readOnly': true,
      if (h != null) ...{'session': h.config.sessionId, 'membersOnline': h.connectedMembers.length, 'seq': h.seq},
    };
  }

  @override
  String? get editBlocked => _session() == null ? 'No session is chosen for the server\'s AI connector.' : readOnlyReason;

  @override
  String? check(CollabTree next) => readOnlyReason;

  @override
  void commit(CollabTree next, Set<String> touched, String label, AgentIdentity agent) => throw StateError(readOnlyReason);

  @override
  bool isNative(Op op, CollabTree before) => false;

  @override
  bool nativeTrusted(Op op, CollabTree before) => false;

  @override
  List<NativeChange> describeNative(Op op, CollabTree before) => const [];

  @override
  List<Op> opsFor(AgentAction action, CollabTree current) => throw ArgumentError(readOnlyReason);

  @override
  List<Map<String, Object?>> trackTemplates() => const [];

  @override
  List<Map<String, Object?>> components({String? role, List<String>? ids}) => const [];

  @override
  Map<String, Object?>? componentParams(String component, {String? prefix, String? group, List<String>? ids, String? search}) =>
      null;

  @override
  Map<String, Object?>? deviceParams(String device, {String? prefix, bool all = false}) => null;

  @override
  String get viewKey => '';

  @override
  Future<Map<String, Object?>> duplicateProject({String? name, required bool open}) async =>
      throw const EditRefused('This host can\'t copy projects');

  @override
  List<String> warningsFor(Set<String> nodes) => const [];

  @override
  List<Map<String, Object?>> presets({String? component, String? kind}) => const [];

  /// The server has no playhead or selection: only the session's tempo and meter.
  @override
  Map<String, Object?>? context() {
    final root = readTree()?.node(rootId);
    if (root == null) return null;
    return {
      'tempo': {'bpm': root.fields['bpm']},
      if (root.fields['beats_per_bar'] != null) 'beatsPerBar': root.fields['beats_per_bar'],
      'note': 'caw-server has no playhead or selection: ask the user where they mean',
    };
  }

  static const _noNotes = 'The server can\'t read notes yet: its patterns are stored MIDI only a C.A.W app decodes. '
      'Ask through the AI connector of a C.A.W app in the session.';

  @override
  String? patternText(String pattern) => throw const EditRefused(_noNotes);

  @override
  Map<String, Object?>? readNotes(String node) => throw const EditRefused(_noNotes);

  @override
  Map<String, Object?>? harmony(Map<String, Object?> args) => throw const EditRefused(_noNotes);

  @override
  Map<String, Object?>? clipTimes(String node) => null;

  @override
  AgentRenderer get renderer => const UnavailableRenderer('The server has no renderer yet: render in your own tools, or '
      'ask a person in the session to play it');
}

/// The connector on the server: settings from the server's settings plus the token and certificate kept in
/// [file], an MCP core over a [ServerWorkspace], and its HTTP listener.
class ServerMcp {
  ServerMcp({required this.file, required this.settings, required HostCore? Function() session, required String version}) {
    connector = _load();
    final workspace = ServerWorkspace(session);
    final book = AgentEditBook(workspace: workspace, settings: () => connector);
    final core = McpServer(
      tools: CawAgentTools(workspace: workspace, book: book, settings: () => connector),
      serverName: 'caw-server',
      serverVersion: version,
      instructions: '$cawServerInstructionsLead $cawAgentInstructions',
      allowLegacy: () => connector.legacyClients,
    );
    // A server has a stable address of its own, so the secret link (mcp.linkAccess) needs no tunnel to be reachable;
    // the listener still serves it only while bound to 127.0.0.1, behind the admin's HTTPS proxy or tunnel.
    http = McpHttpServer(core: core, settings: () => connector, linkReachable: () => true);
    _sync();
  }

  final String file;
  final ServerSettings Function() settings;
  late final ConnectorSettings connector;
  late final McpHttpServer http;

  ConnectorSettings _load() {
    final f = File(file);
    Object? json;
    try {
      if (f.existsSync() && f.lengthSync() <= maxMcpFileBytes) json = jsonDecode(f.readAsStringSync());
    } on FormatException {
      json = null;
    } on FileSystemException {
      json = null;
    }
    final c = ConnectorSettings.fromJson(json);
    if (c.tokenReplaced) _save(c);
    return c;
  }

  /// Copies the server's settings into the connector's (port, bind, limits, log, secret link); makes the LAN
  /// certificate the first time it is needed. Turning the secret link off makes a new link secret.
  void _sync() {
    final s = settings();
    final link = connector.linkSecret;
    final c = connector
      ..enabled = s.mcpEnabled
      ..port = s.mcpPort
      ..bind = ConnectorBind.byWire(s.mcpBind, ConnectorBind.localhost)
      ..requestsPerMinute = s.mcpRequestsPerMinute
      ..legacyClients = s.mcpLegacyClients
      ..activityLog = s.mcpActivityLog
      ..linkAccess = s.mcpLinkAccess;
    http.core.log.enabled = s.mcpActivityLog;
    if (c.linkSecret != link) _save(c);
    if (c.bind == ConnectorBind.lan && c.tlsIdentity == null) {
      c.tlsIdentity = HostCertificate.generate().toJson();
      _save(c);
    }
  }

  void _save(ConnectorSettings c) {
    writePrivateFile(
        file, jsonEncode({'token': c.token, 'linkSecret': c.linkSecret, if (c.tlsIdentity != null) 'tls': c.tlsIdentity}));
  }

  /// Starts the listener when the settings have it on; returns its port, or null when off.
  Future<int?> start() async {
    _sync();
    if (!connector.enabled) return null;
    return http.start();
  }

  /// Applies changed settings: stops, and starts again when on.
  Future<int?> restart() async {
    await http.stop();
    return start();
  }

  Future<void> stop() => http.stop();

  /// A new token; clients with the old one are refused from the next request.
  void regenerateToken() {
    connector.regenerateToken();
    _save(connector);
  }

  /// A new link secret; the old secret link answers 404 from the next request.
  void regenerateLinkSecret() {
    connector.regenerateLinkSecret();
    _save(connector);
  }
}

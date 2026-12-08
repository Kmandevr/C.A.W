// The text the user copies into an AI client: where the C.A.W connector is, the token to send, how to connect (and on
// the local network, the TLS certificate to trust), what the tools do and what runs without asking.
import 'permissions.dart';
import 'settings.dart';
import 'tools.dart';

/// The prompt for [settings], naming [urls] (the endpoint as each reachable address gives it) and [tools].
/// [fingerprint]: the LAN listener's certificate fingerprint when it serves TLS. [withToken] false leaves the token
/// out (for a screenshot or a shared screen) and says where it goes.
String connectionPrompt({
  required ConnectorSettings settings,
  required List<String> urls,
  required List<McpTool> tools,
  String? fingerprint,
  AgentIdentity agent = AgentIdentity.local,
  bool withToken = true,
}) {
  final token = withToken ? settings.token : '<paste the token from C.A.W here>';
  final b = StringBuffer()
    ..writeln('You can work on my music project in C.A.W through its MCP connector.')
    ..writeln()
    ..writeln('Connection (MCP over Streamable HTTP; plain JSON replies, no SSE):')
    ..writeln('- URL: ${urls.isEmpty ? 'http://127.0.0.1:${settings.port}/mcp' : urls.first}');
  for (final u in urls.skip(1)) {
    b.writeln('- or: $u');
  }
  if (fingerprint != null) {
    b.writeln('- TLS: C.A.W\'s own self-signed certificate, SHA-256 fingerprint $fingerprint. Trust only a '
        'certificate with exactly that fingerprint.');
  }
  b
    ..writeln('- Header on every request: Authorization: Bearer $token')
    ..writeln('- Protocol: MCP 2026-07-28${settings.legacyClients ? ' (clients of 2025-03-26 to 2025-11-25 work too)' : ''}.')
    ..writeln('If your client takes an MCP server configuration, add an HTTP server with that URL and that header. '
        'Keep the token secret; I can make a new one in C.A.W at any time, which stops the old one.')
    ..writeln()
    ..writeln('What runs without asking me: ${settings.autoAllow.label.toLowerCase()}.');
  final mine = [for (final r in settings.rules) if (r.agent == agent.id) r];
  if (mine.isNotEmpty) b.writeln('I also always allow: ${mine.map((r) => r.description).join('; ')}.');
  b
    ..writeln('Everything else waits until I allow or deny it in C.A.W; the tool then answers "pending". Native code '
        '(C++ components, plug-ins) is the most I would let through.')
    ..writeln('At most ${settings.maxOpsPerEdit} ops per edit, ${settings.requestsPerMinute} requests a minute.')
    ..writeln()
    ..writeln('Tools:');
  for (final t in tools) {
    b.writeln('- ${t.name}: ${t.description}');
  }
  b
    ..writeln()
    ..writeln('Start with caw_status and caw_project_summary, read before you change, prefer the higher-level tools, '
        'and give each edit a short label I will understand. Build what you can on your own; tell me when something '
        'needs me (an approval, a sound to check by ear).');
  return b.toString();
}

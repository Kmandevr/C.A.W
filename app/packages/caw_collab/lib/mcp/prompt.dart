// The text the user copies into an AI client: where the C.A.W connector is, the token to send, how to connect, what the
// tools do and what the user's settings let the AI do.
import 'settings.dart';
import 'tools.dart';

/// The prompt for [settings], naming [urls] (the endpoint as each reachable address gives it, this device's first)
/// and [tools]. [withToken] false leaves the token out (for a screenshot or a shared screen) and says where it goes.
String connectionPrompt({
  required ConnectorSettings settings,
  required List<String> urls,
  required List<McpTool> tools,
  bool withToken = true,
}) {
  final token = withToken ? settings.token : '<paste the token from C.A.W here>';
  final b = StringBuffer()
    ..writeln('You can work on my music project in C.A.W through its MCP connector.')
    ..writeln()
    ..writeln('Connection (MCP over Streamable HTTP; plain JSON replies, no SSE):')
    ..writeln('- URL: ${urls.isEmpty ? 'http://127.0.0.1:${settings.port}/mcp' : urls.first}');
  for (final u in urls.skip(1)) {
    b.writeln('- or, from another machine on my network: $u');
  }
  b
    ..writeln('- Header on every request: Authorization: Bearer $token')
    ..writeln('- Protocol: MCP 2026-07-28${settings.legacyClients ? ' (clients of 2025-03-26 to 2025-11-25 work too)' : ''}.')
    ..writeln('If your client takes an MCP server configuration, add an HTTP server with that URL and that header. '
        'Keep the token secret; I can make a new one in C.A.W at any time, which stops the old one.')
    ..writeln()
    ..writeln('What you may do (my settings):')
    ..writeln('- Read the project: always.')
    ..writeln('- Add or change things: ${_say(settings.edits)}.')
    ..writeln('- Delete things: ${_say(settings.effectiveDestructive)}.')
    ..writeln('- Native code (C++ components, plug-ins): ${settings.edits == AgentPermission.blocked ? 'not allowed' : 'always waits for my approval unless I already trust that code'}.')
    ..writeln('- At most ${settings.maxOpsPerEdit} ops per edit, ${settings.requestsPerMinute} requests a minute.')
    ..writeln()
    ..writeln('Tools:');
  for (final t in tools) {
    b.writeln('- ${t.name}: ${t.description}');
  }
  b
    ..writeln()
    ..writeln('Start with caw_status and caw_project_summary, read before you change, propose an edit before you '
        'apply it, and give each edit a short label I will understand. Build what you can on your own; tell me when '
        'something needs me (an approval, a sound to check by ear).');
  return b.toString();
}

String _say(AgentPermission p) => switch (p) {
      AgentPermission.blocked => 'not allowed',
      AgentPermission.ask => 'each edit waits for my approval in C.A.W',
      AgentPermission.direct => 'applied at once, and I can undo them',
    };

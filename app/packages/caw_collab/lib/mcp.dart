// The AI connector's core (MCP), in one import: settings and token, the protocol and its HTTP listener, C.A.W's tools,
// the AI's edits with their approval queue and undo, and the prompt the user copies into an AI client. Pure Dart: the
// app supplies the workspace (lib/model/ai/).
library;

export 'mcp/agent_guide.dart';
export 'mcp/agent_tools.dart';
export 'mcp/bounce_tools.dart';
export 'mcp/branch_tools.dart';
export 'mcp/chat_tools.dart';
export 'mcp/context_tools.dart';
export 'mcp/edits.dart';
export 'mcp/http_server.dart';
export 'mcp/more_tools.dart';
export 'mcp/native_diff.dart';
export 'mcp/messages.dart';
export 'mcp/music_guide.dart';
export 'mcp/native_tools.dart';
export 'mcp/permissions.dart';
export 'mcp/prompt.dart';
export 'mcp/rpc.dart';
export 'mcp/server_core.dart';
export 'mcp/settings.dart';
export 'mcp/studio_tools.dart';
export 'mcp/token.dart';
export 'mcp/tools.dart';
export 'mcp/workspace.dart';

// The AI connector's view of the live session's chat (caw_chat_read, caw_chat_send): through the song bridge while
// the open project is the session's song, as the AI's own session member. Nothing here keeps a message.
import 'package:caw_collab/mcp.dart' show AgentChat, AgentChatLine, AgentIdentity;

import '../app_state.dart';

class AppAgentChat implements AgentChat {
  AppAgentChat(this.state);
  final AppState state;

  @override
  List<AgentChatLine>? recent(AgentIdentity agent) => state.agentSessionSink?.agentChat(agent);

  @override
  void send(String text, AgentIdentity agent) {
    final sink = state.agentSessionSink;
    if (sink == null) throw StateError('No live session\'s song is open in C.A.W: there is no chat to write in');
    sink.sendAgentChat(text, agent);
  }

  @override
  String? lastRefusal(AgentIdentity agent) => state.agentSessionSink?.agentChatRefusal(agent);
}

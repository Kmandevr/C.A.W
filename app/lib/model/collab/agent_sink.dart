// Where an AI connector's edits go while the open project is a live session's song (owner, 2026-12-08): to the
// session as the AI's own member's ops through its owner's link, not as the owner's edits; with the owner's
// controls over the AI in the session (bring it in with grants, list its edits, undo them, undo by author).
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart' show AgentChatLine, AgentIdentity;

import '../project.dart' show ProjectDoc;

/// One edit an AI made in the session: the changes it went up as, and the seqs the host confirmed them as.
class SessionAgentEdit {
  SessionAgentEdit(this.agent, this.agentId, this.changes);

  /// The connector identity and its id in the session.
  final AgentIdentity agent;
  final String agentId;

  /// The sync client's change ids.
  final List<int> changes;

  /// Whether this device's owner undid it here.
  bool undone = false;
}

/// The live session's side of the AI connector (the song bridge while it bridges; null on [AppState] otherwise).
abstract interface class AgentSessionSink {
  /// Whether the open project is the session's song: AI edits go to the session.
  bool get takesAgentEdits;

  /// Sends [next] (the open project with [agent]'s edit) to the session as [agent]'s own ops, and makes the open
  /// project follow, as no step of this user's undo. Throws [StateError] when the session can't take it: the host
  /// is too old for AI members, or the AI isn't a member yet (it is brought in, so a retry in a moment goes).
  void pushAgentEdit(ProjectDoc next, AgentIdentity agent);

  /// Brings [agent] into the session as a member of this device's, as far as [grants] (null: as far as this
  /// member); also how its grants change later. Null when the session can't take AI members.
  Future<LocalAgent?> bringAgent(AgentIdentity agent, {List<Grant>? grants});

  /// Takes [agent] out of the session.
  void dropAgent(AgentIdentity agent);

  /// The session's agents as this device sees them (this member's own and others').
  AgentMembers? get agents;

  /// The edits this device's AIs made in this session, oldest first.
  List<SessionAgentEdit> get agentEdits;

  /// Undoes [edit] as this member (the AI's owner), or as the AI itself with [asAgent]; refused with a reason when
  /// a later change depends on it.
  Future<UndoOutcome> undoAgentEdit(SessionAgentEdit edit, {bool asAgent = false});

  /// The session chat's messages as [agent] reads them (caw_chat_read), oldest first; null when it has none.
  List<AgentChatLine>? agentChat(AgentIdentity agent);

  /// Sends [text] in the session chat as [agent]'s own member (caw_chat_send). Throws [StateError] with why it
  /// can't: no chat, an older host, or the AI still joining (it is brought in, so a retry in a moment goes).
  void sendAgentChat(String text, AgentIdentity agent);

  /// Why the host refused [agent]'s latest chat message, until its next one goes.
  String? agentChatRefusal(AgentIdentity agent);

  /// Undoes [author]'s recent confirmed ops [seqs] (the session's owner or a member who manages access may undo
  /// anyone's; others only their own and their AIs').
  Future<UndoOutcome> undoByAuthor(String author, List<int> seqs);
}

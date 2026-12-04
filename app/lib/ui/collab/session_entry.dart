// Where the live session shows in the app's frame (behind the collaboration flag): the status row's avatars of
// everyone in the session, and opening the session sheet with the open project's tracks to assign.
import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/collab/project_tree.dart';
import 'collab_scope.dart';
import 'presence_marks.dart';
import 'session_sheet.dart';

/// Opens the session sheet, if there is a session (the flag is on).
Future<void> openSessionSheet(BuildContext context, AppState state) async {
  final session = CollabScope.read(context);
  if (session == null) return;
  final nodes = ProjectTree.trackNodes(state.project);
  await showSessionSheet(context, session, tracks: [
    for (final l in state.project.layers)
      if (!l.isFolder && nodes[l.id] != null) (id: nodes[l.id]!, name: l.name),
  ]);
}

/// The avatars of everyone in the session and the downloading chip; nothing outside a session or with the flag off.
class SessionStatusStrip extends StatelessWidget {
  const SessionStatusStrip({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final session = CollabScope.of(context);
    if (session == null) return const SizedBox.shrink();
    return PresenceStrip(session: session, onTap: () => openSessionSheet(context, state));
  }
}

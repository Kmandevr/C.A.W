// caw_branch's app side: the open project's local branches (AppState's branches, project_branches.dart) for an AI.
// While this device hosts the song live, a create makes a closed snapshot and a merge lands as the host's edits.
import 'package:caw_collab/mcp.dart';

import '../app_state.dart';
import '../project_branches.dart';

/// [AgentBranches] over the running app.
class AppAgentBranches implements AgentBranches {
  AppAgentBranches(this.state);
  final AppState state;

  static const _keepOrDrop = 'Tell the user: they can keep it (merge into main) or drop it (discard, or switch back '
      'to main), here or in the project menu\'s Branches.';

  static const _liveSnapshot = 'You host this song live, so the branch is a snapshot kept on this device, not opened: '
      'members see nothing of it. Keep editing the live song; to go back to the snapshot, merge it with replace: true '
      '(it lands as your ordinary edits, which members get, one undo step, the song as it was kept as a restore '
      'point); discard it when done.';

  @override
  Future<Map<String, Object?>> branch(String action, {String? name, bool replace = false}) async {
    Future<Map<String, Object?>> listed() async => {
          'current': state.currentBranch,
          'branches': [for (final b in await state.listBranches()) b.toJson()],
        };
    void check(String? failure) {
      if (failure != null) throw EditRefused(failure);
    }

    switch (action) {
      case 'list':
        return listed();
      case 'status':
        return {'current': state.currentBranch, 'blocked': ?state.branchBlockedFor(liveSnapshots: true),
          if (state.hostingLiveSong) 'hostingLive': true,
          'note': state.currentBranch == mainBranch ? 'On main, the song itself.' : 'On a branch: main is unchanged. '
              '$_keepOrDrop'};
      case 'create':
        if (state.hostingLiveSong) {
          check(await state.createBranch(name!, open: false, liveSnapshots: true));
          return {...await listed(), 'snapshot': true, 'next': _liveSnapshot};
        }
        check(await state.createBranch(name!, liveSnapshots: true));
        return {...await listed(), 'next': 'You are on "${state.currentBranch}": edit freely. $_keepOrDrop'};
      case 'switch':
        check(await state.switchBranch(name!, liveSnapshots: true));
        return listed();
      case 'merge':
        final (merge, failure) = await state.mergeBranchIntoMain(name!, replace: replace, liveSnapshots: true);
        check(failure);
        return {...await listed(), 'merge': merge!.toJson(),
          'next': 'Main now holds the merge (one undo step; main\'s old state is a restore point). The branch stays '
              'until discarded.'};
      case 'discard':
        check(await state.discardBranch(name!, liveSnapshots: true));
        return listed();
    }
    throw ArgumentError('unknown action $action');
  }
}

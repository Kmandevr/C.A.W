// AppState's local branches (project_branches.dart): list, create, switch, merge into main and discard, each a
// whole-project change made the way a restore is (one step of the undo history and one revision of the log). While
// this device hosts a live session's song, its branches are snapshots on this device: made without opening, never
// opened, and merged into the live song as the host's ordinary edits, which the song bridge sends like any other
// (nothing of a branch is shared: project_tree.dart leaves `branch` out).
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of '../app_state.dart';

extension AppStateBranches on AppState {
  /// The open branch's name ([mainBranch] for the song itself).
  String get currentBranch => project.branch ?? mainBranch;

  ProjectBranchStore? get _branches {
    final storage = _storage;
    if (storage == null) return null;
    try {
      return ProjectBranchStore(storage.branchesDirectory(project.id));
    } on ArgumentError {
      return null;
    }
  }

  /// Whether the open project is the song of a live session this device hosts (a member's copy has a foreign id).
  bool get hostingLiveSong {
    final live = sessionCopy?.sessionProjectId;
    return live != null && live == project.id && foreignSongId == null;
  }

  /// Why a branch can't be opened while hosting live: it would replace the song every member shares.
  static const liveBranchOpenRefused = 'You are hosting this song live: a branch can\'t be opened here (it would '
      'replace the song for everyone). Make the branch as a snapshot (it stays closed), keep editing the live song, and '
      'merge the snapshot back with replace to restore it; or duplicate the project to try ideas apart, or leave the '
      'session first';

  /// Why a merge into the live song without replace is refused: a snapshot is never opened, so it has no changes of
  /// its own and the merge would keep the live song as it is, changing nothing.
  static const liveMergeNeedsReplace = 'A snapshot of the live song is never opened, so it has no changes of its own: '
      'a merge without replace would keep the live song as it is and change nothing. To restore the snapshot, merge '
      'it with replace: true';

  /// Why branches can't be used now, or null: they live in this device's own copy of a saved project. The Branches
  /// sheet's (this getter's) answer while any live session runs is no; [branchBlockedFor] with `liveSnapshots` is an
  /// AI's caw_branch, which lets the host keep snapshots of its song ([hostingLiveSong]); a member never may.
  String? get branchBlocked => branchBlockedFor();

  String? branchBlockedFor({bool liveSnapshots = false}) {
    if (starting) return 'C.A.W is still starting';
    if (_storage == null) return 'Branches need the project saved on this device';
    if (!mayKeepProject) {
      return 'A session-only copy has no branches: to try ideas, ask the host, or duplicate a copy you may keep';
    }
    if (foreignSongOpen) {
      return 'This live session\'s song is the host\'s: only the host branches it. To try ideas on your own, leave '
          'the session keeping your copy, or duplicate it';
    }
    // Only the session's song is held back: another project open while the session runs is this device's own (AI
    // tester, 2026-12-10: caw_branch was refused on it while hosting, since any running session blocked it).
    final songOpen = onProjectEdit != null && sessionCopy?.sessionProjectId == project.id;
    if (songOpen && !(liveSnapshots && hostingLiveSong)) {
      return 'Branches are for your own copy: leave the live session first';
    }
    if (_historyHeld) return 'Recording or previewing: try again in a moment';
    return null;
  }

  /// Main and every branch, main first, the open one marked.
  Future<List<BranchInfo>> listBranches() async {
    final store = _branches;
    final current = ProjectBranchStore.idOf(currentBranch);
    final stored = store == null ? const <BranchInfo>[] : await store.list();
    final out = [
      BranchInfo(id: mainBranch, name: mainBranch, current: current == mainBranch),
      for (final b in stored)
        BranchInfo(id: b.id, name: b.name, created: b.created, from: b.from, current: b.id == current),
    ];
    // An open branch the list lost (an undo brought it back after a discard) is still listed.
    if (out.every((b) => !b.current)) out.add(BranchInfo(id: current, name: currentBranch, current: true));
    return out;
  }

  BranchInfo? _find(List<BranchInfo> all, String name) {
    final id = ProjectBranchStore.idOf(name);
    return all.where((b) => b.id == id).firstOrNull;
  }

  /// Makes branch [name] from the open state (main or a branch), and opens it unless [open] is false. Returns why
  /// not, or null.
  Future<String?> createBranch(String name, {bool open = true, bool liveSnapshots = false}) async {
    final blocked = branchBlockedFor(liveSnapshots: liveSnapshots);
    if (blocked != null) return blocked;
    if (open && hostingLiveSong) return liveBranchOpenRefused;
    final problem = ProjectBranchStore.nameProblem(name);
    if (problem != null) return problem;
    final store = _branches!;
    final all = await listBranches();
    if (_find(all, name) != null) return 'There is already a branch "${name.trim()}"';
    if (all.length - 1 >= ProjectBranchStore.maxBranches) {
      return 'A project keeps at most ${ProjectBranchStore.maxBranches} branches: discard one first';
    }
    await flush();
    final id = ProjectBranchStore.idOf(name);
    final now = _snapshot();
    // The branch point is the state it starts from; a merge compares both sides with it.
    await store.write(id, now, base: now);
    await store.remember(BranchInfo(id: id, name: name.trim(), created: _wallClock().toUtc(), from: currentBranch));
    if (open) return switchBranch(name, liveSnapshots: liveSnapshots);
    return null;
  }

  /// Opens branch [name] (or [mainBranch]): the open branch's state is kept in its file first. One step of the undo
  /// history, as a restore is. Returns why not, or null.
  Future<String?> switchBranch(String name, {bool liveSnapshots = false}) async {
    final blocked = branchBlockedFor(liveSnapshots: liveSnapshots);
    if (blocked != null) return blocked;
    final target = _find(await listBranches(), name);
    if (target == null) return 'No branch "$name"';
    if (target.current) return null;
    if (hostingLiveSong) return liveBranchOpenRefused;
    final store = _branches!;
    final next = await store.read(target.id);
    final state = next.state;
    if (state == null) return 'Branch "${target.name}" does not read';
    final ProjectDoc doc;
    try {
      doc = ProjectDoc.fromJson({...state, 'id': project.id});
    } on Object catch (e) {
      return 'Branch "${target.name}" does not read: $e';
    }
    await _keepOpenBranch(store);
    doc.branch = target.isMain ? null : target.name;
    await _openAsStep(doc, label: 'Branch ${target.name}');
    return null;
  }

  /// Writes the open branch's state to its file (main's too, while a branch is open).
  Future<void> _keepOpenBranch(ProjectBranchStore store) async {
    await flush();
    await store.write(ProjectBranchStore.idOf(currentBranch), _snapshot());
  }

  /// Merges branch [name] into main and opens main. A restore point of main as it was is made first. With
  /// [replace], or when main has not changed since the branch point, the branch's version replaces main's; otherwise
  /// each track (and pattern, audio file and song setting) comes from the side that changed it, the branch's where
  /// both did ([BranchMerge.conflicts]). One step of the undo history. The branch stays, with its branch point, until
  /// it is discarded. Returns the merge, or why not.
  Future<(BranchMerge?, String?)> mergeBranchIntoMain(String name, {bool replace = false, bool liveSnapshots = false}) async {
    final blocked = branchBlockedFor(liveSnapshots: liveSnapshots);
    if (blocked != null) return (null, blocked);
    final target = _find(await listBranches(), name);
    if (target == null) return (null, 'No branch "$name"');
    if (target.isMain) return (null, 'Main is the song itself: merge a branch into it');
    if (hostingLiveSong && currentBranch != mainBranch) {
      // The live song is a branch here: opening main would swap the song under every member.
      return (null, 'You are hosting branch $currentBranch live: merge after the session, or duplicate the project');
    }
    if (hostingLiveSong && !replace) return (null, liveMergeNeedsReplace);
    final store = _branches!;
    await _keepOpenBranch(store);
    final branchFile = await store.read(target.id);
    final mainState = (await store.read(mainBranch)).state;
    final branchState = branchFile.state;
    if (branchState == null || mainState == null) return (null, 'The branch or main does not read');
    final ProjectDoc mainDoc;
    try {
      mainDoc = ProjectDoc.fromJson({...mainState, 'id': project.id});
    } on Object catch (e) {
      return (null, 'Main does not read as a project: $e');
    }
    // Main as it stood: a restore point, kept as a restore is.
    await _storage!.createRestorePoint(mainDoc, keep: settings.restorePointsKept, kind: CheckpointKind.preRestore,
        author: revisionAuthor, label: 'Before merging ${target.name}');
    // With main open, the merge is made against main as it is now, after the awaits, so an edit made meanwhile is
    // merged too. (While hosting live a merge is always a replace, which takes the snapshot whole. A member's edit
    // already pulled into the song is replaced with the rest; one still waiting in the session's view lands after the
    // restore, because the bridge pushes only what the restore changed against the tree it last pulled. Either way
    // both sides converge.)
    final into = currentBranch == mainBranch ? jsonDecode(_snapshot()) as Map<String, dynamic> : mainState;
    final merged = mergeBranch(base: branchFile.base, main: into, branch: branchState, replace: replace);
    final ProjectDoc doc;
    try {
      doc = ProjectDoc.fromJson({...merged.json, 'id': project.id});
    } on Object catch (e) {
      return (null, 'The merge does not read as a project: $e');
    }
    doc.branch = null;
    // The branch keeps its branch point: an undone merge merges again the same way.
    await _openAsStep(doc, label: 'Merge ${target.name}');
    return (merged, null);
  }

  /// Deletes branch [name] (never main). An open branch closes first: main opens. Returns why not, or null.
  Future<String?> discardBranch(String name, {bool liveSnapshots = false}) async {
    final blocked = branchBlockedFor(liveSnapshots: liveSnapshots);
    if (blocked != null) return blocked;
    final target = _find(await listBranches(), name);
    if (target == null) return 'No branch "$name"';
    if (target.isMain) return 'Main is the song itself: it can\'t be discarded';
    if (target.current) {
      final failed = await switchBranch(mainBranch, liveSnapshots: liveSnapshots);
      if (failed != null) return failed;
    }
    await _branches!.forget(target.id);
    return null;
  }

  /// [next] becomes the open project as one whole-project step, the way [restoreProjectVersion] does it.
  Future<void> _openAsStep(ProjectDoc next, {required String label}) async {
    _lastCheckpoint = _wallClock();
    _historyTimer?.cancel();
    history.settle(_snapshot(reuse: true));
    next
      ..timeSpentSeconds = project.timeSpentSeconds
      ..lastExport = project.lastExport
      ..created = project.created;
    _normalizeOpened(next);
    _nextRevision = (RevisionLog.restore, label);
    project = next;
    _reapplyBookkeeping();
    _afterHistoryMove();
    endUndoStep();
    _nextRevision = null;
    await flush();
    unawaited(checkMissingFiles().catchError((Object _) {}));
  }
}

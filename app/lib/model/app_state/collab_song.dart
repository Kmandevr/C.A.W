// AppState's side of a live session's song (collab/song_bridge.dart): the session's song opened as this device's
// copy, other members' changes applied as one edit that is no step of this user's undo, and the session's files
// relinked as bookkeeping. The engine hears of each through the usual project update, never on the audio path.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of '../app_state.dart';

extension AppStateSong on AppState {
  /// Opens [doc], the session's song as this device's copy. The bridge has made its files this device's own, so
  /// nothing of opening a file is done to it ([_normalizeOpened]); the copy rule decides whether it is ever saved
  /// (set its id as the session's before calling).
  Future<void> openSessionSong(ProjectDoc doc) => _switchTo(doc, normalize: false);

  /// Whether the history is held (an automation take, a preset preview): the session's changes wait until it ends,
  /// so the take stays one step of this user's.
  bool get sessionSongWaits => _historyHeld;

  /// Other members' changes, as the whole project [next]: the open project becomes it, as one edit sent to the
  /// engine and saved (when it may be), with no step of this user's undo. This user's open burst settles first.
  /// [touched] names what they changed (as ops of this project), so this user's own steps skip it
  /// ([ProjectHistory.foreign]). [next] has the open project's id; its stats stay this device's.
  ///
  /// [coalesce] (an AI's edit, which comes in bursts): the project, its undo and its revision change now, but the
  /// screens, the engine and the save hear of a burst once, at most every [burstWindow], instead of once per edit
  /// (a whole-app rebuild and a whole-project engine send each). Anything else that notifies in between shows it.
  void applySessionSong(ProjectDoc next, Iterable<ProjectOp> touched, {bool coalesce = false}) {
    _historyTimer?.cancel();
    if (!starting) history.settle(_snapshot(reuse: true));
    assert(next.id == project.id, 'the session\'s song keeps this device\'s id');
    next
      ..created = project.created
      ..timeSpentSeconds = project.timeSpentSeconds
      ..lastExport = project.lastExport;
    _restoring = true;  // no undo burst, no recorded inverses
    try {
      project = next;
      _reapplyBookkeeping();
      _afterSessionChange(coalesce: coalesce);
    } finally {
      _restoring = false;
    }
    if (!starting) {
      history.foreign(touched, _snapshot(), parentOf: project.opParent);
      _logRevision(_snapshot(reuse: true), kind: RevisionLog.remote);
    }
  }

  /// How often an AI's burst of edits reaches the screens, the engine and the save ([applySessionSong]).
  static const burstWindow = Duration(milliseconds: 100);

  /// The screens' state follows a project another member changed: what it removed is unselected, the rest stays.
  void _afterSessionChange({bool coalesce = false}) {
    _lastGoodRunSources.clear();
    _libraryUndo.clear();
    _automationUndo.clear();
    if (coalesce) {
      _docGen++;  // caches keyed on the project see the change at once
      _forgetRemoved();
      if (_burstTimer?.isActive ?? false) return;
      final id = project.id;
      _burstTimer = Timer(burstWindow, () {
        if (_disposed || project.id != id) return;  // another project opened meanwhile: it announced itself
        _restoring = true;  // the edits were not this user's: no undo burst of theirs
        try {
          _bumpTicks();
          _changed();
        } finally {
          _restoring = false;
        }
      });
      return;
    }
    _forgetRemoved();
    _bumpTicks();
    _changed();
  }

  void _bumpTicks() {
    masterValueTick.value++;
    _moduleValueTicks.removeWhere((id, _) => project.module(id) == null);
    _layerValueTicks.removeWhere((id, _) => id != masterLayerId && project.layers.every((l) => l.id != id));
    for (final n in _moduleValueTicks.values) {
      n.value++;
    }
    for (final n in _layerValueTicks.values) {
      n.value++;
    }
  }

  void _forgetRemoved() {
    if (project.layers.every((l) => l.id != selectedLayerId)) selectedLayerId = null;
    if (project.module(selectedModuleId) == null) {
      selectedModuleId = project.modules.isEmpty ? null : project.modules.first.id;
    }
    final clips = {for (final l in project.layers) ...[for (final c in l.clips) c.id, for (final c in l.audioClips) c.id]};
    if (!clips.contains(selectedClipId)) selectedClipId = null;
    selectedClipIds.removeWhere((id) => !clips.contains(id));
  }

  /// The session's files found on this device (fetched, or held by content): each path [moves] names becomes its
  /// new one, as bookkeeping (no undo step; an undo keeps it), and the engine hears of it.
  void relinkSessionFiles(Map<String, String> moves) {
    var n = 0;
    for (final MapEntry(key: from, value: to) in moves.entries) {
      if (from == to) continue;
      final moved = relinkProjectPath(project, from, to, keepId: true);
      if (moved == 0) continue;
      _kept.relinks[from] = to;
      n += moved;
    }
    if (n > 0) _bookkept(engine: true);
  }
}

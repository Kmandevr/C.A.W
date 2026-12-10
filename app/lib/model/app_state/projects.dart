// AppState's undo and projects: history, library and automation undo, restore points, and opening, switching and trashing projects.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of '../app_state.dart';

class _LibrarySnapshot {
  _LibrarySnapshot(ProjectDoc project)
      : folders = List.of(project.libraryFolders),
        searches = Map.of(project.savedLibrarySearches),
        moduleFolders = {for (final module in project.modules) module.id: module.folderPath},
        moduleTags = {for (final module in project.modules) module.id: List.of(module.tags)};

  final List<String> folders;
  final Map<String, String> searches;
  final Map<String, String> moduleFolders;
  final Map<String, List<String>> moduleTags;
}

/// One step of the automation screen's own undo: the lanes' ops' inverses ([_AutomationOps]), or every lane as it
/// stood ([_AutomationSnapshot]) when the step had a lane edit no op covers (a lane's mode, a take of writing).
sealed class _AutomationStep {}

final class _AutomationOps extends _AutomationStep {
  _AutomationOps(this.ops);
  final List<ProjectOp> ops;
}

/// The automation edits being gathered into one step of the automation screen's undo (a gesture, or one edit).
class _AutomationCapture {
  _AutomationCapture(this.before, this.epoch);

  /// Every lane as the step began: kept when the step has an edit no op covers.
  final _AutomationSnapshot before;

  /// The history's epoch as the step began: another author's change during it skips what it touched on undo.
  final int epoch;

  /// The inverses of the lanes' ops, in the order to apply them back.
  final List<ProjectOp> inverses = [];

  /// A lane changed outside ops during it: the step keeps [before].
  bool coarse = false;

  /// The lanes whose points [inverses] set since its last other op.
  final Set<String> sets = {};
}

final class _AutomationSnapshot extends _AutomationStep {
  _AutomationSnapshot(ProjectDoc project)
      : projectLanes = [for (final lane in project.automation)
          ProjectAutomationLaneDoc.fromJson(lane.toJson(withIds: true))],
        trackLanes = {for (final layer in project.layers) layer.id: [
          for (final lane in layer.automation) AutomationLaneDoc.fromJson(lane.toJson(withIds: true)),
        ]},
        clipLanes = {for (final layer in project.layers) for (final clip in layer.clips) clip.id: [
          for (final lane in clip.automation) lane.copy(),
        ]};

  final List<ProjectAutomationLaneDoc> projectLanes;
  final Map<String, List<AutomationLaneDoc>> trackLanes;
  final Map<String, List<ClipAutomationLaneDoc>> clipLanes;
}

extension AppStateProjects on AppState {
  bool get canUndoLibrary => _libraryUndo.canUndo;

  bool get canRedoLibrary => _libraryUndo.canRedo;

  void _recordLibraryUndo() => _libraryUndo.push(_LibrarySnapshot(project), history.epoch);

  void _restoreLibrarySnapshot(_LibrarySnapshot snapshot) {
    project.libraryFolders = List.of(snapshot.folders);
    project.savedLibrarySearches = Map.of(snapshot.searches);
    for (final module in project.modules) {
      final folder = snapshot.moduleFolders[module.id];
      if (folder != null) module.folderPath = folder;
      final tags = snapshot.moduleTags[module.id];
      if (tags != null) module.tags = List.of(tags);
    }
  }

  // No op touches the library's folders, searches or tags, so another author's ops never make a library step stale.
  bool undoLibraryOperation() {
    final back = _libraryUndo.popUndo();
    if (back == null) return false;
    _libraryUndo.pushRedo(_LibrarySnapshot(project), history.epoch);
    _restoreLibrarySnapshot(back.$1);
    _changed(engine: false);
    return true;
  }

  bool redoLibraryOperation() {
    final next = _libraryUndo.popRedo();
    if (next == null) return false;
    _libraryUndo.push(_LibrarySnapshot(project), history.epoch, clearRedo: false);
    _restoreLibrarySnapshot(next.$1);
    _changed(engine: false);
    return true;
  }
  String _snapshot({bool reuse = false}) {
    final c = _encoded;
    if (reuse && c != null && c.gen == _docGen && identical(c.project, project)) return c.text;
    final text = jsonEncode(project.toJson());
    _encoded = (gen: _docGen, project: project, text: text);
    return text;
  }

  /// The inverses of ops just applied ([ProjectOps]): the undo history keeps them for the burst they are in, and
  /// an automation step being gathered keeps those of lane edits.
  void recordUndo(List<ProjectOp> inverses) {
    if (_restoring || inverses.isEmpty) return;
    if (!starting) history.record(inverses);
    final capture = _automationCapture;
    if (capture == null) return;
    for (final op in inverses.reversed) {
      if (!_isLaneOp(op)) continue;
      // A later set of the same lane adds nothing: the older inverse, applied after it, puts the points back.
      if (op is ProjectSet) {
        if (!capture.sets.add(op.node)) continue;
      } else {
        capture.sets.clear();
      }
      capture.inverses.insert(0, op);
    }
  }

  /// Whether [op] (an inverse) edits a lane: its points, or the lane itself put back or taken out.
  bool _isLaneOp(ProjectOp op) => switch (op) {
        ProjectSet(:final field) => field == OpField.points,
        ProjectInsert(:final node) =>
          node is AutomationLaneDoc || node is ProjectAutomationLaneDoc || node is ClipAutomationLaneDoc,
        ProjectDelete(:final node) => project.isLane(node),
        ProjectMove() => false,
      };

  /// [ProjectHistory.verifyOps]: the inverses applied to a copy of the project after the burst give the project
  /// before it, text for text (with the project's own stats as they stood then, [stamp]: they change without an
  /// edit). One decode and one encode, on the UI isolate after the burst's pause, so a project over
  /// [verifyMaxChars] of JSON isn't checked: its burst keeps the whole project. Every inverse must apply (each is
  /// valid where it stands). Inserts are checked with a copy of what they put back (the copy must not take the real
  /// object); only an insert or move that puts lanes, links and memberships back ([OpRestore]) goes unchecked, as
  /// it holds real objects of the project. A change outside ops in a burst makes it whole anyway
  /// ([changedOutsideOps]).
  bool _verifyOpStep(List<ProjectOp> inverses, String before, String after, Object? stamp) {
    final checked = <ProjectOp>[];
    for (final op in inverses) {
      final copy = detachedOp(op);
      if (copy == null) return true;  // an inverse holding the project's own lanes and links: not checked
      checked.add(copy);
    }
    if (after.length > AppState.verifyMaxChars) return false;
    final copy = ProjectDoc.fromJson(jsonDecode(after) as Map<String, dynamic>);
    if (stamp case (final int spent, final DateTime? exported)) {
      copy
        ..timeSpentSeconds = spent
        ..lastExport = exported;
    }
    for (final op in checked) {
      if (copy.applyOp(op) == null) return false;  // an inverse that names nothing where it is applied
    }
    return jsonEncode(copy.toJson()) == before;
  }

  /// The project changed outside ops and saves later, or never as an edit (a modulator's knob mid-drag, a C++
  /// knob, a native effect's running state stored at a flush): the undo burst it falls in keeps the whole project,
  /// so the change is undone with it.
  void changedOutsideOps() {
    if (starting || _restoring) return;
    history.changedOutsideOps();
  }

  void _recordHistory({bool byOps = false}) {
    if (_restoring) return;
    if (!byOps) _automationCapture?.coarse = true;  // an automation step being gathered keeps every lane
    if (starting) return;
    EasterEggs.instance.streakBroken();
    final could = (history.canUndo, history.canRedo);
    history.begin(coarse: !byOps);
    // Drags save without notifying (so they stay light); the transport's buttons still need to see a flip.
    if ((history.canUndo, history.canRedo) != could) notifyListeners();
    _historyTimer?.cancel();
    if (_historyHeld) return; // a take of automation writing: it settles when the take ends
    _historyTimer = Timer(const Duration(milliseconds: 600), () {
      final was = (history.canUndo, history.canRedo);
      history.settle(_snapshot(reuse: true));
      if ((history.canUndo, history.canRedo) != was) notifyListeners();
    });
  }

  bool get canUndo => history.canUndo;
  bool get canRedo => history.canRedo;

  bool get _historyHeld => _historyHolds > 0;

  /// Goes back one step of project edits (the transport's undo, Ctrl+Z outside an editor with its own).
  bool undo() {
    _historyTimer?.cancel();
    final done = _historyMoved(history.undoStep(_snapshot(), _applyHistoryOps), RevisionLog.undo);
    if (done) EasterEggs.instance.undone();
    return done;
  }

  bool redo() {
    EasterEggs.instance.streakBroken();
    _historyTimer?.cancel();
    return _historyMoved(history.redoStep(_snapshot(), _applyHistoryOps), RevisionLog.redo);
  }

  /// A revision of the open project in its log ([ProjectStorage.appendRevision]): every settled burst of edits,
  /// undo, redo, restore and other author's ops, with the project as it now stands ([current], its JSON), so a crash
  /// before the next save loses nothing. Activity makes an automatic checkpoint every
  /// [RevisionLog.autoCheckpointEvery].
  void _logRevision(String current, {String? kind}) {
    final storage = _storage;
    if (storage == null || starting || !mayKeepProject) return;
    final (k, label) = kind != null ? (kind, null) : (_nextRevision ?? (RevisionLog.edit, null));
    _nextRevision = null;
    final now = _wallClock();
    final seq = storage.appendRevision(project.id, current, kind: k, author: revisionAuthor, label: label, at: now);
    final last = _lastCheckpoint;
    if (last != null && now.difference(last) < RevisionLog.autoCheckpointEvery) return;
    _lastCheckpoint = now;
    final previous = _checkpointing ?? Future<void>.value();
    final doc = project;
    late final Future<void> mine;
    mine = previous
        .then((_) => storage.createRestorePoint(doc,
            keep: settings.restorePointsKept, kind: CheckpointKind.auto, author: revisionAuthor, json: current, now: now,
            seq: seq))
        .then<void>((_) {}, onError: (Object _) {})
        // Once written it is forgotten, so a later flush never waits on a future from another zone.
        .whenComplete(() {
          if (identical(_checkpointing, mine)) _checkpointing = null;
        });
    _checkpointing = mine;
  }

  /// Ops another author made (live collaboration; nothing sends them yet): applied as an edit of the project, but
  /// no step of this user's history. This user's open burst settles first; their own steps from before then skip
  /// what these changed (history.dart). Returns the inverses of the ops that applied.
  ///
  /// While the history is held (an automation take, a preset preview) they wait, and apply when the last hold ends,
  /// so the take stays one step of this user's; they return nothing then.
  List<ProjectOp> applyForeignOps(Iterable<ProjectOp> ops) {
    if (_historyHeld) {
      _foreignWaiting.addAll(ops);
      return const [];
    }
    _historyTimer?.cancel();
    if (!starting) history.settle(_snapshot(reuse: true));
    final applied = <ProjectOp>[];
    _restoring = true;  // no undo burst, no recorded inverses
    try {
      applied.addAll(applyAll(ops));
    } finally {
      _restoring = false;
    }
    if (!starting) {
      history.foreign(applied.reversed, _snapshot(), parentOf: project.opParent);
      if (applied.isNotEmpty) _logRevision(_snapshot(reuse: true), kind: RevisionLog.remote);
    }
    notifyListeners();
    return applied;
  }

  bool _historyMoved(HistoryMove? move, String kind) {
    final moved = switch (move) {
      null => false,
      HistoryRestore(:final text) => _restore(text),
      HistoryApplied() => true,
    };
    if (moved) _logRevision(_snapshot(reuse: true), kind: kind);
    return moved;
  }

  /// An op step of the history, applied as one edit, then loaded as a whole-project undo loads its snapshot: the
  /// project's objects are new, as screens holding them have always seen after an undo.
  ({List<ProjectOp> inverses, String current}) _applyHistoryOps(List<ProjectOp> ops) {
    _restoring = true;
    final List<ProjectOp> inverses;
    try {
      inverses = applyAll(ops, finish: false);  // [_restore] syncs, saves and redraws once
    } finally {
      _restoring = false;
    }
    final current = _snapshot();
    _keptAfterRestore = null;
    if (inverses.isNotEmpty) _restore(current);
    // Bookkeeping put back on the project after the ops (content ids, relinks) is where the history stands.
    final now = _keptAfterRestore ?? current;
    _keptAfterRestore = null;
    return (inverses: inverses, current: now);
  }

  bool _restore(String snapshot) {
    _restoring = true;
    try {
      // The project's own stats (time spent, the last export) are not edits: an undo keeps them.
      final spent = project.timeSpentSeconds, exported = project.lastExport;
      project = ProjectDoc.fromJson(jsonDecode(snapshot) as Map<String, dynamic>)
        ..timeSpentSeconds = spent
        ..lastExport = exported;
      // Content ids and files found by their content are no edits: no undo takes them away (G8).
      final kept = _reapplyBookkeeping();
      _afterHistoryMove();
      if (kept) {
        final now = _snapshot();
        history.rebase(now, force: true);
        _keptAfterRestore = now;
      }
    } finally {
      _restoring = false;
    }
    return true;
  }

  /// After an undo or redo: the screens' state follows the project, which is sent, saved and redrawn.
  void _afterHistoryMove() {
    // The other undo stacks and the last good Run sources describe the project before the undo.
    _lastGoodRunSources.clear();
    _libraryUndo.clear();
    _automationUndo.clear();
    masterValueTick.value++;
    // Ticks of modules and layers the undo removed are dropped (left to their widgets, which go with them).
    _moduleValueTicks.removeWhere((id, _) => project.module(id) == null);
    _layerValueTicks.removeWhere((id, _) => id != masterLayerId && project.layers.every((l) => l.id != id));
    for (final n in _moduleValueTicks.values) { n.value++; }
    for (final n in _layerValueTicks.values) { n.value++; }
    timeSelectionStart = timeSelectionEnd = timeSelectionAnchor = null;
    previewOnly = false;
    if (project.layers.every((l) => l.id != selectedLayerId)) selectedLayerId = null;
    if (project.module(selectedModuleId) == null) {
      selectedModuleId = project.modules.isEmpty ? null : project.modules.first.id;
    }
    selectedClipId = null;
    selectedClipIds.clear();
    _changed();
  }

  Future<void> flush() async {
    _saveTimer?.cancel();
    if (starting) return; // the placeholder before the first project opens is never saved
    if (!mayKeepProject) return; // a session-only copy is never written (collab/rights.dart)
    // Native effects' running state (save_state) goes into the project, so a reload or an export starts from it.
    final e = engine;
    if (e != null) {
      if (project.storeComponentStates(e.componentStates, keep: keepAssetIds)) changedOutsideOps();
      _docGen++;
    }
    _foldTimeSpent();
    final storage = _storage;
    if (storage != null) {
      await storage.save(project, json: _snapshot());
      await _checkpointing;
      await storage.revisionsWritten();
    }
  }

  /// Adds the time counted since the last save to the project (whole seconds; the rest keeps counting).
  void _foldTimeSpent() {
    final whole = _spent.elapsed.inSeconds;
    if (whole <= 0) return;
    project.timeSpentSeconds += whole;
    _spent.reset();
    _docGen++;
  }

  /// An export of project [projectId] finished: the card in Files shows it as the last export.
  void noteExported(String projectId, {DateTime? at}) {
    if (project.id != projectId) return;
    project.lastExport = (at ?? DateTime.now()).toUtc();
    _docGen++;
    _save();
  }

  Future<bool> createRestorePoint() async {
    final storage = _storage;
    if (storage == null || starting || !mayKeepProject) return false;
    await flush();
    await storage.createRestorePoint(project, keep: settings.restorePointsKept, author: revisionAuthor);
    _lastCheckpoint = _wallClock();
    return true;
  }

  Future<List<RestorePointSummary>> listRestorePoints() async =>
      await _storage?.listRestorePoints(project.id) ?? const [];

  /// A restore point of every saved project, the open one saved first (before installing an older C.A.W). Returns
  /// how many were made. They live in the app's own storage: an Android uninstall deletes them too.
  Future<int> backUpAllProjects() async {
    final storage = _storage;
    if (storage == null) return 0;
    await flush();
    var made = 0;
    for (final summary in await listProjects()) {
      try {
        final doc = await storage.load(summary.id);
        if (doc == null) continue;
        await storage.createRestorePoint(doc,
            keep: settings.restorePointsKept, kind: CheckpointKind.preUpdate, author: revisionAuthor);
        made++;
      } catch (_) {
        // A project this version can't read (damaged, or from a newer version) is left as it is.
      }
    }
    return made;
  }

  /// Brings the open project back to restore point [restorePointId] as a new change: a checkpoint of where it
  /// stands is made first, then the restore is one step of the undo history (so it can be undone like any edit) and
  /// one revision of the log; nothing before it is removed.
  Future<bool> restoreProjectVersion(String restorePointId) async {
    final storage = _storage;
    if (storage == null || starting || !mayKeepProject) return false;
    final snapshot = await storage.loadRestorePoint(project.id, restorePointId);
    if (snapshot == null) return false;
    await flush();
    await storage.createRestorePoint(project,
        keep: settings.restorePointsKept, kind: CheckpointKind.preRestore, author: revisionAuthor);
    _lastCheckpoint = _wallClock();
    // The open burst ends as its own step; the restore is the next.
    _historyTimer?.cancel();
    history.settle(_snapshot(reuse: true));
    // The project's own stats (time spent, the last export) are not edits: a restore keeps them, as an undo does.
    snapshot
      ..timeSpentSeconds = project.timeSpentSeconds
      ..lastExport = project.lastExport;
    // Opened as a project is: a checkpoint is a project file, maybe from an older version or naming a stale handle.
    _normalizeOpened(snapshot);
    // A restore brings the open branch back to that state: it stays on its branch (project_branches.dart).
    snapshot.branch = project.branch;
    _nextRevision = (RevisionLog.restore, restorePointId);
    project = snapshot;
    // Content ids and files found by their content are no edits (G8): the restore keeps them, so its step and its
    // revision hold them.
    _reapplyBookkeeping();
    _afterHistoryMove();  // a whole-project edit: sent, saved and redrawn, its burst open
    endUndoStep();
    _nextRevision = null;
    await flush();
    unawaited(checkMissingFiles().catchError((Object _) {}));
    return true;
  }


  void _changed({bool engine = true}) {
    if (engine) _sync();
    _save();
    notifyListeners();
  }

  /// Starts one step of the automation screen's own undo: the lane edits until [endAutomationGesture] undo as one.
  void beginAutomationGesture() {
    if (_automationGestureOpen) return;
    _automationCapture = _AutomationCapture(_AutomationSnapshot(project), history.epoch);
    _automationGestureOpen = true;
  }

  /// Ends the step [beginAutomationGesture] started: its lane ops' inverses, or every lane as it stood when an edit
  /// no op covers was in it. A gesture that changed nothing adds no step.
  void endAutomationGesture() {
    if (!_automationGestureOpen) return;
    _automationGestureOpen = false;
    final capture = _automationCapture;
    _automationCapture = null;
    if (capture == null) return;
    if (capture.coarse) {
      _automationUndo.push(capture.before, capture.epoch);
    } else if (capture.inverses.isNotEmpty) {
      _automationUndo.push(_AutomationOps(List.of(capture.inverses)), capture.epoch);
    } else {
      return;
    }
    notifyListeners();  // the automation screen's undo button
  }

  /// [edit] as one step of the automation screen's own undo, unless a gesture already gathers it.
  void _automationEdit(void Function() edit) {
    if (_automationGestureOpen) return edit();
    beginAutomationGesture();
    try {
      edit();
    } finally {
      endAutomationGesture();
    }
  }

  void _restoreAutomationSnapshot(_AutomationSnapshot snapshot) {
    project.automation = snapshot.projectLanes;
    for (final layer in project.layers) {
      layer.automation = snapshot.trackLanes[layer.id] ?? [];
      for (final clip in layer.clips) {
        if (snapshot.clipLanes[clip.id] case final lanes?) clip.automation = [for (final lane in lanes) lane.copy()];
      }
    }
  }

  bool get canUndoAutomation => _automationUndo.canUndo;
  bool get canRedoAutomation => _automationUndo.canRedo;

  bool undoAutomation() => _moveAutomation(back: true);

  bool redoAutomation() => _moveAutomation(back: false);

  /// One step of the automation screen's own undo. An op step applies its inverses that still apply (another
  /// author's change of the same lane since skips them, as the project's undo does); a whole-lanes step with another
  /// author's ops after it is skipped (it would drop their lane edits too).
  bool _moveAutomation({required bool back}) {
    endAutomationGesture();
    while (true) {
      final entry = back ? _automationUndo.popUndo() : _automationUndo.popRedo();
      if (entry == null) return false;
      final (step, epoch) = entry;
      final _AutomationStep other;
      switch (step) {
        case _AutomationSnapshot():
          if (history.foreignSince(epoch)) continue;
          other = _AutomationSnapshot(project);
          _restoreAutomationSnapshot(step);
          _changed();
        case _AutomationOps(:final ops):
          final valid = [for (final op in ops) if (history.stillApplies(op, epoch)) op];
          if (valid.isEmpty) continue;
          final inverses = applyAll(valid);
          if (inverses.isEmpty) continue;
          other = _AutomationOps(inverses);
      }
      if (back) {
        _automationUndo.pushRedo(other, history.epoch);
      } else {
        _automationUndo.push(other, history.epoch, clearRedo: false);
      }
      return true;
    }
  }

  /// Saves the music video's setup and shots ([ProjectDoc.musicVideo]) with the project; nothing the engine plays.
  void setMusicVideo(Map<String, dynamic> json) {
    project.musicVideo = json;
    _changed(engine: false);
  }

  Future<List<ProjectSummary>> listProjects() async => await _storage?.list() ?? const [];

  /// Looks for the open project's files on this device again ([missingFiles]).
  Future<void> checkMissingFiles() async {
    final opened = project;
    final missing = await findMissingFiles(opened);
    if (!identical(project, opened) || _disposed) return;
    final before = missingFiles.map((m) => m.key).join('|');
    missingFiles = missing;
    if (missing.map((m) => m.key).join('|') != before) notifyListeners();
  }

  /// Builds (or reuses a build of) and loads the project's C++ effects under the trust rules, then sends the
  /// project again so they play. Runs after the project opens, so the rest of it plays at once. Code from elsewhere
  /// waits in [nativeStatus.needsTrust] for the user's Trust or Block.
  Future<void> prepareNativeComponents() async {
    final manager = nativeComponents;
    if (manager == null || project.cppComponents.isEmpty) return;
    final opened = project;
    final status = await manager.prepare(opened);
    if (!identical(project, opened) || _disposed) return;  // another project opened meanwhile
    nativeStatus = status;
    notifyListeners();
    if (status.loaded.isNotEmpty) await _syncNow();
  }

  /// New project: the template Settings › Projects and export names, else blank (with its tempo and meter).
  Future<void> newProject() async => _switchTo(await _named(newProjectDoc()));

  /// New project from template [t] (a template picked in the project menu's New project…).
  Future<void> newProjectFromTemplate(TemplateDoc t) async => _switchTo(await _named(projectFromTemplate(t)));

  /// [p] with a generated name ("Low Roost") unless Settings › Projects and export turned them off; never a name a
  /// saved project has.
  Future<ProjectDoc> _named(ProjectDoc p) async {
    if (!settings.generatedProjectNames) return p;
    final taken = [for (final s in await listProjects()) s.name, project.name];
    return p..name = generateProjectName(taken);
  }

  Future<void> openProject(String id) async {
    final ProjectDoc? p;
    try {
      p = await _storage?.load(id);
    } on NewerProjectFormat catch (e) {
      openError = e.toString();
      notifyListeners();
      return;
    }
    if (p != null) await _switchTo(p);
  }

  /// Imports a portable project as a new project ID ([id], else a fresh one) so it cannot overwrite an existing saved
  /// project. [prepare] sees the copy before it opens (a package relinks its unpacked files there).
  Future<void> importProject(ProjectDoc imported, {String? id, void Function(ProjectDoc copy)? prepare}) {
    // A new project starts on main: the branches stay with the project they were made in.
    final copy = ProjectDoc.fromJson(imported.toJson()..['id'] = id ?? newId('p')..remove('branch'))
      ..droppedModules = imported.droppedModules;
    prepare?.call(copy);
    return _switchTo(copy);
  }

  /// The project menu's Save a copy: a copy under a new id ([name], else "`<name>` copy"), opened; with [open] false
  /// (an AI's caw_duplicate_project) it is only saved, and the open project stays. Null when it may not be kept.
  Future<ProjectDoc?> duplicateProject({String? name, bool open = true}) async {
    if (!mayKeepProject) return null;
    final copy = ProjectDoc.fromJson(project.toJson()..['id'] = newId('p')..remove('branch'))..created = null;
    copy.name = name ?? '${project.name} copy';
    if (open) {
      await _switchTo(copy);
    } else {
      await flush();
      copy.created = DateTime.now().toUtc();
      await _storage?.save(copy);
    }
    return copy;
  }

  Future<void> deleteProject(String id) async {
    if (id == project.id) _saveTimer?.cancel();
    await _storage?.delete(id);
    if (id == project.id) await _leaveGoneProject();
  }

  /// After the open project was deleted: the newest other one opens (or the default project), and the deleted one
  /// is not saved again on the way out. A newest one in a newer format is left alone; the default opens instead.
  Future<void> _leaveGoneProject() async {
    final rest = await listProjects();
    ProjectDoc? next;
    try {
      next = rest.isEmpty ? null : await _storage?.load(rest.first.id);
    } on NewerProjectFormat {
      next = null;
    }
    await _switchTo(next ?? starterProject(), saveCurrent: false);
  }

  /// Files › Projects' Delete: moves projects [ids] to the library's trash (undoable with [restoreProjects] until the
  /// batch is purged). The open project is saved first and then left as [deleteProject] leaves it.
  Future<TrashBatch?> trashProjects(List<String> ids) async {
    final storage = _storage;
    if (storage == null || ids.isEmpty) return null;
    final open = ids.contains(project.id);
    if (open) {
      endUndoStep();  // its last burst is a revision now, in the log that goes with it, not a moment later
      await flush();
      _saveTimer?.cancel();
    }
    final batch = await storage.library.trash(ids);
    if (open) await _leaveGoneProject();
    savedProjects = await listProjects();
    notifyListeners();
    return batch;
  }

  /// Undo of [trashProjects]: the projects come back (into their folders); the open project stays open.
  Future<int> restoreProjects(TrashBatch batch) async {
    final n = await _storage?.library.restore(batch) ?? 0;
    savedProjects = await listProjects();
    notifyListeners();
    return n;
  }
}

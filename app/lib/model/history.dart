// The project's undo and redo history (UI plan: undo and redo in the transport): op groups, one per burst of edits,
// so a drag or a run of typing undoes in one step; an edit no op covers is a whole-project restore.
import 'dart:convert';

import 'collab/project_ops.dart';
import 'audio_clips.dart' show AudioClipDoc;
import 'clip_automation.dart' show ClipAutomationLaneDoc;
import 'project.dart';
import 'routing.dart' show SendDoc;

/// A pair of capped undo and redo stacks of steps [T], each kept with its epoch: how many other authors' ops had
/// been applied when it was made ([ProjectHistory.foreignSince]). The project's history, the library's and the
/// automation screen's own undo all keep their steps here.
class UndoStack<T> {
  UndoStack({required this.limit, this.maxSize = 0, this.sizeOf});

  /// The most undo steps kept; the oldest go first.
  final int limit;

  /// The most the undo steps may weigh in all ([sizeOf]; 0: no cap). Past it the oldest go, the newest always kept.
  final int maxSize;

  /// What one step weighs (null: nothing; only [limit] counts).
  final int Function(T step)? sizeOf;
  int _size = 0;

  final List<(T, int)> _undo = [], _redo = [];

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  /// The undo steps, oldest first.
  List<T> get undoSteps => List.unmodifiable([for (final e in _undo) e.$1]);

  /// The oldest epoch any step holds (null: no steps).
  int? get oldestEpoch {
    int? low;
    for (final e in [..._undo, ..._redo]) {
      if (low == null || e.$2 < low) low = e.$2;
    }
    return low;
  }

  void clear() {
    _undo.clear();
    _redo.clear();
    _size = 0;
  }

  /// A new undo step; [clearRedo] (a new edit) drops what could be redone.
  void push(T step, int epoch, {bool clearRedo = true}) {
    _undo.add((step, epoch));
    _size += sizeOf?.call(step) ?? 0;
    if (clearRedo) _redo.clear();
    while (_undo.length > limit || (maxSize > 0 && _size > maxSize && _undo.length > 1)) {
      _size -= sizeOf?.call(_undo.removeAt(0).$1) ?? 0;
    }
  }

  void pushRedo(T step, int epoch) => _redo.add((step, epoch));

  (T, int)? peekUndo() => _undo.isEmpty ? null : _undo.last;
  (T, int)? peekRedo() => _redo.isEmpty ? null : _redo.last;

  (T, int)? popUndo() {
    if (_undo.isEmpty) return null;
    final e = _undo.removeLast();
    _size -= sizeOf?.call(e.$1) ?? 0;
    return e;
  }

  (T, int)? popRedo() => _redo.isEmpty ? null : _redo.removeLast();
}

/// One step of the project's history: what takes the project back (or forward) over one burst of edits.
sealed class HistoryStep {
  /// About how much memory it holds, in characters of JSON (the history's cap counts it).
  int get size;
}

/// The whole project as it stood before the step (its JSON): an edit no op covers, as every step was before ops.
final class SnapshotStep extends HistoryStep {
  SnapshotStep(this.text);
  final String text;

  @override
  int get size => text.length;
}

/// The ops that undo the step's edits ([ProjectOps]'s inverses), in the order they are applied.
final class OpStep extends HistoryStep {
  OpStep(this.ops) : size = ops.fold(0, (n, op) => n + _opSize(op));
  final List<ProjectOp> ops;

  @override
  final int size;

  /// A set is small; an insert holds what a delete took (a track, a device and its state), and an insert or move
  /// that puts lanes, links and memberships back holds them ([OpRestore.size]).
  static int _opSize(ProjectOp op) {
    final restore = switch (op) { ProjectInsert(:final restore) || ProjectMove(:final restore) => restore, _ => null };
    var size = 64 + (restore?.size ?? 0);
    if (op is ProjectInsert) {
      try {
        size += jsonEncode(op.toJson()).length;
      } on JsonUnsupportedObjectError {
        size += 4096;
      }
    }
    return size;
  }
}

/// What an undo or redo did: a whole-project [HistoryRestore] for the owner to load, or ops already applied.
sealed class HistoryMove {
  const HistoryMove();
}

final class HistoryRestore extends HistoryMove {
  const HistoryRestore(this.text);
  final String text;
}

final class HistoryApplied extends HistoryMove {
  const HistoryApplied();
}

/// Applies [ops] in order (an undo or redo step), returning the inverses of those that applied, in the order to
/// apply them back, and the project's JSON after.
typedef OpApplier = ({List<ProjectOp> inverses, String current}) Function(List<ProjectOp> ops);

/// The project's undo and redo steps. Plain values with no timers: the owner calls [begin] on every edit (and
/// [record] with the inverses of the ops it applied) and [settle] once the edits have paused, so a burst of edits is
/// one step. A burst made only of ops keeps their inverses ([OpStep]); one with any other edit keeps the project as
/// it stood before ([SnapshotStep]), so every edit stays undoable.
///
/// Live collaboration: ops another author made land through [foreign]. Undo and redo then revert only this user's
/// own ops, skipping any whose target another author changed (or deleted) since, and any whole-project step with
/// another author's ops after it, rather than undoing their work too.
class ProjectHistory {
  ProjectHistory({this.limit = 100, this.maxChars = 48 << 20})
      : _steps = UndoStack(limit: limit, maxSize: maxChars, sizeOf: (s) => s.size);

  /// The most steps kept; the oldest go first.
  final int limit;

  /// The most memory the undo steps keep in all, in characters of JSON (#174): a project carrying large component
  /// states would otherwise hold a hundred copies of them. Past it the oldest steps go, though the newest is kept.
  final int maxChars;

  final UndoStack<HistoryStep> _steps;

  /// The project's JSON at the last settle, undo or redo: a [SnapshotStep]'s "before".
  String? _stable;
  bool _open = false;

  /// The open burst has an edit no op covers: it settles as a [SnapshotStep].
  bool _coarse = false;

  /// The inverses of the ops applied since the last settle, oldest first (a knob's live drag steps land here
  /// before the gesture saves).
  final List<ProjectOp> _pending = [];

  /// The (node, field) of the sets in [_pending] since its last other op: a later set of one adds nothing (the
  /// older inverse, applied after it, puts the value from before the burst back).
  final Set<String> _pendingSets = {};

  /// A check that an op step's inverses take the project from its JSON after the burst back to its JSON before
  /// (AppState's: a change made outside ops, such as a field set directly before a knob's commit, would not be
  /// undone). [stamp] is [stableStamp]'s value when the project stood at `before`. False: the burst keeps the whole
  /// project instead, as every step did before ops.
  bool Function(List<ProjectOp> inverses, String before, String after, Object? stamp)? verifyOps;

  /// What the owner keeps beside the project's JSON each time the history takes it as where the project stands
  /// (AppState: the project's own stats, which change without an edit), handed to [verifyOps].
  Object? Function()? stableStamp;
  Object? _stamp;

  /// How many ops other authors made; each step keeps the count from when it was made (its epoch).
  int _foreign = 0;

  /// When (in [_foreign]) another author last set a node's field, touched a node at all, or added or deleted it.
  final Map<String, int> _fieldTouch = {}, _nodeTouch = {}, _gone = {};

  /// Nodes holding what another author changed (a clip holding the lane they edited, the track holding that clip):
  /// a delete of one would take their work with it.
  final Map<String, int> _inner = {};

  /// True while a burst is open too (once there is a project to go back to): its edit is undoable before it settles.
  bool get canUndo => _steps.canUndo || (_open && _stable != null);
  bool get canRedo => _steps.canRedo;

  /// A burst of edits is open: edited since the last [settle].
  bool get open => _open;

  /// The undo steps, oldest first (read only: a device's own steps, device_history.dart).
  List<HistoryStep> get undoSteps => _steps.undoSteps;

  /// The count of other authors' ops so far: a step made now keeps it as its epoch.
  int get epoch => _foreign;

  /// Whether another author's op landed after [epoch].
  bool foreignSince(int epoch) => _foreign > epoch;

  void _setStable(String text) {
    _stable = text;
    _stamp = stableStamp?.call();
  }

  /// The project changed outside ops with no op to undo it (a modulator's knob mid-drag, a native effect's running
  /// state stored): the burst it falls in keeps the whole project.
  void changedOutsideOps() => _coarse = true;

  /// The project changed by bookkeeping that is no edit (content ids given to its files, a moved file found by its
  /// content; asset_ids.dart) and now stands at [current]: no step and redo is kept. With nothing pending the
  /// history takes [current] as where it stands, so the next step's "before" has the change and an undo keeps it;
  /// with a burst open (or ops or a change outside them pending) the change rides in that burst instead. [force]:
  /// right after an undo or redo, where the project stood at the history's last stable point but for this change.
  void rebase(String current, {bool force = false}) {
    if (_stable == null || (!force && (_open || _coarse || _pending.isNotEmpty))) return;
    _setStable(current);
  }

  /// A new project (or one just opened): no history, and [current] is where it stands.
  void reset(String current) {
    _steps.clear();
    _setStable(current);
    _open = false;
    _coarse = false;
    _takePending();
    _foreign = 0;
    _fieldTouch.clear();
    _nodeTouch.clear();
    _gone.clear();
    _inner.clear();
  }

  /// An edit is happening; the burst stays open until [settle]. [coarse]: an edit no op covers (any edit but one
  /// [record]ed), so the burst keeps the whole project.
  void begin({bool coarse = true}) {
    _open = true;
    if (coarse) _coarse = true;
  }

  /// The inverses of ops just applied ([ProjectOps.applyAll]'s, in the order to apply them back).
  void record(List<ProjectOp> inverses) {
    if (_coarse) return;  // the burst keeps the whole project anyway
    for (final op in inverses.reversed) {
      if (op is ProjectSet) {
        if (!_pendingSets.add('${op.node}\u0000${op.field}')) continue;
      } else {
        _pendingSets.clear();
      }
      _pending.add(op);
    }
  }

  /// The burst is over and the project now stands at [current]. A burst that changed nothing (a save with no edit,
  /// such as Run on unedited code) adds no step and keeps redo; one that changed something records how to go back,
  /// and clears redo.
  void settle(String current) {
    _open = false;
    final coarse = _coarse;
    _coarse = false;
    final ops = _takePending();
    final before = _stable, stamp = _stamp;
    _setStable(current);
    if (before == null || before == current) return;
    final whole = coarse || ops.isEmpty || !(verifyOps?.call(ops, before, current, stamp) ?? true);
    _steps.push(whole ? SnapshotStep(before) : OpStep(ops), _foreign);
    onStep?.call(current);
  }

  /// Called with the project's JSON each time a settle records a step (the revision log keeps each as a revision).
  void Function(String current)? onStep;

  /// The snapshot to go back to, given the project now stands at [current]; null when there is none. For a history
  /// of whole-project steps only (an op step needs [undoStep]).
  String? undo(String current) => switch (_go(true, current, null)) {
        HistoryRestore(:final text) => text,
        _ => null,
      };

  /// The snapshot to go forward to; null when there is none.
  String? redo(String current) => switch (_go(false, current, null)) {
        HistoryRestore(:final text) => text,
        _ => null,
      };

  /// Goes back one step, given the project now stands at [current]: an op step is applied through [apply], a
  /// whole-project one is returned to load. Steps that no longer apply are skipped; null when none is left.
  HistoryMove? undoStep(String current, OpApplier apply) => _go(true, current, apply);

  /// Goes forward one step, as [undoStep].
  HistoryMove? redoStep(String current, OpApplier apply) => _go(false, current, apply);

  /// Ops another author made were applied, and the project now stands at [current]. Settle this user's open burst
  /// first (before they are applied), so it holds only this user's edits.
  ///
  /// [parentOf] names the node holding a node (a lane's clip or track, a clip's or send's track), in the project as it
  /// now stands: every node holding what they changed is marked too, so this user's delete of it is skipped.
  void foreign(Iterable<ProjectOp> applied, String current, {String? Function(String id)? parentOf}) {
    for (final op in applied) {
      _foreign++;
      final node = _nodeOf(op);
      if (node == null) continue;
      if (parentOf != null) {
        var up = op is ProjectInsert ? op.parent : parentOf(node);
        for (var depth = 0; up != null && depth < 8; depth++) {
          _inner[up] = _foreign;
          up = parentOf(up);
        }
      }
      _nodeTouch[node] = _foreign;
      switch (op) {
        case ProjectSet(:final field):
          _fieldTouch['$node\u0000$field'] = _foreign;
        case ProjectInsert() || ProjectDelete():
          _gone[node] = _foreign;
        case ProjectMove():
      }
    }
    _setStable(current);
    _prune();
  }

  HistoryMove? _go(bool back, String current, OpApplier? apply) {
    if (_open) {
      settle(current);
    } else if (_coarse && (back ? _steps.peekUndo() : _steps.peekRedo())?.$1 is OpStep) {
      // A change outside ops with no burst open: an op step wouldn't take it back (a whole-project step does, as it
      // always did), so it settles as its own step first and nothing is lost.
      settle(current);
    }
    while (true) {
      final top = back ? _steps.peekUndo() : _steps.peekRedo();
      if (top == null) return null;
      if (top.$1 is OpStep && apply == null) throw StateError('an op step needs undoStep or redoStep');
      final entry = back ? _steps.popUndo()! : _steps.popRedo()!;
      final (step, epoch) = entry;
      switch (step) {
        case SnapshotStep(:final text):
          // Another author edited since: loading the project from before would undo their work too.
          if (_foreign > epoch) continue;
          _takePending();  // live edits not yet in a step are in [current], which the other side keeps
          _other(back, SnapshotStep(current));
          _setStable(text);
          return HistoryRestore(text);
        case OpStep(:final ops):
          // Live edits not yet in a step go back first (a whole-project step would take them back too).
          final valid = [..._takePending(), for (final op in ops) if (_applies(op, epoch)) op];
          if (valid.isEmpty) continue;
          final done = apply!(valid);
          _setStable(done.current);
          if (done.inverses.isEmpty) continue;
          _other(back, OpStep(done.inverses));
          return const HistoryApplied();
      }
    }
  }

  void _other(bool back, HistoryStep step) {
    if (back) {
      _steps.pushRedo(step, _foreign);
    } else {
      _steps.push(step, _foreign, clearRedo: false);
    }
  }

  /// Whether this user's [op] (made at [epoch]) still applies: no other author changed what it puts back since (the
  /// automation screen's own undo asks too).
  bool stillApplies(ProjectOp op, int epoch) => _applies(op, epoch);

  bool _applies(ProjectOp op, int epoch) {
    if (_foreign == epoch) return true;
    final node = _nodeOf(op);
    if (node == null) return true;
    bool after(int? at) => at != null && at > epoch;
    if (op is ProjectSet) return !after(_fieldTouch['$node\u0000${op.field}']) && !after(_gone[node]);
    // An insert or move that puts lanes and links back as they were (whole lists) would drop another author's.
    final restore = switch (op) { ProjectInsert(:final restore) || ProjectMove(:final restore) => restore, _ => null };
    if (restore != null && restore.wholeLists) return false;
    if (op is ProjectDelete && after(_inner[node])) return false;
    return !after(_nodeTouch[node]);
  }

  static String? _nodeOf(ProjectOp op) => switch (op) {
        ProjectSet(:final node) || ProjectMove(:final node) || ProjectDelete(:final node) => node,
        ProjectInsert(:final node) => insertedId(node),
      };

  /// The id or uid a [ProjectInsert] puts [node] back under, or null for no node an op names.
  static String? insertedId(Object node) => switch (node) {
        final LayerDoc l => l.id,
        final ComponentUseDoc d => d.uid,
        final ClipDoc c => c.id,
        final AudioClipDoc c => c.id,
        final ModuleDoc m => m.id,
        final SendDoc s => s.uid,
        final AutomationLaneDoc l => l.uid,
        final ProjectAutomationLaneDoc l => l.uid,
        final ClipAutomationLaneDoc l => l.uid,
        _ => null,
      };

  List<ProjectOp> _takePending() {
    final ops = List.of(_pending.reversed);
    _pending.clear();
    _pendingSets.clear();
    return ops;
  }

  /// Forgets other authors' touches older than every step (none of them can be skipped for those any more).
  void _prune() {
    if (_fieldTouch.length + _nodeTouch.length + _gone.length + _inner.length < 4096) return;
    final low = _steps.oldestEpoch ?? _foreign;
    for (final m in [_fieldTouch, _nodeTouch, _gone, _inner]) {
      m.removeWhere((_, at) => at <= low);
    }
  }
}

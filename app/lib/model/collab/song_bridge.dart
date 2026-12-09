// The live session's song in the editor (behind the collaboration flag): hosting from an open project seeds the
// session's tree with it, its sounds declared by content id and sent to the host; joining opens the session's song as
// a session-only copy (its id the session's, so the copy rule holds save and export back). Every edit of the open
// song goes up as tree ops (the edited project as a tree, against the session's tree as the project last stood for
// it, so a change that came down meanwhile stays: tree_diff.dart); other
// members' changes come down as one edit of the open project through the usual project update, no step of this
// user's undo (simple sets as ops in place, anything else as the whole project). A refused edit rolls back: the
// session's view drops it and the project follows. Paths are each device's own: a sound is named on this device by
// where it is here (its own file, the session cache, or a path never made while it is fetched) and in the session by
// the path the tree has. A member never reads a path the session names: it asks the host for every sound the song
// declares (whatever it holds, so the host learns nothing of its files) and declares only files it made in the
// copy's own audio folder. Leaving with the song kept moves the session's fetched sounds into the library. An AI
// connector's edit of the session's song goes up as the AI's own member's ops (agent_sink.dart), never as this user's.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart' show AgentChatLine, AgentIdentity;
import 'package:caw_services/sha256.dart';
import 'package:flutter/foundation.dart';

import '../app_state.dart';
import '../asset_ids.dart';
import '../audio_edit.dart' show AudioEdit, safeAudioName;
import '../project.dart';
import '../project_dependencies.dart';
import '../project_package.dart' show ProjectPackaging;
import 'agent_sink.dart';
import 'assets.dart';
import 'link.dart';
import 'project_ops.dart';
import 'project_tree.dart';
import 'session.dart';
import 'tree_diff.dart';

/// Project fields that stay each device's own: the project's id, its stats and the app that saved it.
const _localRootFields = {'id', 'created', 'time_spent_s', 'last_export', 'saved_with'};

/// Kinds whose node keeps the project's own id in its `id` field (project_tree.dart).
const _idKinds = {'track', 'clip', 'audio_clip', 'pattern'};

class SongBridge extends ChangeNotifier implements AgentSessionSink {
  SongBridge(this.state, this.session, {this.pushDelay = const Duration(milliseconds: 40)});

  final AppState state;
  final CollabSession session;

  /// How long edits gather before they go up (a drag's steps go as one).
  final Duration pushDelay;

  /// Why this device's last edit didn't reach the session (the host refused it, or it is over the session's
  /// limits); it was rolled back. Cleared by the next session.
  String? refusal;

  SongLink? get _link => switch (session.link) {
        final SongLink l => l,
        _ => null,
      };

  StreamSubscription<Change?>? _sub;
  SyncClient? _client;
  String? _sessionId;
  bool _opening = false, _dirty = false, _applying = false, _paused = false, _attached = false;
  Timer? _pushTimer, _pullTimer;

  // The session's tree as the open project last stood for it (after a pull or a push; null: the view). A push sends
  // what the project has beyond it, never the difference from the view, so a change that came down meanwhile (not
  // pulled yet) is never undone by this device's edit.
  CollabTree? _base;

  // This device's path of each sound by the session's, and back (only those that differ).
  Map<String, String> _toShared = {};
  Map<String, String> _toLocal = {};

  // The paths standing for sounds not here yet: the session's path and content id of each.
  final _missing = <String, ({String shared, String? id})>{};
  final _declaring = <String>{};
  // The content ids the session's song names (a member asks for every one).
  final _songIds = <String>{};
  // On the host: the paths its own project brought or its own edits added (only those are its files to share).
  final _hostOwn = <String>{};
  // Flock and Sampler states as the session has them, by device uid, where this device plays them as Dart writes
  // them ([pathStateAsDartWrites]); and the state it plays, to tell an edit of its own from the session's.
  Map<String, String?> _stateShared = {}, _stateLocal = {};
  final _uploads = <String, String>{};

  /// Whether the open project is the session's song and goes both ways.
  bool get bridging => _client != null && !_paused && state.project.id == session.sessionProjectId;

  /// Whether the open song and the session's view hold the same project, nothing waiting either way.
  bool get inSync {
    final c = _client;
    if (c == null || !c.hasState || !bridging || _dirty || _pushTimer != null || _pullTimer != null) return false;
    try {
      return treeDiff(c.view, _shared(state.project, c.view)).isEmpty;
    } on Object {
      return false;
    }
  }

  void attach() {
    if (_attached) return;
    _attached = true;
    session.addListener(_onSession);
    state.addListener(_onState);
    state.onProjectEdit = _edited;
    state.agentSessionSink = this;
    session.onKeep = _keep;
    _sub = _link?.songChanges.listen(_onSong);
    _onSession();
  }

  @override
  void dispose() {
    if (_attached) {
      session.removeListener(_onSession);
      state.removeListener(_onState);
      if (state.onProjectEdit == _edited) state.onProjectEdit = null;
      if (identical(state.agentSessionSink, this)) state.agentSessionSink = null;
      if (session.onKeep == _keep) session.onKeep = null;
      unawaited(_sub?.cancel());
    }
    _stop();
    super.dispose();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Starting and stopping

  void _onSession() {
    final c = _link?.songClient;
    if (c == null) {
      if (_client != null) _stop();
      return;
    }
    if (!identical(c, _client) && !_opening) unawaited(_start(c));
  }

  void _onSong(Change? change) {
    if (change != null) _noteRefusal(change);
    if (_client == null) {
      _onSession();
      return;
    }
    _schedulePull();
  }

  /// The open project changed hands: leaving the session's song pauses the bridge; coming back to it catches up.
  void _onState() {
    if (_client == null) return;
    final on = state.project.id == session.sessionProjectId;
    if (!on && !_paused) {
      _paused = true;
      _pushTimer?.cancel();
      _pushTimer = null;
      _dirty = false;
    } else if (on && _paused) {
      _paused = false;
      _schedulePull();
    }
  }

  static bool _hasSong(CollabTree t) => t.node(rootId)?.fields.containsKey('id') ?? false;

  Future<void> _start(SyncClient c) async {
    if (!c.hasState) return;
    _sessionId = _link?.songSessionId;
    _toShared = {};
    _toLocal = {};
    _missing.clear();
    _declaring.clear();
    _uploads.clear();
    refusal = null;
    _paused = false;
    _base = null;
    if (session.isHosting) {
      // The open project seeds the session: everything it holds goes up as ops, its sounds declared.
      _client = c;
      session.sessionProjectId = state.project.id;
      _hostOwn
        ..clear()
        ..addAll([for (final r in projectAssetRefs(state.project)) r.path]);
      if (_hasSong(c.view)) {
        _schedulePull();
      } else {
        _dirty = true;
        _push();
      }
      notifyListeners();
      return;
    }
    if (!_hasSong(c.view)) return;  // the host's seed hasn't come yet
    _opening = true;
    try {
      final id = newId('p');
      // Its paths are the host's: nothing of opening a file reads them, from before they are first looked at.
      state.foreignSongId = id;
      final doc = ProjectTree.fromTree(c.view, id: id)
        ..created = null
        ..timeSpentSeconds = 0
        ..lastExport = null;
      _localize(doc);
      // The copy rule holds from the moment the copy opens: its id is the session's before it is open.
      session.sessionProjectId = id;
      await state.openSessionSong(doc);
      if (!identical(_link?.songClient, c)) {
        // The session ended while the copy opened: a copy this device may not keep goes now.
        if (session.lastKept == false && state.project.id == id) {
          session.sessionProjectId = id;
          try {
            await state.dropSessionCopy();
          } finally {
            session.sessionProjectId = null;
          }
        }
        return;
      }
      _client = c;
      notifyListeners();
      _schedulePull();
    } on Object catch (e) {
      // A tree the project reader refuses (a seed still arriving): tried again at the next change.
      debugPrint('Session song not opened yet: $e');
    } finally {
      _opening = false;
    }
  }

  void _stop() {
    _pushTimer?.cancel();
    _pullTimer?.cancel();
    _pushTimer = _pullTimer = null;
    _client = null;
    _dirty = false;
    _paused = false;
    _base = null;
    _agentEdits.clear();
    state.foreignSongId = null;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // This device's edits up

  void _edited() {
    if (_applying || !bridging) return;
    _dirty = true;
    _pushTimer ??= Timer(pushDelay, () {
      _pushTimer = null;
      _push();
    });
  }

  /// Sends what the open project has that the session's view doesn't, and declares its new sounds.
  void _push() {
    final c = _client;
    _pushTimer?.cancel();
    _pushTimer = null;
    if (c == null || !c.hasState || !bridging) return;
    _dirty = false;
    if (session.isHosting) {
      // What the host's project names that the session didn't give it came from its own edits.
      for (final r in projectAssetRefs(state.project)) {
        if (!_toShared.containsKey(r.path) && !_missing.containsKey(r.path)) _hostOwn.add(r.path);
      }
    }
    final CollabTree want;
    try {
      want = _shared(state.project, c.view);
    } on Object {
      _refused('This change is over the session\'s limits.');
      _schedulePull();
      return;
    }
    final from = _base ?? c.view;
    _base = want;
    for (final op in treeDiff(from, want, author: c.member)) {
      try {
        c.edit(op);
      } on OpRejected catch (e) {
        // A change that came down meanwhile took its node (deleted it, filled its place): it wins, and the pull
        // that follows rolls this one back in the project.
        if (_conflicts.contains(e.reason)) {
          _schedulePull();
          continue;
        }
        _refused('This change is over the session\'s limits.');
        _schedulePull();
        break;
      } on ClientFull {
        _refused('Too many changes are waiting for the host.');
        _schedulePull();
        break;
      }
    }
    _declareSounds(c);
  }

  /// Why the view refuses an op when a change that came down meanwhile got there first.
  static const _conflicts = {
    OpRejected.unknownNode, OpRejected.targetDeleted, OpRejected.duplicateNode, OpRejected.notDeleted, OpRejected.occupied,
    OpRejected.cycle,
  };

  /// [p] as the session's tree: its sounds named by the session's paths, its own fields as the session has them.
  CollabTree _shared(ProjectDoc p, CollabTree view) {
    var doc = p;
    if (_toShared.isNotEmpty || _stateShared.isNotEmpty) {
      doc = ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      for (final MapEntry(key: local, value: shared) in _toShared.entries) {
        relinkProjectPath(doc, local, shared, keepId: true);
      }
      _sharedStates(doc);
    }
    final t = ProjectTree.toTree(doc);
    if (_hasSong(view)) {
      final root = view.node(rootId)!.fields, mine = t.node(rootId)!.fields;
      for (final f in _localRootFields) {
        if (canonicalJson(root[f]) == canonicalJson(mine[f])) continue;
        t.apply(SetOp(node: rootId, field: f, value: root[f], author: 'local', clientSeq: 0, baseSeq: 0));
      }
    }
    return t;
  }

  void _refused(String why) {
    refusal = why;
    notifyListeners();
  }

  /// A change the host refused: a refusal for want of permission comes back as a draft, which is dropped (with
  /// every draft after it) so the project rolls back; any other refusal has already left the view.
  void _noteRefusal(Change change) {
    final reason = change.reason;
    if (reason == null || reason == Change.discarded) return;
    if (change.status == ChangeStatus.draft && reason == HostReject.permission) {
      _refused('You don\'t have the right to change that in this session.');
      _client?.discardDrafts();
    } else if (change.status == ChangeStatus.rejected) {
      _refused(switch (reason) {
        HostReject.permission => 'You don\'t have the right to change that in this session.',
        HostReject.locked => 'Someone else is editing that right now.',
        _ => 'The host didn\'t take that change.',
      });
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // AI members' edits up (agent_sink.dart)

  @override
  bool get takesAgentEdits => bridging;

  @override
  AgentMembers? get agents => switch (session.link) {
        final AgentLink l => l.songAgents,
        _ => null,
      };

  final _agentEdits = <SessionAgentEdit>[];

  /// The most AI edits remembered per session (the oldest go first).
  static const maxAgentEdits = 200;

  @override
  List<SessionAgentEdit> get agentEdits => List.unmodifiable(_agentEdits);

  @override
  Future<LocalAgent?> bringAgent(AgentIdentity agent, {List<Grant>? grants}) async {
    final a = agents, c = _client;
    if (a == null || c == null || !c.hostSupportsAgents) return null;
    return a.bring(agent.id, agent.name, grants: grants);
  }

  @override
  void dropAgent(AgentIdentity agent) => agents?.leave(agent.id);

  /// [agent] as a member of the session, joined; else it is brought in (its join's failure, a name that cleans to
  /// nothing say, is caught here and shows on its next try) and [StateError] says to try again, or why not.
  LocalAgent _joinedAgent(AgentMembers a, AgentIdentity agent) {
    final me = a.mine[agent.id];
    if (me != null && me.status == AgentStatus.joined) return me;
    if (me?.status == AgentStatus.refused) throw StateError('The host refused the AI as a member: ${me!.message ?? me.reason}');
    unawaited(a.bring(agent.id, agent.name, grants: me?.grants).then<void>((_) {}, onError: (Object e) {
      debugPrint('The AI could not join the session: $e');
    }));
    throw StateError('The AI is joining the session as its own member: try again in a moment');
  }

  @override
  String? agentChatRefusal(AgentIdentity agent) {
    final l = session.link, id = agents?.mine[agent.id]?.id;
    return l is ChatLink && id != null ? (l as ChatLink).agentChatProblem(id) : null;
  }

  @override
  List<AgentChatLine>? agentChat(AgentIdentity agent) {
    if (!bridging || !session.hasChat) return null;
    final mine = agents?.mine[agent.id]?.id;
    return [
      for (final e in session.chat)
        AgentChatLine(id: e.id, from: e.member, label: session.chatSender(e).label, text: e.text, at: e.at, mine: e.member == mine),
    ];
  }

  @override
  void sendAgentChat(String text, AgentIdentity agent) {
    final l = session.link, a = agents, c = _client;
    if (!bridging || l is! ChatLink || a == null || c == null) throw StateError('No live session is open to chat in');
    if (!c.hostSupportsChat) throw StateError('The session\'s host runs an older C.A.W without chat');
    final me = _joinedAgent(a, agent);
    final why = (l as ChatLink).sendChat(text, as: me.id);
    if (why != null) throw StateError(why);
  }

  @override
  void pushAgentEdit(ProjectDoc next, AgentIdentity agent) {
    final c = _client, a = agents;
    if (c == null || !c.hasState || !bridging || a == null) throw StateError('The live session can\'t take this edit now');
    if (!c.hostSupportsAgents) {
      throw StateError('The session\'s host runs an older C.A.W that can\'t take AI members: the edit was not sent');
    }
    final me = _joinedAgent(a, agent);
    // This user's own edits go up first, as theirs, so none of them rides in the AI's.
    if (_dirty || _pushTimer != null) _push();
    // The AI's edit is what [next] has beyond the open project it was made on, not beyond the view: a change that
    // came down and isn't in the project yet stays.
    final CollabTree base, want;
    try {
      base = _shared(state.project, c.view);
      want = _shared(next, c.view);
    } on Object {
      throw StateError('This change is over the session\'s limits');
    }
    final ops = treeDiff(base, want, author: me.id);
    // All of it or none: a change that came down meanwhile may have taken a node it edits.
    try {
      c.view.trial(ops);
    } on OpRejected catch (e) {
      throw StateError('The session changed what the edit touches: ${e.message}');
    }
    final made = <int>[];
    for (final op in ops) {
      try {
        made.add(c.edit(op, as: me.id).id);
      } on OpRejected catch (e) {
        throw StateError('The session refused part of the edit: ${e.message}');
      } on ClientFull {
        throw StateError('Too many changes are waiting for the host');
      }
    }
    if (made.isEmpty) return;
    _agentEdits.add(SessionAgentEdit(agent, me.id, made));
    if (_agentEdits.length > maxAgentEdits) _agentEdits.removeAt(0);
    // The open project follows the session's view now, as the AI's change (no step of this user's undo), so the
    // connector's next read sees it.
    _pullTimer?.cancel();
    _pullTimer = null;
    _pull();
  }

  @override
  Future<UndoOutcome> undoAgentEdit(SessionAgentEdit edit, {bool asAgent = false}) async {
    final a = agents, c = _client;
    if (a == null || c == null) return const UndoOutcome(done: false, reason: UndoAnswer.invalid, message: 'Not in a session.');
    final seqs = <int>[];
    for (final id in edit.changes) {
      final s = c.change(id)?.seq;
      if (s == null) {
        return const UndoOutcome(done: false, reason: UndoAnswer.invalid, message: 'The host hasn\'t confirmed all of that edit yet.');
      }
      seqs.add(s);
    }
    final out = await a.undo(author: edit.agentId, seqs: seqs, asAgent: asAgent ? edit.agentId : null);
    if (out.done) edit.undone = true;
    return out;
  }

  @override
  Future<UndoOutcome> undoByAuthor(String author, List<int> seqs) async {
    final a = agents;
    if (a == null) return const UndoOutcome(done: false, reason: UndoAnswer.invalid, message: 'Not in a session.');
    return a.undo(author: author, seqs: seqs);
  }

  // ---------------------------------------------------------------------------------------------------------------
  // The session's changes down

  void _schedulePull() => _pullTimer ??= Timer(Duration.zero, _pull);

  void _pull() {
    _pullTimer = null;
    final c = _client;
    if (c == null || !c.hasState || !bridging || _opening) return;
    if (state.sessionSongWaits) {
      _pullTimer = Timer(const Duration(milliseconds: 200), _pull);
      return;
    }
    if (_dirty) _push();  // this device's own edits first, so they are in the view
    final view = c.view;
    try {
      final local = _shared(state.project, view);
      final remote = treeDiff(local, view, author: 'session');
      _base = local;
      if (remote.isNotEmpty) {
        _applying = true;
        try {
          ProjectDoc? read;
          // The session's song as a project of this device's, read once when an op needs its objects.
          ProjectDoc next() => read ??= () {
                final doc = ProjectTree.fromTree(view, local: state.project, id: state.project.id);
                _localize(doc);
                return doc;
              }();
          final sets = _quickOps(remote, local, view);
          final quick = sets ?? _partOps(remote, local, view, next);
          // Every op landed: the project is the view (beyond simple sets, checked against it); else the whole
          // project.
          var landed = quick != null && state.applyForeignOps(quick).length == quick.length;
          CollabTree? after;
          if (landed && sets == null) {
            after = _shared(state.project, view);
            landed = treeDiff(after, view).isEmpty;
            if (!landed) after = null;
          }
          if (!landed) state.applySessionSong(next(), _touched(remote, local, view));
          // The checked tree is the project as it now stands: no second read of it.
          _base = after ?? _shared(state.project, view);
        } finally {
          _applying = false;
        }
      }
    } on Object catch (e) {
      // The session's tree as a project was refused by the project reader: the open project stays as it is.
      debugPrint('Session change not applied: $e');
    }
    _relinkFound();
    _requestSounds();
    _uploadReady(c);
  }

  /// The session's [remote] changes as ops of the project when every one is a set the project's ops cover (a mix
  /// value, a knob, a bypass, a send, a clip's place), else null.
  static List<ProjectOp>? _quickOps(List<Op> remote, CollabTree local, CollabTree view) {
    final out = <ProjectOp>[];
    for (final op in remote) {
      if (op is! SetOp) return null;
      final sets = _asSets(op, local, view);
      if (sets == null) return null;
      out.addAll(sets);
    }
    return out;
  }

  static List<ProjectSet>? _asSets(SetOp op, CollabTree local, CollabTree view) {
    final v = op.value, f = op.field;
    if (op.node == rootId) return f == 'master' && v is num ? [ProjectSet(kMasterNode, OpField.volume, v.toDouble())] : null;
    final n = view.node(op.node);
    if (n == null) return null;
    final id = n.fields['id'];
    bool? flag() => v == null ? false : (v is bool ? v : null);
    switch (n.kind) {
      case 'track' when id is String:
        if ((f == 'volume' || f == 'pan') && v is num) return [ProjectSet(id, f, v.toDouble())];
        if ((f == 'mute' || f == 'solo') && flag() != null) return [ProjectSet(id, f, flag())];
      case 'device':
        if (f == 'bypass' && flag() != null) return [ProjectSet(op.node, OpField.bypass, flag())];
        if (f == 'auto_gain' && flag() != null) return [ProjectSet(op.node, OpField.autoGain, flag())];
        if (f == 'params' && (v == null || v is Map)) {
          final was = local.node(op.node)?.fields['params'];
          final before = was is Map ? was : const {}, after = v is Map ? v : const {};
          final out = <ProjectSet>[];
          for (final k in {...before.keys, ...after.keys}) {
            final x = after[k];
            if (k is! String || (x != null && x is! num)) return null;
            if (x == before[k]) continue;
            out.add(ProjectSet(op.node, OpField.param(k), (x as num?)?.toDouble()));
          }
          return out;
        }
      case 'send':
        if (f == 'level' && v is num) return [ProjectSet(op.node, OpField.level, v.toDouble())];
        if ((f == 'pre' || f == 'mute') && flag() != null) return [ProjectSet(op.node, f, flag())];
      case 'clip' when id is String:
        final field = const {'start_steps': OpField.start, 'length_steps': OpField.length, 'source_offset_steps': OpField.offset}[f];
        if (field != null && v is int) return [ProjectSet(id, field, v)];
    }
    return null;
  }

  /// The session's [remote] changes as ops of the project when each is a set [_quickOps] covers or one of the
  /// edits ops cover beyond them: a clip, audio clip, pattern, send, lane or track added or removed, a lane's
  /// points, a name, a track's output, a send's flags, an audio clip's state. The objects an insert puts in are
  /// [next]'s (the session's song read as this device's project). Null when any change is something else (a move,
  /// a device added): the whole project then. A set of a project's or track's field no op covers is passed over
  /// (a field the project works out from the rest, such as a track's `fader_trims_lane` with a volume lane): the
  /// caller checks the project against the session's song after, and takes the whole project unless they match.
  /// Deletes go first, then inserts in the order of their places, then sets, so each lands where the session has it.
  static List<ProjectOp>? _partOps(List<Op> remote, CollabTree local, CollabTree view, ProjectDoc Function() next) {
    const parts = {'clip', 'audio_clip', 'pattern', 'send', 'lane', 'track'};
    final deletes = <ProjectOp>[], patternDeletes = <ProjectOp>[], sets = <ProjectOp>[];
    final inserts = <(String, int, ProjectOp)>[];
    final inserted = {for (final op in remote) if (op is InsertOp) op.node};
    final audio = <String>{};
    String? idOf(CollabTree tree, String node) {
      final n = tree.node(node);
      if (n == null) return null;
      final id = n.fields['id'];
      return _idKinds.contains(n.kind) ? (id is String ? id : null) : node;
    }

    for (final op in remote) {
      switch (op) {
        case SetOp():
          if (_asSets(op, local, view) case final quick?) {
            sets.addAll(quick);
            continue;
          }
          final kind = view.node(op.node)?.kind;
          final id = idOf(view, op.node);
          final v = op.value, f = op.field;
          if (id == null || kind == null) return null;
          switch ((kind, f)) {
            case ('track' || 'pattern' || 'clip', 'name') when v == null || v is String:
              if (v == null && kind != 'clip') return null;
              sets.add(ProjectSet(id, OpField.name, v));
            case ('track', 'output') when v == null || v is String:
              sets.add(ProjectSet(id, OpField.output, v));
            case ('send', 'feedback' || 'limiter') when v == null || v is bool:
              sets.add(ProjectSet(id, f, v ?? (f == 'limiter')));
            case ('lane', 'points'):
              final points = next().lanePoints(id);
              if (points == null) return null;
              sets.add(ProjectSet(id, OpField.points, points));
            case ('audio_clip', _):
              final c = next().findClip(id)?.audio;
              if (c == null) return null;
              if (audio.add(id)) sets.add(ProjectSet(id, OpField.audio, c.clone()));
            case ('project' || 'track', _):
              continue;  // checked by the caller
            default:
              return null;
          }
        case InsertOp(:final node, :final parent, :final kind):
          if (inserted.contains(parent)) continue;  // inside a node added with it (a track's devices): that brings it
          if (!parts.contains(kind)) return null;
          final id = idOf(view, node), parentId = parent == rootId ? kProjectNode : idOf(view, parent);
          if (id == null || parentId == null) return null;
          final at = next().opPlace(id);
          if (at == null || at.parent != parentId) return null;
          inserts.add(('${at.parent}\u0000${at.list}', at.index, ProjectInsert(at.parent, at.list, at.index, at.node)));
        case DeleteOp(:final node):
          final kind = local.node(node)?.kind;
          final id = idOf(local, node);
          if (kind == null || !parts.contains(kind) || id == null) return null;
          // A pattern goes after the clips playing it (a pattern still played is refused).
          (kind == 'pattern' ? patternDeletes : deletes).add(ProjectDelete(id));
        default:
          return null;
      }
    }
    // Into each list in the order of their places, so each lands at the index the session's song has it.
    final lists = <String, List<(int, ProjectOp)>>{};
    for (final (list, index, op) in inserts) {
      (lists[list] ??= []).add((index, op));
    }
    return [
      ...deletes,
      ...patternDeletes,
      for (final places in lists.values)
        for (final (_, op) in places..sort((a, b) => a.$1.compareTo(b.$1))) op,
      ...sets,
    ];
  }

  /// What [remote] changed, as ops of the project naming it: this user's own undo steps skip those.
  static List<ProjectOp> _touched(List<Op> remote, CollabTree local, CollabTree view) {
    String nodeOf(String node) {
      final n = view.node(node) ?? local.node(node);
      final id = n?.fields['id'];
      return n != null && _idKinds.contains(n.kind) && id is String ? id : node;
    }

    final out = <ProjectOp>[];
    for (final op in remote) {
      switch (op) {
        case SetOp(:final node, :final field):
          if (node == rootId) {
            if (field == 'master') out.add(const ProjectSet(kMasterNode, OpField.volume, null));
            continue;
          }
          out.addAll(_asSets(op, local, view) ?? [ProjectSet(nodeOf(node), field, null)]);
        case InsertOp(:final node) || MoveOp(:final node) || DeleteOp(:final node) || ReviveOp(:final node):
          out.add(ProjectDelete(nodeOf(node)));
        default:
      }
    }
    return out;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Sounds

  /// Names [doc]'s sounds by where they are on this device: its own file (by content, or a file of its own the
  /// session names), the session's cache, or a path never made while it is fetched. A path the session names that
  /// isn't this device's own is never read.
  void _localize(ProjectDoc doc) {
    final toShared = <String, String>{}, toLocal = <String, String>{};
    _missing.clear();
    _songIds.clear();
    final hosting = session.isHosting;
    final assets = _link?.songAssets;
    // Every state the engine reads a file from is one Dart wrote, so the engine never sees a path Dart doesn't (a
    // state Dart can't read in full plays as the default); the session keeps its own.
    final stateShared = <String, String?>{}, stateLocal = <String, String?>{};
    for (final (_, use) in projectComponentUses(doc)) {
      final clean = pathStateAsDartWrites(use);
      if (clean == use.state) continue;
      stateShared[use.uid] = use.state;
      stateLocal[use.uid] = clean;
      use.state = clean;
    }
    _stateShared = stateShared;
    _stateLocal = stateLocal;
    for (final r in projectAssetRefs(doc)) {
      final shared = r.path;
      if (toLocal.containsKey(shared)) continue;
      final id = r.assetId;
      if (id != null && isBlobHash(id)) _songIds.add(id);
      String? found = _found(id, assets);
      // Only the host's own project names its own files; a member never takes a path the session named for one.
      if (found == null && hosting && _hostOwn.contains(shared) && state.isProjectFile(shared) && File(shared).existsSync()) {
        found = shared;
      }
      var local = found ?? _placeholder(shared, id);
      // One file of this device stands for one path of the session's (two paths of one content: the second waits).
      if (local != shared && toShared.containsKey(local)) local = _placeholder(shared, id);
      if (local == _placeholder(shared, id)) _missing[local] = (shared: shared, id: id);
      toLocal[shared] = local;
      if (local != shared) toShared[local] = shared;
    }
    for (final MapEntry(key: shared, value: local) in toLocal.entries) {
      if (local != shared) relinkProjectPath(doc, shared, local, keepId: true);
    }
    _toShared = toShared;
    _toLocal = toLocal;
  }

  /// [doc] (the session's form of the open project) with each state this device cleaned back as the session has
  /// it, unless this user changed it since.
  void _sharedStates(ProjectDoc doc) {
    if (_stateShared.isEmpty) return;
    for (final (_, use) in projectComponentUses(doc)) {
      final uid = use.uid;
      if (_stateShared.containsKey(uid) && use.state == _stateLocal[uid]) use.state = _stateShared[uid];
    }
  }

  String? _found(String? id, CollabAssets? assets) {
    if (id == null || !isBlobHash(id)) return null;
    return state.assetCache.knownPath(id, allow: state.isProjectFile) ?? assets?.statusOf(id).path;
  }

  /// The path a sound not on this device is named by (never made: the engine finds no file and plays silence).
  String _placeholder(String shared, String? id) {
    final sep = Platform.pathSeparator;
    final key = sha256Hex(utf8.encode(shared)).substring(0, 16);
    final name = safeAudioName(shared.split(RegExp(r'[/\\]')).last);
    return '${_link?.missingRoot.path ?? Directory.systemTemp.path}$sep${_sessionId ?? 'session'}$sep$key$sep$name';
  }

  /// Sounds that arrived (fetched, or found by content) take the place of their placeholders.
  void _relinkFound() {
    if (_missing.isEmpty || !bridging) return;
    final assets = _link?.songAssets;
    final moves = <String, String>{};
    for (final MapEntry(key: local, value: m) in _missing.entries.toList()) {
      final found = _found(m.id, assets);
      if (found == null || _toShared.containsKey(found)) continue;
      moves[local] = found;
      _missing.remove(local);
      _toShared.remove(local);
      _toShared[found] = m.shared;
      _toLocal[m.shared] = found;
    }
    if (moves.isEmpty) return;
    _applying = true;
    try {
      state.relinkSessionFiles(moves);
    } finally {
      _applying = false;
    }
  }

  /// A member asks for every sound the song declares, whether or not it holds the content already (it may play its
  /// own copy meanwhile): what it asks for never tells the host which files it has. The host's own device asks only
  /// for what it lacks (members' sounds). The "downloading" state shows while they come.
  void _requestSounds() {
    final assets = _link?.songAssets;
    if (assets == null) return;
    final ids = session.isHosting ? {for (final m in _missing.values) ?m.id} : _songIds;
    for (final id in ids) {
      if (isBlobHash(id) && assets.statusOf(id).state == CollabAssetState.missing) assets.need(id);
    }
  }

  /// Whether this device may send [path]'s bytes to the session: a plain file (not a link, nothing under /proc,
  /// /dev or /sys) that is the host's own project file, or, on a member, one it made in the copy's own audio folder
  /// since it joined (an import, a recording, a render), never a path the session named.
  bool _mayUpload(String path) {
    if (_toShared.containsKey(path) || _missing.containsKey(path)) return false;
    if (!state.assetCache.mayRead(path)) return false;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file) return false;
    } on FileSystemException {
      return false;
    }
    if (session.isHosting) return _hostOwn.contains(path) && state.isProjectFile(path);
    return state.foreignSongOpen && isInsideFolders(path, [state.audioDirectory.path]);
  }

  /// Declares the open project's sounds the session doesn't know yet, when they are this device's own files and hold
  /// their content id; each goes up once the host confirms it.
  void _declareSounds(SyncClient c) {
    final declared = c.view.blobs;
    for (final r in projectAssetRefs(state.project)) {
      final id = r.assetId, path = r.path;
      if (id == null || !isBlobHash(id) || declared.containsKey(id) || _declaring.contains(id) || _uploads.containsKey(id)) continue;
      if (!_mayUpload(path)) continue;
      _declaring.add(id);
      unawaited(_declare(c, id, path));
    }
  }

  Future<void> _declare(SyncClient c, String id, String path) async {
    try {
      final sha = await state.assetCache.hashOf(path);
      if (sha != id || !_mayUpload(path) || !identical(_client, c) || !c.hasState || c.view.blobs.containsKey(id)) return;
      final size = await File(path).length();
      final dot = path.lastIndexOf('.');
      final ext = dot < 0 ? '' : path.substring(dot + 1).toLowerCase();
      final format = RegExp(r'^[a-z0-9]{1,8}$').hasMatch(ext) ? ext : 'bin';
      c.edit(BlobOp(hash: id, size: size, format: format, author: c.member, clientSeq: 0, baseSeq: 0));
      _uploads[id] = path;
    } on Object {
      // Not sent: the file went, or the session refused the declaration; tried again at the next edit.
    } finally {
      _declaring.remove(id);
    }
    _uploadReady(c);
  }

  /// Sends each declared sound of this device's once the host has confirmed its declaration.
  void _uploadReady(SyncClient c) {
    final up = _link?.songUploader;
    if (up == null || _uploads.isEmpty || !c.hasState) return;
    final confirmed = c.confirmed.blobs;
    for (final id in _uploads.keys.toList()) {
      final op = confirmed[id];
      if (op == null) continue;
      final path = _uploads.remove(id)!;
      // Checked again at every chunk: a file that became a link or left the allowed folders stops the upload.
      up.upload(id, op.size, (offset, length) {
        if (!_mayUpload(path)) throw FileSystemException('Not this device\'s own file to send', path);
        final raf = File(path).openSync();
        try {
          raf.setPositionSync(offset);
          return raf.readSync(length);
        } finally {
          raf.closeSync();
        }
      });
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Leaving with the song kept

  /// This device keeps the song (the host, or a member given a copy): the sounds it fetched in the session, which
  /// leaving moved to the kept folder, go into the open project's library folder and the hash cache, and the
  /// project names them there. Only with the copy grant ([CollabSession.mayKeepCopy]); never another project.
  Future<void> _keep() async {
    final id = _sessionId, link = _link;
    if (id == null || link == null || !session.mayKeepCopy) return;
    if (state.project.id != session.sessionProjectId) return;
    final kept = link.keptSounds(id);
    final moves = <String, String>{};
    final dir = state.audioDirectory;
    for (final r in projectAssetRefs(state.project)) {
      final hash = r.assetId;
      if (hash == null || !isBlobHash(hash) || moves.containsKey(r.path)) continue;
      // A sound the session gave this device (from its cache, or one still missing), not one of its own files.
      if (!_toShared.containsKey(r.path) || state.isProjectFile(r.path)) continue;
      final src = File('${kept.path}${Platform.pathSeparator}$hash');
      if (!src.existsSync()) continue;
      try {
        await dir.create(recursive: true);
        final shared = _toShared[r.path] ?? _missing[r.path]?.shared ?? r.path;
        final base = safeAudioName(shared.split(RegExp(r'[/\\]')).last);
        var out = File('${dir.path}${Platform.pathSeparator}$base');
        for (var n = 2; out.existsSync(); n++) {
          final dot = base.lastIndexOf('.');
          out = File('${dir.path}${Platform.pathSeparator}${dot <= 0 ? '$base-$n' : '${base.substring(0, dot)}-$n${base.substring(dot)}'}');
        }
        try {
          await src.rename(out.path);
        } on FileSystemException {
          await src.copy(out.path);
          await src.delete();
        }
        await state.assetCache.remember(out.path, hash);
        moves[r.path] = out.path;
      } on FileSystemException {
        // Left in the kept folder.
      }
    }
    if (moves.isNotEmpty) {
      _applying = true;
      try {
        state.relinkSessionFiles(moves);
      } finally {
        _applying = false;
      }
      unawaited(state.assetCache.save());
    }
    try {
      final folder = kept.parent;
      if (folder.existsSync() && kept.listSync().isEmpty) folder.deleteSync(recursive: true);
    } on FileSystemException {
      // Swept with the kept folder later.
    }
    _toShared = {};
    _toLocal = {};
    _missing.clear();
    await state.flush();
  }
}

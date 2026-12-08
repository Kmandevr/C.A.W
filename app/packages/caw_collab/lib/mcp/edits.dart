// The AI's edits: ops on the project tree checked on a copy and shown as a diff, then applied at once (Direct) or
// held for the user's approval (Ask), each kept with its inverse so it can be undone while nothing has changed it
// since. Only the app resolves an approval: no tool can.
import 'dart:async';
import 'dart:math';

import '../codec.dart' show opFromJsonBody;
import '../fractional_key.dart';
import '../ids.dart';
import '../limits.dart';
import '../ops.dart';
import '../tree.dart';
import '../values.dart' show canonicalJson;
import 'settings.dart';
import 'workspace.dart';

/// The author id the AI's ops carry.
const String agentAuthor = 'agent';

/// What an edit does, for the permission it needs.
enum EditCategory {
  /// Adds or changes things.
  edit('edit'),

  /// Deletes something.
  destructive('destructive'),

  /// Touches native code: always asks unless the user's trust choice already allows it.
  native('native');

  const EditCategory(this.wire);
  final String wire;
}

/// Where an edit stands.
enum EditStatus {
  pending('pending'),
  applied('applied'),
  rejected('rejected'),
  expired('expired'),
  failed('failed'),
  undone('undone');

  const EditStatus(this.wire);
  final String wire;
}

/// The node-id prefix for a kind, as the app's project tree uses them (lib/model/collab/project_tree.dart).
const Map<String, String> kindPrefixes = {
  'track': 't',
  'clip': 'c',
  'audio_clip': 'ac',
  'pattern': 'p',
  'device': 'd',
  'send': 's',
  'lane': 'al',
};

/// Kinds whose node keeps its own id as its `id` field (the project tree reads it back from there).
const Set<String> _idFieldKinds = {'track', 'clip', 'audio_clip', 'pattern'};

/// Why an edit was refused before anything changed; the tool sends [message] back to the AI.
class EditRefused implements Exception {
  const EditRefused(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The result of checking ops on a copy of the project.
class EditPreview {
  EditPreview._(this.ops, this.inverses, this.next, this.touched, this.after, this.changes, this.category, this.created);

  final List<Op> ops;

  /// Each op's inverse, in the order the ops ran (undo applies them reversed).
  final List<Op> inverses;

  /// The project's tree with the edit.
  final CollabTree next;
  final Set<String> touched;

  /// Each touched node's state after the edit, as canonical JSON (an undo checks nothing has changed it since).
  final Map<String, String> after;

  /// One readable line per op.
  final List<Map<String, Object?>> changes;
  final EditCategory category;

  /// Node ids the connector made for inserts that gave none.
  final List<String> created;

  List<String> get lines => [for (final c in changes) c['line'] as String];
}

/// One AI edit as the app and the AI see it.
class AgentEdit {
  AgentEdit._(this.id, this.label, this.client, this.at, this.category, this.preview);
  final String id, label, client;
  final DateTime at;
  final EditCategory category;
  EditPreview preview;
  EditStatus status = EditStatus.pending;

  /// Why it was rejected, failed or couldn't be undone.
  String? reason;

  /// Whether this record is the AI's undo of another edit ([undoOf] is its id).
  String? undoOf;

  final _settled = Completer<void>();

  List<String> get lines => preview.lines;

  Map<String, Object?> toJson() => {
        'id': id,
        'label': label,
        'client': client,
        'at': at.toUtc().toIso8601String(),
        'status': status.wire,
        'category': category.wire,
        if (undoOf != null) 'undoOf': undoOf,
        if (reason != null) 'reason': reason,
        'changes': lines,
      };
}

/// The AI's edits: checking, the approval queue, the applied ones and their undo.
class AgentEditBook {
  AgentEditBook({required this.workspace, required this.settings, DateTime Function()? clock, Random? random})
      : _clock = clock ?? DateTime.now,
        _random = random ?? Random.secure();

  final AgentWorkspace workspace;
  final ConnectorSettings Function() settings;
  final DateTime Function() _clock;
  final Random _random;

  /// The most edits remembered (the oldest settled ones go first) and the most waiting for approval at once.
  static const maxRecords = 100, maxPending = 16;

  final _edits = <String, AgentEdit>{};
  final _changes = StreamController<AgentEdit>.broadcast(sync: true);

  /// Each edit when it is added or changes status: the app's approval prompt listens.
  Stream<AgentEdit> get changes => _changes.stream;

  /// Every remembered edit, oldest first.
  List<AgentEdit> get all {
    _expire();
    return List.unmodifiable(_edits.values);
  }

  /// The edits waiting for the user, oldest first.
  List<AgentEdit> get pending => [for (final e in all) if (e.status == EditStatus.pending) e];

  AgentEdit? byId(String id) {
    _expire();
    return _edits[id];
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Checking

  /// Checks [raw] (the AI's ops as JSON) on a copy of the open project: each op is read, given a default key or id
  /// where it left one out, and applied in order; then the whole is checked as a project. Throws [EditRefused].
  EditPreview preview(Object? raw) {
    final blocked = workspace.editBlocked;
    if (blocked != null) throw EditRefused(blocked);
    if (raw is! List || raw.isEmpty) throw const EditRefused('ops must be a non-empty array of ops');
    final most = settings().maxOpsPerEdit;
    if (raw.length > most) throw EditRefused('${raw.length} ops is over the limit of $most per edit: split it');
    final tree = workspace.readTree();
    if (tree == null) throw const EditRefused('No project is open');
    return _check(tree, [for (var i = 0; i < raw.length; i++) _read(raw[i], i, tree)], fresh: true);
  }

  /// Applies [ops] in order to [tree] (changing it), collecting inverses and the readable changes.
  EditPreview _check(CollabTree tree, List<Op Function(CollabTree)> ops, {bool fresh = false}) {
    if (fresh) _generated.clear();
    final before = workspace.readTree()!;
    final applied = <Op>[], inverses = <Op>[], touched = <String>{}, changes = <Map<String, Object?>>[], created = <String>[];
    var category = EditCategory.edit;
    for (var i = 0; i < ops.length; i++) {
      final Op op;
      try {
        op = ops[i](tree);
      } on EditRefused catch (e) {
        throw EditRefused('op $i: ${e.message}');
      }
      if (op is InsertOp && fresh && !_existed(before, op.node) && _generated.contains(op.node)) created.add(op.node);
      final change = _describe(op, tree);
      final Op? inverse;
      try {
        inverse = tree.apply(op);
      } on OpRejected catch (e) {
        throw EditRefused('op $i (${op.type.wire}) refused: ${e.message}');
      }
      applied.add(op);
      if (inverse != null) inverses.add(inverse);
      touched.add(_nodeOf(op));
      changes.add(change);
      if (op is DeleteOp && category == EditCategory.edit) category = EditCategory.destructive;
      if (workspace.isNative(op, before) && !workspace.nativeTrusted(op, before)) category = EditCategory.native;
    }
    _generated.clear();
    final problem = workspace.check(tree);
    if (problem != null) throw EditRefused('The result is not a valid project: $problem');
    return EditPreview._(applied, inverses, tree, touched, {for (final id in touched) id: _state(tree, id)}, changes,
        category, created);
  }

  final _generated = <String>{};

  static bool _existed(CollabTree t, String id) => t.node(id) != null;

  /// Reads op [i] of the AI's list into a function that makes the op against the tree it will apply to (so a key
  /// or id left out is filled from the tree as it stands after the ops before it).
  Op Function(CollabTree) _read(Object? raw, int i, CollabTree start) {
    if (raw is! Map) throw EditRefused('op $i is not an object');
    final m = <String, Object?>{for (final e in raw.entries) if (e.key is String) e.key as String: e.value};
    final name = m.remove('op');
    final type = name is String ? OpType.byWire(name) : null;
    if (type == null || !const {OpType.set, OpType.insert, OpType.move, OpType.delete, OpType.revive, OpType.text}.contains(type)) {
      throw EditRefused('op $i: "op" must be one of set, insert, move, delete, revive, text');
    }
    return (tree) {
      final body = Map<String, Object?>.of(m);
      if (type == OpType.insert) {
        final kind = body['kind'];
        if (kind is! String) throw const EditRefused('an insert needs a "kind"');
        body['fields'] ??= <String, Object?>{};
        if (body['fields'] is! Map) throw const EditRefused('"fields" must be an object');
        if (body['node'] == null) {
          final id = NodeIds.create(kindPrefixes[kind] ?? 'n', _random);
          body['node'] = id;
          _generated.add(id);
        }
        if (_idFieldKinds.contains(kind)) {
          final f = <String, Object?>{
            for (final e in (body['fields'] as Map).entries)
              if (e.key is String) e.key as String: e.value,
          };
          f['id'] ??= body['node'];
          body['fields'] = f;
        }
      }
      if (type == OpType.text) body['lockEpoch'] ??= 0;
      if ((type == OpType.insert || type == OpType.move) && body['key'] == null) {
        final parent = body['parent'], list = body['list'];
        if (parent is! String || list is! String) throw const EditRefused('needs "parent" and "list"');
        final siblings = tree.children(parent, list, includeDeleted: true);
        String? last;
        for (final s in siblings) {
          final k = tree.node(s)!.key;
          if (last == null || k.compareTo(last) > 0) last = k;
        }
        body['key'] = FractionalKeys.between(last, null);
      }
      try {
        return opFromJsonBody(type, body, CollabLimits.standard)
            .withHeader(author: agentAuthor, clientSeq: 0, baseSeq: 0);
      } on CollabDecodeError catch (e) {
        throw EditRefused(e.message);
      }
    };
  }

  static String _nodeOf(Op op) => switch (op) {
        SetOp(:final node) || TextOp(:final node) || InsertOp(:final node) || MoveOp(:final node) => node,
        DeleteOp(:final node) || ReviveOp(:final node) => node,
        _ => rootId,
      };

  static String _state(CollabTree t, String id) {
    final n = t.node(id);
    if (n == null) return 'null';
    return canonicalJson({'kind': n.kind, 'parent': n.parent, 'list': n.list, 'key': n.key, 'deleted': n.deleted, 'fields': n.fields});
  }

  static String _name(CollabTree t, String id) {
    final n = t.node(id);
    if (n == null) return id;
    final name = n.fields['name'];
    return name is String && name.isNotEmpty ? '${n.kind} $id "${_cut(name, 40)}"' : '${n.kind} $id';
  }

  static String _cut(String s, int max) => s.length <= max ? s : '${s.substring(0, max)}…';

  static String _value(Object? v) => _cut(canonicalJson(v), 80);

  static int _under(CollabTree t, String id) {
    var n = 0;
    final stack = [id];
    while (stack.isNotEmpty) {
      final at = t.node(stack.removeLast())!;
      final kind = t.schema.kinds[at.kind];
      for (final list in kind?.lists.keys ?? const <String>[]) {
        for (final c in t.children(at.id, list)) {
          n++;
          stack.add(c);
        }
      }
    }
    return n;
  }

  /// The change [op] makes to [t] (before it applies), as a line and its parts.
  Map<String, Object?> _describe(Op op, CollabTree t) {
    switch (op) {
      case SetOp(:final node, :final field, :final value):
        final old = t.node(node)?.fields[field];
        return {'op': 'set', 'node': node, 'field': field, 'from': old, 'to': value,
          'line': 'set ${_name(t, node)} .$field: ${_value(old)} -> ${_value(value)}'};
      case TextOp(:final node, :final field, :final value):
        final old = t.node(node)?.fields[field];
        return {'op': 'text', 'node': node, 'field': field,
          'line': 'rewrite ${_name(t, node)} .$field (${old is String ? old.length : 0} -> ${value.length} characters)'};
      case InsertOp(:final node, :final kind, :final parent, :final list, :final fields):
        final name = fields['name'];
        return {'op': 'insert', 'node': node, 'kind': kind, 'parent': parent, 'list': list,
          'line': 'add $kind $node${name is String ? ' "${_cut(name, 40)}"' : ''} to ${_name(t, parent)} .$list'};
      case MoveOp(:final node, :final parent, :final list):
        return {'op': 'move', 'node': node, 'parent': parent, 'list': list,
          'line': 'move ${_name(t, node)} to ${_name(t, parent)} .$list'};
      case DeleteOp(:final node):
        final under = t.node(node) == null ? 0 : _under(t, node);
        return {'op': 'delete', 'node': node,
          'line': 'delete ${_name(t, node)}${under > 0 ? ' and $under node${under == 1 ? '' : 's'} under it' : ''}'};
      case ReviveOp(:final node):
        return {'op': 'revive', 'node': node, 'line': 'bring back ${_name(t, node)}'};
      default:
        return {'op': op.type.wire, 'line': op.type.wire};
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Applying

  /// The permission [category] needs under the current settings.
  AgentPermission permissionFor(EditCategory category) {
    final s = settings();
    return switch (category) {
      EditCategory.edit => s.edits,
      EditCategory.destructive => s.effectiveDestructive,
      // Native code asks even in Direct, unless trust already allows it (then it is an ordinary edit).
      EditCategory.native => s.edits == AgentPermission.blocked ? AgentPermission.blocked : AgentPermission.ask,
    };
  }

  /// The AI's edit: checked, then applied (Direct), queued for the user (Ask), or refused (blocked). Throws
  /// [EditRefused] when it can't be applied or queued.
  AgentEdit submit(Object? rawOps, {required String label, required String client}) {
    final p = preview(rawOps);
    return _submit(p, label, client);
  }

  AgentEdit _submit(EditPreview p, String label, String client, {String? undoOf}) {
    final permission = permissionFor(p.category);
    if (permission == AgentPermission.blocked) {
      throw EditRefused(switch (p.category) {
        EditCategory.destructive => 'The user does not let AI clients delete things',
        _ => 'The user has set AI clients to read-only',
      });
    }
    _expire();
    if (permission == AgentPermission.ask && pending.length >= maxPending) {
      throw const EditRefused('Too many edits are waiting for the user: wait for answers (caw_edit_status)');
    }
    final edit = AgentEdit._(_newId(), _cut(label.trim().isEmpty ? 'AI edit' : label.trim(), 80), client, _clock(), p.category, p)
      ..undoOf = undoOf;
    _remember(edit);
    if (permission == AgentPermission.direct) {
      _commit(edit, fresh: false);
    } else {
      _changes.add(edit);
    }
    return edit;
  }

  /// Waits up to [wait] for [edit] to leave pending.
  Future<void> waitFor(AgentEdit edit, Duration wait) async {
    if (edit.status != EditStatus.pending || wait == Duration.zero) return;
    await edit._settled.future.timeout(wait, onTimeout: () {});
  }

  /// The user approved [id]: its ops are applied to the project as it is now (it may have changed since the AI asked;
  /// if they no longer apply, the edit fails and nothing changes). Returns the edit, or null when no pending one has
  /// that id.
  AgentEdit? approve(String id) {
    final e = byId(id);
    if (e == null || e.status != EditStatus.pending) return null;
    _commit(e, fresh: true);
    return e;
  }

  /// The user declined [id].
  AgentEdit? reject(String id, {String reason = 'The user declined it'}) {
    final e = byId(id);
    if (e == null || e.status != EditStatus.pending) return null;
    _settle(e, EditStatus.rejected, reason);
    return e;
  }

  /// Declines every pending edit (the connector stops, or the user turns it off).
  void rejectAll(String reason) {
    for (final e in pending) {
      _settle(e, EditStatus.rejected, reason);
    }
  }

  void _commit(AgentEdit e, {required bool fresh}) {
    var p = e.preview;
    try {
      if (fresh) {
        final blocked = workspace.editBlocked;
        if (blocked != null) throw EditRefused(blocked);
        final tree = workspace.readTree();
        if (tree == null) throw const EditRefused('No project is open');
        p = _check(tree, [for (final op in p.ops) (_) => op]);
        e.preview = p;
      }
      workspace.commit(p.next, p.touched, e.label);
      _settle(e, EditStatus.applied, null);
    } on EditRefused catch (x) {
      _settle(e, EditStatus.failed, x.message);
    } on StateError catch (x) {
      _settle(e, EditStatus.failed, x.message);
    }
  }

  void _settle(AgentEdit e, EditStatus status, String? reason) {
    e
      ..status = status
      ..reason = reason;
    if (!e._settled.isCompleted) e._settled.complete();
    _changes.add(e);
  }

  /// Undoes applied edit [id]: its inverses, reversed, as a new edit. Refused when another edit (the user's or the
  /// AI's) changed what it changed since. [byUser]: the user asked in the app, so no approval is needed; otherwise
  /// it needs the edit permission like any edit and is returned as the new edit.
  AgentEdit undo(String id, {required bool byUser, String client = 'AI client'}) {
    final e = byId(id);
    if (e == null) throw EditRefused('No edit $id');
    if (e.status != EditStatus.applied) throw EditRefused('Edit $id is ${e.status.wire}, not applied');
    final tree = workspace.readTree();
    if (tree == null) throw const EditRefused('No project is open');
    final changed = [for (final n in e.preview.after.entries) if (_state(tree, n.key) != n.value) n.key];
    if (changed.isNotEmpty) {
      throw EditRefused('Changed since edit $id: ${changed.take(8).map((n) => _name(tree, n)).join(', ')}'
          '${changed.length > 8 ? ' and ${changed.length - 8} more' : ''}. Undo would overwrite those changes');
    }
    final inv = e.preview.inverses.reversed.toList();
    final p = _check(tree, [for (final op in inv) (_) => op]);
    if (byUser) {
      final blocked = workspace.editBlocked;
      if (blocked != null) throw EditRefused(blocked);
      workspace.commit(p.next, p.touched, 'Undo ${e.label}');
      _settle(e, EditStatus.undone, null);
      return e;
    }
    final u = _submit(EditPreview._(p.ops, p.inverses, p.next, p.touched, p.after, p.changes, EditCategory.edit, const []),
        'Undo: ${e.label}', client, undoOf: e.id);
    _watchUndo(u, e);
    return u;
  }

  void _watchUndo(AgentEdit u, AgentEdit of) {
    void done() {
      if (u.status == EditStatus.applied && of.status == EditStatus.applied) _settle(of, EditStatus.undone, null);
    }

    if (u.status != EditStatus.pending) {
      done();
    } else {
      u._settled.future.then((_) => done());
    }
  }

  String _newId() {
    const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    String id;
    do {
      id = 'e${List.generate(6, (_) => digits[_random.nextInt(36)]).join()}';
    } while (_edits.containsKey(id));
    return id;
  }

  void _remember(AgentEdit e) {
    _edits[e.id] = e;
    if (_edits.length <= maxRecords) return;
    for (final old in _edits.values.toList()) {
      if (_edits.length <= maxRecords) break;
      if (old.status != EditStatus.pending) _edits.remove(old.id);
    }
  }

  void _expire() {
    final limit = Duration(minutes: settings().pendingExpiryMinutes);
    final now = _clock();
    for (final e in _edits.values.toList()) {
      if (e.status == EditStatus.pending && now.difference(e.at) >= limit) {
        _settle(e, EditStatus.expired, 'Nobody answered within ${limit.inMinutes} minutes');
      }
    }
  }
}

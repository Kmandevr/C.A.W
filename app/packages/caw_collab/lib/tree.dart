// The generic shared tree: nodes with ids, kinds, fields and ordered child lists, tombstones for deletes, and
// apply(op), which checks an op against the tree, the schema and the limits, applies it, and returns its inverse.
import 'dart:collection';
import 'dart:convert';

import 'codec.dart';
import 'fractional_key.dart';
import 'ids.dart';
import 'limits.dart';
import 'ops.dart';
import 'schema.dart';
import 'values.dart';

/// Why the tree refused an op. [reason] is a stable code (the design names `target_deleted`).
class OpRejected implements Exception {
  const OpRejected(this.reason, this.message);
  final String reason;
  final String message;

  static const invalid = 'invalid';
  static const unknownNode = 'unknown_node';
  static const duplicateNode = 'duplicate_node';
  static const targetDeleted = 'target_deleted';
  static const notDeleted = 'not_deleted';
  static const cycle = 'cycle';
  static const schema = 'schema';
  static const limit = 'limit';
  static const root = 'root';
  static const blobConflict = 'blob_conflict';
  static const occupied = 'occupied';

  @override
  String toString() => 'OpRejected($reason): $message';
}

/// One node. Tombstoned nodes keep everything, so a revive restores the subtree as it was.
/// Read-only outside the tree: only [CollabTree.apply] changes a node, so its index and invariants hold.
class TreeNode {
  TreeNode._(this.id, this.kind, this._parent, this._list, this._key, this._fields)
      : fields = UnmodifiableMapView(_fields);
  final String id;
  final String kind;

  String _parent, _list, _key;
  bool _deleted = false;
  final Map<String, Object?> _fields;

  /// The parent's id, the list it sits in and its key there; empty for the root.
  String get parent => _parent;
  String get list => _list;
  String get key => _key;

  /// Whether this node itself is deleted (its descendants are hidden too, but keep their own flags).
  bool get deleted => _deleted;

  /// Field values, read-only and frozen. A field set to null is absent.
  final Map<String, Object?> fields;
}

/// A tree of nodes under one root, changed only through [apply].
///
/// Convergence rests on order: every replica applies the host's ops in `seq` order, so every replica that applied
/// the same ops holds the same tree. Only some ops also commute: field ops (`set`, `text`) on different nodes or
/// different fields, and inserts of distinct ids under parents that stay visible; children are ordered by
/// (key, id), so concurrent inserts at one position keep one order however they arrive. Structural ops in general
/// do not commute (a delete of a parent against an insert under it, crossed moves): which one lands depends on
/// the host's order.
class CollabTree {
  CollabTree(this.schema, {this.limits = TreeLimits.standard, this.opLimits = CollabLimits.standard}) {
    _nodes[rootId] = TreeNode._(rootId, schema.rootKind, '', '', '', {});
  }

  final Schema schema;
  final TreeLimits limits;
  final CollabLimits opLimits;

  final _nodes = <String, TreeNode>{};
  // parent id -> list name -> child ids (tombstoned ones included).
  final _children = <String, Map<String, Set<String>>>{};
  final _blobs = <String, BlobOp>{};
  String? _snapshotText;
  int _changes = 0;

  /// How many ops have been applied to this tree (a trial's included): a cheap way to tell it changed.
  int get changes => _changes;

  /// An independent copy, for a caller to change: either can change without the other seeing it. Field values are
  /// frozen ([freezeValue]), so the copy shares them; it costs a walk of the nodes, not a rebuild through ops.
  CollabTree copy() {
    final t = CollabTree(schema, limits: limits, opLimits: opLimits);
    for (final n in _nodes.values) {
      t._nodes[n.id] = TreeNode._(n.id, n.kind, n._parent, n._list, n._key, Map.of(n._fields)).._deleted = n._deleted;
    }
    for (final e in _children.entries) {
      t._children[e.key] = {for (final l in e.value.entries) l.key: {...l.value}};
    }
    t._blobs.addAll(_blobs);
    t._snapshotText = _snapshotText;
    t._origin = this;
    t._originChanges = _changes;
    return t;
  }

  // The tree this one was copied from, while neither has changed: its snapshot text is this one's.
  CollabTree? _origin;
  int _originChanges = 0;

  /// [snapshot] as JSON text, kept until the tree next changes (and shared with the tree it was a [copy] of while
  /// both are unchanged): a cheap way to tell whether two reads saw the same tree.
  String snapshotText() {
    final kept = _snapshotText;
    if (kept != null) return kept;
    final o = _origin;
    if (o != null && _changes == 0 && o._changes == _originChanges) return _snapshotText = o.snapshotText();
    _origin = null;
    return _snapshotText = jsonEncode(snapshot());
  }

  /// The node with [id], tombstoned or not.
  TreeNode? node(String id) => _nodes[id];

  /// Every node, tombstones included.
  int get nodeCount => _nodes.length;

  /// The declared blobs by hash.
  Map<String, BlobOp> get blobs => Map.unmodifiable(_blobs);

  /// Whether [id] exists and neither it nor an ancestor is deleted.
  bool isVisible(String id) {
    var n = _nodes[id];
    while (n != null) {
      if (n.deleted) return false;
      if (n.id == rootId) return true;
      n = _nodes[n.parent];
    }
    return false;
  }

  /// The children in [parent]'s [list], ordered by key and then id; tombstoned ones only with [includeDeleted].
  List<String> children(String parent, String list, {bool includeDeleted = false}) {
    final ids = _children[parent]?[list];
    if (ids == null) return const [];
    final out = [for (final id in ids) if (includeDeleted || !_nodes[id]!.deleted) _nodes[id]!];
    out.sort((a, b) {
      final c = a.key.compareTo(b.key);
      return c != 0 ? c : a.id.compareTo(b.id);
    });
    return [for (final n in out) n.id];
  }

  /// [key], or the host's tie-break of it when a sibling in [parent]'s [list] already has it: the author's short
  /// id appended until it is unique ([FractionalKeys.withSuffix]).
  ///
  /// Assumption: tombstoned siblings count (a revive brings them back), and after 8 tries, or once the key would
  /// pass the length limit, the key is left as it is: the (key, id) order still makes it stable.
  String resolveKey(String parent, String list, String key, String author) {
    final taken = {for (final id in _children[parent]?[list] ?? const <String>{}) _nodes[id]!.key};
    var k = key;
    for (var i = 0; i < 8 && taken.contains(k); i++) {
      final next = FractionalKeys.withSuffix(k, author);
      if (next.length > opLimits.maxKeyLength) return k;
      k = next;
    }
    return k;
  }

  /// Applies [op] and returns its inverse (null for ops that have none), or throws [OpRejected] and changes
  /// nothing. The inverse carries [op]'s author with sequence numbers of 0, for the caller to fill.
  ///
  /// Assumption: `access`, `checkpoint` and `restore` change no tree state (permissions, history and the host's
  /// expansion of a restore are later steps); they are checked for form and return no inverse.
  Op? apply(Op op) => _apply(op, null);

  /// Applies [ops] in order to see whether every one would go in, then puts the tree back exactly as it was: only
  /// what the ops touched is restored, so it costs what the ops cost, not a copy of the tree. [check] runs before
  /// each op on the tree as it stands then (after the ops before it) and may throw [OpRejected] to refuse it.
  /// Throws the first [OpRejected]; the tree is unchanged either way.
  void trial(List<Op> ops, {void Function(Op op)? check}) {
    final undo = <void Function()>[];
    try {
      for (final op in ops) {
        check?.call(op);
        _apply(op, undo);
      }
    } finally {
      for (final u in undo.reversed) {
        u();
      }
    }
  }

  // [undo], when given, gets what puts back exactly what the op changed (a trial's roll-back).
  Op? _apply(Op op, List<void Function()>? undo) {
    _snapshotText = null;
    _changes++;
    final problem = opProblem(op, opLimits);
    if (problem != null) throw OpRejected(OpRejected.invalid, problem);
    Op inv(Op o) => o.withHeader(author: op.author, clientSeq: 0, baseSeq: 0);
    switch (op) {
      case SetOp():
        final n = _visible(op.node);
        // A text field changes only through `text` ops, which carry the soft lock's epoch; a set may only clear it.
        if (op.value != null && schema.isText(n.kind, op.field)) {
          throw OpRejected(OpRejected.schema, '${n.kind}.${op.field} is a text field: write it with a text op');
        }
        _fieldCheck(n.kind, op.field, op.value);
        final old = n.fields[op.field];
        _journalField(undo, n, op.field);
        _write(n, op.field, op.value);
        return inv(SetOp(node: n.id, field: op.field, value: old, author: op.author, clientSeq: 0, baseSeq: 0));
      case TextOp():
        final n = _visible(op.node);
        if (!schema.isText(n.kind, op.field)) throw OpRejected(OpRejected.schema, '${n.kind}.${op.field} is not a text field');
        final old = n.fields[op.field];
        _journalField(undo, n, op.field);
        _write(n, op.field, op.value);
        return old is String
            ? inv(TextOp(node: n.id, field: op.field, value: old, lockEpoch: op.lockEpoch, author: op.author, clientSeq: 0, baseSeq: 0))
            : inv(SetOp(node: n.id, field: op.field, value: null, author: op.author, clientSeq: 0, baseSeq: 0));
      case InsertOp():
        final p = _visible(op.parent);
        if (_nodes.containsKey(op.node)) throw OpRejected(OpRejected.duplicateNode, '${op.node} already exists');
        if (_nodes.length >= limits.maxNodes) throw OpRejected(OpRejected.limit, 'over ${limits.maxNodes} nodes');
        final sp = schema.childProblem(p.kind, op.list, op.kind);
        if (sp != null) throw OpRejected(OpRejected.schema, sp);
        _singleCheck(p, op.list, op.node);
        if (_depth(p) + 1 > limits.maxDepth) throw OpRejected(OpRejected.limit, 'deeper than ${limits.maxDepth}');
        for (final e in op.fields.entries) {
          _fieldCheck(op.kind, e.key, e.value);
        }
        final n = TreeNode._(op.node, op.kind, p.id, op.list, op.key, {
          for (final e in op.fields.entries)
            if (e.value != null) e.key: freezeValue(e.value),
        });
        _nodes[n.id] = n;
        _link(n);
        undo?.add(() {
          _unlink(n);
          _nodes.remove(n.id);
        });
        return inv(DeleteOp(node: n.id, author: op.author, clientSeq: 0, baseSeq: 0));
      case MoveOp():
        if (op.node == rootId) throw const OpRejected(OpRejected.root, 'the root cannot move');
        final n = _visible(op.node);
        final p = _visible(op.parent);
        final sp = schema.childProblem(p.kind, op.list, n.kind);
        if (sp != null) throw OpRejected(OpRejected.schema, sp);
        _singleCheck(p, op.list, n.id);
        for (TreeNode? a = p; a != null; a = a.id == rootId ? null : _nodes[a.parent]) {
          if (a.id == n.id) throw const OpRejected(OpRejected.cycle, 'a node cannot move into its own subtree');
        }
        if (_depth(p) + 1 + _height(n, 0) > limits.maxDepth) throw OpRejected(OpRejected.limit, 'deeper than ${limits.maxDepth}');
        final back = MoveOp(node: n.id, parent: n.parent, list: n.list, key: n.key, author: op.author, clientSeq: 0, baseSeq: 0);
        final (wasParent, wasList, wasKey) = (n._parent, n._list, n._key);
        _unlink(n);
        n
          .._parent = p.id
          .._list = op.list
          .._key = op.key;
        _link(n);
        undo?.add(() {
          _unlink(n);
          n
            .._parent = wasParent
            .._list = wasList
            .._key = wasKey;
          _link(n);
        });
        return inv(back);
      case DeleteOp():
        if (op.node == rootId) throw const OpRejected(OpRejected.root, 'the root cannot be deleted');
        final n = _visible(op.node);
        n._deleted = true;
        undo?.add(() => n._deleted = false);
        return inv(ReviveOp(node: n.id, author: op.author, clientSeq: 0, baseSeq: 0));
      case ReviveOp():
        final n = _nodes[op.node];
        if (n == null) throw OpRejected(OpRejected.unknownNode, '${op.node} does not exist');
        if (!n.deleted) throw OpRejected(OpRejected.notDeleted, '${op.node} is not deleted');
        // Assumption: a node under a deleted ancestor can't be revived on its own (the design's undo revives
        // the parent first when the same person deleted it).
        if (!isVisible(n.parent)) throw OpRejected(OpRejected.targetDeleted, 'the parent of ${op.node} is deleted');
        _singleCheck(_nodes[n.parent]!, n.list, n.id);
        n._deleted = false;
        undo?.add(() => n._deleted = true);
        return inv(DeleteOp(node: n.id, author: op.author, clientSeq: 0, baseSeq: 0));
      case BlobOp():
        // Assets are immutable by hash: the same declaration again changes nothing; a different one is refused.
        final had = _blobs[op.hash];
        if (had == null) {
          _blobs[op.hash] = op;
          undo?.add(() => _blobs.remove(op.hash));
        } else if (canonicalJson(had.bodyJson()) != canonicalJson(op.bodyJson())) {
          throw OpRejected(OpRejected.blobConflict, '${op.hash} was declared with other metadata');
        }
        return null;
      case AccessOp():
      case CheckpointOp():
      case RestoreOp():
        return null;
    }
  }

  /// The whole tree, tombstones included, as canonical JSON-shaped data: equal trees give equal snapshots.
  Map<String, Object?> snapshot() {
    final ids = _nodes.keys.toList()..sort();
    final hashes = _blobs.keys.toList()..sort();
    return {
      'schema': schema.hash,
      'nodes': {
        for (final id in ids)
          id: {
            'kind': _nodes[id]!.kind,
            'parent': _nodes[id]!.parent,
            'list': _nodes[id]!.list,
            'key': _nodes[id]!.key,
            'deleted': _nodes[id]!.deleted,
            'fields': Map<String, Object?>.unmodifiable(_nodes[id]!.fields),
          },
      },
      'blobs': {for (final h in hashes) h: _blobs[h]!.bodyJson()},
    };
  }

  /// A tree rebuilt from [snapshot] (what [snapshot] returned, possibly after a trip through JSON), checked as
  /// untrusted input: the schema hash must match [schema], every id, kind, key and value must be well-formed and
  /// within the limits, every parent must exist and accept the child, and no node may sit in a cycle. Throws
  /// [CollabDecodeError] on any problem.
  factory CollabTree.fromSnapshot(Schema schema, Object? snapshot,
      {TreeLimits limits = TreeLimits.standard, CollabLimits opLimits = CollabLimits.standard}) {
    Never bad(String why) => throw CollabDecodeError('snapshot: $why');
    if (snapshot is! Map) bad('not an object');
    if (snapshot['schema'] != schema.hash) bad('made with another schema');
    final nodes = snapshot['nodes'], blobs = snapshot['blobs'];
    if (nodes is! Map || blobs is! Map) bad('nodes or blobs is not an object');
    if (nodes.length > limits.maxNodes) bad('over ${limits.maxNodes} nodes');
    final t = CollabTree(schema, limits: limits, opLimits: opLimits);
    for (final e in nodes.entries) {
      final id = e.key, n = e.value;
      if (id is! String || !NodeIds.isValid(id)) bad('a node id is not an id');
      if (n is! Map) bad('node $id is not an object');
      final kind = n['kind'], parent = n['parent'], list = n['list'], key = n['key'], deleted = n['deleted'], fields = n['fields'];
      if (kind is! String || parent is! String || list is! String || key is! String || deleted is! bool || fields is! Map) {
        bad('node $id is malformed');
      }
      if (!schema.kinds.containsKey(kind)) bad('node $id has an unknown kind');
      final f = <String, Object?>{};
      for (final fe in fields.entries) {
        final name = fe.key;
        if (name is! String || !isValidName(name)) bad('node $id has a bad field name');
        final p = valueProblem(fe.value, opLimits) ?? schema.fieldProblem(kind, name, fe.value);
        if (p != null) bad('node $id: $p');
        if (fe.value != null) f[name] = freezeValue(fe.value);
      }
      if (id == rootId) {
        if (kind != schema.rootKind || parent.isNotEmpty || deleted) bad('the root is malformed');
        t._nodes[rootId]!._fields.addAll(f);
        continue;
      }
      if (!NodeIds.isValid(parent) || !isValidName(list) || !FractionalKeys.isValid(key, maxLength: opLimits.maxKeyLength)) {
        bad('node $id has a bad position');
      }
      t._nodes[id] = TreeNode._(id, kind, parent, list, key, f).._deleted = deleted;
    }
    for (final n in t._nodes.values) {
      if (n.id == rootId) continue;
      final p = t._nodes[n.parent];
      if (p == null) bad('the parent of ${n.id} does not exist');
      final cp = schema.childProblem(p.kind, n.list, n.kind);
      if (cp != null) bad(cp);
      t._link(n);
    }
    for (final n in t._nodes.values) {
      if (n.id != rootId && !n.deleted && schema.isSingle(t._nodes[n.parent]!.kind, n.list) &&
          t.children(n.parent, n.list).length > 1) {
        bad('${n.list} in ${n.parent} holds more than one node');
      }
    }
    for (final n in t._nodes.values) {
      var depth = 0;
      for (var a = n; a.id != rootId; a = t._nodes[a.parent]!) {
        if (++depth > limits.maxDepth) bad('a cycle or a node deeper than ${limits.maxDepth} at ${n.id}');
      }
    }
    for (final e in blobs.entries) {
      final b = e.value;
      if (b is! Map) bad('a blob is not an object');
      final Op op;
      try {
        op = opFromJsonBody(OpType.blob, b, opLimits);
      } on CollabDecodeError catch (err) {
        bad(err.message);
      }
      if (op is! BlobOp || op.hash != e.key) bad('blob ${e.key} is malformed');
      t._blobs[op.hash] = op;
    }
    return t;
  }

  /// What a reader sees: the visible nodes from the root down, children in order, tombstones left out.
  Map<String, Object?> visibleView() => _view(_nodes[rootId]!);

  Map<String, Object?> _view(TreeNode n) {
    final lists = (_children[n.id]?.keys.toList() ?? <String>[])..sort();
    return {
      'id': n.id,
      'kind': n.kind,
      'fields': Map<String, Object?>.unmodifiable(n.fields),
      'lists': {
        for (final l in lists)
          if (children(n.id, l).isNotEmpty) l: [for (final c in children(n.id, l)) _view(_nodes[c]!)],
      },
    };
  }

  TreeNode _visible(String id) {
    final n = _nodes[id];
    if (n == null) throw OpRejected(OpRejected.unknownNode, '$id does not exist');
    if (!isVisible(id)) throw OpRejected(OpRejected.targetDeleted, '$id is deleted');
    return n;
  }

  // A single list ([KindSpec.single]) takes [node] only while no other visible node sits there.
  void _singleCheck(TreeNode parent, String list, String node) {
    if (!schema.isSingle(parent.kind, list)) return;
    if (children(parent.id, list).any((id) => id != node)) {
      throw OpRejected(OpRejected.occupied, '$list in ${parent.id} already holds a node');
    }
  }

  void _fieldCheck(String kind, String field, Object? value) {
    final p = schema.fieldProblem(kind, field, value);
    if (p != null) throw OpRejected(OpRejected.schema, p);
  }

  // What puts [n]'s [field] back as it is now, for a trial's roll-back.
  static void _journalField(List<void Function()>? undo, TreeNode n, String field) {
    if (undo == null) return;
    final had = n._fields.containsKey(field), old = n._fields[field];
    undo.add(() {
      if (had) {
        n._fields[field] = old;
      } else {
        n._fields.remove(field);
      }
    });
  }

  void _write(TreeNode n, String field, Object? value) {
    if (value == null) {
      n._fields.remove(field);
    } else {
      n._fields[field] = freezeValue(value);
    }
  }

  int _depth(TreeNode n) {
    var d = 0;
    for (var a = n; a.id != rootId; a = _nodes[a.parent]!) {
      d++;
    }
    return d;
  }

  // How far the deepest descendant sits below n (0 for a leaf), tombstones included.
  int _height(TreeNode n, int level) {
    if (level > limits.maxDepth) return level;
    var h = 0;
    for (final ids in _children[n.id]?.values ?? const <Set<String>>[]) {
      for (final id in ids) {
        final c = 1 + _height(_nodes[id]!, level + 1);
        if (c > h) h = c;
      }
    }
    return h;
  }

  void _link(TreeNode n) => ((_children[n.parent] ??= {})[n.list] ??= <String>{}).add(n.id);

  void _unlink(TreeNode n) {
    final lists = _children[n.parent];
    final set = lists?[n.list];
    set?.remove(n.id);
    if (set != null && set.isEmpty) lists!.remove(n.list);
    if (lists != null && lists.isEmpty) _children.remove(n.parent);
  }
}

// Undo by author at the host: the inverse of each recent confirmed op, and a plan that undoes chosen ops of one
// author when nothing later depends on them, or names what does (a later change to the same node, something put
// inside what it added), as the AI connector's own undo refuses.
import 'dart:collection';

import '../ids.dart';
import '../ops.dart';
import '../tree.dart';

/// One confirmed op and its inverse (null: it has none, as `access`, `blob` and `checkpoint` ops).
class UndoEntry {
  const UndoEntry(this.op, this.inverse);
  final Op op;
  final Op? inverse;
  int get seq => op.seq!;
  String get author => op.author;
}

/// The host's recent confirmed ops with their inverses, oldest first, at most [capacity] (memory only: after a
/// restart only ops since the latest snapshot are here again, so older ones can't be undone).
class UndoLog {
  UndoLog({this.capacity = 4096});
  final int capacity;
  final _entries = ListQueue<UndoEntry>();
  final _bySeq = <int, UndoEntry>{};

  int get length => _entries.length;

  /// The oldest seq still held (0 when empty).
  int get oldest => _entries.isEmpty ? 0 : _entries.first.seq;

  void record(Op confirmed, Op? inverse) {
    final e = UndoEntry(confirmed, inverse);
    _entries.add(e);
    _bySeq[e.seq] = e;
    while (_entries.length > capacity) {
      _bySeq.remove(_entries.removeFirst().seq);
    }
  }

  void clear() {
    _entries.clear();
    _bySeq.clear();
  }

  UndoEntry? operator [](int seq) => _bySeq[seq];

  /// The seqs of [author]'s ops still held, oldest first.
  List<int> seqsBy(String author) => [for (final e in _entries) if (e.author == author) e.seq];

  /// The inverses that undo [seqs] (all [author]'s), newest first, with their authorship left to the caller; or
  /// why not. [tree] is the state now.
  ({List<Op> inverses, String? problem}) plan(String author, List<int> seqs, CollabTree tree) {
    if (seqs.isEmpty) return (inverses: const [], problem: 'Nothing to undo.');
    final want = seqs.toSet();
    final targets = <UndoEntry>[];
    for (final s in want) {
      final e = _bySeq[s];
      if (e == null) return (inverses: const [], problem: 'Change $s is too old to undo here (the host keeps the last $capacity).');
      if (e.author != author) return (inverses: const [], problem: 'Change $s is not by $author.');
      if (e.inverse == null) return (inverses: const [], problem: 'Change $s (${e.op.type.wire}) can\'t be undone.');
      targets.add(e);
    }
    targets.sort((a, b) => b.seq.compareTo(a.seq));
    for (final t in targets) {
      for (final later in _entries) {
        if (later.seq <= t.seq || want.contains(later.seq)) continue;
        final why = _conflict(t.op, later.op, tree);
        if (why != null) {
          return (inverses: const [], problem: 'Change ${t.seq} can\'t be undone: $why by ${later.author} (change ${later.seq}) depends on it.');
        }
      }
    }
    return (inverses: [for (final t in targets) t.inverse!], problem: null);
  }

  /// Why [later] depends on [undone], or null.
  static String? _conflict(Op undone, Op later, CollabTree tree) {
    bool inside(String? id, String root) {
      var n = id == null ? null : tree.node(id);
      for (var i = 0; n != null && i <= tree.limits.maxDepth + 1; i++) {
        if (n.id == root) return true;
        if (n.id == rootId) return false;
        n = tree.node(n.parent);
      }
      return false;
    }

    String? subject(Op o) => switch (o) {
          SetOp() => o.node,
          TextOp() => o.node,
          InsertOp() => o.node,
          MoveOp() => o.node,
          DeleteOp() => o.node,
          ReviveOp() => o.node,
          _ => null,
        };
    String? container(Op o) => switch (o) {
          InsertOp() => o.parent,
          MoveOp() => o.parent,
          _ => null,
        };
    switch (undone) {
      case SetOp(:final node, :final field) || TextOp(:final node, :final field):
        final f = switch (later) { SetOp() => later.field, TextOp() => later.field, _ => null };
        if (subject(later) == node && (f == field || later is DeleteOp || later is MoveOp)) return 'a later change to $node.$field';
      case InsertOp(:final node) || ReviveOp(:final node):
        if (inside(subject(later), node) || inside(container(later), node)) return 'a later change in $node';
      case DeleteOp(:final node) || MoveOp(:final node):
        if (subject(later) == node) return 'a later change to $node';
      default:
    }
    return null;
  }
}

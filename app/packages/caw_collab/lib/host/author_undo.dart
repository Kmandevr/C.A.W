// Undo by author at the host: the inverse of each recent confirmed op, and a plan that undoes chosen ops of one
// author when nothing later depends on them, or names what does (a later change to the same node, something put
// inside what it added), as the AI connector's own undo refuses. The log is capped by entries and by bytes, a request
// by the changes it names, and planning looks only at the later ops on the nodes involved.
import 'dart:collection';
import 'dart:math';

import '../codec.dart';
import '../ids.dart';
import '../ops.dart';
import '../tree.dart';

/// The most bytes the host's undo log holds (each op and its inverse as their binary encoding): past it the oldest
/// entries go (**[Assumption]** this package's number: ops may be up to [CollabLimits.maxOpBytes] each).
const int maxUndoLogBytes = 64 * 1024 * 1024;

/// The most changes one undo request may name.
const int maxUndoSeqs = 256;

/// One confirmed op and its inverse (null: it has none, as `access`, `blob` and `checkpoint` ops).
class UndoEntry {
  const UndoEntry(this.op, this.inverse, this.bytes);
  final Op op;
  final Op? inverse;

  /// What it counts against [UndoLog.maxBytes].
  final int bytes;
  int get seq => op.seq!;
  String get author => op.author;
}

String? _subject(Op o) => switch (o) {
      SetOp() => o.node,
      TextOp() => o.node,
      InsertOp() => o.node,
      MoveOp() => o.node,
      DeleteOp() => o.node,
      ReviveOp() => o.node,
      _ => null,
    };

String? _container(Op o) => switch (o) {
      InsertOp() => o.parent,
      MoveOp() => o.parent,
      _ => null,
    };

/// The host's recent confirmed ops with their inverses, oldest first, at most [capacity] of them and [maxBytes] in
/// all (memory only: after a restart only ops since the latest snapshot are here again, so older ones can't be
/// undone). Each node's ops are indexed, so a plan reads only the later ops on the nodes it undoes.
class UndoLog {
  UndoLog({this.capacity = 4096, this.maxBytes = maxUndoLogBytes});
  final int capacity, maxBytes;
  final _entries = ListQueue<UndoEntry>();
  final _bySeq = <int, UndoEntry>{};
  // Node id -> the entries whose op names it (as its subject or the parent it goes into), oldest first.
  final _byNode = <String, ListQueue<UndoEntry>>{};
  int _bytes = 0;

  int get length => _entries.length;

  /// What the entries held count against [maxBytes].
  int get bytes => _bytes;

  /// The oldest seq still held (0 when empty).
  int get oldest => _entries.isEmpty ? 0 : _entries.first.seq;

  static Iterable<String> _nodesOf(Op op) {
    final s = _subject(op), c = _container(op);
    return [?s, if (c != null && c != s) c];
  }

  /// Keeps [confirmed] and its [inverse]; [opBytes] is the op's encoded size when the caller has it. The oldest
  /// entries go while the log is over [capacity] or [maxBytes].
  void record(Op confirmed, Op? inverse, {int? opBytes}) {
    final size = (opBytes ?? encodeOpBinary(confirmed).length) + (inverse == null ? 0 : encodeOpBinary(inverse).length);
    final e = UndoEntry(confirmed, inverse, size);
    _entries.add(e);
    _bySeq[e.seq] = e;
    _bytes += size;
    for (final n in _nodesOf(confirmed)) {
      (_byNode[n] ??= ListQueue<UndoEntry>()).add(e);
    }
    while (_entries.isNotEmpty && (_entries.length > capacity || _bytes > maxBytes)) {
      final old = _entries.removeFirst();
      _bySeq.remove(old.seq);
      _bytes -= old.bytes;
      for (final n in _nodesOf(old.op)) {
        final q = _byNode[n];
        // Entries leave in the order they came, so the oldest is first in every list it is in.
        if (q != null && q.isNotEmpty && identical(q.first, old)) q.removeFirst();
        if (q != null && q.isEmpty) _byNode.remove(n);
      }
    }
  }

  void clear() {
    _entries.clear();
    _bySeq.clear();
    _byNode.clear();
    _bytes = 0;
  }

  UndoEntry? operator [](int seq) => _bySeq[seq];

  /// The seqs of [author]'s ops still held, oldest first.
  List<int> seqsBy(String author) => [for (final e in _entries) if (e.author == author) e.seq];

  /// The entries that undo [seqs] (all [author]'s, each with an inverse), newest first; or why not. It reads only
  /// the log, so a request is checked this far (and for permission) before any planning.
  ({List<UndoEntry> targets, String? problem}) targets(String author, List<int> seqs) {
    if (seqs.isEmpty) return (targets: const [], problem: 'Nothing to undo.');
    if (seqs.length > maxUndoSeqs) return (targets: const [], problem: 'At most $maxUndoSeqs changes in one undo.');
    final targets = <UndoEntry>[];
    for (final s in seqs.toSet()) {
      final e = _bySeq[s];
      if (e == null) return (targets: const [], problem: 'Change $s is too old to undo here (the host keeps only its recent changes).');
      if (e.author != author) return (targets: const [], problem: 'Change $s is not by $author.');
      if (e.inverse == null) return (targets: const [], problem: 'Change $s (${e.op.type.wire}) can\'t be undone.');
      targets.add(e);
    }
    targets.sort((a, b) => b.seq.compareTo(a.seq));
    return (targets: targets, problem: null);
  }

  /// Why a later op (not one of [targets]) depends on one of them, or null. [tree] is the state now. A change to a
  /// field or a node reads only that node's later ops; what was put inside an added node is found in one pass over
  /// the ops after the oldest insert or revive, each walking up its ancestors once.
  String? dependents(List<UndoEntry> targets, CollabTree tree) {
    final want = {for (final t in targets) t.seq};
    String why(UndoEntry t, String what, UndoEntry later) =>
        'Change ${t.seq} can\'t be undone: $what by ${later.author} (change ${later.seq}) depends on it.';
    final added = <String, UndoEntry>{};
    for (final t in targets) {
      switch (t.op) {
        case SetOp(:final node, :final field) || TextOp(:final node, :final field):
          for (final later in _byNode[node] ?? const <UndoEntry>[]) {
            if (later.seq <= t.seq || want.contains(later.seq) || _subject(later.op) != node) continue;
            final o = later.op;
            final f = switch (o) { SetOp() => o.field, TextOp() => o.field, _ => null };
            if (f == field || o is DeleteOp || o is MoveOp) return why(t, 'a later change to $node.$field', later);
          }
        case DeleteOp(:final node) || MoveOp(:final node):
          for (final later in _byNode[node] ?? const <UndoEntry>[]) {
            if (later.seq <= t.seq || want.contains(later.seq) || _subject(later.op) != node) continue;
            return why(t, 'a later change to $node', later);
          }
        case InsertOp(:final node) || ReviveOp(:final node):
          final had = added[node];
          if (had == null || had.seq > t.seq) added[node] = t;
        default:
      }
    }
    if (added.isEmpty) return null;
    final from = added.values.map((t) => t.seq).reduce(min);
    // Newest first, back to the oldest insert or revive (a ListQueue reads by index at once).
    for (var i = _entries.length - 1; i >= 0; i--) {
      final later = _entries.elementAt(i);
      if (later.seq <= from) break;
      if (want.contains(later.seq)) continue;
      for (final id in _nodesOf(later.op)) {
        var n = tree.node(id);
        for (var d = 0; n != null && d <= tree.limits.maxDepth + 1; d++) {
          final t = added[n.id];
          if (t != null && t.seq < later.seq) return why(t, 'a later change in ${n.id}', later);
          if (n.id == rootId) break;
          n = tree.node(n.parent);
        }
      }
    }
    return null;
  }

  /// The inverses that undo [seqs] (all [author]'s), newest first, with their authorship left to the caller; or
  /// why not. [tree] is the state now.
  ({List<Op> inverses, String? problem}) plan(String author, List<int> seqs, CollabTree tree) {
    final found = targets(author, seqs);
    if (found.problem != null) return (inverses: const [], problem: found.problem);
    final problem = dependents(found.targets, tree);
    if (problem != null) return (inverses: const [], problem: problem);
    return (inverses: [for (final t in found.targets) t.inverse!], problem: null);
  }
}

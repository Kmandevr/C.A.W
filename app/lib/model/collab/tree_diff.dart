// The ops that turn one shared tree into another (two trees of one schema): what a device's edited project, as a
// tree (project_tree.dart), sends to its session, and what the session's tree changed against it. Sets for fields
// that differ, inserts for new nodes, moves for nodes that changed place or order, revives for nodes brought back
// and deletes for nodes gone; deletes come last so a node moved out of a deleted one moves first.
import 'package:caw_collab/caw_collab.dart';

/// The ops that turn [from] into [to], with [author] as their author and no sequence numbers (a client stamps its
/// own). Applied in order to [from] they give [to], except where a node can't be brought back (its old parent is
/// gone, or a deleted ancestor hides it): that node and what is under it are left out.
List<Op> treeDiff(CollabTree from, CollabTree to, {String author = 'local'}) {
  final ops = <Op>[], deletes = <Op>[];
  final schema = to.schema;

  void sync(String id, {bool fresh = false}) {
    final w = to.node(id)!;
    final h = fresh ? null : from.node(id);
    if (h != null) {
      for (final f in {...w.fields.keys, ...h.fields.keys}) {
        if (canonicalJson(w.fields[f]) == canonicalJson(h.fields[f])) continue;
        ops.add(SetOp(node: id, field: f, value: w.fields[f], author: author, clientSeq: 0, baseSeq: 0));
      }
    }
    for (final list in schema.kinds[w.kind]?.lists.keys ?? const <String>[]) {
      final have = h == null ? const <String>[] : from.children(id, list);
      final wanted = to.children(id, list);
      for (final c in have) {
        // Gone everywhere in [to]; a node [to] holds elsewhere moves there instead.
        if (!to.isVisible(c)) deletes.add(DeleteOp(node: c, author: author, clientSeq: 0, baseSeq: 0));
      }
      // The nodes that stay where they are: the longest run of [wanted] already in this list in the same order.
      final at = {for (var i = 0; i < have.length; i++) have[i]: i};
      final kept = _longestRun([for (final c in wanted) at[c] ?? -1]).map((i) => wanted[i]).toSet();
      // The key of the next kept node after each place, in one pass from the end.
      final nextKept = List<String?>.filled(wanted.length, null);
      String? after;
      for (var i = wanted.length - 1; i >= 0; i--) {
        nextKept[i] = after;
        if (kept.contains(wanted[i])) after = from.node(wanted[i])!.key;
      }
      String? prev;
      for (var i = 0; i < wanted.length; i++) {
        final c = wanted[i];
        if (kept.contains(c)) {
          prev = from.node(c)!.key;
          sync(c);
          continue;
        }
        final next = nextKept[i];
        final String key;
        try {
          key = FractionalKeys.between(prev, next);
        } on ArgumentError {
          // Neighbours with one key (a tie the host broke by id): placed after the previous one.
          prev = FractionalKeys.between(prev, null);
          _place(from, to, c, id, list, prev, ops, author, sync);
          continue;
        }
        prev = key;
        _place(from, to, c, id, list, key, ops, author, sync);
      }
    }
  }

  sync(rootId);
  return [...ops, ...deletes];
}

/// Puts [c] at [key] of [parent]'s [list]: inserted when [from] lacks it, else revived and moved there.
void _place(CollabTree from, CollabTree to, String c, String parent, String list, String key, List<Op> ops, String author,
    void Function(String id, {bool fresh}) sync) {
  final n = from.node(c);
  if (n == null) {
    final w = to.node(c)!;
    ops.add(InsertOp(
        parent: parent, list: list, node: c, key: key, kind: w.kind, fields: w.fields, author: author, clientSeq: 0, baseSeq: 0));
    sync(c, fresh: true);
    return;
  }
  if (!from.isVisible(c)) {
    // Only a node deleted itself, under a parent still there, can come back.
    if (!n.deleted || !from.isVisible(n.parent)) return;
    ops.add(ReviveOp(node: c, author: author, clientSeq: 0, baseSeq: 0));
  }
  if (n.parent != parent || n.list != list || n.key != key) {
    ops.add(MoveOp(node: c, parent: parent, list: list, key: key, author: author, clientSeq: 0, baseSeq: 0));
  }
  sync(c);
}

/// The indices of the longest strictly increasing run of [seq]'s non-negative values (patience sorting).
List<int> _longestRun(List<int> seq) {
  final tails = <int>[], prev = List<int>.filled(seq.length, -1);
  for (var i = 0; i < seq.length; i++) {
    final v = seq[i];
    if (v < 0) continue;
    var lo = 0, hi = tails.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (seq[tails[mid]] < v) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo > 0) prev[i] = tails[lo - 1];
    if (lo == tails.length) {
      tails.add(i);
    } else {
      tails[lo] = i;
    }
  }
  final out = <int>[];
  for (var i = tails.isEmpty ? -1 : tails.last; i >= 0; i = prev[i]) {
    out.add(i);
  }
  return out.reversed.toList();
}

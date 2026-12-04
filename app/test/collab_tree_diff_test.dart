// The ops between two shared trees (lib/model/collab/tree_diff.dart): applied to the first they give the second, for
// field sets, new nodes and subtrees, reorders, moves between parents, a node brought back and deletes, with no op
// when nothing differs.
import 'dart:convert';

import 'package:caw/model/collab/project_tree.dart';
import 'package:caw/model/collab/tree_diff.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/project.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

ProjectDoc song() => ProjectDoc(id: 'song', name: 'Song', bpm: 120, modules: [
      ModuleDoc(id: 'pmain0001', name: 'Main', source: '---\nkind: pattern\n---\n0 C2 1 1\n'),
    ], layers: [
      for (final (i, n) in ['tdrums001', 'tbass0001', 'tkeys0001', 'tlead0001'].indexed)
        LayerDoc(id: n, name: n, color: i, components: [ComponentUseDoc('org.caw.eq', {'gain': 0.5})], clips: [
          ClipDoc(id: 'c${n.substring(1, 6)}01', patternId: 'pmain0001', startSteps: 0, lengthSteps: 16),
          ClipDoc(id: 'c${n.substring(1, 6)}02', patternId: 'pmain0001', startSteps: 16, lengthSteps: 16),
        ]),
    ])
  ..settleIds();

/// A copy of [p] with the same ids.
ProjectDoc copyOf(ProjectDoc p) => ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);

/// [from] with [diff]'s ops applied, as its visible project.
String applied(CollabTree from, CollabTree to) {
  final copy = CollabTree.fromSnapshot(projectSchema, from.snapshot());
  for (final op in treeDiff(from, to)) {
    copy.apply(op);
  }
  return canonicalJson(copy.visibleView());
}

void main() {
  test('nothing differs: no ops', () {
    final a = song();
    expect(treeDiff(ProjectTree.toTree(a), ProjectTree.toTree(copyOf(a))), isEmpty);
  });

  test('sets, a new track, a reorder, a clip moved to another track and a delete all land', () {
    final a = song(), b = copyOf(a);
    b.bpm = 96;
    b.layers[0].volume = 0.4;
    b.layers.add(LayerDoc(id: 'tpads0001', name: 'Pads', color: 5, clips: [
      ClipDoc(id: 'cpads0001', patternId: 'pmain0001', startSteps: 0, lengthSteps: 8),
    ]));
    // The last track first, and one clip of the drums onto the bass.
    b.layers.insert(0, b.layers.removeAt(3));
    b.layers[2].clips.add(b.layers[1].clips.removeAt(1));
    b.layers.removeWhere((l) => l.id == 'tkeys0001');
    final from = ProjectTree.toTree(a), to = ProjectTree.toTree(b);
    final ops = treeDiff(from, to);
    expect(ops.whereType<MoveOp>(), hasLength(2), reason: 'one track moves, one clip moves; the rest stay');
    expect(ops.last, isA<DeleteOp>(), reason: 'deletes come last');
    expect(applied(from, to), canonicalJson(to.visibleView()));
    final back = ProjectTree.fromTree(CollabTree.fromSnapshot(projectSchema, from.snapshot())..applyAll(treeDiff(from, to)));
    expect(back.layers.map((l) => l.id), ['tlead0001', 'tdrums001', 'tbass0001', 'tpads0001']);
    expect(back.layers[2].clips.map((c) => c.id), contains('cdrums02'));
  });

  test('a deleted track comes back by a revive, with its subtree', () {
    final a = song(), b = copyOf(a);
    final from = ProjectTree.toTree(a);
    from.apply(DeleteOp(node: 'tbass0001', author: 'x', clientSeq: 0, baseSeq: 0));
    final ops = treeDiff(from, ProjectTree.toTree(b));
    expect(ops.whereType<ReviveOp>().single.node, 'tbass0001');
    expect(ops.whereType<InsertOp>(), isEmpty);
    expect(applied(from, ProjectTree.toTree(b)), canonicalJson(ProjectTree.toTree(b).visibleView()));
  });
}

extension on CollabTree {
  void applyAll(List<Op> ops) {
    for (final op in ops) {
      apply(op);
    }
  }
}

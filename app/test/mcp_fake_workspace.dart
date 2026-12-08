// A workspace for the AI connector's tests: a project-schema tree in memory with two tracks and a pattern, no app.
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

class FakeWorkspace implements AgentWorkspace {
  FakeWorkspace() {
    void add(String parent, String list, String node, String kind, Map<String, Object?> fields, String key) =>
        tree.apply(InsertOp(parent: parent, list: list, node: node, key: key, kind: kind, fields: fields, author: 'seed', clientSeq: 0, baseSeq: 0));
    tree.apply(SetOp(node: rootId, field: 'name', value: 'Song', author: 'seed', clientSeq: 0, baseSeq: 0));
    tree.apply(SetOp(node: rootId, field: 'bpm', value: 120, author: 'seed', clientSeq: 0, baseSeq: 0));
    add(rootId, 'tracks', 'tdrums001', 'track', {'id': 'tdrums001', 'name': 'Drums', 'volume': 0.8}, 'V');
    add(rootId, 'tracks', 'tbass0001', 'track', {'id': 'tbass0001', 'name': 'Bass', 'volume': 0.7}, 'W');
    add(rootId, 'patterns', 'pbeat0001', 'pattern', {'id': 'pbeat0001', 'name': 'Beat', 'source': '0 C2 1 1'}, 'V');
    add('tdrums001', 'clips', 'cclip0001', 'clip', {'id': 'cclip0001', 'start_steps': 0}, 'V');
  }

  CollabTree tree = CollabTree(projectSchema);
  String? blocked;
  String? invalidWhen;  // a field name: a tree whose root has it is "not a valid project"
  int commits = 0;
  final Set<String> lastTouched = {};
  bool trustNative = false;

  @override
  CollabTree? readTree() => CollabTree.fromSnapshot(projectSchema, tree.snapshot());

  @override
  Map<String, Object?> status() => {'project': tree.node(rootId)!.fields['name']};

  @override
  String? get editBlocked => blocked;

  @override
  String? check(CollabTree next) =>
      invalidWhen != null && next.node(rootId)!.fields.containsKey(invalidWhen) ? '$invalidWhen is not allowed' : null;

  @override
  void commit(CollabTree next, Set<String> touched, String label) {
    tree = CollabTree.fromSnapshot(projectSchema, next.snapshot());
    commits++;
    lastTouched
      ..clear()
      ..addAll(touched);
  }

  @override
  bool isNative(Op op, CollabTree before) => op is SetOp && op.node == rootId && op.field == 'cpp_components';

  @override
  bool nativeTrusted(Op op, CollabTree before) => trustNative;

  @override
  AgentRenderer get renderer => const UnavailableRenderer();
}

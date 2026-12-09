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
  String? project = 'proj1';
  AgentIdentity? lastAgent;
  int opsForCalls = 0;

  @override
  CollabTree? readTree() => CollabTree.fromSnapshot(projectSchema, tree.snapshot());

  @override
  Map<String, Object?> status() => {'project': tree.node(rootId)!.fields['name']};

  @override
  String? get editBlocked => blocked;

  /// Whether the fake project is a live session's song.
  bool live = false;

  @override
  bool get liveSession => live;

  @override
  String? check(CollabTree next) =>
      invalidWhen != null && next.node(rootId)!.fields.containsKey(invalidWhen) ? '$invalidWhen is not allowed' : null;

  @override
  String? get projectId => project;

  @override
  void commit(CollabTree next, Set<String> touched, String label, AgentIdentity agent) {
    lastAgent = agent;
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
  List<NativeChange> describeNative(Op op, CollabTree before) {
    if (op is! SetOp || op.field != 'cpp_components') return const [];
    String? src(Object? v) => v is List && v.isNotEmpty && v.first is Map ? (((v.first as Map)['files'] as Map?)?['main.cpp'] as String?) : null;
    return [NativeChange(component: 'comp', file: 'main.cpp', before: src(before.node(rootId)!.fields['cpp_components']), after: src(op.value))];
  }

  /// Sets a track's name or a pattern's source; anything else is refused.
  @override
  List<Op> opsFor(AgentAction action, CollabTree current) {
    opsForCalls++;
    Op set(String node, String field, Object? value) => SetOp(node: node, field: field, value: value, author: 'agent', clientSeq: 0, baseSeq: 0);
    return switch (action) {
      SetTrackAction(:final track, :final name?) when current.node(track) != null => [set(track, 'name', name)],
      WritePatternAction(:final id?, :final source) when current.node(id) != null => [set(id, 'source', source)],
      BatchAction() => () {
          final out = <Op>[];
          runBatchSteps(action, (s) => out.addAll(opsFor(s, current)));
          return out;
        }(),
      _ => throw ArgumentError('Not in this fake'),
    };
  }

  @override
  List<Map<String, Object?>> trackTemplates() => const [{'id': 'tpl1', 'name': 'Kick', 'summary': 'A kick'}];

  @override
  List<Map<String, Object?>> components({String? role, List<String>? ids}) => const [];

  @override
  Map<String, Object?>? componentParams(String component, {String? prefix, String? group, List<String>? ids, String? search}) =>
      null;

  @override
  Map<String, Object?>? deviceParams(String device, {String? prefix, bool all = false}) => null;

  @override
  String get viewKey => '';

  @override
  Future<Map<String, Object?>> duplicateProject({String? name, required bool open}) async =>
      throw const EditRefused('This host can\'t copy projects');

  @override
  List<String> warningsFor(Set<String> nodes) => const [];

  @override
  List<Map<String, Object?>> presets({String? component, String? kind}) => const [{'preset': 'Init', 'name': 'Init', 'kind': 'device', 'source': 'built-in', 'component': 'org.caw.flagship'}];

  /// What caw_context answers.
  Map<String, Object?> contextData = const {'playhead': {'bar': 1, 'beat': 1.0}};

  @override
  Map<String, Object?>? context() => contextData;

  @override
  String? patternText(String pattern) => null;

  @override
  Map<String, Object?>? readNotes(String node) =>
      tree.node(node)?.kind == 'pattern' ? {'id': node, 'text': tree.node(node)!.fields['source'], 'notes': const []} : null;

  /// What caw_harmony answers (null: no project).
  Map<String, Object?>? harmonyData = const {'bars': []};

  @override
  Map<String, Object?>? harmony(Map<String, Object?> args) => harmonyData;

  @override
  Map<String, Object?>? clipTimes(String node) => tree.node(node)?.kind == 'clip' ? const {'range': 'bar 1'} : null;

  /// The renderer the tools see.
  AgentRenderer render = const UnavailableRenderer();

  @override
  AgentRenderer get renderer => render;
}

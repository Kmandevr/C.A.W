// The app's side of the AI connector without the app: an AgentProjectHost over a ProjectDoc in memory, with a gain
// effect as its only component, for the workspace's tests.
import 'package:caw/engine/component_info.dart';
import 'package:caw/engine/engine.dart' show NativeComponentTrust;
import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/templates.dart';
import 'package:caw/model/user_presets.dart';
import 'package:caw_collab/mcp.dart';

class FakeAgentHost implements AgentProjectHost {
  FakeAgentHost(this.project);

  @override
  ProjectDoc project;

  /// Null: the tests change [project] in place, so the workspace rebuilds its tree on every read.
  @override
  int? get projectGen => null;

  @override
  String? editBlocked;

  @override
  bool liveSession = false;

  @override
  AgentView view = const AgentView();

  List<ProjectOp> touched = [];
  AgentIdentity? agent;
  NativeComponentTrust? trust;

  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent) {
    project = next;
    this.touched = touched.toList();
    this.agent = agent;
  }

  /// What caw_duplicate_project asked for.
  final duplicated = <({String? name, bool open})>[];

  /// The renders' wait for the engine (AgentRenderHost.engineSettled, for the subclasses that render).
  int settles = 0;
  Future<void> engineSettled() async => settles++;

  @override
  Future<({String id, String name})> duplicateProject({String? name, required bool open}) async {
    duplicated.add((name: name, open: open));
    return (id: 'pcopy', name: name ?? '${project.name} copy');
  }

  @override
  NativeComponentTrust? trustFor(String componentId, String fingerprint) => trust;

  @override
  Map<String, Object?> status() => {'project': project.name};

  @override
  List<TemplateDoc> trackTemplates = [];

  @override
  List<UserPreset> userPresets = [];

  @override
  List<NativeComponentInfo> components = const [
    NativeComponentInfo(id: 'caw.gain', name: 'Gain', role: 'effect', parameters: [
      ComponentParameterInfo(id: 'gain', name: 'Gain', defaultValue: 1, min: 0, max: 2),
    ]),
  ];
}

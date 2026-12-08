// The open project as the AI connector's workspace: the project as a caw_collab tree, checked back through the
// project file's own reader, and the AI's edit applied as another author's change (no step of the user's undo; the
// user's own steps skip what it changed). Native code: changing a C++ component's source asks unless the user's
// existing trust choice already covers that exact source.
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../../engine/engine.dart' show NativeComponentTrust;
import '../app_state.dart';
import '../collab/project_ops.dart' show ProjectDelete, ProjectOp;
import '../collab/project_tree.dart';
import '../cpp_component.dart';
import '../native_trust.dart';
import '../project.dart';

/// What the workspace needs from the app, so it can be tested without an engine.
abstract interface class AgentProjectHost {
  /// The open project.
  ProjectDoc get project;

  /// Why the project can't take an edit now, or null.
  String? get editBlocked;

  /// Makes [next] the open project as another author's edit; [touched] names what it changed.
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched);

  /// The user's trust choice for exactly [fingerprint] of [componentId] (null: none, it would ask).
  NativeComponentTrust? trustFor(String componentId, String fingerprint);

  /// Name, tempo and the like for `caw_status`.
  Map<String, Object?> status();
}

/// The workspace over an [AgentProjectHost].
class AppAgentWorkspace implements AgentWorkspace {
  AppAgentWorkspace(this.host, {this.renderer = const UnavailableRenderer()});

  final AgentProjectHost host;

  static const _cppField = 'cpp_components';

  @override
  final AgentRenderer renderer;

  @override
  CollabTree? readTree() => ProjectTree.toTree(host.project, author: agentAuthor);

  @override
  Map<String, Object?> status() => host.status();

  @override
  String? get editBlocked => host.editBlocked;

  @override
  String? check(CollabTree next) {
    try {
      ProjectTree.fromTree(next, local: host.project, id: host.project.id);
      return null;
    } on Object catch (e) {
      final text = '$e';
      return text.length > 300 ? '${text.substring(0, 300)}…' : text;
    }
  }

  @override
  void commit(CollabTree next, Set<String> touched, String label) {
    final ProjectDoc doc;
    try {
      doc = ProjectTree.fromTree(next, local: host.project, id: host.project.id);
    } on Object catch (e) {
      throw StateError('The project reader refused the edit: $e');
    }
    // Conservative: every touched node counts as changed as a whole, so none of the user's own undo steps puts back
    // something the AI changed since.
    host.applyAgentProject(doc, [
      for (final id in touched) ProjectDelete(_projectId(next, id)),
    ]);
  }

  /// The project's own id for node [id] (a track's, clip's or pattern's `id` field), else the node id (a device's,
  /// send's or lane's uid).
  static String _projectId(CollabTree t, String id) {
    final f = t.node(id)?.fields['id'];
    return f is String ? f : id;
  }

  @override
  bool isNative(Op op, CollabTree before) => op is SetOp && op.node == rootId && op.field == _cppField;

  @override
  bool nativeTrusted(Op op, CollabTree before) {
    if (op is! SetOp) return false;
    final had = _fingerprints(before.node(rootId)?.fields[_cppField]);
    final now = _fingerprints(op.value);
    if (now == null || had == null) return false;
    for (final e in now.entries) {
      if (had[e.key] == e.value) continue;  // that component's source is unchanged
      if (host.trustFor(e.key, e.value) != NativeComponentTrust.trusted) return false;
    }
    return true;
  }

  /// Each component's source fingerprint, by component id; null when [value] isn't a list of components.
  static Map<String, String>? _fingerprints(Object? value) {
    if (value == null) return const {};
    if (value is! List) return null;
    final out = <String, String>{};
    try {
      for (final c in value) {
        if (c is! Map) return null;
        final doc = CppComponentDoc.fromJson(Map<String, dynamic>.from(c));
        out[doc.componentId] = NativeTrustStore.sourceFingerprint(doc);
      }
    } on Object {
      return null;
    }
    return out;
  }
}

/// [AgentProjectHost] over the running app.
class AppStateAgentHost implements AgentProjectHost {
  AppStateAgentHost(this.state);
  final AppState state;

  @override
  ProjectDoc get project => state.project;

  @override
  String? get editBlocked {
    if (state.starting) return 'C.A.W is still starting';
    if (state.sessionSongWaits) return 'The user is recording or previewing: try again in a moment';
    return null;
  }

  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched) => state.applySessionSong(next, touched);

  @override
  NativeComponentTrust? trustFor(String componentId, String fingerprint) =>
      state.nativeComponents?.trust.decide(componentId, fingerprint);

  @override
  Map<String, Object?> status() => {
        'project': state.project.name,
        'bpm': state.project.bpm,
        'tracks': state.project.layers.length,
        'patterns': state.project.modules.length,
      };
}

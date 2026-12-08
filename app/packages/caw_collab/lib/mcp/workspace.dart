// What the AI connector's tools need from the app: the open project as a shared-document tree, a check that a tree is
// still a valid project, a way to commit the AI's edit, the native-code gate, and rendering (unavailable for now).
import '../ops.dart';
import '../tree.dart';

/// The app's side of the connector. Every method runs on the app's own isolate, between frames.
abstract interface class AgentWorkspace {
  /// A copy of the open project's tree that the caller may change, or null when no project is open.
  CollabTree? readTree();

  /// The project's name, its tempo, whether it plays, and the like: state that isn't in the tree, for `caw_status`.
  Map<String, Object?> status();

  /// Why the agent may not edit now (no project open, a session-only copy, a recording), or null when it may.
  String? get editBlocked;

  /// Why [next] can't become the project (the project reader refuses it), or null when it can.
  String? check(CollabTree next);

  /// Makes [next] the open project, as one edit by the agent (another author: it is no step of the user's own undo,
  /// and the user's own steps skip what it changed). [touched] names the nodes it changed. Throws [StateError] when
  /// the project can't take it.
  void commit(CollabTree next, Set<String> touched, String label);

  /// Whether [op] touches native code (a C++ component's source or a native plug-in), checked against [before].
  bool isNative(Op op, CollabTree before);

  /// Whether the user's existing trust choice already allows what [op] does with native code.
  bool nativeTrusted(Op op, CollabTree before);

  /// Rendering and analysis; [UnavailableRenderer] until the headless engine path exists.
  AgentRenderer get renderer;
}

/// What a render or an analysis gives back.
class RenderOutcome {
  const RenderOutcome.unavailable(this.reason)
      : available = false,
        data = const {};
  const RenderOutcome.done(this.data)
      : available = true,
        reason = null;

  final bool available;
  final String? reason;
  final Map<String, Object?> data;

  Map<String, Object?> toJson() => {'available': available, if (reason != null) 'reason': reason, ...data};
}

/// Renders or analyses part of the project for the AI.
abstract interface class AgentRenderer {
  Future<RenderOutcome> render(Map<String, Object?> request);
  Future<RenderOutcome> analyse(Map<String, Object?> request);
}

/// The renderer when there is no engine behind the connector.
class UnavailableRenderer implements AgentRenderer {
  const UnavailableRenderer([this.reason = 'C.A.W has no renderer for AI clients yet: render in your own tools, or ask the user to play it']);
  final String reason;

  @override
  Future<RenderOutcome> render(Map<String, Object?> request) async => RenderOutcome.unavailable(reason);

  @override
  Future<RenderOutcome> analyse(Map<String, Object?> request) async => RenderOutcome.unavailable(reason);
}

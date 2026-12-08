// What the AI connector's tools need from the app: the open project as a shared-document tree, a check that a tree is
// still a valid project, a way to commit an AI's edit under its identity, the native-code gate with the full source
// a change shows, the higher-level actions the app turns into ops, and rendering (unavailable for now).
import '../ops.dart';
import '../tree.dart';
import 'permissions.dart';

/// The app's side of the connector. Every method runs on the app's own isolate, between frames.
abstract interface class AgentWorkspace {
  /// A copy of the open project's tree that the caller may change, or null when no project is open.
  CollabTree? readTree();

  /// The open project's id (an edit is undone only on the project it was made on), or null.
  String? get projectId;

  /// The project's name, its tempo and the like: state that isn't in the tree, for `caw_status`.
  Map<String, Object?> status();

  /// Why AI clients may not edit now (no project open, a recording), or null when they may.
  String? get editBlocked;

  /// Whether the open project is a live session's song: the AI's edits then go to the session as its own member's
  /// ops, and native code always asks the user (owner, 2026-12-08).
  bool get liveSession;

  /// Why [next] can't become the project (the project reader refuses it, a C++ component id is repeated), or null.
  String? check(CollabTree next);

  /// Makes [next] the open project, as one edit by [agent] (another author: no step of the user's own undo, and
  /// the user's own steps skip what it changed). [touched] names the nodes it changed. Throws [StateError] when
  /// the project can't take it.
  void commit(CollabTree next, Set<String> touched, String label, AgentIdentity agent);

  /// Whether [op] touches native code (a C++ component's source, a device that loads one, a native plug-in),
  /// checked against [before] (the tree just before [op]).
  bool isNative(Op op, CollabTree before);

  /// Whether the user's existing trust choice already allows what [op] does with native code.
  bool nativeTrusted(Op op, CollabTree before);

  /// The native source [op] changes, whole: one entry per file, for the approval prompt (never cut short).
  List<NativeChange> describeNative(Op op, CollabTree before);

  /// The ops that carry out [action] on [current] (the app builds them with its own model), or throws
  /// [ArgumentError] with a reason the AI can act on.
  List<Op> opsFor(AgentAction action, CollabTree current);

  /// Track templates an AI may add from: each `{id, name, summary}`.
  List<Map<String, Object?>> trackTemplates();

  /// Components a device can be: each `{id, name, role, parameters: [{id, name, min, max, default}]}`.
  List<Map<String, Object?>> components();

  /// Rendering and analysis; [UnavailableRenderer] until the headless engine path exists.
  AgentRenderer get renderer;
}

/// One native source file a change touches: its text before and after, whole (null: the file is new, or removed).
class NativeChange {
  const NativeChange({required this.component, required this.file, this.before, this.after});
  final String component, file;
  final String? before, after;

  Map<String, Object?> toJson() => {'component': component, 'file': file, 'before': before, 'after': after};
}

/// A higher-level change an AI asks for; the app turns it into tree ops ([AgentWorkspace.opsFor]).
sealed class AgentAction {
  const AgentAction();
}

/// A new track: from track template [templateId], or empty, named [name].
class AddTrackAction extends AgentAction {
  const AddTrackAction({this.templateId, this.name});
  final String? templateId, name;
}

/// Writes pattern [id]'s source (both what the editor shows and what plays), or adds a pattern when [id] is null.
class WritePatternAction extends AgentAction {
  const WritePatternAction({this.id, this.name, required this.source});
  final String? id, name;
  final String source;
}

/// Sets a device's parameter [param] to [value]. [device] is the device's node id (its uid).
class SetParameterAction extends AgentAction {
  const SetParameterAction({required this.device, required this.param, required this.value});
  final String device, param;
  final double value;
}

/// Changes a track's mix and name: only the fields given.
class SetTrackAction extends AgentAction {
  const SetTrackAction({required this.track, this.name, this.volume, this.pan, this.mute, this.solo});
  final String track;
  final String? name;
  final double? volume, pan;
  final bool? mute, solo;
}

/// Adds a device of component [component] to [track] (or the master when null), as its instrument or an effect.
class AddDeviceAction extends AgentAction {
  const AddDeviceAction({this.track, required this.component, this.instrument = false});
  final String? track;
  final String component;
  final bool instrument;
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

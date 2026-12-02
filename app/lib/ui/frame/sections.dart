// The app's three main sections (Build, Files, Arrange), which one is in front, Build's open files, and what can be
// dragged between them. Screens reach it with SectionController.of(context); the frame (shell.dart) shows it.
import 'package:flutter/widgets.dart';

/// The three main tab types (owner, 2026-11-09, `docs/decisions.md` "The app's layout").
enum Section { build, files, arrange }

/// What a Build tab edits: a project C++ component (by its component id) or a pattern (by its module id).
enum BuildTabKind { cpp, pattern }

@immutable
class BuildTab {
  const BuildTab(this.kind, this.id);
  final BuildTabKind kind;
  final String id;

  @override
  bool operator ==(Object other) => other is BuildTab && other.kind == kind && other.id == id;
  @override
  int get hashCode => Object.hash(kind, id);
}

/// The section in front and Build's open tabs. A screen that opens something elsewhere (Files opening a C++
/// source, an FX card opening its code) calls [openBuild] or [show]; the frame follows.
class SectionController extends ChangeNotifier {
  Section _current = Section.arrange;
  Section get current => _current;

  final List<BuildTab> _tabs = [];
  List<BuildTab> get buildTabs => List.unmodifiable(_tabs);
  BuildTab? _activeTab;
  BuildTab? get activeBuildTab => _activeTab != null && _tabs.contains(_activeTab) ? _activeTab : _tabs.lastOrNull;

  /// The track Arrange is focused on (the focus view), or null for all tracks.
  String? _focusedLayer;
  String? get focusedLayer => _focusedLayer;

  /// The top bars (the status row, Arrange's toolbar). They hide only on a deliberate pull of their handle
  /// (owner, 2026-11-10: "Hide only on a deliberate pull"); scrolling never hides them.
  final ValueNotifier<bool> barsShown = ValueNotifier(true);

  /// While the handle is pulled: how far the bars are toward hidden, from 0 (shown) to 1 (hidden), so they follow the
  /// finger; null otherwise.
  final ValueNotifier<double?> barsPull = ValueNotifier(null);

  /// The sections the user came from, oldest first, each at most once (Back's section history).
  final List<Section> _trail = [];

  /// Moves to [s], remembering where the user was for [back].
  void _go(Section s) {
    if (_current == s) return;
    _trail
      ..remove(s)
      ..remove(_current)
      ..add(_current);
    _current = s;
  }

  void show(Section s) {
    if (_current == s) return;
    _go(s);
    notifyListeners();
  }

  /// Back at the frame (`lib/ui/back_dispatcher.dart`): Arrange's focus view goes back to all tracks, else the
  /// section the user came from comes back, else Arrange, the home section. False in Arrange with nowhere to go.
  bool back() {
    if (_current == Section.arrange && _focusedLayer != null) {
      _focusedLayer = null;
      notifyListeners();
      return true;
    }
    final to = _trail.isNotEmpty ? _trail.removeLast() : (_current == Section.arrange ? null : Section.arrange);
    if (to == null) return false;
    _current = to;
    notifyListeners();
    return true;
  }

  @override
  void dispose() {
    barsShown.dispose();
    barsPull.dispose();
    super.dispose();
  }

  /// Opens [tab] in Build (adding it when new) and brings Build to the front.
  void openBuild(BuildTab tab) {
    if (!_tabs.contains(tab)) _tabs.add(tab);
    _activeTab = tab;
    _go(Section.build);
    notifyListeners();
  }

  /// Adds [tab] to Build without bringing Build to the front.
  void addBuild(BuildTab tab) {
    if (_tabs.contains(tab)) return;
    _tabs.add(tab);
    _activeTab ??= tab;
    notifyListeners();
  }

  void activateBuild(BuildTab tab) {
    if (!_tabs.contains(tab) || _activeTab == tab) return;
    _activeTab = tab;
    notifyListeners();
  }

  void closeBuild(BuildTab tab) {
    if (!_tabs.remove(tab)) return;
    if (_activeTab == tab) _activeTab = _tabs.lastOrNull;
    notifyListeners();
  }

  /// Drops tabs whose component or pattern is gone ([exists] says which still are).
  void pruneBuild(bool Function(BuildTab tab) exists) {
    final before = _tabs.length;
    _tabs.removeWhere((t) => !exists(t));
    if (_tabs.length != before) notifyListeners();
  }

  /// Focuses Arrange on [layerId] (null: back to all tracks) and brings Arrange to the front.
  void focusLayer(String? layerId) {
    if (_focusedLayer == layerId && _current == Section.arrange) return;
    _focusedLayer = layerId;
    _go(Section.arrange);
    notifyListeners();
  }

  /// Set by [focusClip]: Arrange opens the focus view's Clip tab, where the sample editor is ([takeClipTab]).
  bool _clipTab = false;

  /// Focuses Arrange on [layerId] with its Clip tab open (the sample editor, from a tap on an audio file in Files).
  void focusClip(String layerId) {
    _clipTab = true;
    _focusedLayer = layerId;
    _go(Section.arrange);
    notifyListeners();
  }

  /// Whether a [focusClip] asked for the Clip tab; asking clears it.
  bool takeClipTab() {
    final v = _clipTab;
    _clipTab = false;
    return v;
  }

  static SectionController of(BuildContext context) => maybeOf(context)!;

  static SectionController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SectionScope>()?.notifier;
}

class SectionScope extends InheritedNotifier<SectionController> {
  const SectionScope({super.key, required SectionController controller, required super.child})
      : super(notifier: controller);
}

/// What can be dragged from Files (or a browser sheet) onto a track or an effect slot.
enum AssetKind {
  nativeEffect, // a native component, by component id: a stereo effect or an instrument, built-in (org.caw.*) or the project's C++
  pattern,      // a MIDI pattern source, by module id
  midiFile,     // an imported MIDI file (its parts are patterns), by MidiFileDoc id
  devicePreset, // a user device preset (a component with its values), by preset id
  trackPreset,  // a user track preset (an instrument and effects), by preset id
  audioFile,    // an audio file: a project asset by its id, or a WAV in app storage by its absolute path
  chainTemplate, // a bundled chain template (several effects at once), by ChainTemplate id
}

@immutable
class AssetDrag {
  const AssetDrag(this.kind, this.id, this.name, {this.instrument = false});
  final AssetKind kind;
  final String id;
  final String name;

  /// An instrument: it plays a track instead of joining its effects, as REAPER's
  /// instruments are FX in the chain that come first (docs/ui.md, REAPER reference).
  final bool instrument;
}

// App-wide settings (audio, MIDI, recording, editing, look, projects, export) saved as settings.json, plus themes/
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../ui/arrange/clip_look.dart';
import '../ui/code_prefs.dart';
import '../ui/frame_rate.dart';
import '../ui/glass.dart';
import '../ui/devices/kit/touch_engage.dart' show KnobDrag;
import '../ui/haptics.dart';
import '../ui/motion.dart';
import '../ui/theme.dart';
import '../ui/tokens.dart' show Corners, CornerStyle, Radii;
import '../ui/widgets.dart' show PeakMeter;
import 'atomic_file.dart';
import 'memory_budget.dart';

enum Density { comfortable, compact }

/// The frame (owner, 2026-11-10): Auto (the desktop frame on a big window: DeX, an external display, a tablet),
/// Phone (always the phone frame) or Desktop (the rail, docking panels and floating windows, even on a phone).
enum LayoutMode {
  auto('Auto'),
  phone('Phone'),
  desktop('Desktop');

  const LayoutMode(this.label);
  final String label;
}

/// The UI font (a theme's look): the system's, or the bundled JetBrains Mono (the only bundled font).
enum UiFont {
  system('System'),
  mono('JetBrains Mono');

  const UiFont(this.label);
  final String label;

  /// The font family to give the Material theme (null: the system's).
  String? get family => this == mono ? Neon.mono : null;
}

/// How a long-press menu opens (owner, 2026-11-09): a compact list near the finger, or a Bitwig-style ring.
enum LongPressMenuStyle { list, ring }

/// When a code change swaps into the playing sound.
enum SwapTiming { now, beat, bar }

enum PerformanceMode { fullExperience, balanced, lightweight, minimal }

extension PerformanceModeDetails on PerformanceMode {
  String get label => switch (this) {
    PerformanceMode.fullExperience => 'Full Experience',
    PerformanceMode.balanced => 'Balanced',
    PerformanceMode.lightweight => 'Lightweight',
    PerformanceMode.minimal => 'Minimal',
  };

  String get description => switch (this) {
    PerformanceMode.fullExperience => 'All visual features and full-strength active glow.',
    PerformanceMode.balanced => 'Reduced decorative glow with full editing and meter responsiveness.',
    PerformanceMode.lightweight => 'No decorative glow and a smaller voice budget; editing and meters stay responsive.',
    PerformanceMode.minimal => 'Minimal visual effects and no scope panels; audio and editing responsiveness are preserved.',
  };
}

int _settingInt(Object? value, int fallback) => value is num ? value.toInt() : fallback;
double _settingDouble(Object? value, double fallback) => value is num ? value.toDouble() : fallback;
String _settingText(Object? value, int maxLength) {
  if (value is! String) return '';
  return value.substring(0, value.length > maxLength ? maxLength : value.length);
}

class ExportProfile {
  const ExportProfile({
    required this.name,
    required this.kind,
    this.sampleRate = 48000,
    this.float32 = false,
    this.seconds = 8,
    this.frames = 64,
  });

  final String name, kind;
  final int sampleRate, frames;
  final bool float32;
  final double seconds;

  Map<String, dynamic> toJson() => {
    'name': name, 'kind': kind, 'sample_rate': sampleRate,
    'float32': float32, 'seconds': seconds, 'frames': frames,
  };

  static ExportProfile? fromJson(Object? raw) {
    if (raw is! Map || raw['name'] is! String || raw['kind'] is! String) return null;
    final name = (raw['name'] as String).trim();
    final kind = raw['kind'] as String;
    if (name.isEmpty || name.length > 64 ||
        !const {'loop', 'free', 'oneShot', 'wavetable', 'midi'}.contains(kind)) {
      return null;
    }
    final rate = _settingInt(raw['sample_rate'], 48000);
    final frames = _settingInt(raw['frames'], 64);
    return ExportProfile(
      name: name,
      kind: kind,
      sampleRate: rate == 44100 ? 44100 : 48000,
      float32: raw['float32'] == true,
      seconds: _settingDouble(raw['seconds'], 8).clamp(1.0, 120.0).toDouble(),
      frames: const [1, 8, 16, 32, 64, 128, 256].contains(frames) ? frames : 64,
    );
  }
}

class ExportHistoryEntry {
  const ExportHistoryEntry({
    required this.fileName,
    required this.kind,
    required this.createdAtMs,
    this.sampleRate = 48000,
    this.float32 = false,
    this.seconds = 8,
    this.frames = 64,
    this.target = '',
    this.param = '',
  });

  final String fileName, kind, target, param;
  final int createdAtMs, sampleRate, frames;
  final bool float32;
  final double seconds;

  Map<String, dynamic> toJson() => {
    'file_name': fileName, 'kind': kind, 'created_at_ms': createdAtMs,
    'sample_rate': sampleRate, 'float32': float32, 'seconds': seconds, 'frames': frames,
    'target_id': target, 'param': param,
  };

  static ExportHistoryEntry? fromJson(Object? raw) {
    if (raw is! Map || raw['file_name'] is! String || raw['kind'] is! String ||
        raw['created_at_ms'] is! num) {
      return null;
    }
    final fileName = (raw['file_name'] as String).trim();
    final kind = raw['kind'] as String;
    if (fileName.isEmpty || fileName.length > 160 ||
        !const {'loop', 'free', 'oneShot', 'wavetable', 'midi'}.contains(kind)) {
      return null;
    }
    final rate = _settingInt(raw['sample_rate'], 48000);
    final frames = _settingInt(raw['frames'], 64);
    return ExportHistoryEntry(
      fileName: fileName,
      kind: kind,
      createdAtMs: (raw['created_at_ms'] as num).toInt().clamp(0, 4102444800000).toInt(),
      sampleRate: rate == 44100 ? 44100 : 48000,
      float32: raw['float32'] == true,
      seconds: _settingDouble(raw['seconds'], 8).clamp(1.0, 120.0).toDouble(),
      frames: const [1, 8, 16, 32, 64, 128, 256].contains(frames) ? frames : 64,
      target: _settingText(raw['target_id'], 128),
      param: _settingText(raw['param'], 128),
    );
  }
}

/// When the metronome clicks: never, while recording (and its count-in), or whenever the song plays.
enum Metronome { off, recording, always }

/// What a MIDI recording does where the track already has clips (REAPER's record modes, UG 3.32): a new clip whose
/// loop passes are takes, notes added into the clips there (overdub), or the notes there replaced over the time
/// recorded (replace).
enum MidiRecordMode {
  takes('New clip, takes'),
  overdub('Overdub'),
  replace('Replace');

  const MidiRecordMode(this.label);
  final String label;
}

/// Keep the screen awake (#244): never, while playing or recording, or whenever C.A.W is in front.
enum KeepAwake {
  off('Off'),
  playing('While playing'),
  always('Always');

  const KeepAwake(this.label);
  final String label;
}

/// A new track's colour (#244): the next of the theme's track colours each time, or one colour per kind (MIDI,
/// audio, sampler).
enum TrackColorScheme {
  cycle('Next colour'),
  byKind('By kind');

  const TrackColorScheme(this.label);
  final String label;
}

/// A new track's name (#244): its kind and number (Track 3, Audio 3) or its instrument's name and number (Flagship 2).
enum TrackNaming {
  numbered('Kind and number'),
  byInstrument('Instrument name');

  const TrackNaming(this.label);
  final String label;
}

/// Where a project's arrangement view was (#244, Remember zoom per project): the time zoom (pixels per step, at
/// comfortable density), the step at the view's left edge and the tracks' scroll in pixels.
typedef ArrangeView = ({double zoom, double left, double top});

/// Sound quality (owner, 2026-11-10), in the engine's order (CAW_QUALITY_*): Eco spends less on oversampling,
/// unison copies, reverb density and display updates; High oversamples the saturator further.
enum SoundQuality { eco, normal, high }

/// The device buffer (owner, 2026-11-10), in the engine's order (CAW_BUFFER_*): Auto uses a larger one while not
/// recording (fewer wake-ups, less battery), Low latency always the smallest, Battery always the larger.
enum AudioBuffer { auto, lowLatency, battery }

/// The metronome's click, in the engine's order (CAW_CLICK_*).
enum ClickSound {
  classic('Classic'),
  wood('Wood'),
  tick('Tick');

  const ClickSound(this.label);
  final String label;
}

/// How a MIDI keyboard's velocity becomes a note's: as played, softer touches louder (Soft), harder needed (Hard),
/// or always [Settings.midiFixedVelocity].
enum VelocityCurve {
  linear('Linear'),
  soft('Soft'),
  hard('Hard'),
  fixed('Fixed');

  const VelocityCurve(this.label);
  final String label;

  /// [v] (0..1) through the curve.
  double apply(double v, double fixed) => switch (this) {
        VelocityCurve.linear => v,
        VelocityCurve.soft => math.sqrt(v.clamp(0.0, 1.0)),
        VelocityCurve.hard => v * v,
        VelocityCurve.fixed => fixed,
      };
}

/// What New project starts from: an empty project, or the bundled Mid tempo template.
/// How the exporter names a file: project, tempo and length (the default), the project alone, or the project and
/// the date and time.
enum ExportNaming {
  detailed('Project, tempo, length'),
  project('Project only'),
  dated('Project, date and time');

  const ExportNaming(this.label);
  final String label;
}

/// Which palette the chosen theme shows (owner, 2026-11-11: one switch for light or dark; Follow system tracks
/// Android's and Windows' dark mode, live).
enum LookMode {
  dark('Dark'),
  light('Light'),
  system('Follow system');

  const LookMode(this.label);
  final String label;
}

/// The piano roll's tool when it opens.
enum StartTool {
  draw('Draw'),
  select('Select');

  const StartTool(this.label);
  final String label;
}

class Settings extends ChangeNotifier {
  /// Settings kept in [dir] (settings.json and themes/); with no folder they live in memory only.
  Settings({this.dir}) {
    Neon.active = activeTheme;
    _applyPerformanceMode();
  }

  final Directory? dir;

  String themeName = calmNeon.name;

  /// Light, dark or the system's ([platformBrightness]). Only the palette changes: the profile stays.
  LookMode lookMode = LookMode.dark;

  /// The platform's light or dark setting, kept up to date by the app ([setPlatformBrightness]).
  Brightness platformBrightness = Brightness.dark;

  /// True when the light palette shows.
  bool get showsLight => lookMode == LookMode.light || (lookMode == LookMode.system && platformBrightness == Brightness.light);
  Density density = Density.compact; // owner, 2026-11-09: compact, not oversized

  /// Live coding: code swaps in by itself [liveDelayMs] after the last edit, at [swapTiming].
  bool liveUpdate = true;
  int liveDelayMs = 400;
  SwapTiming swapTiming = SwapTiming.now;

  /// Legacy compatibility: true for Lightweight/Minimal profiles. Nothing switches the profile by itself (owner,
  /// 2026-12-01: nothing changes on its own for load); the Performance page suggests Lightweight after dropouts.
  /// Older files' `light_on_overload`, `light_auto` and `light_by_self` are ignored.
  PerformanceMode performanceMode = PerformanceMode.balanced;
  bool get lightMode => performanceMode == PerformanceMode.lightweight || performanceMode == PerformanceMode.minimal;
  set lightMode(bool value) => performanceMode = value ? PerformanceMode.lightweight : PerformanceMode.balanced;
  /// The frame rate (owner, 2026-11-12): [FrameRateController.auto] (0: the screen's highest rate while anything
  /// moves, its lowest when still) or a cap in Hz from [FrameRateController.caps]. Auto by default, and for a file
  /// from before the setting or with a value it doesn't know.
  int frameRate = FrameRateController.auto;

  void _applyPerformanceMode() {
    Neon.performanceMode = performanceMode.index;
    Neon.light = lightMode;
    Neon.showScopes = performanceMode != PerformanceMode.minimal;
    Motion.setting = motion;
    Motion.haptics = haptics;
    KnobDrag.sideways = knobSideways;
    Haptics.strength = hapticStrength;
    Glass.enabled = glass && !activeTheme.flat; // the Flat family never shows glass, whatever the switch says
    Glass.blurEnabled = glassBlur;
    Motion.minimalProfile = performanceMode == PerformanceMode.minimal;
    EditMotion.feel = motionFeel;
    Haptics.feel = {...hapticFeel};
    ClipLook.corner = clipCorner;
    Corners.style = corners;
    ClipLook.fill = clipFill;
    EditMotion.kinds = {...editMotionKinds};
    Radii.scale = roundness;
    Neon.glowStrength = glowStrength;
    PeakMeter.fallDbPerSecond = meterFall;
    CodePrefs.fontSize = codeFontSize;
    CodePrefs.tabWidth = codeTabWidth;
    CodePrefs.lineNumbers = codeLineNumbers;
    CodePrefs.wrap = codeWrap;
    FrameRateController.current?.setCap(frameRate);
    FrameRateController.current?.setProfileCap(profileFrameCap);
  }

  /// The frame-rate cap the performance profile sets, in Hz (owner, 2026-11-12): Lightweight 60, Minimal 30; Full
  /// and Balanced none (the Frame rate setting alone). The lower of it and [frameRate] is in force.
  int get profileFrameCap => switch (performanceMode) {
        PerformanceMode.lightweight => 60,
        PerformanceMode.minimal => 30,
        _ => 0,
      };

  /// Motion (owner, 2026-11-04): Full, Reduced (fades only) or Off (owner, 2026-11-11: Off keeps the motion that
  /// helps use the app, [Motion.usability]). Minimal and the system setting lower it further.
  MotionLevel motion = MotionLevel.full;

  /// Edit animations (owner, 2026-11-11): their style, and the kinds turned on ([EditMotion]).
  EditMotionStyle get editMotionStyle =>
      motionFeel.curve == MotionCurve.bouncy ? EditMotionStyle.playful : EditMotionStyle.subtle;
  set editMotionStyle(EditMotionStyle v) =>
      motionFeel = v == EditMotionStyle.playful ? MotionFeel.playful : MotionFeel.subtle;

  /// The theme's animation style (owner, 2026-11-11): pace, curve, entrance and exit ([EditMotion.feel]). Subtle and
  /// Playful ([editMotionStyle]) are two of its looks.
  MotionFeel motionFeel = MotionFeel.subtle;

  /// Each haptic kind's feel, Light, Firm or Off ([Haptics.feel]); a kind left out is Light.
  Map<HapticKind, HapticFeel> hapticFeel = {};

  /// The corners of surfaces, buttons, chips, clips and track headers (owner, 2026-12-02: Cut by default; [Corners]).
  CornerStyle corners = CornerStyle.cut;

  /// Arrange's clips: corner shape and fill ([ClipLook]).
  ClipCorner clipCorner = ClipCorner.rounded;
  ClipFill clipFill = ClipFill.standard;
  Set<EditMotionKind> editMotionKinds = {...EditMotionKind.values};

  /// A theme's look besides its colours: the UI font, the text size (times the system's), the corners' roundness
  /// ([Radii.scale]) and how strong the active glow is ([Neon.glowStrength]).
  UiFont uiFont = UiFont.system;
  double textScale = 1;
  static const minTextScale = 0.85, maxTextScale = 1.3;
  double roundness = 1;
  static const maxRoundness = 2.0;
  double glowStrength = 1;
  static const maxGlowStrength = 2.0;

  /// The profile the starter themes share (they are read-only): the look, layout and behaviour in force the last
  /// time a starter theme was left for a custom one, put back when a starter is chosen again. Null until then.
  Map<String, String>? baseProfile;

  /// Haptics on every touch, step and drag; on by default (owner).
  bool haptics = true;

  /// Knobs turn with a sideways drag, so an up-and-down swipe scrolls the page (owner, 2026-11-24: the default); off,
  /// the old up-and-down drag after a short hold.
  bool knobSideways = true;

  /// The startup animation plays to its end even when loading finishes first (owner, 2026-11-17: "so it doesn't feel
  /// like it's there for no reason"); off, it shows only while the app loads. On by default.
  bool fullStartupAnimation = true;

  /// How strong the haptics are, 0 to 1 (owner, 2026-11-10: "a little bit more, just barely"; 0.5 is the base).
  double hapticStrength = 0.5;

  /// Which frame the app uses (owner, 2026-11-10): Auto picks the desktop frame on a big enough window.
  LayoutMode layoutMode = LayoutMode.auto;

  /// Phone landscape: the focus view's side panel's share of the width (owner, 2026-11-10: resizable, 2/3).
  double focusPanelShare = defaultFocusPanelShare;
  static const defaultFocusPanelShare = 2 / 3, minFocusPanelShare = 0.3, maxFocusPanelShare = 0.8;

  /// The docking layouts by screen shape (`phonePortrait`, `phoneLandscape`, `desktop`), kept as raw JSON: the dock
  /// reads them and falls back to a preset when one is missing or damaged.
  Map<String, Object?> dockLayouts = {};

  /// The gap between tracks in the arrangement, in logical pixels (owner, 2026-11-04: tracks shouldn't sit on top
  /// of each other with no room).
  double trackGap = 6;
  static const maxTrackGap = 24.0;

  /// Arrange's track header width and track row height in logical pixels, dragged from the header's right edge and
  /// a row's bottom edge (owner, 2026-11-10: narrower, thinner headers); 0 uses the screen's default.
  double headerWidth = 0, trackHeight = 0;
  static const minHeaderWidth = 96.0, maxHeaderWidth = 320.0;
  static const minTrackHeight = 40.0, maxTrackHeight = 160.0;

  /// How fast peak meters fall, in dB per second (owner, 2026-11-10: faster than the old 24, still smooth).
  double meterFall = 96;
  static const meterFalls = [48.0, 96.0, 144.0, 192.0];

  /// Long-press menus on tracks, clips and effects: a list by default, a ring as a choice.
  LongPressMenuStyle longPressMenu = LongPressMenuStyle.list;

  /// Frosted blur on floating surfaces while glass is on; off keeps the glass look with no blur (much cheaper).
  bool glassBlur = true;

  /// The phone's floating quick-actions bar (owner, 2026-11-04: not very useful yet, so off by default).
  bool quickActions = false;

  /// The one-time hint to set C.A.W's battery to Unrestricted for background playback was answered "Don't show
  /// again" (owner, 2026-11-12; Android).
  bool backgroundHintOff = false;

  /// Glass surfaces (owner, 2026-11-04): frosted blur on floating things, a glass look on panels; on by default.
  bool glass = true;

  /// How strongly clips and track headers glow with their track's level: 0 is off, 1 is strong; subtle by default.
  double reactiveGlow = 0.35;

  /// Vim editing in the code editor (WASD moves; I types). Off by default.
  bool vimCode = false;

  /// Vim keys in the keyboard-focus areas (FX chain, mixer, Files, Settings...): H J K L move like the arrows. Off by
  /// default (the owner's movement keys are WASD).
  bool vimKeys = false;

  /// The key hint strip (which keys work where the keyboard focus is): null follows the keyboard (shown once a
  /// hardware keyboard is used, and on a desktop), true or false as chosen in Settings › Code and keys › Keys and shortcuts.
  bool? keyHints;

  /// The music video editor has shown its photosensitivity warning (the first time Strobe is added).
  bool strobeWarned = false;

  /// Settings › AI has shown the public tunnel's warning and the user confirmed it (the first time it is turned on).
  bool tunnelWarned = false;

  /// Record has shown its tip on the arm button once ("Record just works", owner 2026-11-17).
  bool recordTipShown = false;

  /// The app version that last ran ('' before What's new existed): a newer one shows its changelog entry once.
  String lastSeenVersion = '';

  /// Whether settings.json existed when these settings were read (false on a fresh install).
  bool existedOnLoad = false;

  /// Recording (owner, 2026-11-10): when the metronome clicks, and how many bars the count-in has (0: none).
  Metronome metronome = Metronome.recording;
  int countInBars = 1;

  /// The transport's Automate button's write mode ('touch', 'latch', 'write', 'read'; owner, 2026-11-10: Touch).
  String automationMode = 'touch';

  /// Sound quality and the device buffer (owner, 2026-11-10).
  SoundQuality soundQuality = SoundQuality.normal;
  AudioBuffer audioBuffer = AudioBuffer.auto;

  /// Settings › Audio device: the playback device by the backend's id (two identical interfaces share a name) and by name,
  /// which opens it when the id has changed (a driver reinstall) ('' both: the system default), the engine's sample
  /// rate (fixed when the engine is made, so a change applies at the next start), a callback size in frames (0: the
  /// buffer mode chooses) and exclusive mode where the backend takes it (WASAPI, AAudio).
  String audioDevice = '';
  String audioDeviceId = '';
  int sampleRate = 48000;
  static const sampleRates = [44100, 48000, 88200, 96000];
  int bufferFrames = 0;

  /// The AAudio output's buffer sized automatically (#236, caw_audio_tune_buffer; Settings › Audio device › Listening and
  /// buffer, "Find the smallest stable buffer"): on by default since 1.1.2 (the platform's own answer to dropouts, as
  /// Oboe's LatencyTuner: a burst more at each underrun; a fixed size only grows), and the size it settled on per kind
  /// of output (AudioDeviceKind's name → frames), where the next stream on that kind starts. Saved under a new key,
  /// so the old default's saved "off" (#244: off until it had run on phones) does not carry over.
  bool bufferTuning = true;
  final Map<String, int> tunedBufferFrames = {};
  /// Settings › Audio device (#244, owner 2026-11-18): playback stops when headphones or a Bluetooth device disconnect
  /// (Android's "becoming noisy" broadcast; a removed output on desktop). On by default.
  bool pauseOnUnplug = true;

  /// Settings › Audio device (owner, 2026-12-04, Android): notification sounds silenced through Do Not Disturb while C.A.W is
  /// in front or playing, the notifications still shown (model/notification_silencer.dart). Off by default.
  bool silenceNotifications = false;

  /// The live output's safety limiter (API 35, #244): on by default; never in exports.
  bool safetyLimiter = true;
  /// Play-ahead (docs/engine.md "Play-ahead"): on by default; the Performance page's CPU section switches it
  /// (owner, 2026-12-03), so a sound that only play-ahead makes can be checked by turning it off.
  bool playAhead = true;

  /// Settings › Performance › RAM budget (owner, 2026-12-02): the total and its split between plug-ins, the
  /// engine and play-ahead, saved as "memory". Null until the person sets it: [memoryFor] the device's default then.
  MemoryBudget? memory;

  /// The RAM budget in force on a device whose engine work budget is [deviceMiB] (null: unknown).
  MemoryBudget memoryFor(int? deviceMiB) => memory ?? MemoryBudget.forDevice(deviceMiB);

  /// Settings › Audio device (device shell, 1.0.8): whether a newly added device starts with its auto gain on. Each device
  /// keeps its own switch after that (the header's ear icon). Off by default.
  bool autoGainNewDevices = false;

  /// Mono check (#244): the live output in mono, for listening. Never saved: off at every start, never in exports.
  bool monoCheck = false;

  /// Keep the screen awake (#244); while playing or recording by default.
  KeepAwake keepAwake = KeepAwake.playing;

  /// New tracks (#244): an audio track's monitoring ('off', 'auto' or 'on'), the instrument a MIDI track Record
  /// makes gets ('' none), the colour scheme and the naming scheme.
  String newTrackMonitor = 'auto';
  String newTrackInstrument = 'org.caw.synth.flagship';
  TrackColorScheme trackColors = TrackColorScheme.cycle;
  TrackNaming trackNaming = TrackNaming.numbered;

  /// Remember zoom per project (#244): each project reopens at its arrangement zoom and scroll ([projectViews],
  /// the most recent [maxProjectViews] projects by id).
  bool rememberZoom = true;
  final Map<String, ArrangeView> projectViews = {};
  static const maxProjectViews = 64;

  /// The FX chain rows the user collapsed (device shell), per project id: `layer/slot/component` keys (the project
  /// keeps no id per device, so a row's state stays with its place). UI state, never in the project file and no undo
  /// step; the most recent [maxProjectViews] projects are kept, and per project the newest [maxFxCollapsed] keys.
  final Map<String, Set<String>> fxCollapsed = {};
  static const maxFxCollapsed = 512;

  /// Whether the FX chain row [slot] of project [projectId] is open (rows are open until collapsed).
  bool fxRowOpen(String projectId, String slot) => !(fxCollapsed[projectId]?.contains(slot) ?? false);

  /// Opens or collapses an FX chain row; false when nothing changed. Past [maxFxCollapsed] the oldest key goes.
  bool setFxRowOpen(String projectId, String slot, bool open) {
    final set = fxCollapsed.remove(projectId) ?? <String>{};
    final changed = open ? set.remove(slot) : set.add(slot);
    while (set.length > maxFxCollapsed) {
      set.remove(set.first);  // insertion order: the oldest first
    }
    if (set.isNotEmpty) fxCollapsed[projectId] = set;  // newest last
    while (fxCollapsed.length > maxProjectViews) {
      fxCollapsed.remove(fxCollapsed.keys.first);
    }
    return changed;
  }

  /// Drops project [projectId]'s collapsed-row keys that [keep] refuses (rows whose device is gone); true when any went.
  bool pruneFxRows(String projectId, bool Function(String key) keep) {
    final set = fxCollapsed[projectId];
    if (set == null) return false;
    final n = set.length;
    set.removeWhere((k) => !keep(k));
    if (set.isEmpty) fxCollapsed.remove(projectId);
    return set.length != n;
  }

  /// App settings' groups the user folded or opened (owner, 2026-12-10: "make things collapsible so you don't need to
  /// see sections that you don't want to see"), by group name (`SettingsCard.name`): true folded, false open. A group
  /// not here has its own default. UI state, `settings_folds` in settings.json, at most [maxSettingsFolds] groups.
  final Map<String, bool> settingsFolds = {};
  static const maxSettingsFolds = 128;

  /// Whether App settings' group [group] is folded: the user's choice, else [byDefault].
  bool settingsGroupFolded(String group, {bool byDefault = false}) => settingsFolds[group] ?? byDefault;

  /// Keeps [view] as project [id]'s, newest last, dropping the oldest past [maxProjectViews].
  void rememberProjectView(String id, ArrangeView view) {
    projectViews.remove(id);
    projectViews[id] = view;
    while (projectViews.length > maxProjectViews) {
      projectViews.remove(projectViews.keys.first);
    }
  }

  /// Left-handed layout (#244): the transport's buttons and the side rail are mirrored.
  bool leftHanded = false;

  static const bufferSizes = [0, 16, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 2048, 4096, 8192];
  bool exclusiveAudio = false;

  /// Settings › MIDI and controllers: the keyboard read ('' every connected one), its channel (0 every channel, else 1-16),
  /// the velocity curve (and the Fixed value), and whether notes play the selected track outside a recording.
  String midiDevice = '';
  int midiChannel = 0;
  VelocityCurve velocityCurve = VelocityCurve.linear;
  double midiFixedVelocity = 0.8;
  bool midiThru = true;

  /// The MIDI devices turned off in Settings › MIDI and controllers (by name; the others are read), MPE, and the semitones a full
  /// pitch bend moves (MPE: the master channel's; member channels and MIDI 2.0 per-note bend use 48).
  Set<String> midiClosed = {};
  bool midiMpe = false;
  int midiBendRange = 2;

  /// MIDI out (engine API 48): the device each MIDI-out port (0..15) sends to on this machine, by the device's name
  /// (a project names only the port: devices are per machine). `MidiOutRouting` opens them; no screen sets it yet
  /// (the look is the owner's, Hub #35).
  Map<int, String> midiOutDevices = {};

  /// Following an incoming MIDI clock (engine API 47): its transport and tempo drive the engine's, and the devices'
  /// clock bytes reach it (`MidiClockFollow`). Off by default; no screen sets it yet.
  bool midiClockFollow = false;

  /// The on-screen keys: velocity from where a key is touched (0), else this fixed velocity; the octave they open on.
  double keysVelocity = 0;
  int keysOctave = 3;

  /// The metronome's click: its sound and volume (0..1).
  ClickSound clickSound = ClickSound.classic;
  double clickVolume = 1;

  /// Recording: bars played before the record point when Record starts from a stop (not recorded), and how much
  /// earlier than heard (ms) a played note is written, for the output's delay.
  int preRollBars = 0;
  double recordOffsetMs = 0;

  /// The MIDI record mode (Record's long-press).
  MidiRecordMode midiRecordMode = MidiRecordMode.takes;
  static const maxRecordOffsetMs = 250.0;

  /// Settings › Piano roll › Drawing notes: the piano roll opens with this grid (1/n note), snapping, tool and note length (steps; 0
  /// follows the grid); the arrangement follows the playhead; the mouse wheel zooms without Ctrl; deleting a track asks.
  int rollGrid = 16;
  static const rollGrids = [4, 8, 16, 32, 64];
  bool rollSnap = true;
  StartTool rollTool = StartTool.draw;
  double rollNoteSteps = 0;
  static const rollNoteLengths = [0.0, 1.0, 2.0, 4.0, 8.0, 16.0];
  bool followPlayhead = true;

  /// How long after the last interaction (or selection change) the view follows the playhead again, in seconds
  /// (owner, 2026-11-11); 0 is Never: it waits for the next Play.
  double followResume = 2.5;

  /// Smooth following (owner, 2026-11-11): the view scrolls continuously so the playhead stays a third from the left;
  /// off, it pages on when the playhead nears the edge (the default).
  bool followSmooth = false;
  static const minFollowResume = 0.5, maxFollowResume = 10.0;
  bool wheelZooms = false;
  bool confirmDelete = false;

  /// Settings › Code and keys › Code editor: the code font size (the C++ editor's is scaled from it), tab width, line numbers and
  /// soft wrap (the C++ editor; the .caw editor always wraps).
  double codeFontSize = 15;
  static const minCodeFontSize = 10.0, maxCodeFontSize = 24.0;
  int codeTabWidth = 4;
  bool codeLineNumbers = true;
  bool codeWrap = false;

  /// Settings › Projects and export: how long after the last edit the project is saved, how many restore points each
  /// project keeps, and what New project starts with.
  int autosaveMs = 500;
  static const autosaveDelays = [500, 2000, 5000, 15000, 30000];
  int restorePointsKept = 20;
  double newProjectBpm = 140; // ProjectDoc's own default
  int newProjectBeatsPerBar = 4;
  /// The template New project opens (`lib/model/templates.dart` ids; '' is a blank project).
  String newProjectTemplate = '';

  /// New projects get generated names ("Low Roost") instead of "New project" (project_names.dart).
  bool generatedProjectNames = true;

  /// The hidden Parrot theme was found (About); until then it is not offered.
  bool parrotUnlocked = false;

  /// Settings › Projects and export › Export: what the exporter opens with.
  String exportKind = 'loop';
  int exportSampleRate = 48000;
  bool exportFloat32 = false;
  double exportSeconds = 8;
  ExportNaming exportNaming = ExportNaming.detailed;

  /// The piano roll's sizes, look and touch choices.
  RollLook roll = const RollLook();

  /// The pattern editor's key row, buttons and scope.
  EditorLook editor = const EditorLook();

  /// Themes the user made or imported, saved one file each in themes/.
  /// User-saved export presets and the most recent successful exports.
  List<ExportProfile> exportProfiles = [];
  List<ExportHistoryEntry> exportHistory = [];

  List<CawTheme> customThemes = [];

  /// A theme being edited, shown live instead of the chosen one until it is saved or dropped.
  CawTheme? _draft;

  /// Bumped when the look changed so the screens rebuild from scratch (fixed `const` colours repaint then).
  int lookRevision = 0;
  String _shownLook = '';

  List<CawTheme> get themes => [...starterThemes, if (parrotUnlocked) parrotTheme, ...customThemes];

  /// A built-in theme (Parrot too): never changed, only duplicated.
  bool isStarter(String name) => starterThemes.any((t) => t.name == name) || name == parrotTheme.name;
  CawTheme themeNamed(String name) => themes.firstWhere((t) => t.name == name, orElse: () => calmNeon);
  /// The chosen theme in the palette shown ([showsLight]); the same object while the theme and mode stay.
  CawTheme get theme => themeNamed(themeName).shown(showsLight);
  CawTheme get activeTheme => (_draft ?? themeNamed(themeName)).shown(showsLight);
  bool get compact => density == Density.compact;

  /// Opens the settings next to the projects folder (the app support folder), or [base] in tests.
  static Future<Settings> open({Directory? base}) async {
    try {
      base ??= await getApplicationSupportDirectory();
    } catch (_) {
      return Settings();
    }
    final s = Settings(dir: base);
    try {
      await s._load();
    } catch (_) {
      // Unreadable settings: start with the defaults.
    }
    return s;
  }

  File? get _file => dir == null ? null : File('${dir!.path}${Platform.pathSeparator}settings.json');
  Directory? get _themesDir => dir == null ? null : Directory('${dir!.path}${Platform.pathSeparator}themes');

  Map<String, dynamic> toJson() => {
        'theme': themeName,
        'theme_families': 2,
        'theme_mode': lookMode.name,
        'density': density.name,
        'live_update': liveUpdate,
        'live_delay_ms': liveDelayMs,
        'swap_timing': swapTiming.name,
        'performance_mode': performanceMode.name,
        'light_mode': lightMode, // retained for older builds that read settings.json
        'buffer_tuning': bufferTuning, // retained for older builds that read settings.json
        'buffer_tuning_on': bufferTuning,
        'tuned_buffer_frames': tunedBufferFrames,
        'frame_rate': frameRate,
        'vim_code': vimCode,
        'vim_keys': vimKeys,
        if (keyHints != null) 'key_hints': keyHints,
        if (strobeWarned) 'strobe_warned': true,
        if (tunnelWarned) 'tunnel_warned': true,
        if (recordTipShown) 'record_tip_shown': true,
        if (lastSeenVersion.isNotEmpty) 'last_seen_version': lastSeenVersion,
        'motion': motion.name,
        'edit_motion_style': editMotionStyle.name,
        'motion_feel': motionFeel.encode(),
        'haptic_feel': Haptics.encodeFeel(hapticFeel),
        'clip_corner': clipCorner.name,
        'corners': corners.name,
        'clip_fill': clipFill.name,
        'edit_motion_kinds': EditMotion.kindNames(editMotionKinds),
        'ui_font': uiFont.name,
        'text_scale': textScale,
        'roundness': roundness,
        'glow_strength': glowStrength,
        if (baseProfile != null) 'base_profile': baseProfile,
        'haptics': haptics,
        'knob_sideways': knobSideways,
        'full_startup_animation': fullStartupAnimation,
        'haptic_strength': hapticStrength,
        'layout_mode': layoutMode.name,
        'focus_panel_share': focusPanelShare,
        'glass': glass,
        'quick_actions': quickActions,
        'background_hint_off': backgroundHintOff,
        'track_gap': trackGap,
        if (headerWidth > 0) 'header_width': headerWidth,
        if (trackHeight > 0) 'track_height': trackHeight,
        'meter_fall': meterFall,
        'long_press_menu': longPressMenu.name,
        'glass_blur': glassBlur,
        'dock_layouts': dockLayouts,
        'reactive_glow': reactiveGlow,
        'export_profiles': [for (final profile in exportProfiles) profile.toJson()],
        'export_history': [for (final entry in exportHistory) entry.toJson()],
        'roll': roll.toJson(),
        'editor': editor.toJson(),
        'metronome': metronome.name,
        'count_in_bars': countInBars,
        'automation_mode': automationMode,
        'sound_quality': soundQuality.name,
        'audio_buffer': audioBuffer.name,
        'settings_version': version,
        'audio_device': audioDevice,
        'audio_device_id': audioDeviceId,
        'sample_rate': sampleRate,
        'buffer_frames': bufferFrames,
        'exclusive_audio': exclusiveAudio,
        'midi_device': midiDevice,
        'midi_channel': midiChannel,
        'velocity_curve': velocityCurve.name,
        'midi_fixed_velocity': midiFixedVelocity,
        'midi_thru': midiThru,
        'midi_closed': midiClosed.toList(),
        'midi_mpe': midiMpe,
        'midi_bend_range': midiBendRange,
        if (midiOutDevices.isNotEmpty) 'midi_out_devices': {for (final e in midiOutDevices.entries) '${e.key}': e.value},
        if (midiClockFollow) 'midi_clock_follow': true,
        'keys_velocity': keysVelocity,
        'keys_octave': keysOctave,
        'click_sound': clickSound.name,
        'click_volume': clickVolume,
        'pre_roll_bars': preRollBars,
        'record_offset_ms': recordOffsetMs,
        'midi_record_mode': midiRecordMode.name,
        'roll_grid': rollGrid,
        'roll_snap': rollSnap,
        'roll_tool': rollTool.name,
        'roll_note_steps': rollNoteSteps,
        'follow_playhead': followPlayhead,
        'follow_resume': followResume,
        'follow_smooth': followSmooth,
        'wheel_zooms': wheelZooms,
        'confirm_delete': confirmDelete,
        'code_font_size': codeFontSize,
        'code_tab_width': codeTabWidth,
        'code_line_numbers': codeLineNumbers,
        'code_wrap': codeWrap,
        'autosave_ms': autosaveMs,
        'restore_points_kept': restorePointsKept,
        'new_project_bpm': newProjectBpm,
        'new_project_beats_per_bar': newProjectBeatsPerBar,
        'new_project_template': newProjectTemplate,
        'generated_project_names': generatedProjectNames,
        if (parrotUnlocked) 'parrot_unlocked': true,
        'export_kind': exportKind,
        'export_sample_rate': exportSampleRate,
        'export_float32': exportFloat32,
        'export_seconds': exportSeconds,
        'export_naming': exportNaming.name,
        'pause_on_unplug': pauseOnUnplug,
        'silence_notifications': silenceNotifications,
        'safety_limiter': safetyLimiter,
        'play_ahead': playAhead,
        if (memory != null) 'memory': memory!.toJson(),
        'auto_gain_new_devices': autoGainNewDevices,
        'keep_awake': keepAwake.name,
        'new_track_monitor': newTrackMonitor,
        'new_track_instrument': newTrackInstrument,
        'track_colors': trackColors.name,
        'track_naming': trackNaming.name,
        'remember_zoom': rememberZoom,
        if (projectViews.isNotEmpty)
          'project_views': {for (final e in projectViews.entries) e.key: [e.value.zoom, e.value.left, e.value.top]},
        if (fxCollapsed.isNotEmpty) 'fx_collapsed': {for (final e in fxCollapsed.entries) e.key: e.value.toList()},
        if (settingsFolds.isNotEmpty) 'settings_folds': {...settingsFolds},
        'left_handed': leftHanded,
      };

  /// The settings file's layout: 1 (no `settings_version`) had no Audio, MIDI, Editing, Projects or Export pages; 2
  /// adds them. Every version-1 key keeps its name and meaning, so an older build still reads a newer file.
  static const version = 2;

  /// The file's version when it was read (1 for a file from before `settings_version`).
  int loadedVersion = version;

  void fromJson(Map<String, dynamic> j) {
    T pick<T extends Enum>(List<T> values, Object? v, T fallback) =>
        values.where((e) => e.name == v).firstOrNull ?? fallback;
    final saved = j['theme'];
    final savedTheme = saved is String ? saved : null;
    parrotUnlocked = j['parrot_unlocked'] == true;
    themeName = migrateThemeName(savedTheme, birdFamilies: j['theme_families'] == 2,
        customNames: {for (final t in customThemes) t.name}) ?? themeName;
    // Parrot is never the default: a file naming it before it was found opens Raven.
    if (themeName == parrotTheme.name && !parrotUnlocked) themeName = calmNeon.name;
    lookMode = pick(LookMode.values, j['theme_mode'], lookMode);
    density = pick(Density.values, j['density'], density);
    liveUpdate = (j['live_update'] as bool?) ?? liveUpdate;
    liveDelayMs = ((j['live_delay_ms'] as num?)?.toInt() ?? liveDelayMs).clamp(0, 10000);
    swapTiming = pick(SwapTiming.values, j['swap_timing'], swapTiming);
    final savedMode = j['performance_mode'];
    if (savedMode is String) {
      performanceMode = PerformanceMode.values.where((m) => m.name == savedMode).firstOrNull ?? performanceMode;
    } else if (j['light_mode'] is bool) {
      performanceMode = j['light_mode'] == true ? PerformanceMode.lightweight : PerformanceMode.balanced;
    }
    bufferTuning = (j['buffer_tuning_on'] as bool?) ?? true;
    if (j['tuned_buffer_frames'] case final Map m) {
      tunedBufferFrames.clear();
      for (final e in m.entries.take(16)) {
        if (e.key is String && (e.key as String).length <= 32 && e.value is int && e.value > 0 && e.value <= 65536) {
          tunedBufferFrames[e.key as String] = e.value as int;
        }
      }
    }
    final fr = j['frame_rate'];
    frameRate = fr is num && FrameRateController.caps.contains(fr.toInt()) ? fr.toInt() : FrameRateController.auto;
    vimCode = (j['vim_code'] as bool?) ?? vimCode;
    vimKeys = (j['vim_keys'] as bool?) ?? vimKeys;
    if (j['key_hints'] is bool) keyHints = j['key_hints'] as bool;
    strobeWarned = j['strobe_warned'] == true;
    tunnelWarned = j['tunnel_warned'] == true;
    recordTipShown = j['record_tip_shown'] == true;
    final seen = j['last_seen_version'];
    if (seen is String && seen.length <= 64) lastSeenVersion = seen.trim();
    motion = pick(MotionLevel.values, j['motion'], motion);
    editMotionStyle = pick(EditMotionStyle.values, j['edit_motion_style'], editMotionStyle);
    motionFeel = MotionFeel.decode(j['motion_feel'] as String?) ?? motionFeel;
    if (j['haptic_feel'] is String) hapticFeel = Haptics.decodeFeel(j['haptic_feel'] as String);
    clipCorner = pick(ClipCorner.values, j['clip_corner'], clipCorner);
    corners = pick(CornerStyle.values, j['corners'], corners);
    clipFill = pick(ClipFill.values, j['clip_fill'], clipFill);
    final kinds = j['edit_motion_kinds'];
    if (kinds is List) editMotionKinds = EditMotion.parseKinds(kinds);
    uiFont = pick(UiFont.values, j['ui_font'], uiFont);
    double? unit(String k, double min, double max) {
      final v = j[k];
      return v is num && v.isFinite ? v.toDouble().clamp(min, max) : null;
    }
    textScale = unit('text_scale', minTextScale, maxTextScale) ?? textScale;
    roundness = unit('roundness', 0, maxRoundness) ?? roundness;
    glowStrength = unit('glow_strength', 0, maxGlowStrength) ?? glowStrength;
    final base = j['base_profile'];
    if (base is Map) {
      baseProfile = {
        for (final e in base.entries.take(256))
          if (e.key is String && e.value is String && CawTheme.isProfileKey(e.key as String)) e.key as String: e.value as String,
      };
    }
    if (j['haptics'] is bool) haptics = j['haptics'] as bool;
    if (j['knob_sideways'] is bool) knobSideways = j['knob_sideways'] as bool;
    if (j['full_startup_animation'] is bool) fullStartupAnimation = j['full_startup_animation'] as bool;
    final hs = j['haptic_strength'];
    if (hs is num && hs.isFinite) hapticStrength = hs.toDouble().clamp(0.0, 1.0);
    layoutMode = pick(LayoutMode.values, j['layout_mode'], layoutMode);
    final fs = j['focus_panel_share'];
    if (fs is num && fs.isFinite) focusPanelShare = fs.toDouble().clamp(minFocusPanelShare, maxFocusPanelShare);
    if (j['glass'] is bool) glass = j['glass'] as bool;
    if (j['quick_actions'] is bool) quickActions = j['quick_actions'] as bool;
    if (j['background_hint_off'] is bool) backgroundHintOff = j['background_hint_off'] as bool;
    final gap = j['track_gap'];
    if (gap is num && gap.isFinite) trackGap = gap.toDouble().clamp(0.0, maxTrackGap);
    final hw = j['header_width'];
    if (hw is num && hw.isFinite && hw > 0) headerWidth = hw.toDouble().clamp(minHeaderWidth, maxHeaderWidth);
    final th = j['track_height'];
    if (th is num && th.isFinite && th > 0) trackHeight = th.toDouble().clamp(minTrackHeight, maxTrackHeight);
    final fall = j['meter_fall'];
    if (fall is num && fall.isFinite) meterFall = fall.toDouble().clamp(6.0, 240.0);
    longPressMenu = pick(LongPressMenuStyle.values, j['long_press_menu'], longPressMenu);
    metronome = pick(Metronome.values, j['metronome'], metronome);
    soundQuality = pick(SoundQuality.values, j['sound_quality'], soundQuality);
    audioBuffer = pick(AudioBuffer.values, j['audio_buffer'], audioBuffer);
    final countIn = j['count_in_bars'];
    if (countIn is num && countIn.isFinite) countInBars = countIn.toInt().clamp(0, 4);
    if (const ['touch', 'latch', 'write', 'read'].contains(j['automation_mode'])) automationMode = j['automation_mode'] as String;
    if (j['glass_blur'] is bool) glassBlur = j['glass_blur'] as bool;
    final dock = j['dock_layouts'];
    if (dock is Map) dockLayouts = {for (final e in dock.entries) if (e.key is String) e.key as String: e.value};
    final glow = j['reactive_glow'];
    if (glow is num && glow.isFinite) reactiveGlow = glow.toDouble().clamp(0.0, 1.0);
    exportProfiles = ((j['export_profiles'] is List ? j['export_profiles'] as List : const []))
        .map(ExportProfile.fromJson).whereType<ExportProfile>().take(32).toList();
    exportHistory = ((j['export_history'] is List ? j['export_history'] as List : const []))
        .map(ExportHistoryEntry.fromJson).whereType<ExportHistoryEntry>().take(20).toList();
    final r = j['roll'];
    if (r is Map<String, dynamic>) roll = RollLook.fromJson(r);
    final e = j['editor'];
    if (e is Map<String, dynamic>) editor = EditorLook.fromJson(e);
    _fromJsonV2(j, pick);
  }

  void _fromJsonV2(Map<String, dynamic> j, T Function<T extends Enum>(List<T>, Object?, T) pick) {
    double? num_(String k, double min, double max) {
      final v = j[k];
      return v is num && v.isFinite ? v.toDouble().clamp(min, max) : null;
    }
    String? text(String k, int max) => j[k] is String ? _settingText(j[k], max) : null;
    bool? flag(String k) => j[k] is bool ? j[k] as bool : null;
    final v = j['settings_version'];
    loadedVersion = v is num ? v.toInt() : 1;
    // Version 1 files: the old exporter opened at 48 kHz, 24-bit, 8 s and the loop, as the version-2 defaults do;
    // "Low latency" chose the smallest buffer, which version 2's 0 frames (the mode chooses) still means.
    audioDevice = text('audio_device', 255) ?? audioDevice;
    audioDeviceId = text('audio_device_id', 511) ?? audioDeviceId;
    final rate = j['sample_rate'];
    if (rate is num && sampleRates.contains(rate.toInt())) sampleRate = rate.toInt();
    final frames = j['buffer_frames'];
    if (frames is num && bufferSizes.contains(frames.toInt())) bufferFrames = frames.toInt();
    exclusiveAudio = flag('exclusive_audio') ?? exclusiveAudio;
    midiDevice = text('midi_device', 255) ?? midiDevice;
    midiChannel = num_('midi_channel', 0, 16)?.round() ?? midiChannel;
    velocityCurve = pick(VelocityCurve.values, j['velocity_curve'], velocityCurve);
    midiFixedVelocity = num_('midi_fixed_velocity', 0.05, 1) ?? midiFixedVelocity;
    midiThru = flag('midi_thru') ?? midiThru;
    final closed = j['midi_closed'];
    if (closed is List) midiClosed = {for (final n in closed.take(64)) if (n is String && n.length <= 255) n};
    midiMpe = flag('midi_mpe') ?? midiMpe;
    midiBendRange = num_('midi_bend_range', 1, 48)?.round() ?? midiBendRange;
    final outs = j['midi_out_devices'];
    if (outs is Map) {
      midiOutDevices = {
        for (final e in outs.entries.take(16))
          if (int.tryParse('${e.key}') case final p? when p >= 0 && p < 16)
            if (e.value case final String name when name.isNotEmpty && name.length <= 255) p: name,
      };
    }
    midiClockFollow = flag('midi_clock_follow') ?? midiClockFollow;
    keysVelocity = num_('keys_velocity', 0, 1) ?? keysVelocity;
    keysOctave = num_('keys_octave', 1, 6)?.round() ?? keysOctave;
    clickSound = pick(ClickSound.values, j['click_sound'], clickSound);
    clickVolume = num_('click_volume', 0, 1) ?? clickVolume;
    preRollBars = num_('pre_roll_bars', 0, 4)?.round() ?? preRollBars;
    recordOffsetMs = num_('record_offset_ms', 0, maxRecordOffsetMs) ?? recordOffsetMs;
    midiRecordMode = pick(MidiRecordMode.values, j['midi_record_mode'], midiRecordMode);
    final grid = j['roll_grid'];
    if (grid is num && rollGrids.contains(grid.toInt())) rollGrid = grid.toInt();
    rollSnap = flag('roll_snap') ?? rollSnap;
    rollTool = pick(StartTool.values, j['roll_tool'], rollTool);
    final len = j['roll_note_steps'];
    if (len is num && rollNoteLengths.contains(len.toDouble())) rollNoteSteps = len.toDouble();
    followPlayhead = flag('follow_playhead') ?? followPlayhead;
    followSmooth = flag('follow_smooth') ?? followSmooth;
    final resume = j['follow_resume'];
    if (resume is num && resume.isFinite) {
      followResume = resume <= 0 ? 0 : resume.toDouble().clamp(minFollowResume, maxFollowResume);
    }
    wheelZooms = flag('wheel_zooms') ?? wheelZooms;
    confirmDelete = flag('confirm_delete') ?? confirmDelete;
    codeFontSize = num_('code_font_size', minCodeFontSize, maxCodeFontSize) ?? codeFontSize;
    final tab = j['code_tab_width'];
    if (tab is num && const [2, 4, 8].contains(tab.toInt())) codeTabWidth = tab.toInt();
    codeLineNumbers = flag('code_line_numbers') ?? codeLineNumbers;
    codeWrap = flag('code_wrap') ?? codeWrap;
    final save = j['autosave_ms'];
    if (save is num && autosaveDelays.contains(save.toInt())) autosaveMs = save.toInt();
    restorePointsKept = num_('restore_points_kept', 1, 100)?.round() ?? restorePointsKept;
    newProjectBpm = num_('new_project_bpm', 20, 400) ?? newProjectBpm;
    if (j['generated_project_names'] is bool) generatedProjectNames = j['generated_project_names'] as bool;
    newProjectBeatsPerBar = num_('new_project_beats_per_bar', 1, 16)?.round() ?? newProjectBeatsPerBar;
    final template = j['new_project_template'];
    if (template is String && template.length <= 128) {
      newProjectTemplate = template;
    } else if (j['new_project_start'] == 'firstLoop') {
      newProjectTemplate = 'builtin:first-loop';  // the setting's earlier form
    }
    if (const {'loop', 'free', 'oneShot', 'wavetable', 'midi'}.contains(j['export_kind'])) {
      exportKind = j['export_kind'] as String;
    }
    final er = j['export_sample_rate'];
    if (er is num && (er == 44100 || er == 48000)) exportSampleRate = er.toInt();
    exportFloat32 = flag('export_float32') ?? exportFloat32;
    exportSeconds = num_('export_seconds', 1, 120) ?? exportSeconds;
    exportNaming = pick(ExportNaming.values, j['export_naming'], exportNaming);
    pauseOnUnplug = flag('pause_on_unplug') ?? pauseOnUnplug;
    silenceNotifications = flag('silence_notifications') ?? silenceNotifications;
    safetyLimiter = flag('safety_limiter') ?? safetyLimiter;
    playAhead = flag('play_ahead') ?? playAhead;
    if (j.containsKey('memory')) memory = MemoryBudget.fromJson(j['memory']);
    autoGainNewDevices = flag('auto_gain_new_devices') ?? autoGainNewDevices;
    if (j['fx_collapsed'] case final Map rows) {
      fxCollapsed.clear();
      for (final e in rows.entries.take(maxProjectViews)) {
        if (e.key is! String || (e.key as String).length > 128 || e.value is! List) continue;
        final keys = {for (final k in (e.value as List).take(maxFxCollapsed)) if (k is String && k.length <= 300) k};
        if (keys.isNotEmpty) fxCollapsed[e.key as String] = keys;
      }
    }
    if (j['settings_folds'] case final Map folds) {
      settingsFolds.clear();
      for (final e in folds.entries.take(maxSettingsFolds)) {
        if (e.key case final String k when k.length <= 64 && e.value is bool) settingsFolds[k] = e.value as bool;
      }
    }
    keepAwake = pick(KeepAwake.values, j['keep_awake'], keepAwake);
    if (const ['off', 'auto', 'on'].contains(j['new_track_monitor'])) newTrackMonitor = j['new_track_monitor'] as String;
    final instrument = j['new_track_instrument'];
    if (instrument is String && instrument.length <= 128) newTrackInstrument = instrument;
    trackColors = pick(TrackColorScheme.values, j['track_colors'], trackColors);
    trackNaming = pick(TrackNaming.values, j['track_naming'], trackNaming);
    rememberZoom = flag('remember_zoom') ?? rememberZoom;
    if (j['project_views'] case final Map views) {
      projectViews.clear();
      for (final e in views.entries.take(maxProjectViews)) {
        final v = e.value;
        if (e.key is! String || (e.key as String).length > 128 || v is! List || v.length != 3) continue;
        if (!v.every((x) => x is num && x.isFinite)) continue;
        final z = (v[0] as num).toDouble(), left = (v[1] as num).toDouble(), top = (v[2] as num).toDouble();
        if (z <= 0 || z > 1000 || left < 0 || top < 0) continue;
        projectViews[e.key as String] = (zoom: z, left: left, top: top);
      }
    }
    leftHanded = flag('left_handed') ?? leftHanded;
  }

  Future<void> _load() async {
    final themes = _themesDir;
    if (themes != null && await themes.exists()) {
      final found = <CawTheme>[];
      await for (final f in themes.list()) {
        if (f is! File || !f.path.endsWith('.theme')) continue;
        try {
          final t = CawTheme.parse(await f.readAsString());
          // A custom theme named like a family added later (Flat, Dawn...) keeps its colours under a new name.
          final named = isStarter(t.name) ? t.copyWith(name: '${t.name} (mine)') : t;  // Raven, Parrot...
          if (!isStarter(named.name) && !found.any((x) => x.name == named.name)) found.add(named);
        } catch (_) {
          // A damaged theme file is skipped, not fatal.
        }
      }
      found.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      customThemes = found;
    }
    try {
      final f = _file;
      if (f != null && await f.exists()) existedOnLoad = true;
      if (existedOnLoad) fromJson(jsonDecode(await f!.readAsString()) as Map<String, dynamic>);
    } catch (_) {
      // Damaged settings fall back to the defaults.
    }
    Neon.active = activeTheme;
    _applyPerformanceMode();
    _shownLook = _lookKey;
  }

  /// What a look change compares: the theme's colours, the parts of its look read when a widget builds (corners,
  /// glow strength), the profiles chosen ([_profileRevision]: a new dock layout is read when the shell is made) and
  /// the code editor's font, tabs, numbers and wrap (read when an editor builds). A change rebuilds the screens once
  /// on leaving Settings. A profile value saved into the theme (a track height, say) doesn't count by itself.
  String get _lookKey => '${activeTheme.copyWith(profile: const {}).toFile()}|${activeTheme.light}|$roundness|$glowStrength|'
      '$_profileRevision|$codeFontSize|$codeTabWidth|$codeLineNumbers|$codeWrap|$clipCorner|$clipFill|$corners';

  /// Bumped each time a theme's profile is put in force, so the screens (and the dock) are made again from it.
  int _profileRevision = 0;

  Future<bool> saveExportProfile(ExportProfile profile) async {
    final name = profile.name.trim();
    if (name.isEmpty || name.length > 64) return false;
    final exists = exportProfiles.any((item) => item.name.toLowerCase() == name.toLowerCase());
    if (!exists && exportProfiles.length >= 32) return false;
    exportProfiles = [
      ...exportProfiles.where((item) => item.name.toLowerCase() != name.toLowerCase()),
      ExportProfile(name: name, kind: profile.kind, sampleRate: profile.sampleRate,
        float32: profile.float32, seconds: profile.seconds, frames: profile.frames),
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    notifyListeners();
    await save();
    return true;
  }

  /// Record's long-press: the metronome and the count-in, saved at once.
  Future<void> setRecording({Metronome? metronome, int? countInBars, MidiRecordMode? mode}) async {
    if (metronome != null) this.metronome = metronome;
    if (mode != null) midiRecordMode = mode;
    if (countInBars != null) this.countInBars = countInBars.clamp(0, 4);
    notifyListeners();
    await save();
  }

  Future<void> deleteExportProfile(String name) async {
    final next = exportProfiles.where((profile) => profile.name != name).toList();
    if (next.length == exportProfiles.length) return;
    exportProfiles = next;
    notifyListeners();
    await save();
  }

  Future<void> recordExport(ExportHistoryEntry entry) async {
    exportHistory = [entry, ...exportHistory.where((item) =>
      item.fileName != entry.fileName || item.createdAtMs != entry.createdAtMs)].take(20).toList();
    notifyListeners();
    await save();
  }

  /// The save in progress; each save waits for the one before it, so two never share the temporary file.
  Future<void> _saving = Future.value();

  /// Writes through a temporary file so a crash mid-save never leaves half a file. Saves run one after another.
  /// With a custom theme chosen, a changed look, layout or behaviour is saved into that theme too ([syncProfile]).
  Future<void> save() {
    final theme = syncProfile();
    return _saving = _saving.catchError((_) {}).then((_) async {
      if (theme != null) await _writeTheme(theme);
      await _write();
    });
  }

  Future<void> _write() async {
    final f = _file;
    if (f == null) return;
    await f.parent.create(recursive: true);
    await writeFileAtomically(f, const JsonEncoder.withIndent(' ').convert(toJson()));
  }

  /// True while [adjust] tells its listeners: a continuous control on the Settings page is moving, which the app's
  /// frame doesn't need to rebuild for (the page shows it).
  bool get adjusting => _adjusting;
  bool _adjusting = false;

  /// Changes settings and shows them without saving, for continuous controls; [save] when the drag ends.
  void adjust(void Function(Settings) change) {
    change(this);
    Neon.active = activeTheme;
    _applyPerformanceMode();
    _adjusting = true;
    try {
      notifyListeners();
    } finally {
      _adjusting = false;
    }
  }

  /// Changes settings, shows them and saves them.
  Future<void> update(void Function(Settings) change) async {
    change(this);
    Neon.active = activeTheme;
    _applyPerformanceMode();
    notifyListeners();
    await save();
  }

  /// Shows [draft] live everywhere while it is edited; null goes back to the chosen theme.
  void preview(CawTheme? draft) {
    _draft = draft;
    Neon.active = activeTheme;
    _applyPerformanceMode();
    notifyListeners();
  }

  /// Light, dark or follow the system: only the palette changes, the profile in force stays. Saved.
  Future<void> setLookMode(LookMode mode) => update((x) => x.lookMode = mode);

  /// The platform's light or dark mode changed (or is first known, [quiet]: nothing is built yet). With Follow
  /// system on, the palette follows at once and the screens are made again once ([commitLook]).
  void setPlatformBrightness(Brightness b, {bool quiet = false}) {
    if (b == platformBrightness) return;
    platformBrightness = b;
    if (lookMode != LookMode.system) return;
    Neon.active = activeTheme;
    _applyPerformanceMode();
    if (quiet) {
      _shownLook = _lookKey;
    } else {
      commitLook();
    }
  }

  /// After leaving the settings: if the look changed, rebuild every screen once so fixed colours repaint too.
  void commitLook() {
    final now = _lookKey;
    if (now == _shownLook) return;
    _shownLook = now;
    lookRevision++;
    notifyListeners();
  }

  /// The look, layout and behaviour in force, as a theme's profile ([CawTheme.profile]): what a theme saved or
  /// exported now carries, and what choosing it later puts back.
  Map<String, String> captureProfile() {
    String on(bool v) => v ? 'on' : 'off';
    String n(double v) => double.parse(v.toStringAsFixed(4)).toString();
    return {
      'look.font': uiFont.name,
      'look.text_scale': n(textScale),
      'look.roundness': n(roundness),
      'look.glass': on(glass),
      'look.glass_blur': on(glassBlur),
      'look.glow_strength': n(glowStrength),
      'look.reactive_glow': n(reactiveGlow),
      'look.density': density.name,
      'layout.track_height': n(trackHeight),
      'layout.header_width': n(headerWidth),
      'layout.track_gap': n(trackGap),
      'layout.focus_panel_share': n(focusPanelShare),
      'layout.dock': jsonEncode(dockLayouts),
      'layout.toolbars': jsonEncode(editor.toJson()),
      'behaviour.long_press_menu': longPressMenu.name,
      'behaviour.haptics': on(haptics),
      'behaviour.knob_drag': knobSideways ? 'sideways' : 'vertical',
      'behaviour.haptic_strength': n(hapticStrength),
      'behaviour.motion': motion.name,
      'behaviour.edit_style': editMotionStyle.name,
      'behaviour.motion_feel': motionFeel.encode(),
      'behaviour.haptic_feel': Haptics.encodeFeel(hapticFeel),
      'look.clip_corner': clipCorner.name,
      'look.corners': corners.name,
      'look.clip_fill': clipFill.name,
      'behaviour.edit_kinds': EditMotion.kindNames(editMotionKinds).join(','),
      'behaviour.follow': on(followPlayhead),
      'behaviour.follow_resume': followResume <= 0 ? 'never' : n(followResume),
      'behaviour.follow_style': followSmooth ? 'smooth' : 'page',
      'behaviour.snap': on(rollSnap),
      'behaviour.grid': '$rollGrid',
      'behaviour.value_grid': roll.valueGrid.name,
    };
  }

  /// Puts [profile]'s values in force. A key it leaves out, or a value that doesn't read, keeps the current setting
  /// (a colours-only theme changes nothing here). Doesn't notify or save.
  void applyProfile(Map<String, String> profile) {
    T? pick<T extends Enum>(List<T> values, String k) => values.where((e) => e.name == profile[k]).firstOrNull;
    bool? flag(String k) => switch (profile[k]?.toLowerCase()) {
          'on' || 'true' || 'yes' || '1' => true,
          'off' || 'false' || 'no' || '0' => false,
          _ => null,
        };
    double? number(String k, double min, double max) {
      final v = double.tryParse(profile[k] ?? '');
      return v == null || !v.isFinite ? null : v.clamp(min, max).toDouble();
    }
    Object? json(String k) {
      try {
        return profile[k] == null ? null : jsonDecode(profile[k]!);
      } catch (_) {
        return null;
      }
    }

    uiFont = pick(UiFont.values, 'look.font') ?? uiFont;
    textScale = number('look.text_scale', minTextScale, maxTextScale) ?? textScale;
    roundness = number('look.roundness', 0, maxRoundness) ?? roundness;
    glass = flag('look.glass') ?? glass;
    glassBlur = flag('look.glass_blur') ?? glassBlur;
    glowStrength = number('look.glow_strength', 0, maxGlowStrength) ?? glowStrength;
    reactiveGlow = number('look.reactive_glow', 0, 1) ?? reactiveGlow;
    density = pick(Density.values, 'look.density') ?? density;
    // 0 is the screen's default height and width; anything else is kept in range.
    final th = number('layout.track_height', 0, maxTrackHeight);
    if (th != null) trackHeight = th == 0 ? 0 : th.clamp(minTrackHeight, maxTrackHeight);
    final hw = number('layout.header_width', 0, maxHeaderWidth);
    if (hw != null) headerWidth = hw == 0 ? 0 : hw.clamp(minHeaderWidth, maxHeaderWidth);
    trackGap = number('layout.track_gap', 0, maxTrackGap) ?? trackGap;
    focusPanelShare = number('layout.focus_panel_share', minFocusPanelShare, maxFocusPanelShare) ?? focusPanelShare;
    final dock = json('layout.dock');
    if (dock is Map) dockLayouts = {for (final e in dock.entries) if (e.key is String) e.key as String: e.value};
    final bars = json('layout.toolbars');
    if (bars is Map<String, dynamic>) editor = EditorLook.fromJson(bars);
    longPressMenu = pick(LongPressMenuStyle.values, 'behaviour.long_press_menu') ?? longPressMenu;
    haptics = flag('behaviour.haptics') ?? haptics;
    final knobDrag = profile['behaviour.knob_drag']?.toLowerCase();
    if (knobDrag == 'sideways' || knobDrag == 'vertical') knobSideways = knobDrag == 'sideways';
    hapticStrength = number('behaviour.haptic_strength', 0, 1) ?? hapticStrength;
    motion = pick(MotionLevel.values, 'behaviour.motion') ?? motion;
    editMotionStyle = pick(EditMotionStyle.values, 'behaviour.edit_style') ?? editMotionStyle;
    motionFeel = MotionFeel.decode(profile['behaviour.motion_feel']) ?? motionFeel;
    final feel = profile['behaviour.haptic_feel'];
    if (feel != null) hapticFeel = Haptics.decodeFeel(feel);
    clipCorner = pick(ClipCorner.values, 'look.clip_corner') ?? clipCorner;
    corners = pick(CornerStyle.values, 'look.corners') ?? corners;
    clipFill = pick(ClipFill.values, 'look.clip_fill') ?? clipFill;
    final kinds = profile['behaviour.edit_kinds'];
    if (kinds != null) editMotionKinds = EditMotion.parseKinds(kinds.split(',').map((k) => k.trim()));
    followPlayhead = flag('behaviour.follow') ?? followPlayhead;
    final resume = profile['behaviour.follow_resume'];
    if (resume?.trim().toLowerCase() == 'never') {
      followResume = 0;
    } else {
      followResume = number('behaviour.follow_resume', minFollowResume, maxFollowResume) ?? followResume;
    }
    final style = profile['behaviour.follow_style']?.trim().toLowerCase();
    if (style == 'smooth' || style == 'page') followSmooth = style == 'smooth';
    rollSnap = flag('behaviour.snap') ?? rollSnap;
    final grid = int.tryParse(profile['behaviour.grid'] ?? '');
    if (grid != null && rollGrids.contains(grid)) rollGrid = grid;
    final valueGrid = pick(ValueGrid.values, 'behaviour.value_grid');
    if (valueGrid != null) roll = roll.copyWith(valueGrid: valueGrid);
  }

  /// Chooses the theme [name] and puts its whole profile in force (owner, 2026-11-11: switching theme switches all
  /// of it). Leaving a starter theme keeps the current values as the starters' shared profile ([baseProfile]);
  /// choosing a starter puts that back. Saved.
  Future<void> chooseTheme(String name) => update((x) => x._choose(name));

  /// The hidden theme found (About's version tapped seven times): offered from now on, not chosen.
  Future<void> unlockParrot() async {
    if (parrotUnlocked) return;
    await update((x) => x.parrotUnlocked = true);
  }

  void _choose(String name) {
    final next = themeNamed(name);
    if (isStarter(themeName) && !isStarter(next.name)) baseProfile = captureProfile();
    if (isStarter(next.name)) {
      if (!isStarter(themeName) && baseProfile != null) applyProfile(baseProfile!);
    } else {
      applyProfile(next.profile);
    }
    _draft = null;
    themeName = next.name;
    _profileRevision++;
  }

  /// With a custom theme chosen: saves the profile in force into it when it differs from the theme's (in memory;
  /// [save] writes its file). Returns the theme to write, or null when nothing changed (a starter theme is never
  /// changed: its profile is [baseProfile], which settings.json holds).
  CawTheme? syncProfile() {
    if (isStarter(themeName)) return null;
    final i = customThemes.indexWhere((t) => t.name == themeName);
    if (i < 0) return null;
    final now = captureProfile();
    final had = customThemes[i].profile;
    if (now.entries.every((e) => had[e.key] == e.value)) return null;
    final t = customThemes[i].copyWith(profile: {...had, ...now});
    customThemes = [...customThemes]..[i] = t;
    return t;
  }

  Future<void> _writeTheme(CawTheme t) async {
    final d = _themesDir;
    if (d == null) return;
    await d.create(recursive: true);
    await File('${d.path}${Platform.pathSeparator}${_fileName(t.name)}').writeAsString(t.toFile(), flush: true);
  }

  /// A name not used by any theme yet, based on [name].
  String freeName(String name, {String? except}) {
    var out = name;
    var n = 2;
    while (themes.any((t) => t.name == out && t.name != except)) {
      out = '$name ${n++}';
    }
    return out;
  }

  String _fileName(String name) => '${name.replaceAll(RegExp(r'[^A-Za-z0-9 _-]'), '_').trim()}.theme';

  /// Saves [t] as a custom theme (replacing one of the same name) and makes it the chosen theme, its profile in
  /// force ([chooseTheme]; a theme saved from the editor carries the profile in force, so nothing moves). A starter
  /// theme's name is never overwritten: the copy gets a new name. Returns the saved theme.
  Future<CawTheme> saveTheme(CawTheme t, {String? replacing}) async {
    if (isStarter(t.name)) t = t.copyWith(name: freeName('${t.name} copy'));
    if (replacing != null && replacing != t.name && !isStarter(replacing)) {
      await deleteTheme(replacing, save: false);
      if (themeName == replacing) themeName = t.name; // renamed: not a switch away and back
    }
    customThemes = [...customThemes.where((x) => x.name != t.name), t]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    await _writeTheme(t);
    _draft = null;
    await chooseTheme(t.name);
    return customThemes.firstWhere((x) => x.name == t.name, orElse: () => t);
  }

  /// Adds [t] to the custom themes under a free name without choosing it (a project package's theme: Add theme).
  Future<CawTheme> addTheme(CawTheme t) async {
    final named = t.copyWith(name: freeName(t.name));
    customThemes = [...customThemes, named]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    await _writeTheme(named);
    notifyListeners();
    return named;
  }

  Future<void> deleteTheme(String name, {bool save = true}) async {
    if (isStarter(name)) return;
    customThemes = customThemes.where((t) => t.name != name).toList();
    final d = _themesDir;
    if (d != null) {
      final f = File('${d.path}${Platform.pathSeparator}${_fileName(name)}');
      if (await f.exists()) await f.delete();
    }
    if (save) await chooseTheme(themeName == name ? calmNeon.name : themeNamed(themeName).name);
  }
}

/// Which C keys of the roll's keyboard carry a note name.
enum KeyLabels { none, octaves, all }

/// What one finger dragged on empty grid does in the draw tool (owner's default: scroll).
enum EmptyDrag { scroll, select, draw }

/// The value grid that volume, timbre, velocity and chance snap to while snapping is on (owner, 2026-11-04).
enum ValueGrid {
  quarter(0.25, '1/4'),
  eighth(0.125, '1/8'),
  sixteenth(0.0625, '1/16'),
  tenPercent(0.1, '10%'),
  fivePercent(0.05, '5%');

  const ValueGrid(this.step, this.label);
  final double step;
  final String label;
}

/// The piano roll's sizes, look and touch choices, each clamped to a range that stays usable.
class RollLook {
  const RollLook({
    this.rowHeight = 16,
    this.velocityLane = 56,
    this.chanceLane = 40,
    this.gridStrength = 1,
    this.keyLabels = KeyLabels.octaves,
    this.grab = 12,
    this.emptyDrag = EmptyDrag.scroll,
    this.holdMs = 500,
    this.valueGrid = ValueGrid.eighth,
    this.hearNotes = true,
  });

  final double rowHeight, velocityLane, chanceLane, gridStrength;
  final KeyLabels keyLabels;

  /// How close to a note's end (px) a touch resizes it instead of moving it; notes shorter than twice this are
  /// also easier to hit, since a touch this close beside one counts as on it.
  final double grab;
  final EmptyDrag emptyDrag;

  /// How long holding a note takes to open its extras.
  final int holdMs;

  final ValueGrid valueGrid;

  /// Notes sound while you place, move, hold or bend them (owner, 2026-11-05).
  final bool hearNotes;

  RollLook copyWith({
    double? rowHeight,
    double? velocityLane,
    double? chanceLane,
    double? gridStrength,
    KeyLabels? keyLabels,
    double? grab,
    EmptyDrag? emptyDrag,
    int? holdMs,
    ValueGrid? valueGrid,
    bool? hearNotes,
  }) =>
      RollLook(
        rowHeight: (rowHeight ?? this.rowHeight).clamp(10, 40).toDouble(),
        velocityLane: (velocityLane ?? this.velocityLane).clamp(32, 160).toDouble(),
        chanceLane: (chanceLane ?? this.chanceLane).clamp(24, 120).toDouble(),
        gridStrength: (gridStrength ?? this.gridStrength).clamp(0.2, 2).toDouble(),
        keyLabels: keyLabels ?? this.keyLabels,
        grab: (grab ?? this.grab).clamp(6, 40).toDouble(),
        emptyDrag: emptyDrag ?? this.emptyDrag,
        holdMs: (holdMs ?? this.holdMs).clamp(250, 1500),
        valueGrid: valueGrid ?? this.valueGrid,
        hearNotes: hearNotes ?? this.hearNotes,
      );

  Map<String, dynamic> toJson() => {
        'row_height': rowHeight,
        'velocity_lane': velocityLane,
        'chance_lane': chanceLane,
        'grid_strength': gridStrength,
        'key_labels': keyLabels.name,
        'grab': grab,
        'empty_drag': emptyDrag.name,
        'hold_ms': holdMs,
        'value_grid': valueGrid.name,
        'hear_notes': hearNotes,
      };

  static RollLook fromJson(Map<String, dynamic> j) {
    double? n(String k) => (j[k] as num?)?.toDouble();
    return const RollLook().copyWith(
      rowHeight: n('row_height'),
      velocityLane: n('velocity_lane'),
      chanceLane: n('chance_lane'),
      gridStrength: n('grid_strength'),
      keyLabels: KeyLabels.values.where((e) => e.name == j['key_labels']).firstOrNull,
      grab: n('grab'),
      emptyDrag: EmptyDrag.values.where((e) => e.name == j['empty_drag']).firstOrNull,
      holdMs: n('hold_ms')?.round(),
      valueGrid: ValueGrid.values.where((e) => e.name == j['value_grid']).firstOrNull,
      hearNotes: j['hear_notes'] is bool ? j['hear_notes'] as bool : null,
    );
  }
}

/// The pattern editor's layout: what the symbol key row holds, whether the Solo button and the scope show, and
/// where the Run bar sits.
class EditorLook {
  const EditorLook({
    this.keyRow = defaultKeyRow,
    this.soloButton = true,
    this.scope = true,
    this.barOnTop = false,
  });

  static const defaultKeyRow = [
    't', '>>', '<<', '&', '|', '^', '%', '(', ')', '?', ':', '~', '*', '+', '-', '/', '=', '255', 'let ', 'param ', //
  ];

  /// The symbol key row's keys, in order; a key may end in a space ("let ").
  final List<String> keyRow;

  /// The Solo preview button and the scope.
  final bool soloButton, scope;

  /// The key row and Run bar above the code instead of under it.
  final bool barOnTop;

  EditorLook copyWith({
    List<String>? keyRow,
    bool? soloButton,
    bool? scope,
    bool? barOnTop,
  }) =>
      EditorLook(
        keyRow: List.unmodifiable([
          for (final k in keyRow ?? this.keyRow)
            if (k.trim().isNotEmpty && k.length <= 16) k
        ].take(64)),
        soloButton: soloButton ?? this.soloButton,
        scope: scope ?? this.scope,
        barOnTop: barOnTop ?? this.barOnTop,
      );

  Map<String, dynamic> toJson() => {
        'key_row': keyRow,
        'solo_button': soloButton,
        'scope': scope,
        'bar_on_top': barOnTop,
      };

  static EditorLook fromJson(Map<String, dynamic> j) {
    final row = j['key_row'];
    return const EditorLook().copyWith(
      keyRow: row is List ? [for (final k in row) if (k is String) k] : null,
      soloButton: j['solo_button'] as bool?,
      scope: j['scope'] as bool?,
      barOnTop: j['bar_on_top'] as bool?,
    );
  }
}

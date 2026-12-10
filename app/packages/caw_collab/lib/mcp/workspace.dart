// What the AI connector's tools need from the app: the open project as a shared-document tree, a check that a tree is
// still a valid project, a way to commit an AI's edit under its identity, the native-code gate with the full source
// a change shows, the higher-level actions the app turns into ops, and rendering (unavailable for now).
import '../ops.dart';
import '../tree.dart';
import 'permissions.dart';

part 'studio_actions.dart';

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

  /// Components a device can be, compact: each `{id, name, role, source (built-in, third-party, project C++),
  /// description, models, presets, parameterCount}`, only those of [role] or [ids] when given.
  List<Map<String, Object?>> components({String? role, List<String>? ids});

  /// [component]'s parameters in full (name, group, unit, range, default, scale, choice labels, what leaves one
  /// inert), only those matching [prefix], [group], [ids] and [search] when given; repeated per-slot sets (a drum
  /// kit's pads) once, as a template, when none is. Null for an unknown component.
  Map<String, Object?>? componentParams(String component, {String? prefix, String? group, List<String>? ids, String? search});

  /// Device [device]'s values as the engine plays them: its own, else its preset's, else the defaults, with choice
  /// labels; only ids starting with [prefix] when given, and only those away from their defaults unless [all]. Null
  /// for an unknown device.
  Map<String, Object?>? deviceParams(String device, {String? prefix, bool all = false});

  /// `caw_duplicate_project`: copies the open project as the app's Duplicate does ([name], else "`<name>` copy"),
  /// opening the copy when [open]: `{id, name, opened}`. Throws [EditRefused] where this host can't.
  Future<Map<String, Object?>> duplicateProject({String? name, required bool open});

  /// What a read shows beside the tree (the stopped playhead, the selection) as text, so a revision moves with it;
  /// '' when nothing.
  String get viewKey;

  /// What an applied edit that touched [nodes] leaves odd but allowed (a track sending to the bus it already outputs
  /// to), one line each for the AI; empty when nothing.
  List<String> warningsFor(Set<String> nodes);

  /// Presets an AI can apply, built-in and the user's own: each `{preset, name, kind, source, component}` (a track
  /// preset's `template` for caw_add_track), only those of [component] or [kind] (`device` or `track`) when given.
  List<Map<String, Object?>> presets({String? component, String? kind});

  /// Where the user is, for plain requests ("put a kick here"): the playhead (bar, beat, seconds), the selected
  /// tracks, clips and notes (node ids), the loop range and time selection, the tempo and the time signature. Null
  /// when no project is open.
  Map<String, Object?>? context();

  /// A pattern's notes as pattern text (the piano roll's Text view: a header, then `at note(s) len vel extras` lines,
  /// decoded from the MIDI the project stores), for `caw_read_code`; null when [pattern] is no pattern node. Throws
  /// [EditRefused] when this host can't read notes.
  String? patternText(String pattern);

  /// `caw_read_notes`: pattern [node]'s (a pattern or a clip node id) text, length, and notes in bars and beats with
  /// their bends in semitones, and the clips that play it; null when [node] is neither. Throws [EditRefused] when this
  /// host can't read notes.
  Map<String, Object?>? readNotes(String node);

  /// `caw_harmony` for arguments [args] (span, step, tracks); null when no project is open. Throws [ArgumentError]
  /// for arguments that don't fit, [EditRefused] when this host can't read notes.
  Map<String, Object?>? harmony(Map<String, Object?> args);

  /// A clip's or audio clip's times in bars and beats (range, loop length), or an automation lane's points in bars
  /// and beats, for `caw_read_node`; null for other nodes or where the host can't tell.
  Map<String, Object?>? clipTimes(String node);

  /// Rendering and analysis ([UnavailableRenderer] where there is no engine).
  AgentRenderer get renderer;
}

/// A tool's call refused with a reason the AI reads (an edit that doesn't apply, a read this host can't do).
class EditRefused implements Exception {
  const EditRefused(this.message);
  final String message;
  @override
  String toString() => message;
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

  /// The least category the edit is checked as, whatever its ops are: removing notes only rewrites a pattern's
  /// source, yet it deletes.
  AgentCategory get atLeast => AgentCategory.edit;
}

/// A new track: from track template [templateId] (an instrument template with its [preset]), or empty, named [name].
class AddTrackAction extends AgentAction {
  const AddTrackAction({this.templateId, this.name, this.preset, this.folder = false, this.parent});
  final String? templateId, name, preset;

  /// An empty folder track (a group whose bus mixes its tracks) instead of a track.
  final bool folder;

  /// The folder track (node id) it goes into, at the end of its tracks.
  final String? parent;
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

/// The most a track's volume gains: +12 dB, 10^(12/20), as the app's faders and the engine hold it (the app's
/// `kMaxMixGain`; a test keeps the two equal). 1 is 0 dB.
const double agentMaxTrackGain = 3.9810717055349722;

/// Changes a track's mix, name, colour and routing: only the fields given. [output] is a bus folder's track node id,
/// `master` or `default` (its folder's bus, else the master); [sends] add, change or remove its sends.
class SetTrackAction extends AgentAction {
  const SetTrackAction({required this.track, this.name, this.volume, this.pan, this.mute, this.solo, this.color,
      this.output, this.sends = const [], this.parent, this.index, this.lengthBeats, this.swing});
  final String track;

  /// The track's swing: its own, straight ("off") or the song's ("follow").
  final AgentSwing? swing;

  /// Its place among the tracks of its folder (or of the song), 0 first; past the end: last.
  final int? index;

  /// The track's own length (0 follows the loop): matters only to an old track with no clips.
  final double? lengthBeats;

  /// Moves the track (with what is inside it) into folder track [parent] (node id), or out of any folder with "root".
  final String? parent;

  final String? name, output;
  final double? volume, pan;
  final bool? mute, solo;
  final int? color;
  final List<AgentSend> sends;
}

/// A send an AI adds, changes ([level], [pre], [mute]) or [remove]s: the track's send to track [to].
class AgentSend {
  const AgentSend({required this.to, this.level, this.pre, this.mute, this.remove = false});
  final String to;
  final double? level;
  final bool? pre, mute;
  final bool remove;

  /// The loudest a send is: +12 dB, as the mixer's.
  static const maxLevel = 3.9810717055349722;

  static AgentSend parse(Object? v) {
    if (v is! Map) throw ArgumentError('each send is an object {to, level?, pre?, mute?, remove?}');
    final to = v['to'], level = v['level'];
    if (to is! String || to.isEmpty || to.length > 256) throw ArgumentError('each send needs to (a track node id)');
    if (level != null && (level is! num || !level.isFinite || level < 0 || level > maxLevel)) {
      throw ArgumentError('a send\'s level must be from 0 to $maxLevel (1 is 0 dB)');
    }
    bool? flag(String k) {
      final x = v[k];
      if (x != null && x is! bool) throw ArgumentError('a send\'s $k must be true or false');
      return x as bool?;
    }
    return AgentSend(to: to, level: (level as num?)?.toDouble(), pre: flag('pre'), mute: flag('mute'),
        remove: flag('remove') ?? false);
  }
}

/// Adds a device of component [component] to [track] (or the master when null), as its instrument or an effect.
class AddDeviceAction extends AgentAction {
  const AddDeviceAction({this.track, required this.component, this.instrument = false, this.replace = false, this.preset,
      this.replacesThirdParty = false, this.key});

  /// The new effect's sidechain key.
  final AgentKey? key;
  final String? track;
  final String component;

  /// As the track's instrument; with [replace], in place of the one it has (asks the user when that one is a
  /// third-party or C++ component: its state goes).
  final bool instrument, replace;

  /// A preset of [component] to start from ([AgentWorkspace.presets]' `preset`).
  final String? preset;

  /// The instrument [replace] swaps out is not a built-in one (its saved state goes): checked as a delete.
  final bool replacesThirdParty;

  @override
  AgentCategory get atLeast => replacesThirdParty ? AgentCategory.destructive : AgentCategory.edit;
}

/// A rendered file to add to the project: its [asset] (the project file's form), and a clip of it on project track
/// [layer] at song step [atStep] with id [clipId] when it goes onto the timeline.
class RenderedAudio {
  const RenderedAudio({required this.asset, this.layer, this.atStep, this.clipId, this.name = ''});
  final Map<String, Object?> asset;
  final String? layer, clipId;
  final double? atStep;
  final String name;
}

/// Adds a rendered file (and its clip) to the project ([RenderedAudio]).
class AddAudioAction extends AgentAction {
  const AddAudioAction(this.audio);
  final RenderedAudio audio;
}

/// A bounce (caw_bounce, bounce_tools.dart) put into the project as one edit: rendered file [asset] (the project
/// file's form) as audio clip [clipId] at song step [atStep] on new track [trackId] after [source] (a track's or
/// folder's project id; null: the master, at the end), which [replace] mutes (its notes and devices kept). [tap] is
/// where it was heard: `pre` (the new track takes the source's fader, pan, sends and volume lane) or `post`.
class BounceAction extends AgentAction {
  const BounceAction({required this.asset, required this.source, required this.trackId, required this.clipId,
      required this.atStep, this.replace = false, this.tap = 'pre', this.name = ''});
  final Map<String, Object?> asset;
  final String? source;
  final String trackId, clipId, tap, name;
  final double atStep;
  final bool replace;
}

/// A sidechain key: track [track] (its node id, or its project id as a device's stored key names it) heard [pre] or
/// post its fader.
class AgentKey {
  const AgentKey(this.track, {this.pre = true});
  final String track;
  final bool pre;

  /// The shape [parse] reads, for errors and descriptions.
  static const shape = '{"track": <track id>, "tap": "pre" or "post"} ("layer" is read as "track": a device\'s key '
      'reads back as {"layer", "tap"})';

  /// Reads `{"track": id, "tap": "pre" | "post"}` (tap defaults to pre, as the app's key picker); `layer` is taken for
  /// `track`, as a device's key reads back (caw_read_node).
  static AgentKey parse(Object? v) {
    if (v is! Map) throw ArgumentError('key is $shape');
    if (v.containsKey('track') && v.containsKey('layer') && v['track'] != v['layer']) {
      throw ArgumentError('key.track and key.layer differ: give one');
    }
    final track = v['track'] ?? v['layer'];
    if (track is! String || track.isEmpty) throw ArgumentError('key is $shape');
    final unknown = v.keys.where((k) => !const {'track', 'layer', 'tap'}.contains(k));
    if (unknown.isNotEmpty) throw ArgumentError('key has no ${unknown.first}: it is $shape');
    final tap = v['tap'] ?? 'pre';
    if (tap != 'pre' && tap != 'post') throw ArgumentError('key.tap is "pre" or "post"');
    return AgentKey(track, pre: tap == 'pre');
  }
}

/// Loads preset [preset] ([AgentWorkspace.presets]' `preset`) into device [device] (its node id), and/or sets its
/// [bypass]: one undoable edit.
class SetDeviceAction extends AgentAction {
  const SetDeviceAction({required this.device, this.preset, this.bypass, this.key, this.clearKey = false, this.index,
      this.toTrack});
  final String device;

  /// Its place in its chain (0 first), and the track node id (or `master`) whose effects it moves to.
  final int? index;
  final String? toTrack;

  /// A sidechain key to set, or [clearKey] to remove the one it has.
  final AgentKey? key;
  final bool clearKey;
  final String? preset;
  final bool? bypass;
}

/// A place in the song an AI names: the playhead, a bar and beat (both from 1; the beat in the bar's own signature
/// units, fractions allowed), or sixteenth steps from the start.
class AgentPosition {
  const AgentPosition.playhead()
      : bar = null,
        beat = null,
        steps = null;
  const AgentPosition.barBeat(int this.bar, [double this.beat = 1]) : steps = null;
  const AgentPosition.steps(double this.steps)
      : bar = null,
        beat = null;

  final int? bar;
  final double? beat, steps;
  bool get isPlayhead => bar == null && steps == null;

  /// Reads `"playhead"`, `{"bar", "beat"?}` or `{"steps"}`; throws [ArgumentError] for anything else.
  static AgentPosition parse(Object? v) {
    if (v == null || v == 'playhead') return const AgentPosition.playhead();
    if (v is Map) {
      final bar = v['bar'], beat = v['beat'], steps = v['steps'];
      if (steps is num && steps.isFinite && steps >= 0 && bar == null) return AgentPosition.steps(steps.toDouble());
      if (bar is int && bar >= 1 && (beat == null || (beat is num && beat.isFinite && beat >= 1))) {
        return AgentPosition.barBeat(bar, (beat as num?)?.toDouble() ?? 1);
      }
    }
    throw ArgumentError('a position is "playhead", {"bar": 1.., "beat": 1..} or {"steps": 0..}');
  }
}

/// A note an AI places: [pitch] as a MIDI note number (60 is middle C), [startBeats] after the position and
/// [lengthBeats] long (quarter notes), [velocity] 0-1.
class AgentNote {
  const AgentNote({required this.pitch, this.startBeats = 0, this.lengthBeats = 1, this.velocity = 0.8});
  final double pitch, startBeats, lengthBeats, velocity;

  /// The most notes one call places.
  static const maxPerCall = 1000;

  /// Reads one note's JSON; throws [ArgumentError] with what is wrong.
  static AgentNote parse(Object? v) {
    if (v is! Map) throw ArgumentError('each note is an object {pitch, start_beats?, length_beats?, velocity?}');
    double number(String k, double fallback, double lo, double hi, {bool open = false}) {
      final x = v[k];
      if (x == null) return fallback;
      if (x is! num || !x.isFinite || x < lo || x > hi || (open && x <= lo)) {
        throw ArgumentError('$k must be a number from $lo to $hi');
      }
      return x.toDouble();
    }
    if (v['pitch'] == null) throw ArgumentError('each note needs a pitch (a MIDI note number, 60 is middle C)');
    return AgentNote(
      pitch: number('pitch', 60, 0, 127),
      startBeats: number('start_beats', 0, 0, 1048576),
      lengthBeats: number('length_beats', 1, 0, 1048576, open: true),
      velocity: number('velocity', 0.8, 0, 1),
    );
  }
}

/// Places [notes] (or a clip of pattern [pattern]) on [track] at [at]: into the pattern of the clip that plays
/// there, or a new pattern clip when none does. [lengthBeats] is a new clip's length (default: whole bars). With
/// [loop], a new clip fills the loop range exactly, looping at the loop length the other tracks' clips there use
/// (notes count from the loop's start).
class PlaceAction extends AgentAction {
  const PlaceAction({required this.track, this.at = const AgentPosition.playhead(), this.notes = const [], this.pattern,
      this.lengthBeats, this.loop = false});
  final String track;
  final AgentPosition at;
  final List<AgentNote> notes;
  final String? pattern;
  final double? lengthBeats;
  final bool loop;
}

/// What `caw_edit_notes` does to the notes it picks.
enum NoteEditKind {
  add, move, resize, delete, velocity, quantize, legato, reverse, invertUp('invert_up'), invertDown('invert_down'),
  humanize, split, join,
  // The piano roll's generators: euclid and random write new notes from the position; the rest change the picked notes.
  euclid, random, arpeggiate, chordStamp('chord_stamp'), connect, tremolo, vibrato, invertPitch('invert_pitch');

  /// Writes new notes: needs no notes picked.
  bool get writes => this == add || this == euclid || this == random;

  const NoteEditKind([this._wire]);
  final String? _wire;
  String get wire => _wire ?? name;

  static NoteEditKind? byWire(Object? v) => values.where((k) => k.wire == v).firstOrNull;
}

/// A note an AI picks: the one starting [startBeats] after the position (or the pattern's start) on [pitch], or every
/// note starting there when [pitch] is null.
class NotePick {
  const NotePick({this.pitch, this.startBeats = 0});
  final double? pitch;
  final double startBeats;

  /// Reads `{pitch?, start_beats?}`; throws [ArgumentError] with what is wrong.
  static NotePick parse(Object? v) {
    if (v is! Map) throw ArgumentError('each note is an object {pitch?, start_beats}');
    final p = v['pitch'], s = v['start_beats'] ?? 0;
    if (p != null && (p is! num || !p.isFinite || p < 0 || p > 127)) throw ArgumentError('pitch must be a number from 0 to 127');
    if (s is! num || !s.isFinite || s < 0) throw ArgumentError('start_beats must be a number from 0');
    return NotePick(pitch: (p as num?)?.toDouble(), startBeats: s.toDouble());
  }
}

/// Edits notes of a pattern: the one played by the clip on [track] at [at] (song time), or [pattern] itself (times
/// from its start). [add] places [notes]; the others change the notes [picks] name, or every note starting within
/// [spanBeats] after the position.
class EditNotesAction extends AgentAction {
  const EditNotesAction({required this.kind, this.track, this.pattern, this.at = const AgentPosition.playhead(),
      this.notes = const [], this.picks = const [], this.spanBeats, this.byBeats = 0, this.bySemitones = 0,
      this.lengthBeats, this.byLengthBeats, this.velocity, this.gridBeats, this.amount, this.options = const {}});
  final NoteEditKind kind;

  /// A generator's settings (pulses, steps, cell_beats...), as the AI gave them; the app checks them.
  final Map<String, Object?> options;
  final String? track, pattern;
  final AgentPosition at;
  final List<AgentNote> notes;
  final List<NotePick> picks;
  final double? spanBeats, lengthBeats, byLengthBeats, velocity, gridBeats, amount;
  final double byBeats, bySemitones;

  @override
  AgentCategory get atLeast => kind == NoteEditKind.delete ? AgentCategory.destructive : AgentCategory.edit;
}

/// Changes a clip (a pattern clip or an audio clip, by node id): only the fields given. [start] moves it in time and
/// [track] to another track; [lengthBeats] trims its end; [loop], [loopBeats] (a pattern clip's own loop length, 0
/// for its pattern's) and [offsetBeats] (where in its pattern it starts) set how it repeats; fades (seconds, with
/// their curves) and [gainDb] are an audio clip's.
class SetClipAction extends AgentAction {
  const SetClipAction({required this.clip, this.start, this.track, this.lengthBeats, this.loop, this.loopBeats,
      this.offsetBeats, this.fadeIn, this.fadeOut, this.fadeInCurve, this.fadeOutCurve, this.gainDb, this.mute, this.lock,
      this.name, this.take, this.splitAt, this.join = const [], this.reverse, this.pitchSemitones, this.pitchCents,
      this.copyTo, this.copyTrack});
  final String clip;

  /// An audio clip: played backwards (true) or forwards, as the clip tab's Reverse turns it.
  final bool? reverse;

  /// An audio clip's pitch: whole or fractional semitones (-24..24) and cents (-100..100), added; one left out keeps
  /// that part of the pitch it has.
  final double? pitchSemitones, pitchCents;

  /// An audio clip: another clip of the same file, the same window and settings, placed here (on [copyTrack], else
  /// its own track).
  final AgentPosition? copyTo;
  final String? copyTrack;

  /// Whether this changes what only an audio clip has (the reverse, the pitch, a copy).
  bool get audioOnly => reverse != null || pitchSemitones != null || pitchCents != null || copyTo != null;

  /// The take it plays: 1-based among its takes, or "next" / "prev".
  final Object? take;

  /// Splits it there (song time): the right part is a new clip with its own pattern.
  final AgentPosition? splitAt;

  /// Joins these clips (node ids, on its track) with it into one clip of a new pattern.
  final List<String> join;
  final AgentPosition? start;
  final String? track, fadeInCurve, fadeOutCurve, name;
  final double? lengthBeats, loopBeats, offsetBeats, fadeIn, fadeOut, gainDb;
  final bool? loop, mute, lock;
}

/// Changes the tempo and time signature: [bpm] at [at] (the song's start when null: the project's tempo; elsewhere a
/// tempo change, [ramp] gliding to it from the one before), [removeTempoAt] removes the change there; [signature]
/// (numerator, denominator) from bar [bar] (from 1), [removeSignatureBar] removes the change at that bar.
class SetTempoAction extends AgentAction {
  const SetTempoAction({this.bpm, this.at, this.ramp, this.removeTempoAt, this.signature, this.bar = 1,
      this.removeSignatureBar});
  final double? bpm;
  final AgentPosition? at, removeTempoAt;
  final bool? ramp;
  final (int, int)? signature;
  final int bar;
  final int? removeSignatureBar;
}

/// A point an AI puts in an automation lane: [value] at [at], with the [curve] from it to the next.
class AgentAutomationPoint {
  const AgentAutomationPoint({required this.at, required this.value, this.curve});
  final AgentPosition at;
  final double value;
  final String? curve;

  /// The curves a segment takes (the project file's names).
  static const curves = ['linear', 'slow', 'fast', 's', 'step'];

  /// The most points one call sets.
  static const maxPerCall = 1000;

  static AgentAutomationPoint parse(Object? v) {
    if (v is! Map) throw ArgumentError('each point is an object {at, value, curve?}');
    final value = v['value'], curve = v['curve'];
    if (value is! num || !value.isFinite) throw ArgumentError('each point needs a value (a number)');
    if (curve != null && !curves.contains(curve)) throw ArgumentError('curve must be one of ${curves.join(', ')}');
    if (v['at'] == null) throw ArgumentError('each point needs at (a position)');
    return AgentAutomationPoint(at: AgentPosition.parse(v['at']), value: value.toDouble(), curve: curve as String?);
  }
}

/// Sets ([clear] false) or clears points of an automation lane: track [track]'s `volume` or `pan` ([target]), or
/// parameter [param] of device [device]. Setting makes the lane when there is none (flat at the value the control
/// holds); clearing removes the points from [from] to [to], or the whole lane when neither is given.
class SetAutomationAction extends AgentAction {
  const SetAutomationAction({this.track, this.target, this.device, this.param, this.clear = false, this.points = const [],
      this.from, this.to, this.removeAt = const []});
  final String? track, target, device, param;
  final bool clear;
  final List<AgentAutomationPoint> points;

  /// The points to remove, one at each of these places (within 1/960 beat); each must be there.
  final List<AgentPosition> removeAt;
  final AgentPosition? from, to;
}

// ---------------------------------------------------------------------------------------------------------------
// The song's own settings and deletes (native_tools.dart).

/// A marker or section an AI adds ([id] null), changes or [remove]s: [at] (and [end] for a section), [name], [color].
class AgentMarker {
  const AgentMarker({this.id, this.at, this.end, this.name, this.color, this.remove = false});
  final String? id, name;
  final AgentPosition? at, end;
  final int? color;
  final bool remove;

  static AgentMarker parse(Object? v) {
    if (v is! Map) throw ArgumentError('each marker is an object {id?, at?, end?, name?, color?, remove?}');
    final id = v['id'], name = v['name'], color = v['color'], remove = v['remove'];
    if (id != null && (id is! String || id.isEmpty || id.length > 64)) throw ArgumentError('a marker\'s id is a string');
    if (name != null && (name is! String || name.length > 64)) throw ArgumentError('a marker\'s name is a string of up to 64');
    if (color != null && (color is! int || color < 0 || color > 7)) throw ArgumentError('a marker\'s color is 0 to 7');
    if (remove != null && remove is! bool) throw ArgumentError('a marker\'s remove is true or false');
    final m = AgentMarker(id: id as String?, name: name as String?, color: color as int?, remove: remove == true,
        at: v['at'] == null ? null : AgentPosition.parse(v['at']), end: v['end'] == null ? null : AgentPosition.parse(v['end']));
    if (m.id == null && (m.at == null || m.remove)) throw ArgumentError('a new marker needs at');
    return m;
  }
}

/// The song's own settings: its [key] ("A minor"), [masterVolume] (linear), the loop range ([loopOn], [loopStart],
/// [loopEnd]; [clearLoop] removes it) and [markers].
class SetSongAction extends AgentAction {
  const SetSongAction({this.key, this.masterVolume, this.loopOn, this.loopStart, this.loopEnd, this.clearLoop = false,
      this.markers = const [], this.aiNote, this.swing});
  final String? key;

  /// The song's swing, which every pattern clip plays with unless its track, pattern or clip has its own.
  final AgentSwing? swing;

  /// The project's AI note, whole ('' clears it).
  final String? aiNote;
  final double? masterVolume;
  final bool? loopOn;
  final AgentPosition? loopStart, loopEnd;
  final bool clearLoop;
  final List<AgentMarker> markers;

  @override
  AgentCategory get atLeast => markers.any((m) => m.remove) ? AgentCategory.destructive : AgentCategory.edit;
}

/// A new pattern copied from [pattern] (its node id): named [name] (default "`<name>` copy"), its notes moved by
/// [transpose] semitones, and only the notes starting from [fromSteps] up to [toSteps] (pattern steps, the end not
/// included) when given, moved to start the copy, which is then that long.
class DuplicatePatternAction extends AgentAction {
  const DuplicatePatternAction({required this.pattern, this.name, this.transpose = 0, this.fromSteps, this.toSteps,
      this.fromBar, this.toBar});
  final String pattern;
  final String? name;
  final int transpose;
  final double? fromSteps, toSteps;

  /// The range in the pattern's bars (1-based, both included), when given instead of steps.
  final int? fromBar, toBar;
}

/// A swing setting an AI gives: [follow] (the part follows the next scope out: clip, pattern, track, song), [off]
/// (straight), or its own [amount] 0..100 % (100 a full triplet feel) on [grid] 8 or 16 with [offGrid] "snap",
/// "proportional" or null (auto: snap for 1/8 at 50 % and over). A playback setting: no note moves in a pattern.
class AgentSwing {
  const AgentSwing({this.follow = false, this.off = false, this.amount = 0, this.grid = 16, this.offGrid});
  final bool follow, off;
  final int amount, grid;
  final String? offGrid;

  /// The JSON schema of a swing argument.
  static const Map<String, Object?> schema = {
    'description': '"off" (straight), "follow" (the next scope out: clip, pattern, track, song) or '
        '{amount 0-100 %: 100 is a full triplet feel, grid "1/8" or "1/16", offgrid "snap" or "proportional"}',
    'anyOf': [
      {'type': 'string', 'enum': ['off', 'follow']},
      {'type': 'object', 'properties': {
        'amount': {'type': 'integer', 'minimum': 0, 'maximum': 100},
        'grid': {'type': 'string', 'enum': ['1/8', '1/16']},
        'offgrid': {'type': 'string', 'enum': ['snap', 'proportional', 'auto']},
      }, 'required': ['amount'], 'additionalProperties': false},
    ],
  };

  static AgentSwing parse(Object? v) {
    if (v == 'off') return const AgentSwing(off: true);
    if (v == 'follow') return const AgentSwing(follow: true);
    if (v is! Map) throw ArgumentError('swing is "off", "follow" or {amount, grid?, offgrid?}');
    final a = v['amount'], g = v['grid'] ?? '1/16', o = v['offgrid'];
    if (a is! num || !a.isFinite || a != a.roundToDouble() || a < 0 || a > 100) {
      throw ArgumentError('swing amount is a whole number from 0 to 100 (%; 100 is a full triplet feel)');
    }
    if (g != '1/8' && g != '1/16') throw ArgumentError('swing grid is "1/8" or "1/16"');
    if (o != null && o != 'snap' && o != 'proportional' && o != 'auto') {
      throw ArgumentError('swing offgrid is "snap", "proportional" or "auto"');
    }
    return AgentSwing(amount: a.toInt(), grid: g == '1/8' ? 8 : 16, offGrid: o == 'auto' ? null : o as String?);
  }

  String get label => follow ? 'follow' : off ? 'straight' : '$amount % ${grid == 8 ? '1/8' : '1/16'}';
}

/// Sets the swing of the song ([project]) and of parts by node id ([ids]: tracks, clips or patterns), in one edit.
class SetSwingAction extends AgentAction {
  const SetSwingAction({this.project = false, this.ids = const [], required this.swing});
  final bool project;
  final List<String> ids;
  final AgentSwing swing;
}

/// Deletes nodes by id: tracks (those inside a folder move up), clips, audio clips, devices, patterns no clip plays,
/// automation lanes, sends, and markers (by their own id).
class DeleteAction extends AgentAction {
  const DeleteAction(this.ids);
  final List<String> ids;

  @override
  AgentCategory get atLeast => AgentCategory.destructive;
}

// ---------------------------------------------------------------------------------------------------------------
// Levelling and mastering (caw_level, caw_master: the app measures, then makes one of these).

/// Sets tracks' faders at once: [volumes] by track node id (linear gain). A track whose volume is automated has its
/// lane's points scaled by the same ratio instead.
class LevelAction extends AgentAction {
  const LevelAction(this.volumes);
  final Map<String, double> volumes;
}

/// A built-in device on the master chain a mastering pass adds ([uid] null; at [index] of the chain, else the end)
/// or tunes ([uid]): its [component], the [params] it sets, and un-bypassed.
class AgentMasterDevice {
  const AgentMasterDevice({this.uid, required this.component, required this.params, this.index});
  final String? uid;
  final String component;
  final Map<String, double> params;
  final int? index;
}

/// Adds or tunes the master chain's devices in one edit (caw_master).
class MasterChainAction extends AgentAction {
  const MasterChainAction(this.devices);
  final List<AgentMasterDevice> devices;
}

/// Measures and acts in one call (caw_level, caw_master, caw_mix_check): a renderer that can also render stems.
/// [RenderOutcome.action] is the edit to make (checked like any edit), [RenderOutcome.data] the report.
abstract interface class AgentMixer {
  Future<RenderOutcome> mix(String tool, Map<String, Object?> args);
}

/// What a render or an analysis gives back.
class RenderOutcome {
  const RenderOutcome.unavailable(this.reason)
      : available = false,
        data = const {},
        addToProject = null,
        action = null,
        actionLabel = null;
  const RenderOutcome.done(this.data, {this.addToProject, this.action, this.actionLabel})
      : available = true,
        reason = null;

  /// The edit a levelling or mastering call makes, and its label for the user.
  final AgentAction? action;
  final String? actionLabel;

  final bool available;
  final String? reason;
  final Map<String, Object?> data;

  /// A file rendered into the project, for the connector to add as one undoable edit (the render was allowed: the
  /// edit applies at once).
  final RenderedAudio? addToProject;

  Map<String, Object?> toJson() => {'available': available, if (reason != null) 'reason': reason, ...data};
}

/// Renders or analyses part of the project for the AI.
abstract interface class AgentRenderer {
  Future<RenderOutcome> render(Map<String, Object?> request);
  Future<RenderOutcome> analyse(Map<String, Object?> request);
}

/// A renderer that runs one render at a time and can say which is running.
abstract interface class AgentRenderBusy {
  /// The tool whose render is running now and how many seconds ago it started, or null when none runs.
  (String, int)? get running;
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

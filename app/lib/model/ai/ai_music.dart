// The project in musical terms for AI clients, so the AI never decodes MIDI or does step maths: bar ranges (1-based,
// inclusive), every clip's span and loop, the notes that sound in a span across tracks (clips unrolled, pitch bends
// and the instrument's transpose applied, drums left out), a pattern's notes as pattern text and in bars and beats
// (caw_read_notes), and the harmony of a span (caw_harmony: per beat and per bar, chord labels, the key the notes
// play against the project's stated key).
import 'dart:math' as math;

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart' show AgentPosition;

import '../audio_clips.dart' show AudioClipDoc;
import '../clip_automation.dart' show ClipAutomationProject;
import '../device_names.dart';
import '../pattern_doc.dart';
import '../project.dart';
import 'ai_actions.dart';
import 'ai_swing.dart';
import 'music_theory.dart';

double _r(double v, [int places = 3]) {
  final f = math.pow(10, places);
  return (v * f).roundToDouble() / f;
}

/// Where song step [step] is as a 1-based bar and beat (the beat in the bar's own signature units).
({int bar, double beat}) barBeatOf(ProjectDoc p, double step) {
  final bb = p.bars.barBeatAt(step / 4);
  return (bar: bb.bar + 1, beat: _r(bb.beat + 1));
}

/// A span of the song in bars: "bars 9–16" (1-based, both ends included) when it is whole bars, else "bar 9 beat 3 up
/// to bar 12 beat 1" (the end not included), with its first bar and beat, last bar, and length in bars and beats.
Map<String, Object?> barRange(ProjectDoc p, double start, double end) {
  final a = barBeatOf(p, start), b = barBeatOf(p, end);
  final whole = a.beat == 1 && b.beat == 1 && end > start;
  final lastBar = b.beat == 1 ? b.bar - 1 : b.bar;
  final String label;
  if (whole) {
    label = lastBar == a.bar ? 'bar ${a.bar}' : 'bars ${a.bar}–$lastBar';
  } else {
    label = 'bar ${a.bar} beat ${_num(a.beat)} up to bar ${b.bar} beat ${_num(b.beat)} (not included)';
  }
  double barPos(double step) {
    final bb = p.bars.barBeatAt(step / 4);
    return bb.bar + bb.beat / p.bars.signatureOfBar(bb.bar).num;
  }

  return {
    'range': label,
    'start_bar': a.bar,
    'start_beat': a.beat,
    'last_bar': math.max(a.bar, lastBar),
    'length_bars': _r(barPos(end) - barPos(start)),
    'length_beats': _r((end - start) / 4),
  };
}

String _num(double v) => v == v.roundToDouble() ? '${v.round()}' : '$v';

/// A pattern's text and doc (what the piano roll's Text view shows: the project stores it as MIDI and reads it back
/// as this text), or null when [m] has none that parses.
({String text, PatternDoc doc})? patternOf(ModuleDoc m) {
  final doc = _parsed(m.source);
  if (doc != null) return (text: m.source, doc: doc);
  final run = _parsed(m.runSource);
  return run == null ? null : (text: m.runSource, doc: run);
}

/// Pattern texts parsed lately, by text: a read parses each clip's pattern, and a song plays one pattern from many
/// clips, read after read (a parsed [PatternDoc] never changes). Bounded in entries and characters.
final _parsedTexts = <String, PatternDoc?>{};
var _parsedChars = 0;

PatternDoc? _parsed(String text) {
  if (_parsedTexts.containsKey(text)) return _parsedTexts[text];
  final doc = PatternDoc.parse(text).doc;
  if (text.length > 256 << 10) return doc;
  if (_parsedTexts.length >= 512 || _parsedChars + text.length > 8 << 20) {
    _parsedTexts.clear();
    _parsedChars = 0;
  }
  _parsedChars += text.length;
  return _parsedTexts[text] = doc;
}

/// The module node [node] names: a pattern node, or a clip node's pattern.
ModuleDoc? moduleOfNode(ProjectDoc p, CollabTree t, String node) {
  final n = t.node(node);
  if (n == null || !t.isVisible(node)) return null;
  Object? id;
  if (n.kind == 'pattern') {
    id = n.fields['id'];
  } else if (n.kind == 'clip') {
    final clip = _clips(p).where((e) => e.$2.id == n.fields['id']).firstOrNull;
    id = clip?.$2.patternId;
  }
  return id is String ? p.module(id) : null;
}

Iterable<(LayerDoc, ClipDoc)> _clips(ProjectDoc p) sync* {
  for (final l in p.layers) {
    for (final c in l.clips) {
      yield (l, c);
    }
  }
}

/// The instrument's coarse tuning, where its parameters exist: `transpose` and `osc1_semi` in semitones, `octave` and
/// `osc1_octave` in octaves (Magpie's transpose, Kestrel's first oscillator). Zero and no names when it has none.
({double semitones, List<String> from}) instrumentTranspose(LayerDoc l) {
  final i = l.instrument;
  if (i == null) return (semitones: 0, from: const []);
  var s = 0.0;
  final from = <String>[];
  for (final (param, scale) in const [('transpose', 1.0), ('octave', 12.0), ('osc1_semi', 1.0), ('osc1_octave', 12.0)]) {
    final v = i.params[param];
    if (v != null && v.isFinite && v != 0) {
      s += v.round() * scale;
      from.add('$param ${_num(v.roundToDouble())}');
    }
  }
  return (semitones: s, from: from);
}

/// Instruments whose notes are drum hits, not pitches: left out of harmony.
const unpitchedInstruments = {'org.caw.drums'};

/// The name an AI reads for component [id]: "Starling · Piano, guitar, harp (org.caw.starling)".
String deviceLabel(ComponentUseDoc d) {
  final title = DeviceNames.title(d.id, d.id);
  return '${title == d.id ? d.id : '$title (${d.id})'}${d.preset != null ? ', preset "${d.preset}"' : ''}';
}

/// Whether track [l] is heard: not muted, no folder above it muted, and when anything is soloed, it or a folder
/// above it is. ([Assumption] VCA groups are not counted.)
bool trackSounds(ProjectDoc p, LayerDoc l) {
  final byId = {for (final x in p.layers) x.id: x};
  List<LayerDoc> chain(LayerDoc x) {
    final out = [x];
    var parent = x.parentId;
    for (var d = 0; parent != null && d < p.layers.length; d++) {
      final up = byId[parent];
      if (up == null) break;
      out.add(up);
      parent = up.parentId;
    }
    return out;
  }

  final mine = chain(l);
  if (mine.any((x) => x.mute)) return false;
  final anySolo = p.layers.any((x) => x.solo);
  return !anySolo || mine.any((x) => x.solo) || p.layers.any((x) => x.solo && chain(x).contains(l));
}

/// One note as it sounds in the song: from [start] to [end] (song steps), its pattern note, and the track's transpose.
class SoundingNote {
  SoundingNote(this.layer, this.start, this.end, this.note, this.transpose, this.noteStart, this.noteLength);
  final LayerDoc layer;
  final double start, end, noteStart, noteLength, transpose;
  final PatternNote note;

  /// The pitch it sounds at song step [step]: the note, the bend curve (semitones) and the transpose; vibrato left out.
  double pitchAt(double step) {
    final u = noteLength <= 0 ? 0.0 : ((step - noteStart) / noteLength).clamp(0.0, 1.0).toDouble();
    return note.pitch + transpose + NoteExpression.valueAt(note.expr.bend, u);
  }

  double get weight => note.vel * note.prob;
}

/// The most loop repeats one clip is unrolled for.
const _maxRepeats = 4096;

/// Every note of the pitched (with [unpitched], also the kits'), sounding tracks' clips that sounds within
/// [from]..[to] (song steps), each cut to its clip's end and to its loop repeat's end. [only] limits it to those
/// tracks' project ids.
List<SoundingNote> soundingNotes(ProjectDoc p, double from, double to, {Set<String>? only, bool unpitched = false}) {
  final out = <SoundingNote>[];
  for (final l in p.layers) {
    if (l.isFolder || (only != null && !only.contains(l.id)) || !trackSounds(p, l)) continue;
    if (!unpitched && unpitchedInstruments.contains(l.instrument?.id)) continue;
    final tr = instrumentTranspose(l).semitones;
    for (final c in l.clips) {
      if (c.mute) continue;
      final cStart = c.startSteps.toDouble(), cEnd = (c.startSteps + c.lengthSteps).toDouble();
      final lo = math.max(cStart, from), hi = math.min(cEnd, to);
      if (hi <= lo) continue;
      final m = p.module(c.patternId);
      final doc = m == null ? null : patternOf(m)?.doc;
      if (doc == null) continue;
      final loop = c.loop ? p.clipLoopSteps(c).toDouble() : double.infinity;
      final origin = cStart - c.sourceOffsetSteps;  // where the pattern's step 0 falls in the first repeat
      final firstK = loop.isFinite ? math.max(0, ((lo - origin) / loop).floor()) : 0;
      final lastK = loop.isFinite ? ((hi - origin) / loop).floor() : 0;
      for (var k = firstK; k <= lastK && k - firstK < _maxRepeats; k++) {
        final base = origin + (loop.isFinite ? k * loop : 0);
        final repeatEnd = loop.isFinite ? base + loop : cEnd;
        for (final n in doc.notes) {
          final at = n.at.toDouble(), len = n.len.toDouble();
          if (loop.isFinite && at >= loop) continue;
          final s = base + at;
          if (s < cStart) continue;
          final e = math.min(math.min(s + len, repeatEnd), cEnd);
          if (e <= lo || s >= hi) continue;
          out.add(SoundingNote(l, s, e, n, tr, s, len));
        }
      }
    }
  }
  return out;
}

/// The clip's times for an AI: its bar range, whether and how it loops, and its pattern's length.
Map<String, Object?> clipTimes(ProjectDoc p, ClipDoc c) {
  final m = p.module(c.patternId);
  final doc = m == null ? null : patternOf(m)?.doc;
  final patternSteps = doc?.lengthSteps(p.beatsPerBar);
  final loop = p.clipLoopSteps(c);
  return {
    ...barRange(p, c.startSteps.toDouble(), (c.startSteps + c.lengthSteps).toDouble()),
    'loops': c.loop,
    if (c.loop) 'loop_length_beats': _r(loop / 4),
    if (c.loop) 'loop_length_bars': _r(loop / p.stepsPerBar),
    if (c.loop && c.lengthSteps > loop) 'repeats': _r(c.lengthSteps / loop, 2),
    if (patternSteps != null) 'pattern_length_beats': _r(patternSteps / 4),
    if (c.sourceOffsetSteps != 0) 'offset_beats': _r(c.sourceOffsetSteps / 4),
    if (c.mute) 'muted': true,
  };
}

/// An audio clip's times: its bar range and length in seconds.
Map<String, Object?> audioClipTimes(ProjectDoc p, AudioClipDoc c) => {
      ...barRange(p, c.startSteps, c.endAt(p.bpm)),
      'length_seconds': _r(c.lengthSeconds),
      if (c.mute) 'muted': true,
    };

/// What `caw_read_node` adds to a clip or audio clip node: its times in bars and beats; to an automation lane, its
/// points in bars and beats (a clip's lane: beats into its pattern); null for other nodes.
Map<String, Object?>? clipTimesOfNode(ProjectDoc p, CollabTree t, String node) {
  final n = t.node(node);
  if (n == null) return null;
  if (n.kind == 'lane') {
    final inClip = t.node(n.parent)?.kind == 'clip';
    final raw = n.fields['points'];
    final points = [for (final x in raw is List ? raw : const []) if (x is Map && x['step'] is num) x];
    return {
      if (inClip) 'points_note': 'a clip\'s lane: beats into its pattern, repeating with the clip\'s loop',
      'points': [
        for (final x in points.take(500))
          {
            ...(inClip
                ? {'beats': _r((x['step'] as num) / 4)}
                : () {
                    final at = agentPosition(p, (x['step'] as num).toDouble());
                    return {'bar': at['bar'], 'beat': at['beat']};
                  }()),
            'value': x['value'],
            if (x['curve'] != null) 'curve': x['curve'],
          },
      ],
      if (points.length > 500) 'points_cut': 'the first 500 of ${points.length}',
    };
  }
  final id = n.fields['id'];
  for (final l in p.layers) {
    if (n.kind == 'clip') {
      final c = l.clips.where((c) => c.id == id).firstOrNull;
      if (c != null) return clipTimes(p, c);
    } else if (n.kind == 'audio_clip') {
      final c = l.audioClips.where((c) => c.id == id).firstOrNull;
      if (c != null) return audioClipTimes(p, c);
    }
  }
  return null;
}

/// How the pattern text reads, for the AI.
const patternTextFormat = 'The pattern text, as the piano roll\'s Text view shows it (the project stores each '
    'pattern as MIDI; this is it as text, and caw_write_pattern takes the same text back). A header between --- lines '
    '(name, length: steps or "4 bars"), then one note line each: at  note(s)  len  vel  extras. at and len are '
    'sixteenth steps from the pattern\'s start (4 a beat, 16 a 4/4 bar; fractions as 1/3), note a name (C4 is MIDI 60, octaves 0-9; '
    'sharps as C#4 or flats as Db4, read back as sharps) or a MIDI number (below C0, as a number), a chord as notes joined by commas (E3,G3,B3), vel 0-1. Extras: prob, ratchet, slide, and MPE expression: bend t:semitones '
    'points through the note (t 0-1, e.g. bend 0:0 1:-7 glides down 7 semitones), vib depth rate, press and timbre '
    'curves.';

/// The most notes `caw_read_notes` lists in bars and beats beside the text.
const maxListedNotes = 1000;

/// `caw_read_notes` for a pattern or clip node: the text, the length, and each note in bars and beats with its bend.
Map<String, Object?>? readNotes(ProjectDoc p, CollabTree t, String node) {
  final m = moduleOfNode(p, t, node);
  if (m == null) return null;
  final read = patternOf(m);
  final bpb = p.beatsPerBar;
  String? nodeOf(String kind, String id) => nodeOfProjectId(t, kind, id);
  if (read == null) {
    return {'id': nodeOf('pattern', m.id), 'name': m.name, 'text': m.source, 'error': 'The pattern text does not parse'};
  }
  final doc = read.doc;
  final steps = doc.lengthSteps(bpb);
  final notes = [...doc.notes]..sort((a, b) => a.at.compareTo(b.at) != 0 ? a.at.compareTo(b.at) : a.pitch.compareTo(b.pitch));
  Map<String, Object?> one(PatternNote n) {
    final beats = n.at.toDouble() / 4, len = n.len.toDouble() / 4;
    final bend = n.expr.bend;
    final hi = bend.fold<double>(0, (m, x) => math.max(m, x.v)), lo = bend.fold<double>(0, (m, x) => math.min(m, x.v));
    return {
      'bar': beats ~/ bpb + 1,
      'beat': _r(beats % bpb + 1),
      'note': pitchName(n.pitch),
      'midi': n.pitch,
      'length_beats': _r(len),
      'velocity': n.vel,
      if (n.prob != 1) 'chance': n.prob,
      if (n.ratchet != 1) 'ratchet': n.ratchet,
      if (n.slide) 'slide': true,
      if (bend.isNotEmpty)
        'bend': {
          'semitones_over_time': [for (final x in bend) {'after_beats': _r(x.t * len), 'semitones': x.v}],
          'lowest_semitones': lo,
          'highest_semitones': hi,
          'ends_on': pitchName(n.pitch + bend.last.v),
        },
      if (n.expr.vibDepth > 0) 'vibrato': {'depth_semitones': n.expr.vibDepth, 'rate_hz': n.expr.vibRate},
    };
  }

  return {
    'id': nodeOf('pattern', m.id),
    'name': m.name,
    'length_bars': _r(steps / (bpb * 4)),
    'length_beats': _r(steps / 4),
    'note_count': notes.length,
    'text': read.text,
    'text_format': patternTextFormat,
    'notes': [for (final n in notes.take(maxListedNotes)) one(n)],
    if (notes.length > maxListedNotes) 'notes_cut': 'Only the first $maxListedNotes notes are listed; the text has all',
    'notes_note': 'bar and beat count from 1 within the pattern (quarter-note beats, $bpb a bar); bends are in '
        'semitones over the note, the pitch the curve reaches added to the note',
    'played_by': [
      for (final (l, c) in _clips(p))
        if (c.patternId == m.id) {'clip': nodeOf('clip', c.id), 'track': nodeOf('track', l.id), 'track_name': l.name,
          ...clipTimes(p, c), 'swing': swingReport(clipSwing(p, l, c))},
    ],
    // The pattern's own swing; each clip in played_by gives the swing it plays with. The notes above are where they
    // are written: swing moves the off-beats late as they play.
    'swing': swingSettingReport(m.swing),
  };
}

/// The span an AI names for harmony (`start`, `end` or `length_beats`; default the loop range, else the song's first
/// [maxDefaultBars] bars), in song steps, and whether the default was cut.
(double, double, bool) harmonySpan(ProjectDoc p, Map<String, Object?> a, AgentView view) {
  final start = a['start'] == null ? null : resolvePosition(p, AgentPosition.parse(a['start']), view);
  final lb = a['length_beats'];
  if (lb != null && (lb is! num || !lb.isFinite || lb <= 0)) throw ArgumentError('length_beats must be above 0');
  if (start != null || a['end'] != null || lb != null) {
    final s = start ?? 0.0;
    final e = a['end'] != null
        ? resolvePosition(p, AgentPosition.parse(a['end']), view)
        : lb != null
            ? s + (lb as num) * 4
            : (p.hasLoopRange && p.loopEndSteps > s ? p.loopEndSteps.toDouble() : p.arrangementEndSteps.toDouble());
    if (e <= s) throw ArgumentError('the span ends before it starts');
    return (s, e, false);
  }
  if (p.hasLoopRange) return (p.loopStartSteps.toDouble(), p.loopEndSteps.toDouble(), false);
  final end = p.arrangementEndSteps.toDouble(), cap = (maxDefaultBars * p.stepsPerBar).toDouble();
  return (0, math.min(end, cap), end > cap);
}

const maxDefaultBars = 32;

/// The most windows one caw_harmony call reports.
const maxHarmonySteps = 512;

/// The key the notes in [notes] play, over [from]..[to]: the Krumhansl-Kessler estimate, the tonic the bass leans on,
/// the pitch classes in use from it and the mode they make, against the project's stated key.
Map<String, Object?> soundingKey(ProjectDoc p, List<SoundingNote> notes, double from, double to) {
  final pcs = List<double>.filled(12, 0), bass = List<double>.filled(12, 0);
  int? firstBass;
  // Every sixteenth: the weight of each pitch class, and the lowest pitch for the bass. The notes sounding at each
  // are found by bucket, in their own order (the sums come out exactly as a scan of every note would give them).
  final count = to > from ? (to - from).ceil() : 0;
  final at = List<List<SoundingNote>?>.filled(count, null);
  for (final n in notes) {
    // The sixteenths k whose middle from + k + 0.5 lies in [start, end].
    final first = math.max(0, (n.start - from - 0.5).ceil());
    final last = math.min(count - 1, (n.end - from - 0.5).ceil() - 1);
    for (var k = first; k <= last; k++) {
      (at[k] ??= []).add(n);
    }
  }
  for (var k = 0; k < count; k++) {
    final mid = from + k + 0.5;
    double? lowest;
    var lowW = 0.0;
    for (final n in at[k] ?? const <SoundingNote>[]) {
      if (n.start > mid || n.end <= mid) continue;
      final pitch = n.pitchAt(mid);
      pcs[pitch.round() % 12] += n.weight;
      if (lowest == null || pitch < lowest) {
        lowest = pitch;
        lowW = n.weight;
      }
    }
    if (lowest != null) {
      bass[lowest.round() % 12] += lowW;
      firstBass ??= lowest.round() % 12;
    }
  }
  final est = estimateKey(pcs);
  final stated = MusicKey.parse(p.key);
  final unset = statedKeyIsDefault(p);
  final statedOut = {'stated': unset ? 'unset (default ${p.key})' : p.key};
  if (est == null) {
    return {...statedOut, 'sounding': null, 'note': 'Nothing pitched sounds in this span'};
  }
  // The bass's longest pitch class; a tie goes to the first bass note heard.
  var tonic = firstBass ?? 0;
  for (var i = 0; i < 12; i++) {
    if (bass[i] > bass[tonic] * 1.01) tonic = i;
  }
  final used = strongPitchClasses(pcs, floor: 0.1);
  final ordered = [for (var i = 0; i < 12; i++) if (used.contains((tonic + i) % 12)) (tonic + i) % 12];
  final mode = modeOf(tonic, used);
  final out = <String, Object?>{
    ...statedOut,
    'sounding': est.toJson(),
    'bass_tonic': pitchClassNames[tonic],
    'pitch_classes_from_bass_tonic': ordered.map((i) => pitchClassNames[i]).join(' '),
    'mode': mode,
    'method': 'pitch-class durations (bends and transpose applied) correlated with the Krumhansl-Kessler key '
        'profiles; the bass tonic is the pitch class the lowest sounding note holds longest (a tie: the first)',
  };
  if (unset) {
    out['note'] = 'Nobody has set the project\'s key (${p.key} is the default every project starts with); the notes '
        'fit ${est.key.name}${mode != null ? ' and read as $mode' : ''}';
  } else if (stated == null) {
    out['note'] = 'The project\'s key field ("${p.key}") does not read as a key; go by what sounds';
  } else if (stated != est.key && est.correlationOf(stated) < est.correlation - 0.05) {
    out['note'] = 'The project\'s key field says ${stated.name}, but the notes fit ${est.key.name} better '
        '(${_r(est.correlation, 2)} against ${_r(est.correlationOf(stated), 2)})${mode != null ? ' and read as $mode' : ''}: '
        'write to what sounds, not to the key field';
  } else if (mode != null && tonic != stated.tonic) {
    out['note'] = 'The bass centres on ${pitchClassNames[tonic]}, so the notes read as $mode rather than ${stated.name}';
  }
  return out;
}

/// Whether the project's key field still holds the default every project starts with (`ProjectDoc.key`'s default),
/// so the user most likely never set it. The file keeps no "set" flag, so a user who picked that same key reads as
/// unset too: the AI is told it is the default, not that it is wrong.
bool statedKeyIsDefault(ProjectDoc p) => p.key == projectDefaultKey;

/// The key a new project starts with, read from `ProjectDoc`'s own default so the two can't disagree.
final String projectDefaultKey = ProjectDoc(id: '', name: '').key;

/// `caw_harmony`: the sounding pitches across the pitched, unmuted tracks over a span, per step (default a beat) and
/// per bar, each with a chord label, and the key they play.
Map<String, Object?> harmony(ProjectDoc p, CollabTree t, Map<String, Object?> a, AgentView view) {
  final (from, to, cut) = harmonySpan(p, a, view);
  final sb = a['step_beats'];
  if (sb != null && (sb is! num || !sb.isFinite || sb < 0.25 || sb > 64)) throw ArgumentError('step_beats must be from 0.25 to 64');
  final step = ((sb as num?)?.toDouble() ?? 1) * 4;
  if ((to - from) / step > maxHarmonySteps) {
    throw ArgumentError('That is ${((to - from) / step).ceil()} steps, over $maxHarmonySteps: a shorter span or a larger '
        'step_beats');
  }
  Set<String>? only;
  final tracks = a['tracks'];
  if (tracks != null) {
    if (tracks is! List || tracks.isEmpty || tracks.any((x) => x is! String)) throw ArgumentError('tracks is a list of track node ids');
    only = {};
    for (final x in tracks.cast<String>()) {
      final n = t.node(x);
      if (n == null || n.kind != 'track') throw ArgumentError('No track $x');
      only.add(n.fields['id'] as String);
    }
  }
  final notes = soundingNotes(p, from, to, only: only);
  final rows = <Map<String, Object?>>[];
  final barPcs = <int, List<double>>{}, barBass = <int, List<double>>{};
  for (var s = from; s < to - 1e-9; s += step) {
    final e = math.min(s + step, to);
    final here = [for (final n in notes) if (n.start < e && n.end > s) n];
    final pitches = <double>[];
    final bent = <String>[];
    final at = barBeatOf(p, s);
    barPcs.putIfAbsent(at.bar, () => List.filled(12, 0));
    barBass.putIfAbsent(at.bar, () => List.filled(12, 0));
    for (final n in here) {
      final a0 = math.max(n.start, s), a1 = math.min(n.end, e);
      final pitch = n.pitchAt((a0 + a1) / 2);
      pitches.add(pitch);
      barPcs[at.bar]![pitch.round() % 12] += (a1 - a0) * n.weight;
      final off = pitch - n.note.pitch - n.transpose;
      if (off.abs() >= 0.5) {
        bent.add('${pitchName(pitch)} (${pitchName(n.note.pitch + n.transpose)} bent ${off > 0 ? '+' : ''}${_r(off, 2)})');
      }
    }
    pitches.sort();
    if (pitches.isNotEmpty) barBass[at.bar]![pitches.first.round() % 12] += e - s;
    final names = <String>[];
    for (final x in pitches) {
      final name = pitchName(x);
      if (!names.contains(name)) names.add(name);
    }
    rows.add({
      'bar': at.bar,
      'beat': at.beat,
      'chord': chordLabel(pitches),
      if (pitches.isNotEmpty) 'bass': pitchName(pitches.first),
      'pitches': names,
      if (bent.isNotEmpty) 'bent': bent,
    });
  }
  final bars = [
    for (final b in barPcs.keys)
      () {
        final w = barPcs[b]!, bw = barBass[b]!;
        final strong = strongPitchClasses(w, floor: 0.25);
        if (strong.isEmpty) return {'bar': b, 'chord': 'silence'};
        var bass = strong.first;
        for (var i = 0; i < 12; i++) {
          if (bw[i] > bw[bass]) bass = i;
        }
        final ps = [bass.toDouble(), for (final x in strong) if (x != bass) x + 12.0];
        return {'bar': b, 'chord': chordLabel(ps), 'pitch_classes': [for (final x in strong) pitchClassNames[x]].join(' ')};
      }(),
  ];
  final byTrack = <LayerDoc, List<SoundingNote>>{};
  for (final n in notes) {
    byTrack.putIfAbsent(n.layer, () => []).add(n);
  }
  String? nodeOf(String kind, String id) => nodeOfProjectId(t, kind, id);
  return {
    'span': barRange(p, from, to),
    if (cut) 'span_note': 'No loop range is set: the first $maxDefaultBars bars are read; pass start and end for more',
    'step_beats': step / 4,
    'key': soundingKey(p, notes, from, to),
    'tracks': [
      for (final l in p.layers)
        if (!l.isFolder && (only == null || only.contains(l.id)))
          () {
            final ns = byTrack[l] ?? const <SoundingNote>[];
            final tr = instrumentTranspose(l);
            final unpitched = unpitchedInstruments.contains(l.instrument?.id);
            final lo = ns.isEmpty ? null : ns.map((n) => n.note.pitch + n.transpose).reduce(math.min);
            final hi = ns.isEmpty ? null : ns.map((n) => n.note.pitch + n.transpose).reduce(math.max);
            return {
              'id': nodeOf('track', l.id),
              'name': l.name,
              if (l.instrument != null) 'instrument': deviceLabel(l.instrument!),
              if (tr.from.isNotEmpty) 'transpose_semitones': tr.semitones,
              if (tr.from.isNotEmpty) 'transpose_from': tr.from.join(', '),
              if (unpitched) 'left_out': 'drums: hits, not pitches'
              else if (!trackSounds(p, l)) 'left_out': 'muted (or another track is soloed)',
              'notes_in_span': ns.length,
              if (lo != null) 'range': '${pitchName(lo)}–${pitchName(hi!)}',
            };
          }(),
    ],
    'bars': bars,
    'steps': rows,
    'how': 'Each step lists what sounds at its middle: pitch bends (the note\'s own MPE curve) and the instrument\'s '
        'coarse transpose applied, drums, muted tracks and muted clips left out. Chord labels name the root, '
        'quality and bass ("C/E"); "add" names notes outside the chord.',
  };
}

/// What `caw_context` adds so the AI has the whole song at once: every track with its instrument and effects, every
/// clip's bar range and loop, each pattern's text (up to a size), and the key the notes play.
Map<String, Object?> songPicture(ProjectDoc p, CollabTree t) {
  String? nodeOf(String kind, String id) => nodeOfProjectId(t, kind, id);
  var budget = 24000;
  final patterns = <Map<String, Object?>>[];
  for (final m in p.modules) {
    final read = patternOf(m);
    final steps = read?.doc.lengthSteps(p.beatsPerBar);
    final entry = <String, Object?>{
      'id': nodeOf('pattern', m.id),
      'name': m.name,
      if (steps != null) 'length_bars': _r(steps / p.stepsPerBar),
      if (steps != null) 'length_beats': _r(steps / 4),
      if (read != null) 'note_count': read.doc.notes.length,
    };
    if (read != null && read.text.length <= 3000 && read.text.length <= budget) {
      entry['text'] = read.text;
      budget -= read.text.length;
    } else {
      entry['text'] = null;
      entry['read_with'] = 'caw_read_notes {"id": "${entry['id']}"} (left out here for size)';
    }
    patterns.add(entry);
  }
  final (from, to) = p.hasLoopRange
      ? (p.loopStartSteps.toDouble(), p.loopEndSteps.toDouble())
      : (0.0, math.min(p.arrangementEndSteps, maxDefaultBars * p.stepsPerBar).toDouble());
  return {
    'tracks': [
      for (final l in p.layers)
        {
          'id': nodeOf('track', l.id),
          'name': l.name,
          'kind': l.isFolder ? (l.busEnabled ? 'folder bus (mixes its tracks)' : 'folder (a group only)')
              : l.isAudio ? 'audio' : 'instrument',
          if (l.parentId != null) 'in_folder': nodeOf('track', l.parentId!),
          if (l.instrument != null) 'instrument': deviceLabel(l.instrument!),
          if (instrumentTranspose(l).from.isNotEmpty) 'transpose_semitones': instrumentTranspose(l).semitones,
          if (l.noteComponents.isNotEmpty) 'note_effects': [for (final d in l.noteComponents) deviceLabel(d)],
          if (l.components.isNotEmpty) 'effects': [for (final d in l.components) deviceLabel(d)],
          'volume': l.volume,
          'volume_db': l.volume <= 0 ? '-inf' : _r(20 * math.log(l.volume) / math.ln10, 1),
          if (l.pan != 0) 'pan': l.pan,
          if (l.mute) 'muted': true,
          if (l.solo) 'soloed': true,
          if (!trackSounds(p, l) && !l.mute) 'silent': 'another track is soloed',
          'clips': [
            for (final c in l.clips)
              {'id': nodeOf('clip', c.id), 'pattern': nodeOf('pattern', c.patternId),
                'name': c.name ?? p.module(c.patternId)?.name, ...clipTimes(p, c)},
          ],
          if (l.audioClips.isNotEmpty)
            'audio_clips': [
              for (final c in l.audioClips) {'id': nodeOf('audio_clip', c.id), 'name': c.name, ...audioClipTimes(p, c)},
            ],
        },
    ],
    'patterns': patterns,
    if (p.markers.isNotEmpty)
      'markers': [
        for (final m in [...p.markers]..sort((a, b) => a.startSteps.compareTo(b.startSteps)))
          {
            'id': m.id,
            'name': m.name,
            'kind': m.isRegion ? 'section' : 'marker',
            'start': agentPosition(p, m.startSteps.toDouble()),
            if (m.isRegion) 'end': agentPosition(p, m.endSteps!.toDouble()),
            if (m.isRegion) ...barRange(p, m.startSteps.toDouble(), m.endSteps!.toDouble()),
          },
      ],
    'pattern_text_format': patternTextFormat,
    'key': {
      ...soundingKey(p, soundingNotes(p, from, to), from, to),
      'over': barRange(p, from, to)['range'],
    },
  };
}

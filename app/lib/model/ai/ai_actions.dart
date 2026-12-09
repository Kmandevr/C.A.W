// The AI connector's context and the higher-level edits beyond the first five, made with the app's own model: where
// the user is (playhead, selection, loop, tempo and meter, in bars and seconds) and placing notes or a clip at a
// position. Each action changes a copy of the project; the workspace diffs it into tree ops.
import 'dart:math' as math;

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../clip_automation.dart' show ClipAutomationProject;
import '../comping.dart' show midiCompAt;
import '../pattern_doc.dart';
import '../project.dart';
import 'ai_music.dart';
import '../swing.dart' show resolveSwing;
import 'ai_swing.dart';

/// What the user is looking at and where the playhead is: the app's state outside the project.
class AgentView {
  const AgentView({this.playheadStep = 0, this.playing = false, this.selectedTrack, this.selectedClips = const {},
      this.timeSelection, this.selectedNotes});

  /// Where the playhead is, in sixteenth steps (paused: where play resumes; stopped: 0).
  final double playheadStep;
  final bool playing;

  /// The selected track's and clips' project ids.
  final String? selectedTrack;
  final Set<String> selectedClips;

  /// The time selection in steps (start, end), or null.
  final (int, int)? timeSelection;

  /// The piano roll's selected notes (a pattern's project id and note ids), or null when the editor doesn't share them.
  final ({String pattern, List<int> notes})? selectedNotes;
}

/// The node id of the node of [kind] whose project id is [id] (tracks, clips, audio clips and patterns keep it as
/// their `id` field), or null.
String? nodeOfProjectId(CollabTree t, String kind, String id) {
  Iterable<String> lists(String parent, List<String> names) sync* {
    for (final n in names) {
      yield* t.children(parent, n);
    }
  }

  final candidates = switch (kind) {
    'track' => t.children(rootId, 'tracks'),
    'pattern' => t.children(rootId, 'patterns'),
    'clip' || 'audio_clip' => [for (final tr in t.children(rootId, 'tracks')) ...lists(tr, ['clips', 'audio_clips'])],
    _ => const <String>[],
  };
  for (final n in candidates) {
    if (t.node(n)?.fields['id'] == id) return n;
  }
  return null;
}

/// A position as the AI reads it: steps, beats, bar and beat (from 1), seconds and a label ("3.2").
Map<String, Object?> agentPosition(ProjectDoc p, double step) {
  final beat = step / 4;
  final bb = p.bars.barBeatAt(beat);
  return {
    'bar': bb.bar + 1,
    'beat': _round(bb.beat + 1),
    'label': p.bars.label(beat),
    'steps': _round(step),
    'seconds': _round(p.secondsAtStep(step)),
  };
}

double _round(double v) => (v * 1000).roundToDouble() / 1000;

/// The song step [at] names.
double resolvePosition(ProjectDoc p, AgentPosition at, AgentView view) {
  if (at.isPlayhead) return view.playheadStep;
  if (at.steps != null) return at.steps!;
  final bar = at.bar! - 1;
  final sig = p.bars.signatureOfBar(bar);
  if (at.beat! - 1 >= sig.num) throw ArgumentError('bar ${at.bar} has ${sig.num} beats (${sig.label})');
  return p.bars.beatOf(bar, at.beat! - 1) * 4;
}

/// What `caw_context` answers for project [p] in [tree] with the app's [view].
Map<String, Object?> agentContext(ProjectDoc p, CollabTree tree, AgentView view) {
  final playhead = view.playheadStep;
  final sig = p.bars.signatureAt(playhead / 4);
  String? node(String kind, String id) => nodeOfProjectId(tree, kind, id);
  final clips = <Map<String, Object?>>[];
  for (final l in p.layers) {
    for (final c in l.clips) {
      if (!view.selectedClips.contains(c.id)) continue;
      clips.add({'id': node('clip', c.id), 'kind': 'clip', 'track': node('track', l.id), 'pattern': node('pattern', c.patternId),
        'start': agentPosition(p, c.startSteps.toDouble()), 'lengthBeats': c.lengthSteps / 4, ...clipTimes(p, c),
        'swing': swingReport(clipSwing(p, l, c))});
    }
    for (final c in l.audioClips) {
      if (!view.selectedClips.contains(c.id)) continue;
      clips.add({'id': node('audio_clip', c.id), 'kind': 'audio_clip', 'track': node('track', l.id),
        'start': agentPosition(p, c.startSteps), 'lengthSeconds': c.lengthSeconds, ...audioClipTimes(p, c)});
    }
  }
  final track = view.selectedTrack == null ? null : p.layers.where((l) => l.id == view.selectedTrack).firstOrNull;
  final notes = view.selectedNotes;
  return {
    'playhead': agentPosition(p, playhead),
    'playing': view.playing,
    'tempo': {
      'bpm': p.tempo.bpmAt(playhead / 4),
      if (p.tempoMap.length > 1) 'map': [for (final t in p.tempoMap) t.toJson()],
    },
    'timeSignature': {'num': sig.num, 'den': sig.den},
    // Swing (a playback setting: the notes keep their written places): the song's, and every part with its own.
    'swing': {
      'song': swingReport(p.swing),
      'tracks': [
        for (final l in p.layers)
          if (l.swing != null) {'id': node('track', l.id), 'name': l.name, 'swing': swingSettingReport(l.swing)},
      ],
      'patterns': [
        for (final m in p.modules)
          if (m.swing != null) {'id': node('pattern', m.id), 'name': m.name, 'swing': swingSettingReport(m.swing)},
      ],
      'clips': [
        for (final l in p.layers)
          for (final c in l.clips)
            if (c.swing != null) {'id': node('clip', c.id), 'track': node('track', l.id), 'swing': swingSettingReport(c.swing)},
      ],
      'note': 'nearest first: clip, pattern, track, song; caw_set_swing changes it',
    },
    if (p.timeSignatures.length > 1)
      'timeSignatures': [for (final s in p.timeSignatures) {'bar': s.bar + 1, 'num': s.num, 'den': s.den}],
    'loop': p.hasLoopRange
        ? {
            'on': p.loopRange,
            'start': agentPosition(p, p.loopStartSteps.toDouble()),
            'end': agentPosition(p, p.loopEndSteps.toDouble()),
            ...barRange(p, p.loopStartSteps.toDouble(), p.loopEndSteps.toDouble()),
            'clips_sounding': _clipsIn(p, tree, p.loopStartSteps.toDouble(), p.loopEndSteps.toDouble()),
          }
        : null,
    'timeSelection': switch (view.timeSelection) {
      (final a, final b) when b > a => {'start': agentPosition(p, a.toDouble()), 'end': agentPosition(p, b.toDouble()),
        ...barRange(p, a.toDouble(), b.toDouble())},
      _ => null,
    },
    'warnings': loopWarnings(p),
    'selection': {
      'tracks': [if (track != null) {'id': node('track', track.id), 'name': track.name,
        'swing': swingReport(resolveSwing([track.swing, p.swing]))}],
      'clips': clips,
      'notes': notes == null
          ? null
          : {'pattern': node('pattern', notes.pattern), 'ids': notes.notes},
    },
    if (notes == null) 'notesNote': 'The piano roll does not share its note selection with the connector yet',
  };
}

/// [PlaceAction] with `at: {"loop": true}`: a new clip on [l] filling the loop range exactly, looping at the loop
/// length the other tracks' clips over the range use (else its pattern's length, or for notes the range's).
void _placeOverLoop(ProjectDoc copy, CollabTree current, LayerDoc l, PlaceAction a) {
  if (!copy.hasLoopRange) throw ArgumentError('The song has no loop range: place at a bar instead');
  final start = copy.loopStartSteps, end = copy.loopEndSteps, length = end - start;
  final range = barRange(copy, start.toDouble(), end.toDouble())['range'];
  if (l.clips.any((c) => c.startSteps < end && c.startSteps + c.lengthSteps > start)) {
    throw ArgumentError('${l.name} already has a clip in the loop range ($range): add to it with caw_edit_notes, or '
        'move it with caw_set_clip');
  }
  final counts = <int, int>{};
  for (final o in copy.layers) {
    if (identical(o, l)) continue;
    for (final c in o.clips) {
      if (c.mute || !c.loop || c.startSteps >= end || c.startSteps + c.lengthSteps <= start) continue;
      final k = copy.clipLoopSteps(c);
      counts[k] = (counts[k] ?? 0) + 1;
    }
  }
  final neighbour = counts.isEmpty ? null : counts.entries.reduce((x, y) => y.value > x.value ? y : x).key;
  final bpb = copy.beatsPerBar;
  if (a.pattern != null) {
    final m = copy.modules.where((m) => m.id == current.node(a.pattern!)?.fields['id']).firstOrNull;
    if (m == null || current.node(a.pattern!)?.kind != 'pattern') throw ArgumentError('No pattern ${a.pattern}');
    final doc = PatternDoc.parse(m.runSource).doc ?? PatternDoc.parse(m.source).doc;
    final own = doc?.lengthSteps(bpb) ?? copy.stepsPerBar;
    final loop = neighbour ?? own;
    l.clips.add(ClipDoc(id: newId('c'), patternId: m.id, startSteps: start, lengthSteps: length,
        loopSteps: loop == own ? null : loop));
    return;
  }
  final loop = neighbour ?? length;
  final notes = [
    for (final n in a.notes)
      PatternNote(id: 0, at: Steps.fromDouble(n.startBeats * 4), len: Steps.fromDouble(n.lengthBeats * 4), pitch: n.pitch,
          vel: n.velocity),
  ];
  final span = notes.map((n) => n.end).reduce(Steps.max);
  if (span > Steps(loop)) {
    throw ArgumentError('The notes run past the loop length the clips over the loop use (${loop / 4} beats): keep '
        'start_beats plus length_beats within it; the clip repeats it over $range');
  }
  final name = numberedPatternName(copy, l.name);
  final text = PatternDoc.blank(name: name, steps: loop).paste(PatternClip(notes, span), Steps.zero).doc.serialize();
  final module = ModuleDoc(id: newId('m'), name: name, source: text);
  copy.modules.add(module);
  l.clips.add(ClipDoc(id: newId('c'), patternId: module.id, startSteps: start, lengthSteps: length));
}

/// A new pattern's name after its track, numbered past the patterns already named so ("Piano 1", "Piano 2"), as the
/// piano roll names a track's patterns. A track with no name gives "Pattern N".
String numberedPatternName(ProjectDoc p, String track) {
  final base = track.trim().isEmpty ? 'Pattern' : track.trim();
  var n = 1;
  while (p.modules.any((m) => m.name == '$base $n')) {
    n++;
  }
  return '$base $n';
}

/// [name] itself when no pattern has it, else it with the first free number after it ("Bass 2").
String uniquePatternName(ProjectDoc p, String name) {
  if (!p.modules.any((m) => m.name == name)) return name;
  var n = 2;
  while (p.modules.any((m) => m.name == '$name $n')) {
    n++;
  }
  return '$name $n';
}

/// The unmuted clips on sounding tracks that play somewhere in [from]..[to], with their bar ranges.
List<Map<String, Object?>> _clipsIn(ProjectDoc p, CollabTree t, double from, double to) => [
      for (final l in p.layers)
        if (!l.isFolder && trackSounds(p, l))
          for (final c in l.clips)
            if (!c.mute && c.startSteps < to && c.startSteps + c.lengthSteps > from)
              {'id': nodeOfProjectId(t, 'clip', c.id), 'track': nodeOfProjectId(t, 'track', l.id), 'track_name': l.name,
                'name': c.name ?? p.module(c.patternId)?.name, ...clipTimes(p, c)},
    ];

/// What an AI should know about the loop: `loop_bars` (the song's minimum length) against the loop range, and a loop
/// range that is drawn but off.
List<String> loopWarnings(ProjectDoc p) {
  final out = <String>[];
  if (p.hasLoopRange) {
    final range = barRange(p, p.loopStartSteps.toDouble(), p.loopEndSteps.toDouble());
    final bars = range['length_bars'] as double;
    if (bars != p.loopBars || p.loopStartSteps != 0) {
      out.add('loop_bars (${p.loopBars}) is the song\'s minimum length in bars, not the loop range: the loop range is '
          '${range['range']} (${_n(bars)} bars, steps ${p.loopStartSteps}-${p.loopEndSteps})');
    }
    if (!p.loopRange) out.add('The loop range ${range['range']} is drawn but off: playback runs through the song');
  }
  return out;
}

String _n(double v) => v == v.roundToDouble() ? '${v.round()}' : '$v';

/// [PlaceAction] on [copy] (the project the AI's edit is made on), [current] its tree.
void applyPlace(ProjectDoc copy, CollabTree current, PlaceAction a, AgentView view) {
  final trackId = current.node(a.track)?.fields['id'];
  final l = copy.layers.where((l) => l.id == trackId && current.node(a.track)?.kind == 'track').firstOrNull;
  if (l == null) throw ArgumentError('No track ${a.track}');
  if (l.isFolder) throw ArgumentError('Track ${a.track} is a folder: place on a track inside it');
  if (a.loop) return _placeOverLoop(copy, current, l, a);
  final at = resolvePosition(copy, a.at, view);
  if (at < 0 || at >= copy.maxArrangementSteps) throw ArgumentError('That position is outside the song');
  final bpb = copy.beatsPerBar;

  if (a.pattern != null) {
    final m = copy.modules.where((m) => m.id == current.node(a.pattern!)?.fields['id']).firstOrNull;
    if (m == null || current.node(a.pattern!)?.kind != 'pattern') throw ArgumentError('No pattern ${a.pattern}');
    final doc = PatternDoc.parse(m.runSource).doc ?? PatternDoc.parse(m.source).doc;
    final start = at.floor();
    final length = a.lengthBeats != null ? (a.lengthBeats! * 4).ceil() : (doc?.lengthSteps(bpb) ?? copy.stepsPerBar);
    l.clips.add(ClipDoc(id: newId('c'), patternId: m.id, startSteps: start,
        lengthSteps: length.clamp(1, copy.maxArrangementSteps - start).toInt()));
    return;
  }

  final notes = [
    for (final n in a.notes)
      PatternNote(id: 0, at: Steps.fromDouble(n.startBeats * 4), len: Steps.fromDouble(n.lengthBeats * 4), pitch: n.pitch,
          vel: n.velocity),
  ];
  final span = notes.map((n) => n.end).reduce(Steps.max);

  // The clip that plays at [at]: its pattern takes the notes.
  final playing = [
    for (final c in l.clips)
      if (c.startSteps <= at && at < c.startSteps + c.lengthSteps) c,
  ];
  if (playing.isNotEmpty) {
    final c = playing.last;
    final m = copy.module(c.patternId);
    final doc = m == null ? null : PatternDoc.parse(m.source).doc;
    if (m == null || doc == null) throw ArgumentError('The clip there plays a pattern that does not parse: fix its code first');
    final rel = midiCompAt(copy, c, at);
    final into = Steps.fromDouble(rel);
    final end = into + span;
    if (end > Steps(doc.lengthSteps(bpb))) {
      throw ArgumentError('The notes run past the end of pattern "${m.name}" (${doc.lengthSteps(bpb) / 4} beats): '
          'place fewer, or lengthen the pattern');
    }
    if (!c.loop && at + span.toDouble() > c.startSteps + c.lengthSteps) {
      throw ArgumentError('The notes run past the end of the clip there');
    }
    final text = doc.paste(PatternClip(notes, span), into).doc.serialize();
    m
      ..source = text
      ..runSource = text;
    return;
  }

  // No clip plays there: a new pattern clip from the start of the bar (after any clip ending inside that bar),
  // whole bars long, up to the next clip on the track.
  final barStart = (copy.bars.beatOfBar(copy.bars.barAt(at / 4)) * 4).floor();
  var start = barStart;
  for (final c in l.clips) {
    final cEnd = c.startSteps + c.lengthSteps;
    if (cEnd > start && cEnd <= at) start = cEnd;
  }
  final need = Steps.fromDouble(at - start) + span;
  final bar = copy.stepsPerBar;
  var length = a.lengthBeats != null ? (a.lengthBeats! * 4).ceil() : math.max(1, (need / Steps(bar)).ceil()) * bar;
  final next = l.clips.where((c) => c.startSteps > at).map((c) => c.startSteps).fold<int?>(null, (m, s) => m == null || s < m ? s : m);
  if (next != null && start + length > next) length = next - start;
  if (Steps(length) < need) {
    throw ArgumentError('The notes run into the next clip on the track: place them in it, or fewer');
  }
  length = length.clamp(1, copy.maxArrangementSteps - start).toInt();
  final name = numberedPatternName(copy, l.name);
  final offset = Steps.fromDouble(at - start);
  final text = PatternDoc.blank(name: name, steps: length).paste(PatternClip(notes, span), offset).doc.serialize();
  final module = ModuleDoc(id: newId('m'), name: name, source: text);
  copy.modules.add(module);
  l.clips.add(ClipDoc(id: newId('c'), patternId: module.id, startSteps: start, lengthSteps: length));
}

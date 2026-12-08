// The AI connector's context and the higher-level edits beyond the first five, made with the app's own model: where
// the user is (playhead, selection, loop, tempo and meter, in bars and seconds) and placing notes or a clip at a
// position. Each action changes a copy of the project; the workspace diffs it into tree ops.
import 'dart:math' as math;

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../comping.dart' show midiCompAt;
import '../pattern_doc.dart';
import '../project.dart';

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
        'start': agentPosition(p, c.startSteps.toDouble()), 'lengthBeats': c.lengthSteps / 4});
    }
    for (final c in l.audioClips) {
      if (!view.selectedClips.contains(c.id)) continue;
      clips.add({'id': node('audio_clip', c.id), 'kind': 'audio_clip', 'track': node('track', l.id),
        'start': agentPosition(p, c.startSteps), 'lengthSeconds': c.lengthSeconds});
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
    if (p.timeSignatures.length > 1)
      'timeSignatures': [for (final s in p.timeSignatures) {'bar': s.bar + 1, 'num': s.num, 'den': s.den}],
    'loop': p.hasLoopRange
        ? {'on': p.loopRange, 'start': agentPosition(p, p.loopStartSteps.toDouble()), 'end': agentPosition(p, p.loopEndSteps.toDouble())}
        : null,
    'timeSelection': switch (view.timeSelection) {
      (final a, final b) when b > a => {'start': agentPosition(p, a.toDouble()), 'end': agentPosition(p, b.toDouble())},
      _ => null,
    },
    'selection': {
      'tracks': [if (track != null) {'id': node('track', track.id), 'name': track.name}],
      'clips': clips,
      'notes': notes == null
          ? null
          : {'pattern': node('pattern', notes.pattern), 'ids': notes.notes},
    },
    if (notes == null) 'notesNote': 'The piano roll does not share its note selection with the connector yet',
  };
}

/// [PlaceAction] on [copy] (the project the AI's edit is made on), [current] its tree.
void applyPlace(ProjectDoc copy, CollabTree current, PlaceAction a, AgentView view) {
  final trackId = current.node(a.track)?.fields['id'];
  final l = copy.layers.where((l) => l.id == trackId && current.node(a.track)?.kind == 'track').firstOrNull;
  if (l == null) throw ArgumentError('No track ${a.track}');
  if (l.isFolder) throw ArgumentError('Track ${a.track} is a folder: place on a track inside it');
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
  var n = 1;
  while (copy.modules.any((m) => m.name == 'Pattern $n')) {
    n++;
  }
  final name = 'Pattern $n';
  final offset = Steps.fromDouble(at - start);
  final text = PatternDoc.blank(name: name, steps: length).paste(PatternClip(notes, span), offset).doc.serialize();
  final module = ModuleDoc(id: newId('m'), name: name, source: text);
  copy.modules.add(module);
  l.clips.add(ClipDoc(id: newId('c'), patternId: module.id, startSteps: start, lengthSteps: length));
}

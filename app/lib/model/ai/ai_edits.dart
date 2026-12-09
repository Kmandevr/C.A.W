// The AI connector's plain edits of what is already in the project, made with the app's own model on a copy of it
// (the workspace diffs the copy into tree ops): notes in a pattern (caw_edit_notes) and a clip's place, length, loop,
// fades, gain and mute (caw_set_clip), the tempo map and time signatures (caw_set_tempo), and automation lanes
// (caw_set_automation), and a track's output and sends (caw_set_track).
import 'dart:math' as math;

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../arrange_tempo.dart' show roundBpm;
import '../audio_clips.dart';
import '../automation_curve.dart';
import '../automation_edit.dart' show erasePoints;
import '../comping.dart' show midiCompAt;
import '../pattern_doc.dart';
import '../project.dart';
import '../routing.dart';
import '../tempo_map.dart';
import 'ai_actions.dart';
import 'ai_native.dart' show applyNoteTool;

/// [EditNotesAction] on [copy] (the project the AI's edit is made on), [current] its tree.
void applyEditNotes(ProjectDoc copy, CollabTree current, EditNotesAction a, AgentView view) {
  if (a.kind == NoteEditKind.add && a.track != null) {
    applyPlace(copy, current, PlaceAction(track: a.track!, at: a.at, notes: a.notes), view);
    return;
  }
  // The pattern, and the step of it that start_beats 0 names.
  final ModuleDoc? m;
  final double origin;
  final String where;
  if (a.pattern != null) {
    m = copy.modules.where((m) => m.id == current.node(a.pattern!)?.fields['id']).firstOrNull;
    if (m == null || current.node(a.pattern!)?.kind != 'pattern') throw ArgumentError('No pattern ${a.pattern}');
    origin = 0;
    where = 'pattern "${m.name}"';
  } else {
    final l = trackOf(copy, current, a.track!);
    final at = resolvePosition(copy, a.at, view);
    final c = [for (final c in l.clips) if (c.startSteps <= at && at < c.startSteps + c.lengthSteps) c].lastOrNull;
    if (c == null) {
      throw ArgumentError('No clip plays on track ${a.track} there: caw_list_tracks and caw_read_node show where its '
          'clips are');
    }
    m = copy.module(c.patternId);
    if (m == null) throw ArgumentError('The clip there plays a missing pattern');
    origin = midiCompAt(copy, c, at);
    where = 'pattern "${m.name}" (played by the clip there)';
  }
  var doc = PatternDoc.parse(m.source).doc;
  if (doc == null) throw ArgumentError('$where does not parse: fix its code first');
  final length = Steps(doc.lengthSteps(copy.beatsPerBar));
  Steps step(double beats) => Steps.fromDouble(origin + beats * 4);

  if (a.kind == NoteEditKind.add) {
    for (final n in a.notes) {
      final at = step(n.startBeats);
      if (at >= length) throw ArgumentError('A note at ${n.startBeats} beats starts past the end of $where');
      doc = doc!.insert(at, n.pitch, Steps.fromDouble(n.lengthBeats * 4), vel: n.velocity).doc;
    }
    _write(m, doc!);
    return;
  }

  // The notes picked: by pitch and start, or every note starting in the span.
  final sel = <int>{};
  if (a.spanBeats != null) {
    final from = step(0), to = step(a.spanBeats!);
    sel.addAll([for (final n in doc.notes) if (n.at >= from && n.at < to) n.id]);
    if (sel.isEmpty) throw ArgumentError('No note starts in those ${a.spanBeats} beats of $where');
  }
  for (final p in a.picks) {
    final at = step(p.startBeats);
    // Within 1/960 beat (tester, 2026-12-09): a start read back as 3.667 beats is the note at 14.667 steps.
    final want = origin + p.startBeats * 4;
    final hit = [
      for (final n in doc.notes)
        if ((n.at.toDouble() - want).abs() <= 4 / 960 + 1e-9 && (p.pitch == null || n.pitch.round() == p.pitch!.round())) n.id,
    ];
    if (hit.isEmpty) {
      throw ArgumentError('No note${p.pitch == null ? '' : ' of pitch ${_n(p.pitch!)}'} starts ${_n(p.startBeats)} '
          'beats in, at step ${_n(at.toDouble())} of $where: caw_read_code shows its notes (at, pitch, length in steps)');
    }
    sel.addAll(hit);
  }

  final d = doc;
  doc = switch (a.kind) {
    NoteEditKind.delete => d.delete(sel),
    NoteEditKind.move => _move(d, sel, a, length, where),
    NoteEditKind.resize => a.lengthBeats != null
        ? d.setNoteLength(sel, Steps.fromDouble(a.lengthBeats! * 4))
        : d.resize(sel, Steps.fromDouble(a.byLengthBeats! * 4)),
    NoteEditKind.velocity => d.setVelocity(sel, a.velocity!),
    NoteEditKind.quantize => d.quantize(sel, Steps.fromDouble((a.gridBeats ?? 0.25) * 4)),
    NoteEditKind.legato => d.legato(sel),
    NoteEditKind.reverse => d.reverse(sel),
    NoteEditKind.invertUp => d.invertUp(sel),
    NoteEditKind.invertDown => d.invertDown(sel),
    NoteEditKind.humanize => d.humanize(sel, timing: a.amount ?? 0.1, velocity: a.amount ?? 0.1),
    NoteEditKind.add => d,
    _ => applyNoteTool(d, sel, a, origin, copy),
  };
  _write(m, doc);
}

/// The picked notes moved; refused when one would leave the pattern, pass the MIDI range or land on another note.
PatternDoc _move(PatternDoc d, Set<int> sel, EditNotesAction a, Steps length, String where) {
  final dt = Steps.fromDouble(a.byBeats * 4);
  for (final id in sel) {
    final n = d.byId(id)!;
    final at = n.at + dt, pitch = n.pitch + a.bySemitones;
    if (at < Steps.zero || at >= length) throw ArgumentError('That moves a note outside $where');
    if (pitch < 0 || pitch > 127) throw ArgumentError('That moves a note outside MIDI notes 0-127');
  }
  final out = d.move(sel, dt, a.bySemitones);
  for (final id in sel) {
    final n = out.byId(id)!;
    if (out.notes.any((o) => !sel.contains(o.id) && o.at == n.at && o.pitch.round() == n.pitch.round())) {
      throw ArgumentError('A moved note would land on another note of that pitch at step ${_n(n.at.toDouble())}: '
          'delete that one first');
    }
  }
  return out;
}

void _write(ModuleDoc m, PatternDoc doc) {
  final text = doc.serialize();
  m
    ..source = text
    ..runSource = text;
}

/// [SetClipAction] on [copy], [current] its tree.
void applySetClip(ProjectDoc copy, CollabTree current, SetClipAction a, AgentView view) {
  final n = current.node(a.clip);
  final kind = n?.kind;
  if (n == null || !current.isVisible(a.clip) || (kind != 'clip' && kind != 'audio_clip')) {
    throw ArgumentError('No clip ${a.clip}');
  }
  final id = n.fields['id'];
  final from = copy.layers.where((l) => kind == 'clip' ? l.clips.any((c) => c.id == id) : l.audioClips.any((c) => c.id == id)).first;
  final moves = a.start != null || a.track != null || a.lengthBeats != null || a.offsetBeats != null;
  final start = a.start == null ? null : resolvePosition(copy, a.start!, view);
  if (start != null && (start < 0 || start >= copy.maxArrangementSteps)) throw ArgumentError('That start is outside the song');
  final to = a.track == null ? null : trackOf(copy, current, a.track!);

  if (kind == 'clip') {
    final c = from.clips.firstWhere((c) => c.id == id);
    if (moves && c.lock && a.lock != false) throw ArgumentError('Clip ${a.clip} is locked: unlock it (lock: false) first');
    if (a.fadeIn != null || a.fadeOut != null || a.fadeInCurve != null || a.fadeOutCurve != null || a.gainDb != null) {
      throw ArgumentError('A pattern clip has no fades or gain: change its notes\' velocity, the track\'s volume '
          '(caw_set_track) or its automation (caw_set_automation)');
    }
    if (to != null && to.isAudio) throw ArgumentError('Track ${a.track} is an audio track: a pattern clip can\'t go there');
    if (start != null) c.startSteps = start.round();
    if (a.lengthBeats != null) c.lengthSteps = math.max(1, (a.lengthBeats! * 4).round());
    c.lengthSteps = c.lengthSteps.clamp(1, copy.maxArrangementSteps - c.startSteps).toInt();
    if (a.loop != null) c.loop = a.loop!;
    if (a.loopBeats != null) c.loopSteps = a.loopBeats! <= 0 ? null : math.max(1, (a.loopBeats! * 4).round());
    if (a.offsetBeats != null) c.sourceOffsetSteps = (a.offsetBeats! * 4).round();
    if (a.mute != null) c.mute = a.mute!;
    if (a.lock != null) c.lock = a.lock!;
    if (a.name != null) c.name = a.name;
    if (to != null && to != from) {
      from.clips.remove(c);
      to.clips.add(c);
    }
    return;
  }

  final c = from.audioClips.firstWhere((c) => c.id == id);
  if (moves && c.lock && a.lock != false) throw ArgumentError('Clip ${a.clip} is locked: unlock it (lock: false) first');
  if (a.loopBeats != null || a.offsetBeats != null) {
    throw ArgumentError('loop_beats and offset_beats are a pattern clip\'s; an audio clip loops its file with loop');
  }
  if (to != null && (to.clips.isNotEmpty || to.instrument != null || to.midiOut != null)) {
    throw ArgumentError('Track ${a.track} plays notes: an audio clip goes on an audio track or an empty one');
  }
  if (start != null) c.startSteps = start;
  if (a.lengthBeats != null) {
    final steps = math.max(AudioClipDoc.minLengthSteps, a.lengthBeats! * 4);
    if (c.fixed) {
      c.lengthSeconds = copy.tempo.secondsAt((c.startSteps + steps) / 4) - copy.tempo.secondsAt(c.startSteps / 4);
    } else {
      c.setLength(steps, copy.bpm);
    }
  }
  if (a.loop != null) c.loop = a.loop!;
  final asset = copy.asset(c.assetId);
  if (asset != null && asset.seconds > 0 && !c.loop &&
      c.offsetSeconds + c.sourceSeconds(copy.bpm, asset.bpm) > asset.seconds + 1e-3) {
    throw ArgumentError('That runs past the end of its file (${(asset.seconds * 1000).round() / 1000} s): loop it, '
        'or make it shorter');
  }
  final seconds = c.fixed
      ? c.lengthSeconds
      : copy.tempo.secondsAt((c.startSteps + c.lengthAt(copy.bpm)) / 4) - copy.tempo.secondsAt(c.startSteps / 4);
  final fadeIn = a.fadeIn ?? c.fadeIn, fadeOut = a.fadeOut ?? c.fadeOut;
  if (fadeIn + fadeOut > seconds + 1e-6) {
    throw ArgumentError('The fades (${_n(fadeIn)} s and ${_n(fadeOut)} s) are longer than the clip (${_n(seconds)} s)');
  }
  c
    ..fadeIn = fadeIn
    ..fadeOut = fadeOut;
  if (a.fadeInCurve != null) c.fadeInCurve = FadeCurve.parse(a.fadeInCurve);
  if (a.fadeOutCurve != null) c.fadeOutCurve = FadeCurve.parse(a.fadeOutCurve);
  if (a.gainDb != null) c.gain = dbToGain(a.gainDb!).clamp(0.0, AudioClipDoc.maxGain).toDouble();
  if (a.mute != null) c.mute = a.mute!;
  if (a.lock != null) c.lock = a.lock!;
  if (a.name != null) c.name = a.name;
  if (to != null && to != from) {
    from.audioClips.remove(c);
    to.audioClips.add(c);
  }
}

/// [SetTempoAction] on [copy], as the arrangement's tempo lane and signature row change them.
void applySetTempo(ProjectDoc copy, SetTempoAction a, AgentView view) {
  if (a.removeTempoAt != null) {
    final beat = resolvePosition(copy, a.removeTempoAt!, view) / 4;
    final map = copy.tempoMap;
    final i = map.indexWhere((t) => (t.beat - beat).abs() < 1e-6);
    if (i <= 0) {
      throw ArgumentError(i == 0 ? 'The song\'s own tempo can\'t be removed: set it with bpm'
          : 'No tempo change there: caw_context lists the tempo map (beats from the start)');
    }
    copy.tempoMap = [...map]..removeAt(i);
  }
  if (a.bpm != null) {
    final bpm = roundBpm(a.bpm!);
    final beat = a.at == null ? 0.0 : resolvePosition(copy, a.at!, view) / 4;
    if (beat < 0 || beat * 4 >= copy.maxArrangementSteps) throw ArgumentError('That position is outside the song');
    if (beat == 0 && a.ramp == true) throw ArgumentError('The song\'s first tempo can\'t ramp: give at for a change later');
    copy.tempoMap = beat == 0
        ? [copy.tempoMap.first.copyWith(bpm: bpm), ...copy.tempoMap.skip(1)]
        : [
            ...copy.tempoMap.where((t) => (t.beat - beat).abs() >= 1e-6),
            TempoPoint(beat, bpm, ramp: a.ramp ?? false),
          ];
  }
  if (a.removeSignatureBar != null) {
    final bar = a.removeSignatureBar! - 1;
    if (!copy.timeSignatures.any((s) => s.bar == bar)) {
      throw ArgumentError('No time signature change at bar ${a.removeSignatureBar}: caw_context lists them');
    }
    copy.timeSignatures = [for (final s in copy.timeSignatures) if (s.bar != bar) s];
  }
  if (a.signature case (final num, final den)) {
    if (num < 1 || num > 32 || !kSignatureDens.contains(den)) {
      throw ArgumentError('A time signature is 1-32 over ${kSignatureDens.join(', ')}');
    }
    final bar = a.bar - 1;
    copy.timeSignatures = [for (final s in copy.timeSignatures) if (s.bar != bar) s, TimeSignature(bar, 0, num, den)];
  }
}

/// A device parameter's range and default, or null when the app doesn't know the component's parameters.
typedef ParamRange = ({double min, double max, double defaultValue})? Function(String componentId, String param);

/// [SetAutomationAction] on [copy], [current] its tree; [range] checks a device parameter's values.
void applySetAutomation(ProjectDoc copy, CollabTree current, SetAutomationAction a, AgentView view, ParamRange range) {
  late final List<AutomationPointDoc> Function() points;
  late final void Function(List<AutomationPointDoc>) setPoints;
  late final bool Function() exists;
  late final void Function() make, remove;
  final double lo, hi, start;
  final String what;

  if (a.track != null) {
    final l = trackOf(copy, current, a.track!, folderOk: true);
    if (l.isFolder && !l.busEnabled) throw ArgumentError('Track ${a.track} is a folder without a bus: it has no mix to automate');
    final target = a.target!;
    AutomationLaneDoc? lane() => l.automation.where((x) => x.target == target).firstOrNull;
    (lo, hi) = target == 'volume' ? (0.0, kMaxMixGain) : (-1.0, 1.0);
    start = target == 'volume' ? 1.0 : l.pan; // the fader trims a volume lane: unity sounds as the fader does
    what = '$target of track ${a.track}';
    exists = () => lane() != null;
    points = () => lane()!.points;
    setPoints = (p) => lane()!.points = p;
    make = () => l.automation.add(AutomationLaneDoc(target: target, points: []));
    remove = () => l.automation.remove(lane());
  } else {
    // The device and where it sits: the master's chain, or a track's instrument, effects or per-note effects.
    ({String type, String? layer, int? index, ComponentUseDoc use})? found;
    for (final (i, u) in copy.masterComponents.indexed) {
      if (u.uid == a.device) found = (type: 'component', layer: null, index: i, use: u);
    }
    for (final l in copy.layers) {
      if (l.instrument?.uid == a.device) found = (type: 'instrument', layer: l.id, index: null, use: l.instrument!);
      for (final (i, u) in l.components.indexed) {
        if (u.uid == a.device) found = (type: 'component', layer: l.id, index: i, use: u);
      }
      for (final (i, u) in l.noteComponents.indexed) {
        if (u.uid == a.device) found = (type: 'noteComponent', layer: l.id, index: i, use: u);
      }
    }
    final f = found;
    if (f == null) throw ArgumentError('No device ${a.device}');
    final param = a.param!;
    final r = range(f.use.id, param);
    if (r == null && !copy.cppComponents.any((c) => c.componentId == f.use.id)) {
      throw ArgumentError('${f.use.id} has no parameter $param (caw_list_components)');
    }
    (lo, hi) = r == null ? (-1000000.0, 1000000.0) : (r.min, r.max);
    start = f.use.params[param] ?? r?.defaultValue ?? 0;
    what = '$param of device ${a.device}';
    bool same(ProjectAutomationLaneDoc x) => x.targetType == f.type && x.target == param && x.layerId == f.layer &&
        (f.type == 'instrument' || (x.device != null ? x.device == f.use.uid : x.component == f.index));
    ProjectAutomationLaneDoc? lane() => copy.automation.where(same).firstOrNull;
    exists = () => lane() != null;
    points = () => lane()!.points;
    setPoints = (p) => lane()!.points = p;
    make = () => copy.automation.add(ProjectAutomationLaneDoc(targetType: f.type, target: param, layerId: f.layer,
        component: f.index, device: f.type == 'instrument' ? null : f.use.uid, points: []));
    remove = () => copy.automation.remove(lane());
  }

  if (a.removeAt.isNotEmpty) {
    if (!exists()) throw ArgumentError('There is no automation of $what');
    final left = [for (final p in points()) p.copy()];
    for (final at in a.removeAt) {
      final step = resolvePosition(copy, at, view);
      final i = left.indexWhere((p) => (p.step - step).abs() <= 4 / 960 + 1e-9);
      if (i < 0) {
        final b = agentPosition(copy, step);
        throw ArgumentError('No point of $what at bar ${b['bar']} beat ${b['beat']} (caw_read_node on the lane lists them)');
      }
      left.removeAt(i);
    }
    if (left.isEmpty) throw ArgumentError('That removes every point: clear the lane instead (it asks)');
    setPoints(left);
    return;
  }
  if (a.clear) {
    if (!exists()) throw ArgumentError('There is no automation of $what');
    if (a.from == null) {
      remove();
      return;
    }
    final from = resolvePosition(copy, a.from!, view), to = resolvePosition(copy, a.to!, view);
    setPoints(erasePoints(points(), from, to));
    return;
  }
  final made = [
    for (final p in a.points)
      if (p.value < lo || p.value > hi)
        throw ArgumentError('$what takes values from ${_n(lo)} to ${_n(hi)}')
      else
        AutomationPointDoc(step: resolvePosition(copy, p.at, view), value: p.value, curve: AutomationCurve.parse(p.curve)),
  ];
  if (made.any((p) => p.step < 0 || p.step >= copy.maxArrangementSteps)) throw ArgumentError('A point is outside the song');
  if (!exists()) {
    // A new lane holds the control's value until the first point, as the automation picker makes one.
    make();
    setPoints([AutomationPointDoc(step: 0, value: start.clamp(lo, hi).toDouble())]);
  }
  final kept = [for (final p in points()) if (!made.any((m) => (m.step - p.step).abs() < 1e-6)) p.copy()];
  setPoints([...kept, ...made]..sort((x, y) => x.step.compareTo(y.step)));
}

/// A [SetTrackAction]'s routing on [l] (in [copy]): its output and sends, checked as the mixer checks them (a bus
/// folder that plays, no loop, at most [SendDoc.maxSends] sends).
void applyRouting(ProjectDoc copy, CollabTree current, LayerDoc l, SetTrackAction a) {
  final out = a.output;
  if (out != null) {
    if (out == 'default') {
      l.output = null;
    } else if (out == 'master') {
      l.output = LayerDoc.toMaster;
    } else {
      final bus = trackOf(copy, current, out, folderOk: true);
      if (!RoutingPlan.of(copy).canOutput(l, bus.id)) {
        throw ArgumentError('Track $out is not a bus folder this track can play into (a folder with its bus on, '
            'that doesn\'t lead back to this track)');
      }
      l.output = bus.id;
    }
  }
  for (final s in a.sends) {
    final to = trackOf(copy, current, s.to, folderOk: true);
    final i = l.sends.indexWhere((x) => x.to == to.id);
    if (s.remove) {
      if (i < 0) throw ArgumentError('Track ${a.track} has no send to ${s.to}');
      l.sends.removeAt(i);
      continue;
    }
    final SendDoc send;
    if (i >= 0) {
      send = l.sends[i];
    } else {
      if (l.sends.length >= SendDoc.maxSends) throw ArgumentError('A track has at most ${SendDoc.maxSends} sends');
      if (to.id == l.id || !RoutingPlan.of(copy).canSend(l, to.id)) {
        throw ArgumentError('Track ${a.track} can\'t send to ${s.to}: it would loop back, or that track takes no input');
      }
      send = SendDoc(to.id);
      l.sends.add(send);
    }
    if (s.level != null) send.level = s.level!.clamp(0.0, kMaxMixGain).toDouble();
    if (s.pre != null) send.pre = s.pre!;
    if (s.mute != null) send.mute = s.mute!;
  }
}

/// The track node [node] names in [current], as [copy]'s layer; throws [ArgumentError] when it is none or a folder.
LayerDoc trackOf(ProjectDoc copy, CollabTree current, String node, {bool folderOk = false}) {
  final id = current.node(node)?.fields['id'];
  final l = copy.layers.where((l) => l.id == id && current.node(node)?.kind == 'track').firstOrNull;
  if (l == null) throw ArgumentError('No track $node');
  if (l.isFolder && !folderOk) throw ArgumentError('Track $node is a folder: name a track inside it');
  return l;
}

String _n(double v) => v == v.roundToDouble() ? '${v.round()}' : '${(v * 1000).round() / 1000}';

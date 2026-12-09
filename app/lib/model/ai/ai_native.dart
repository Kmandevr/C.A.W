// The AI connector's edits for what the user does in the app beyond notes and clips, made with the app's own model on
// a copy of the project: the song's settings (key, master volume, loop range, markers and sections), deletes, a
// track's place and length, moving effects, a clip's take, split and glue, and the piano roll's generators.
import 'dart:math' as math;

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../arrange_edit.dart' show clipNotes, kClipEditMaxNotes;
import '../audio_clips.dart' show reverseAudioClip, setAudioClipPitch, splitAudioClip;
import '../collab/project_ops.dart';
import '../music_key.dart';
import '../pattern_doc.dart';
import '../project.dart';
import 'ai_actions.dart';
import 'ai_edits.dart' show trackOf;
import 'ai_swing.dart';

/// [SetSongAction] on [copy].
void applySetSong(ProjectDoc copy, SetSongAction a, AgentView view) {
  if (a.key case final k?) {
    final key = MusicalKey.parse(k);
    if (key == null) throw ArgumentError('key "$k" is not a key: write it like "A minor" or "F# major"');
    copy.key = '${key.root} ${key.minor ? 'minor' : 'major'}';
  }
  if (a.masterVolume case final v?) copy.master = v.clamp(0.0, kMaxMixGain).toDouble();
  if (a.aiNote case final n?) copy.aiNote = n.trim().isEmpty ? null : n;
  if (a.swing case final s?) {
    if (s.follow) throw ArgumentError('the song has nothing to follow: give "off" or an amount');
    copy.swing = swingSetting(s) ?? copy.swing;
  }
  final max = copy.maxArrangementSteps;
  int step(AgentPosition p) => resolvePosition(copy, p, view).round().clamp(0, max).toInt();
  if (a.clearLoop) {
    copy
      ..loopRange = false
      ..loopStartSteps = 0
      ..loopEndSteps = 0;
  } else if (a.loopOn != null || a.loopStart != null || a.loopEnd != null) {
    final start = a.loopStart == null ? copy.loopStartSteps : step(a.loopStart!);
    final end = a.loopEnd == null ? copy.loopEndSteps : step(a.loopEnd!);
    if (end <= start) throw ArgumentError('The loop range must end after it starts (give start and end)');
    copy
      ..loopStartSteps = start
      ..loopEndSteps = end
      ..loopRange = a.loopOn ?? true;
  }
  for (final m in a.markers) {
    if (m.id == null) {
      final from = step(m.at!), to = m.end == null ? null : step(m.end!);
      if (to != null && to <= from) throw ArgumentError('A section must end after it starts');
      final region = to != null;
      if (region && copy.sections.any((o) => o.startSteps < to && o.endSteps! > from)) {
        throw ArgumentError('A section from ${from / 4} to ${to / 4} beats would overlap another section');
      }
      final count = copy.markers.where((x) => x.isRegion == region).length + 1;
      copy.markers.add(MarkerDoc(id: newId('k'), name: m.name ?? (region ? 'Section $count' : 'Marker $count'),
          startSteps: from, endSteps: to, color: m.color ?? (copy.markers.length + (region ? 3 : 5)) % LayerDoc.trackColors));
      continue;
    }
    final x = copy.markers.where((x) => x.id == m.id).firstOrNull;
    if (x == null) throw ArgumentError('No marker ${m.id} (caw_context lists them)');
    if (m.remove) {
      copy.markers.remove(x);
      continue;
    }
    if (m.name != null) x.name = m.name!.trim().isEmpty ? x.name : m.name!.trim();
    if (m.color != null) x.color = m.color!;
    if (m.at != null) {
      final len = (x.endSteps ?? x.startSteps) - x.startSteps;
      x.startSteps = step(m.at!);
      if (x.isRegion) x.endSteps = x.startSteps + len;
    }
    if (m.end != null) {
      final e = step(m.end!);
      if (e <= x.startSteps) throw ArgumentError('A section must end after it starts');
      x.endSteps = e;
    }
    if (x.isRegion && copy.sections.any((o) => !identical(o, x) && o.startSteps < x.endSteps! && o.endSteps! > x.startSteps)) {
      throw ArgumentError('Section "${x.name}" would overlap another section');
    }
  }
}

/// [DuplicatePatternAction] on [copy]: a new pattern (module) after the others.
void applyDuplicatePattern(ProjectDoc copy, CollabTree current, DuplicatePatternAction a) {
  final n = current.node(a.pattern);
  final m = n == null || n.kind != 'pattern' || !current.isVisible(a.pattern)
      ? null
      : copy.modules.where((m) => m.id == n.fields['id']).firstOrNull;
  if (m == null) throw ArgumentError('No pattern ${a.pattern} (caw_context lists them)');
  var doc = PatternDoc.parse(m.source).doc ??
      (throw ArgumentError('Pattern ${a.pattern} doesn\'t parse: fix it with caw_write_pattern first'));
  final length = doc.lengthSteps(copy.beatsPerBar);
  final bar = copy.stepsPerBar;
  double? from = a.fromSteps, to = a.toSteps;
  if (a.fromBar != null || a.toBar != null) {
    from = ((a.fromBar ?? 1) - 1) * bar.toDouble();
    to = a.toBar == null ? null : a.toBar! * bar.toDouble();
  }
  if (from != null || to != null) {
    final lo = from ?? 0, hi = math.min(to ?? length.toDouble(), length.toDouble());
    if (lo >= hi) {
      throw ArgumentError('The range is outside the pattern: it is ${length / bar} bars (${length / 4} beats) long');
    }
    final start = Steps.fromDouble(lo), end = Steps.fromDouble(hi);
    final out = {for (final x in doc.notes) if (x.at < start || x.at >= end) x.id};
    doc = doc.delete(out);
    // Each kept note is cut at the range's end, then the block moves to the copy's start.
    final long = {for (final x in doc.notes) if (x.end > end) x.id};
    for (final id in long) {
      final x = doc.notes.firstWhere((x) => x.id == id);
      doc = doc.setNoteLength({id}, end - x.at);
    }
    doc = doc.move({for (final x in doc.notes) x.id}, Steps.zero - start, 0);
    final span = (end - start).toDouble();
    doc = span % bar == 0 && span > 0 ? doc.setLength(bars: span ~/ bar) : doc.setLength(steps: math.max(1, span.ceil()));
  }
  if (a.transpose != 0 && doc.notes.isNotEmpty) {
    final lo = doc.notes.map((x) => x.pitch).reduce(math.min), hi = doc.notes.map((x) => x.pitch).reduce(math.max);
    if (lo + a.transpose < 0 || hi + a.transpose > 127) {
      throw ArgumentError('Transposing by ${a.transpose} takes a note outside MIDI 0-127 (the notes span $lo-$hi)');
    }
    doc = doc.move({for (final x in doc.notes) x.id}, Steps.zero, a.transpose.toDouble());
  }
  final name = uniquePatternName(copy, a.name ?? '${m.name} copy');
  final text = doc.setName(name).serialize();
  copy.modules.add(ModuleDoc(id: newId('m'), name: name, source: text, folderPath: m.folderPath, tags: [...m.tags]));
}

/// [DeleteAction] on [copy], [current] its tree.
void applyDelete(ProjectDoc copy, CollabTree current, DeleteAction a) {
  // Patterns go last, once the clips being deleted no longer play them.
  final patterns = <String>[];
  for (final id in a.ids) {
    final n = current.node(id);
    if (n == null || !current.isVisible(id)) {
      if (copy.markers.any((m) => m.id == id)) {
        copy.markers.removeWhere((m) => m.id == id);
        continue;
      }
      throw ArgumentError('No node or marker $id');
    }
    final own = n.fields['id'];
    switch (n.kind) {
      case 'track':
        if (copy.applyOp(ProjectDelete(own as String)) == null) throw ArgumentError('Track $id is already gone');
      case 'clip' || 'audio_clip':
        final l = copy.layers.where((l) => l.clips.any((c) => c.id == own) || l.audioClips.any((c) => c.id == own)).firstOrNull;
        if (l == null) continue;  // its track went in this same call
        final locked = l.clips.any((c) => c.id == own && c.lock) || l.audioClips.any((c) => c.id == own && c.lock);
        if (locked) throw ArgumentError('Clip $id is locked: unlock it first (caw_set_clip lock: false)');
        l.clips.removeWhere((c) => c.id == own);
        l.audioClips.removeWhere((c) => c.id == own);
      case 'pattern':
        patterns.add(own as String);
      case 'device':
        final spot = copy.findDevice(id);
        if (spot == null) continue;
        if (spot.chain == DeviceChain.instrument) {
          spot.layer!.instrument = null;
          copy.automation.removeWhere((x) => x.targetType == 'instrument' && x.layerId == spot.layer!.id);
        } else if (copy.applyOp(ProjectDelete(id)) == null) {
          throw ArgumentError('Device $id can\'t be deleted');
        }
      case 'send':
        for (final l in copy.layers) {
          l.sends.removeWhere((s) => s.uid == id);
        }
      case 'lane':
        copy.automation.removeWhere((x) => x.uid == id);
        for (final l in copy.layers) {
          l.automation.removeWhere((x) => x.uid == id);
          for (final c in l.clips) {
            c.automation.removeWhere((x) => x.uid == id);
          }
        }
      default:
        throw ArgumentError('A ${n.kind} can\'t be deleted on its own');
    }
  }
  for (final p in patterns) {
    final users = [for (final l in copy.layers) for (final c in l.clips) if (c.patternId == p || c.takes.contains(p)) c];
    if (users.isNotEmpty) {
      throw ArgumentError('${users.length} clip${users.length == 1 ? '' : 's'} play pattern ${copy.module(p)?.name ?? p}: '
          'delete them in the same call, or keep the pattern');
    }
    copy.modules.removeWhere((m) => m.id == p);
  }
}

/// A track's place among its folder's tracks ([index], 0 first) and its own length, from [SetTrackAction].
void applyTrackPlace(ProjectDoc copy, LayerDoc l, SetTrackAction a) {
  if (a.lengthBeats case final b?) l.lengthSteps = (b * 4).round();
  final index = a.index;
  if (index == null) return;
  bool inside(LayerDoc x, String folder) {
    var p = x.parentId;
    for (var d = 0; p != null && d <= copy.layers.length; d++) {
      if (p == folder) return true;
      p = copy.layers.where((y) => y.id == p).firstOrNull?.parentId;
    }
    return false;
  }
  final block = [for (final x in copy.layers) if (identical(x, l) || inside(x, l.id)) x];
  final rest = [for (final x in copy.layers) if (!block.contains(x)) x];
  final sibs = [for (final x in rest) if (x.parentId == l.parentId) x];
  int at;
  if (index < sibs.length) {
    at = rest.indexOf(sibs[index]);
  } else if (sibs.isNotEmpty) {
    at = rest.indexOf(sibs.last) + 1;
    while (at < rest.length && inside(rest[at], sibs.last.id)) {
      at++;
    }
  } else {
    final folder = rest.where((x) => x.id == l.parentId).firstOrNull;
    at = folder == null ? rest.length : rest.indexOf(folder) + 1;
  }
  if (copy.applyOp(ProjectMove(l.id, l.parentId ?? kProjectNode, OpList.layers, at)) == null) {
    throw ArgumentError('${l.name} can\'t go there');
  }
}

/// Moves a device within its chain ([SetDeviceAction.index]) or to another track's or the master's effects.
void applyDeviceMove(ProjectDoc copy, CollabTree current, SetDeviceAction a) {
  final spot = copy.findDevice(a.device);
  if (spot == null) throw ArgumentError('No device ${a.device}');
  if (spot.chain == DeviceChain.instrument) throw ArgumentError('An instrument stays on its track: move effects only');
  String parent;
  String list = spot.chain == DeviceChain.noteComponents ? OpList.noteComponents : OpList.components;
  if (a.toTrack == null) {
    parent = spot.layer?.id ?? kMasterNode;
  } else if (a.toTrack == 'master') {
    parent = kMasterNode;
    list = OpList.components;
  } else {
    final to = trackOf(copy, current, a.toTrack!, folderOk: true);
    parent = to.id;
  }
  final chain = parent == kMasterNode ? copy.masterComponents
      : list == OpList.noteComponents ? copy.layers.firstWhere((l) => l.id == parent).noteComponents
      : copy.layers.firstWhere((l) => l.id == parent).components;
  final same = identical(chain, spot.layer == null ? copy.masterComponents
      : spot.chain == DeviceChain.noteComponents ? spot.layer!.noteComponents : spot.layer!.components);
  final at = a.index ?? (same ? chain.length - 1 : chain.length);
  if (copy.applyOp(ProjectMove(a.device, parent, list, at)) == null) throw ArgumentError('Device ${a.device} can\'t go there');
}

/// An audio clip's reverse, pitch, split and copy ([SetClipAction.reverse], [SetClipAction.pitchSemitones] and
/// [SetClipAction.pitchCents], [SetClipAction.splitAt], [SetClipAction.copyTo]), as the clip tab and Split make them.
void applyAudioClipNative(ProjectDoc copy, CollabTree current, SetClipAction a, AgentView view) {
  final own = current.node(a.clip)?.fields['id'];
  final l = copy.layers.where((l) => l.audioClips.any((c) => c.id == own)).firstOrNull;
  if (l == null) throw ArgumentError('No audio clip ${a.clip}');
  final clip = l.audioClips.firstWhere((c) => c.id == own);
  final asset = copy.asset(clip.assetId);
  final seconds = asset?.seconds ?? 0, assetBpm = asset?.bpm;
  if (clip.lock && (a.audioOnly && a.copyTo == null || a.splitAt != null)) {
    throw ArgumentError('Clip ${a.clip} is locked: unlock it first (lock: false)');
  }
  if (a.splitAt != null && (a.audioOnly || a.join.isNotEmpty)) throw ArgumentError('split_at goes alone');
  if (a.splitAt case final at?) {
    final step = resolvePosition(copy, at, view);
    final right = splitAudioClip(clip, step, newId('ac'), bpm: copy.bpm, assetBpm: assetBpm, assetSeconds: seconds);
    if (right == null) throw ArgumentError('The split must fall inside the clip');
    l.audioClips.add(right);
    return;
  }
  if (a.reverse case final r? when r != clip.reverse) {
    reverseAudioClip(clip, seconds, bpm: copy.bpm, assetBpm: assetBpm);
  }
  if (a.pitchSemitones != null || a.pitchCents != null) {
    final whole = clip.pitch.truncateToDouble();
    final semis = a.pitchSemitones ?? whole, cents = a.pitchCents ?? (clip.pitch - whole) * 100;
    final total = semis + cents / 100;
    if (total < -24 || total > 24) throw ArgumentError('The pitch must stay within -24 to 24 semitones');
    setAudioClipPitch(clip, total);
  }
  if (a.copyTo case final at?) {
    final step = resolvePosition(copy, at, view);
    if (step < 0 || step >= copy.maxArrangementSteps) throw ArgumentError('That place is outside the song');
    final to = a.copyTrack == null ? l : trackOf(copy, current, a.copyTrack!);
    if (to.isFolder) throw ArgumentError('A folder track holds no clips');
    // As a paste lands: audio goes on an audio track (or an empty one), never beside pattern clips.
    if (to.clips.isNotEmpty) throw ArgumentError('Track ${a.copyTrack} plays patterns: put the audio on an audio track');
    to.audioClips.add(clip.copyWith(id: newId('ac'), startSteps: step)..lock = false);
  }
}

/// A clip's take, a split or a glue ([SetClipAction.take], [SetClipAction.splitAt], [SetClipAction.join]).
void applyClipNative(ProjectDoc copy, CollabTree current, SetClipAction a, AgentView view) {
  final own = current.node(a.clip)?.fields['id'];
  final l = copy.layers.where((l) => l.clips.any((c) => c.id == own)).firstOrNull;
  if (l == null || current.node(a.clip)?.kind != 'clip') throw ArgumentError('No pattern clip ${a.clip}');
  final clip = l.clips.firstWhere((c) => c.id == own);
  if (clip.lock) throw ArgumentError('Clip ${a.clip} is locked: unlock it first (lock: false)');
  if (a.take != null) {
    if (clip.takes.length < 2) throw ArgumentError('Clip ${a.clip} has no takes (a loop recording makes them)');
    final now = clip.takes.indexOf(clip.patternId);
    final i = switch (a.take) {
      'next' => now + 1,
      'prev' => (now < 0 ? clip.takes.length : now) - 1,
      final int n when n <= clip.takes.length => n - 1,
      _ => throw ArgumentError('Clip ${a.clip} has ${clip.takes.length} takes'),
    } % clip.takes.length;
    final id = clip.takes[i];
    if (copy.module(id) == null) throw ArgumentError('Take ${i + 1} is missing its pattern');
    // A comp gives way to the whole take; its own pattern goes when nothing else plays it.
    final old = clip.patternId;
    clip
      ..comp = []
      ..patternId = id;
    if (!clip.takes.contains(old) && !copy.layers.any((x) => x.clips.any((c) => c.patternId == old))) {
      copy.modules.removeWhere((m) => m.id == old);
    }
  }
  if (a.splitAt case final at?) {
    final step = resolvePosition(copy, at, view).round();
    final end = clip.startSteps + clip.lengthSteps;
    if (step <= clip.startSteps || step >= end) throw ArgumentError('The split must fall inside the clip');
    final original = copy.module(clip.patternId);
    final src = original == null ? null : PatternDoc.parse(original.runSource).doc;
    final notes = src == null || end - step > kPatternMaxSteps
        ? null
        : clipNotes(src, clip, copy.beatsPerBar, from: step, tails: false);
    if (notes == null) throw ArgumentError('That clip\'s pattern does not parse, or the right part is too long to write out');
    final module = _patternModule(uniquePatternName(copy, '${original!.name} part'), end - step, notes);
    copy.modules.add(module);
    l.clips.add(ClipDoc(id: newId('c'), patternId: module.id, startSteps: step, lengthSteps: end - step,
        loop: clip.loop, name: clip.name, color: clip.color, mute: clip.mute));
    clip.lengthSteps = step - clip.startSteps;
  }
  if (a.join.isNotEmpty) {
    final clips = [clip];
    for (final id in a.join) {
      final o = current.node(id)?.fields['id'];
      final c = l.clips.where((c) => c.id == o).firstOrNull;
      if (c == null) throw ArgumentError('Clip $id is not a pattern clip on the same track');
      if (c.lock) throw ArgumentError('Clip $id is locked');
      if (!clips.contains(c)) clips.add(c);
    }
    if (clips.length < 2) throw ArgumentError('join needs another clip');
    clips.sort((x, y) => x.startSteps.compareTo(y.startSteps));
    final lo = clips.map((c) => c.startSteps).reduce(math.min);
    final hi = clips.map((c) => c.startSteps + c.lengthSteps).reduce(math.max);
    if (hi - lo > kPatternMaxSteps) throw ArgumentError('The joined clip would be too long for one pattern');
    final notes = <PatternNote>[];
    for (final c in clips) {
      if (c.mute) continue;
      final m = copy.module(c.patternId);
      final src = m == null ? null : PatternDoc.parse(m.runSource).doc;
      if (src == null) continue;
      final part = clipNotes(src, c, copy.beatsPerBar, limit: kClipEditMaxNotes - notes.length);
      if (part == null) throw ArgumentError('Too many notes to join');
      notes.addAll([for (final n in part) n.copyWith(at: n.at + Steps(c.startSteps - lo))]);
    }
    final first = clips.first;
    final module = _patternModule(uniquePatternName(copy, first.name ?? copy.module(first.patternId)?.name ?? 'Joined'),
        hi - lo, notes);
    copy.modules.add(module);
    l.clips.removeWhere(clips.contains);
    l.clips.add(ClipDoc(id: newId('c'), patternId: module.id, startSteps: lo, lengthSteps: hi - lo, loop: false,
        color: first.color));
  }
}

ModuleDoc _patternModule(String name, int lengthSteps, List<PatternNote> notes) {
  var doc = PatternDoc.blank(name: name, steps: lengthSteps.clamp(1, kPatternMaxSteps).toInt());
  if (notes.isNotEmpty) {
    final span = notes.map((n) => n.end).reduce(Steps.max);
    doc = doc.paste(PatternClip(notes, span), Steps.zero).doc;
  }
  return ModuleDoc(id: newId('m'), name: name, source: doc.serialize());
}

/// One of caw_edit_notes' note tools beyond the first ones on [d]: the notes [sel] picks, [origin] the step
/// start_beats 0 names, [key] the project's key. Throws [ArgumentError] for options that don't fit.
PatternDoc applyNoteTool(PatternDoc d, Set<int> sel, EditNotesAction a, double origin, ProjectDoc copy) {
  final o = a.options;
  double opt(String k, double fallback, double lo, double hi) {
    final v = o[k];
    if (v == null) return fallback;
    if (v is! num || !v.isFinite || v < lo || v > hi) throw ArgumentError('options.$k must be a number from $lo to $hi');
    return v.toDouble();
  }
  Steps beats(String k, double fallback) => Steps.fromDouble(opt(k, fallback, 1 / 64, 1024) * 4);
  final known = switch (a.kind) {
    NoteEditKind.split => {'at_beats'},
    NoteEditKind.euclid => {'pulses', 'steps', 'rotate', 'pitch', 'cell_beats', 'velocity', 'start_beats'},
    NoteEditKind.random => {'span_beats', 'cell_beats', 'low', 'high', 'density', 'seed', 'start_beats'},
    NoteEditKind.arpeggiate => {'rate_beats', 'order'},
    NoteEditKind.chordStamp => {'seventh'},
    NoteEditKind.connect => {'glide'},
    NoteEditKind.tremolo => {'cycle_beats', 'depth', 'wave', 'repeat', 'rate_beats'},
    NoteEditKind.vibrato => {'cents', 'hz', 'fade'},
    NoteEditKind.invertPitch => {'center'},
    _ => const <String>{},
  };
  final unknown = o.keys.where((k) => !known.contains(k)).toList();
  if (unknown.isNotEmpty) throw ArgumentError('${a.kind.wire} takes no option ${unknown.join(', ')}');
  final k = copy.keyNumbers;
  final key = k == null ? null : (root: k.$1, scale: k.$2 == 0 ? const [0, 2, 4, 5, 7, 9, 11] : const [0, 2, 3, 5, 7, 8, 10]);
  final at = Steps.fromDouble(origin + opt('start_beats', 0, 0, 1048576) * 4);
  switch (a.kind) {
    case NoteEditKind.split:
      return d.split(sel, Steps.fromDouble(origin + opt('at_beats', 0, 0, 1048576) * 4)).doc;
    case NoteEditKind.join:
      return d.join(sel).doc;
    case NoteEditKind.euclid:
      final r = d.euclid(at: at, pulses: opt('pulses', 4, 0, 64).round(), steps: opt('steps', 16, 1, 64).round(),
          rotate: opt('rotate', 0, -64, 64).round(), cell: beats('cell_beats', 0.25), pitch: opt('pitch', 36, 0, 127),
          vel: opt('velocity', 1, 0, 1));
      if (r.ids.isEmpty) throw ArgumentError('euclid wrote no notes: give pulses above 0');
      return r.doc;
    case NoteEditKind.random:
      final r = d.randomInKey(at: at, span: beats('span_beats', 4), cell: beats('cell_beats', 0.25),
          lo: opt('low', 48, 0, 127).round(), hi: opt('high', 72, 0, 127).round(), density: opt('density', 0.5, 0, 1),
          key: key, seed: opt('seed', 1, 0, 2147483647).round());
      if (r.ids.isEmpty) throw ArgumentError('random wrote no notes: raise density or span_beats');
      return r.doc;
    case NoteEditKind.arpeggiate:
      final order = o['order'] ?? 'up';
      if (order is! String || !const ['up', 'down', 'updown'].contains(order)) throw ArgumentError('options.order is up, down or updown');
      return d.arpeggiate(sel, beats('rate_beats', 0.25), order: order).doc;
    case NoteEditKind.chordStamp:
      return d.chordStamp(sel, key: key, seventh: o['seventh'] == true).doc;
    case NoteEditKind.connect:
      return d.connect(sel, glide: opt('glide', 0, 0, 1));
    case NoteEditKind.tremolo:
      final wave = TremoloWave.values.where((w) => w.name == (o['wave'] ?? 'sine')).firstOrNull;
      if (wave == null) throw ArgumentError('options.wave is sine, triangle or square');
      final cycle = beats('cycle_beats', 0.25), depth = opt('depth', 0.5, 0, 1);
      if (o['repeat'] == true) {
        final r = d.tremoloRepeat(sel, rate: beats('rate_beats', 0.125), cycle: cycle, depth: depth, wave: wave);
        if (r.ids.isEmpty) throw ArgumentError('tremolo would write too many hits: a larger rate_beats');
        return r.doc;
      }
      return d.tremolo(sel, cycle: cycle, depth: depth, wave: wave);
    case NoteEditKind.vibrato:
      return d.setVibrato(sel, depth: opt('cents', 30, 0, 1200) / 100, rate: opt('hz', 5.5, 0.1, 30), fade: opt('fade', 0, 0, 1));
    case NoteEditKind.invertPitch:
      final notes = [for (final id in sel) d.byId(id)!.pitch];
      final center = opt('center', notes.isEmpty ? 60 : (notes.reduce(math.min) + notes.reduce(math.max)) / 2, 0, 127);
      return d.invertPitch(sel, center);
    default:
      throw ArgumentError('${a.kind.wire} is not a note tool');
  }
}

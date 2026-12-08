// The AI connector's plain edits of what is already in the project, made with the app's own model on a copy of it
// (the workspace diffs the copy into tree ops): notes in a pattern (caw_edit_notes).
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../comping.dart' show midiCompAt;
import '../pattern_doc.dart';
import '../project.dart';
import 'ai_actions.dart';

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
    final hit = [
      for (final n in doc.notes)
        if ((n.at - at).toDouble().abs() < 1e-6 && (p.pitch == null || n.pitch.round() == p.pitch!.round())) n.id,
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

/// The track node [node] names in [current], as [copy]'s layer; throws [ArgumentError] when it is none or a folder.
LayerDoc trackOf(ProjectDoc copy, CollabTree current, String node, {bool folderOk = false}) {
  final id = current.node(node)?.fields['id'];
  final l = copy.layers.where((l) => l.id == id && current.node(node)?.kind == 'track').firstOrNull;
  if (l == null) throw ArgumentError('No track $node');
  if (l.isFolder && !folderOk) throw ArgumentError('Track $node is a folder: name a track inside it');
  return l;
}

String _n(double v) => v == v.roundToDouble() ? '${v.round()}' : '${(v * 1000).round() / 1000}';

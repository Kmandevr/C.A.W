// The studio tools' edits and reads on the app's model (packages/caw_collab/lib/mcp/studio_tools.dart): bars
// inserted, deleted, copied or moved across every track (caw_arrange), a modulator assigned to a knob (caw_modulate),
// the transport for caw_cue, and the user's other saved projects read-only (caw_list_projects, `project` on reads).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../../engine/component_info.dart';
import '../../engine/engine.dart' show NativeComponentTrust;
import '../arrange_tempo.dart' show dropRedundantTempo, signatureCut, signaturePaste, tempoCut, tempoPaste;
import '../audio_clips.dart';
import '../collab/project_ops.dart' show ProjectOp;
import '../modulation.dart';
import '../pattern_doc.dart';
import '../project.dart';
import '../project_library.dart' show LibraryLimits, ProjectMeta;
import '../templates.dart';
import '../tempo_map.dart';
import '../user_presets.dart';
import 'ai_actions.dart';
import 'ai_workspace.dart';

// ---------------------------------------------------------------------------------------------------------------
// caw_arrange

/// [ArrangeAction] on [p]: whole bars across every track. Clips crossing an edge are split there (the right part
/// plays on from where the left stopped, with the same pattern); clips, audio clips, automation points, markers and
/// sections, tempo and signature changes and the loop range move with the bars.
void applyArrange(ProjectDoc p, ArrangeAction a) {
  final bars = p.bars;
  int stepOfBar(int bar) => (bars.beatOfBar(bar - 1) * 4).round();
  switch (a.kind) {
    case ArrangeKind.insertBars:
      final at = stepOfBar(a.at);
      final len = (a.count * bars.signatureOfBar(a.at - 1).barBeats * 4).round();
      _splitAt(p, at);
      _insert(p, at, len);
    case ArrangeKind.deleteBars:
      final from = stepOfBar(a.at), to = stepOfBar(a.at + a.count);
      _splitAt(p, from);
      _splitAt(p, to);
      _delete(p, from, to);
    case ArrangeKind.copyBars || ArrangeKind.moveBars:
      final from = stepOfBar(a.from), to = stepOfBar(a.to + 1), dest = stepOfBar(a.dest), len = to - from;
      final move = a.kind == ArrangeKind.moveBars;
      for (final s in {from, to, dest}) {
        _splitAt(p, s);
      }
      // What the bars hold, at their places now.
      final clips = [
        for (final l in p.layers)
          for (final c in l.clips) if (c.startSteps >= from && c.startSteps < to) (layer: l, clip: c, start: c.startSteps),
      ];
      final audio = [
        for (final l in p.layers)
          for (final c in l.audioClips) if (c.startSteps >= from && c.startSteps < to) (layer: l, clip: c, start: c.startSteps),
      ];
      final points = [
        for (final lane in _lanes(p))
          for (final q in lane) if (q.step >= from && q.step < to) (lane: lane, point: q),
      ];
      final markers = [
        for (final m in p.markers)
          if (m.startSteps >= from && m.startSteps < to && (m.endSteps == null || m.endSteps! <= to)) (marker: m, start: m.startSteps),
      ];
      final map0 = p.tempoMap, sigs0 = p.timeSignatures;
      _insert(p, dest, len);
      final shift = dest - from;
      for (final c in clips) {
        if (move) {
          c.clip.startSteps = c.start + shift;
        } else {
          c.layer.clips.add(ClipDoc.fromJson(c.clip.toJson())
            ..id = newId('c')
            ..startSteps = c.start + shift);
        }
      }
      for (final c in audio) {
        if (move) {
          c.clip.startSteps = c.start + shift;
        } else {
          c.layer.audioClips.add(c.clip.copyWith(id: newId('ac'), startSteps: c.start + shift));
        }
      }
      for (final q in points) {
        q.lane
          ..add(q.point.copy(step: q.point.step - from + dest, fresh: true))
          ..sort((x, y) => x.step.compareTo(y.step));
      }
      for (final m in markers) {
        final end = m.marker.endSteps;
        if (move) {
          m.marker
            ..startSteps = m.start + shift
            ..endSteps = end == null ? null : end - from + dest;
        } else {
          p.markers.add(MarkerDoc(id: newId('k'), name: m.marker.name, startSteps: m.start + shift,
              endSteps: end == null ? null : end - from + dest, color: m.marker.color));
        }
      }
      p.tempoMap = dropRedundantTempo(tempoPaste(p.tempoMap, map0, from / 4, to / 4, dest / 4));
      p.timeSignatures = signaturePaste(p.timeSignatures, sigs0, from / 4, to / 4, dest / 4);
      if (move) {
        // The bars' old place, now empty of clips and markers: its points, tempo and signatures go and the rest closes up.
        final old = from >= dest ? from + len : from;
        _delete(p, old, old + len);
      }
      p.markers = sectionsApart(p.markers);
  }
  final end = p.layers.fold<double>(0, (e, l) => [
        e,
        for (final c in l.clips) (c.startSteps + c.lengthSteps).toDouble(),
        for (final c in l.audioClips) c.endAt(p.bpm),
      ].reduce((x, y) => x > y ? x : y));
  if (end > p.maxArrangementSteps) throw ArgumentError('the song would be longer than C.A.W holds');
}

/// Every automation lane's points: the project's and each track's.
Iterable<List<AutomationPointDoc>> _lanes(ProjectDoc p) sync* {
  for (final l in p.automation) {
    yield l.points;
  }
  for (final layer in p.layers) {
    for (final l in layer.automation) {
      yield l.points;
    }
  }
}

/// Splits every clip and audio clip that plays across [step] into two there.
void _splitAt(ProjectDoc p, int step) {
  for (final l in p.layers) {
    for (final c in [...l.clips]) {
      final end = c.startSteps + c.lengthSteps;
      if (c.startSteps >= step || end <= step) continue;
      final cut = step - c.startSteps;
      var offset = c.sourceOffsetSteps + cut;
      final src = p.module(c.patternId);
      final length = src == null ? null : PatternDoc.parse(src.runSource).doc?.lengthSteps(p.beatsPerBar);
      if (c.loop && length != null && length > 0) offset %= c.loopLength(length);
      l.clips.add(ClipDoc.fromJson(c.toJson())
        ..id = newId('c')
        ..startSteps = step
        ..lengthSteps = end - step
        ..sourceOffsetSteps = offset);
      c.lengthSteps = cut;
    }
    for (final c in [...l.audioClips]) {
      if (c.startSteps >= step || c.endAt(p.bpm) <= step) continue;
      final asset = p.asset(c.assetId);
      final right = splitAudioClip(c, step.toDouble(), newId('ac'), bpm: p.bpm, assetBpm: asset?.bpm,
          assetSeconds: asset?.seconds ?? 0);
      if (right != null) l.audioClips.add(right);
    }
  }
}

/// Opens [len] empty steps at [at]: everything from it on moves later.
void _insert(ProjectDoc p, int at, int len) {
  for (final l in p.layers) {
    for (final c in l.clips) {
      if (c.startSteps >= at) c.startSteps += len;
    }
    for (final c in l.audioClips) {
      if (c.startSteps >= at) c.startSteps += len;
    }
  }
  for (final lane in _lanes(p)) {
    for (var i = 0; i < lane.length; i++) {
      if (lane[i].step >= at) lane[i] = lane[i].copy(step: lane[i].step + len);
    }
  }
  for (final m in p.markers) {
    if (m.startSteps >= at) {
      m.startSteps += len;
      if (m.endSteps != null) m.endSteps = m.endSteps! + len;
    } else if (m.endSteps != null && m.endSteps! > at) {
      m.endSteps = m.endSteps! + len; // a section the bars go into grows
    }
  }
  if (p.loopStartSteps >= at) p.loopStartSteps += len;
  if (p.loopEndSteps > at) p.loopEndSteps += len;
  final a = at / 4, d = len / 4;
  final map = p.tempoMap, hold = TempoMath(map).bpmAt(a);
  p.tempoMap = dropRedundantTempo(normalizeTempoMap([
    for (final t in map) if (t.beat <= a) t,
    if (!map.any((t) => t.beat == a)) TempoPoint(a, hold),
    for (final t in map) if (t.beat > a) t.copyWith(beat: t.beat + d),
  ], fallbackBpm: map.first.bpm));
  p.timeSignatures = signaturesFromBeats([
    for (final s in p.timeSignatures) (beat: s.beat > a ? s.beat + d : s.beat, num: s.num, den: s.den),
  ], p.timeSignatures.first.num);
}

/// Removes steps [from]..[to] and what starts in them: the rest moves up.
void _delete(ProjectDoc p, int from, int to) {
  final len = to - from;
  int map(int x) => x < from ? x : (x < to ? from : x - len);
  for (final l in p.layers) {
    l.clips.removeWhere((c) => c.startSteps >= from && c.startSteps < to);
    l.audioClips.removeWhere((c) => c.startSteps >= from && c.startSteps < to);
    for (final c in l.clips) {
      if (c.startSteps >= to) c.startSteps -= len;
    }
    for (final c in l.audioClips) {
      if (c.startSteps >= to) c.startSteps -= len;
    }
  }
  for (final lane in _lanes(p)) {
    lane.removeWhere((q) => q.step >= from && q.step < to);
    for (var i = 0; i < lane.length; i++) {
      if (lane[i].step >= to) lane[i] = lane[i].copy(step: lane[i].step - len);
    }
  }
  p.markers.removeWhere((m) => m.endSteps == null && m.startSteps >= from && m.startSteps < to);
  for (final m in [...p.markers]) {
    m.startSteps = map(m.startSteps);
    if (m.endSteps != null) {
      m.endSteps = map(m.endSteps!);
      if (m.endSteps! <= m.startSteps) p.markers.remove(m);
    }
  }
  p.loopStartSteps = map(p.loopStartSteps);
  p.loopEndSteps = map(p.loopEndSteps);
  final a = from / 4, b = to / 4;
  p.tempoMap = dropRedundantTempo(normalizeTempoMap([
    for (final t in tempoCut(p.tempoMap, a, b)) t.beat >= b ? t.copyWith(beat: t.beat - (b - a)) : t,
  ], fallbackBpm: p.tempoMap.first.bpm));
  final cut = signatureCut(p.timeSignatures, a, b);
  p.timeSignatures = signaturesFromBeats([
    for (final s in cut) (beat: s.beat >= b ? s.beat - (b - a) : s.beat, num: s.num, den: s.den),
  ], cut.first.num);
}

// ---------------------------------------------------------------------------------------------------------------
// caw_modulate

/// [ModulateAction] on [p] ([current] its tree): a modulator (new, or the one named) linked to the target, or the
/// links to the target removed. A new modulator shows on the target's track and hears it, as the app's Add does.
void applyModulate(ProjectDoc p, CollabTree current, ModulateAction a, List<NativeComponentInfo> components) {
  final ModTarget target;
  String? layerId;
  NativeComponentInfo? info(String id) => components.where((c) => c.id == id).firstOrNull;
  if (a.device != null) {
    ModTarget? found;
    for (final l in p.layers) {
      if (l.instrument?.uid == a.device) {
        found = ModTarget.instrument(l.id, a.param!);
        layerId = l.id;
      }
      final i = l.components.indexWhere((u) => u.uid == a.device);
      if (i >= 0) {
        found = ModTarget.component(l.id, i, a.param!, device: a.device);
        layerId = l.id;
      }
      if (l.noteComponents.any((u) => u.uid == a.device)) throw ArgumentError('A per-note effect can\'t be modulated');
    }
    final mi = p.masterComponents.indexWhere((u) => u.uid == a.device);
    if (mi >= 0) found = ModTarget.component(null, mi, a.param!, device: a.device);
    if (found == null) throw ArgumentError('No device ${a.device} (caw_context lists them)');
    final use = [for (final l in p.layers) ...[?l.instrument, ...l.components], ...p.masterComponents]
        .firstWhere((u) => u.uid == a.device);
    final params = info(use.id)?.parameters;
    if (params != null && !params.any((q) => q.id == a.param)) {
      throw ArgumentError('${use.id} has no parameter ${a.param} (caw_component_params)');
    }
    target = found;
  } else {
    final id = current.node(a.track!)?.fields['id'];
    final l = p.layers.where((l) => l.id == id && current.node(a.track!)?.kind == 'track').firstOrNull;
    if (l == null) throw ArgumentError('No track ${a.track}');
    layerId = l.id;
    target = a.target == 'pan' ? ModTarget.pan(l.id) : ModTarget.volume(l.id);
  }
  if (a.remove) {
    final gone = [for (final l in p.modLinks) if (l.target == target && (a.modulator == null || l.source == a.modulator)) l];
    if (gone.isEmpty) throw ArgumentError('Nothing modulates that${a.modulator == null ? '' : ' from ${a.modulator}'}');
    p.modLinks.removeWhere(gone.contains);
    return;
  }
  ModulatorDoc? m;
  if (a.modulator != null) {
    m = p.modulator(a.modulator);
    if (m == null) throw ArgumentError('No modulator ${a.modulator} (caw_read_node {"id": "root", "field": "modulators"})');
  } else {
    final component = ModulateAction.components[a.source]!;
    if (a.source == 'macro') m = p.modulators.where((x) => x.componentId == component && x.layerId == layerId).firstOrNull;
    if (m == null) {
      if (p.modulators.length >= kMaxModulators) throw ArgumentError('The project holds its most modulators');
      final same = p.modulators.where((x) => x.componentId == component).length;
      final base = ModulatorKinds.label(component);
      m = ModulatorDoc(id: p.newModulatorId(), name: same == 0 ? base : '$base ${same + 1}', componentId: component,
          layerId: layerId, inputId: layerId, hears: ModulatorKinds.hears(component));
      p.modulators.add(m);
    }
  }
  final params = info(m.componentId)?.parameters;
  for (final MapEntry(:key, :value) in a.settings.entries) {
    final q = params?.where((q) => q.id == key).firstOrNull;
    if (params != null && q == null) throw ArgumentError('${m.componentId} has no setting $key');
    if (q != null && (value < q.min || value > q.max)) throw ArgumentError('$key must be from ${q.min} to ${q.max}');
    m.params[key] = value;
  }
  if (p.modulationLoops(m.id, target)) throw ArgumentError('That would make a loop: the modulator would hear itself');
  final link = p.modLinks.where((l) => l.source == m!.id && l.output == a.output && l.target == target).firstOrNull;
  final bipolar = a.bipolar ?? (m.componentId == ModulatorKinds.lfo || m.componentId == ModulatorKinds.random);
  if (link != null) {
    if (a.depth != null) link.amount = a.depth!;
    link.bipolar = bipolar;
  } else {
    if (p.modLinks.length >= kMaxModLinks) throw ArgumentError('The project holds its most modulation links');
    p.modLinks.add(ModLinkDoc(id: p.nextModLinkId, source: m.id, output: a.output, target: target,
        amount: a.depth ?? 0.25, bipolar: bipolar));
  }
}

// ---------------------------------------------------------------------------------------------------------------
// caw_cue and the other projects

/// What the studio tools need from the app beyond [AgentProjectHost]: the transport and the saved projects.
abstract interface class AgentStudioHost {
  /// Moves the playhead to [step] and starts playback when [play] (and it isn't playing).
  void cueTransport(double step, {required bool play});

  /// The saved projects as the library lists them.
  Future<List<ProjectMeta>> savedProjects();

  /// Saved project [id] read from its file, within the library's limits; null when there is none. Throws
  /// [EditRefused] when it can't be read.
  Future<ProjectDoc?> readSavedProject(String id);
}

/// Reads a saved project file at [path], at most [LibraryLimits.projectBytes], decoding off the UI isolate. The file
/// is untrusted: [ProjectDoc.fromJson] is the project file's own bounded reader.
Future<ProjectDoc> readProjectFileForAgent(String path) async {
  final f = File(path);
  final size = await f.length();
  if (size > LibraryLimits.projectBytes) throw const EditRefused('That project is too big to read here');
  final Object? json;
  try {
    json = await Isolate.run(() => jsonDecode(File(path).readAsStringSync()));
  } on FormatException {
    throw const EditRefused('That project\'s file does not read');
  }
  if (json is! Map<String, dynamic>) throw const EditRefused('That project\'s file does not read');
  try {
    return ProjectDoc.fromJson(json);
  } on NewerProjectFormat {
    throw const EditRefused('That project was saved by a newer C.A.W');
  } catch (_) {
    throw const EditRefused('That project\'s file does not read');
  }
}

/// caw_cue on [host]: the playhead to [at], and playback when [play].
Map<String, Object?> studioCue(AgentProjectHost host, AgentPosition at, {bool play = false}) {
  final s = host is AgentStudioHost ? host as AgentStudioHost : throw const EditRefused('C.A.W has no transport here');
  final step = resolvePosition(host.project, at, host.view);
  if (step < 0 || step >= host.project.maxArrangementSteps) throw ArgumentError('that position is past the song');
  final already = host.view.playing;
  s.cueTransport(step, play: play);
  return {
    'playhead': agentPosition(host.project, step),
    'playing': play || already,
    // play: false only moves the playhead: playback is the user's to stop (tester, 1.1.4-alpha.7).
    if (!play && already) 'note': 'The user was already playing: play: false moved the playhead and did not stop '
        'playback (only the user stops it).',
  };
}

/// caw_list_projects on [host].
Future<List<Map<String, Object?>>> studioListProjects(AgentProjectHost host) async {
  final s = host is AgentStudioHost ? host as AgentStudioHost : throw const EditRefused('C.A.W can\'t list other projects here');
  return [
    for (final m in await s.savedProjects())
      {'id': m.id, 'name': m.name, 'modified': m.modified.toUtc().toIso8601String(), 'tracks': m.tracks,
        if (m.bpm > 0) 'bpm': m.bpm, if (m.id == host.project.id) 'open': true},
  ];
}

/// Saved project [id] as a read-only workspace ([open] itself when it is the open one).
Future<AgentWorkspace?> studioReadOnly(AgentProjectHost host, String id, AgentWorkspace open) async {
  if (id == host.project.id) return open;
  final s = host is AgentStudioHost ? host as AgentStudioHost : throw const EditRefused('C.A.W can\'t read other projects here');
  final doc = await s.readSavedProject(id);
  return doc == null ? null : AppAgentWorkspace(ReadOnlyProjectHost(doc, host));
}

/// Another saved project as a workspace host that only reads: no edits, no transport, the open project's catalogue.
class ReadOnlyProjectHost implements AgentProjectHost {
  ReadOnlyProjectHost(this.project, this.app);
  final AgentProjectHost app;

  @override
  final ProjectDoc project;

  @override
  int? get projectGen => 0;

  @override
  String? get editBlocked => 'That project is read-only here';

  @override
  bool get liveSession => false;

  @override
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent) =>
      throw const EditRefused('That project is read-only here');

  @override
  NativeComponentTrust? trustFor(String componentId, String fingerprint) => null;

  @override
  Future<({String id, String name})> duplicateProject({String? name, required bool open}) =>
      throw const EditRefused('That project is read-only here');

  @override
  Map<String, Object?> status() => {'project': project.name, 'readOnly': true};

  @override
  List<TemplateDoc> get trackTemplates => app.trackTemplates;

  @override
  List<NativeComponentInfo> get components => app.components;

  @override
  List<UserPreset> get userPresets => app.userPresets;

  @override
  AgentView get view => const AgentView();
}

// caw_bounce's app side (owner, 2026-12-09): a track, a folder's bus or the master rendered, as the app's own Bounce
// does (freeze.dart: the engine's song render as a worker-pool job, off the UI isolate, into the project's audio
// folder as a `bounce_` file, which a later open deletes once nothing names it), and the [BounceAction] that puts it
// into the project as one edit: an audio clip on a new track after the source, the source muted when it replaces it.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:caw_collab/mcp.dart';

import '../audio_clips.dart';
import '../collab/project_tree.dart';
import '../freeze.dart' show bounceFilePrefix;
import '../project.dart';
import '../routing.dart' show SendDoc;
import '../song_export.dart' show SongRenderStarter;
import 'ai_actions.dart';
import 'ai_render.dart';

/// Renders the bounce caw_bounce's arguments [a] ask for, on [host] with [starter]; the outcome's action is the
/// edit to make.
Future<RenderOutcome> agentBounce(AgentRenderHost host, SongRenderStarter starter, Map<String, Object?> a,
    {required DateTime now}) async {
  final blocked = host.renderBlocked;
  if (blocked != null) return RenderOutcome.unavailable(blocked);
  if (host.liveSession) {
    return const RenderOutcome.unavailable('In a live session a render stays on this device: bounce outside the session');
  }
  final p = host.project;
  final tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
  final source = a['source'];
  if (source is! String || source.isEmpty) throw ArgumentError('source is a track node id or "master"');
  LayerDoc? layer;
  if (source != 'master') {
    final n = tree.node(source);
    if (n == null || n.kind != 'track' || !tree.isVisible(source)) throw ArgumentError('No track $source');
    layer = p.layers.firstWhere((l) => l.id == n.fields['id']);
    if (layer.isFolder && !layer.busEnabled) {
      throw ArgumentError('${layer.name} is only a group (no bus): bounce its tracks, or make it a bus');
    }
  }
  final tap = a['tap'] ?? 'pre';
  if (tap != 'pre' && tap != 'post') throw ArgumentError('tap is "pre" or "post"');
  final result = a['result'] ?? 'new_track';
  if (result != 'new_track' && result != 'replace') throw ArgumentError('result is "new_track" or "replace"');
  if (result == 'replace' && layer == null) throw ArgumentError('the master can\'t be replaced: bounce it to a new track');
  final tail = a['tail'];
  if (tail != null && tail is! bool) throw ArgumentError('tail is true or false');
  final name = a['name'];
  if (name != null && (name is! String || name.length > 64)) throw ArgumentError('name is up to 64 characters');

  // The span: as asked, else the source's clips (a folder's: its tracks'), else the loop range or the song.
  final spanGiven = a['start'] != null || a['end'] != null || a['length_beats'] != null;
  double start, end;
  if (spanGiven) {
    final spec = AgentRenderSpec.parse({
      for (final k in const ['start', 'end', 'length_beats']) k: ?a[k],
    }, p, tree, host.view);
    (start, end) = (spec.startStep, spec.endStep);
  } else {
    final span = layer == null ? null : _clipSpan(p, layer);
    if (span != null) {
      (start, end) = span;
    } else if (p.loopsRange) {
      (start, end) = (p.loopStartSteps.toDouble(), p.loopEndSteps.toDouble());
    } else {
      (start, end) = (0, p.arrangementEndSteps.toDouble());
    }
  }
  if (end <= start) throw ArgumentError('the span ends before it starts');
  final withTail = (tail as bool?) ?? !spanGiven;
  final seconds = p.secondsAtStep(end) - p.secondsAtStep(start);
  if (seconds + (withTail ? AgentRenderLimits.maxTailSeconds : 0) > AgentRenderLimits.maxSeconds) {
    throw ArgumentError('${seconds.toStringAsFixed(1)} s is over the ${AgentRenderLimits.maxSeconds ~/ 60} minutes one '
        'render may take: bounce a shorter span');
  }

  // What the render plays: the source live and unmuted, nothing soloed (the master: the song as it plays).
  final copy = ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
  if (layer != null) {
    for (final x in copy.layers) {
      x.solo = false;
      if (x.id == layer.id) x.mute = false;
    }
  }
  final dir = host.audioDirectory;
  await dir.create(recursive: true);
  final rate = host.sampleRate;
  final file = '$bounceFilePrefix${layer?.id ?? 'master'}_${now.millisecondsSinceEpoch.toRadixString(36)}';
  final request = {
    'out_dir': dir.path, 'project': 'bounce', 'pattern': file,
    'mix': layer == null,
    if (layer != null) ...{'layers': [layer.id], 'stem_tap': tap, 'stems_through_master': false},
    'bounds': 'selection', 'start_steps': start.floor(), 'end_steps': end.ceil(),
    'sample_rate': rate, 'bit_depth': 32, 'normalize': 'none',
    if (withTail) ...{'tail': 'silence', 'tail_seconds': AgentRenderLimits.maxTailSeconds, 'silence_db': -90}
    else 'tail': 'none',
  };
  final out = await starter(host.engineJson(copy), jsonEncode(request)).result;
  Object? parsed;
  try {
    parsed = out == null ? null : jsonDecode(out);
  } on FormatException {
    parsed = null;
  }
  if (parsed is! Map || parsed['ok'] != true) {
    return RenderOutcome.unavailable('The bounce failed: ${parsed is Map ? parsed['error'] : out ?? 'no result'}');
  }
  final files = parsed['files'];
  final f = files is List && files.isNotEmpty && files.first is Map ? files.first as Map : null;
  final path = f?['path'], frames = f?['frames'];
  if (path is! String || frames is! num) return const RenderOutcome.unavailable('The bounce wrote no file');
  if (await File(path).length() > AgentRenderLimits.maxFileBytes) {
    await File(path).delete();
    return const RenderOutcome.unavailable('The bounce is over the size cap');
  }
  final length = frames / rate;
  final what = layer?.name ?? 'Master';
  final label = name is String && name.trim().isNotEmpty ? name.trim() : '$what (bounce)';
  final asset = AudioAssetDoc(id: newId('a'), path: path, name: label, seconds: length, channels: 2, sourceRate: rate);
  host.assetAdded(asset);
  final action = BounceAction(asset: asset.toJson(), source: layer?.id, trackId: newId('l'), clipId: newId('ac'),
      atStep: start.floorToDouble(), replace: result == 'replace', tap: tap as String, name: label);
  return RenderOutcome.done({
    'path': path,
    'seconds': (length * 100).roundToDouble() / 100,
    'span': {'start': agentPosition(p, start.floorToDouble()), 'end': agentPosition(p, end.ceilToDouble()),
      'tail': withTail},
    'source': layer == null ? 'master' : layer.isFolder ? 'folder' : 'track',
    'tap': layer == null ? 'post' : tap,
    'track': action.trackId,
    'clip': action.clipId,
    'asset': asset.id,
    if (result == 'replace') 'muted': source,
    'next': 'The clip is an audio clip: caw_set_clip trims, moves, loops, fades and sets its gain.',
  }, action: action, actionLabel: 'Bounce $what to audio${result == 'replace' ? ' (replace)' : ''}');
}

/// [l]'s clips' span in whole steps (a folder's: every track inside it), or null when it has none.
(double, double)? _clipSpan(ProjectDoc p, LayerDoc l) {
  final inside = <LayerDoc>[l];
  if (l.isFolder) {
    final ids = {l.id};
    for (final x in p.layers) {
      if (x.parentId != null && ids.contains(x.parentId)) {
        ids.add(x.id);
        inside.add(x);
      }
    }
  }
  final starts = <double>[], ends = <double>[];
  for (final x in inside) {
    for (final c in x.clips) {
      starts.add(c.startSteps.toDouble());
      ends.add((c.startSteps + c.lengthSteps).toDouble());
    }
    for (final c in x.audioClips) {
      starts.add(c.startSteps.floorToDouble());
      ends.add(c.endAt(p.bpm).ceilToDouble());
    }
  }
  if (starts.isEmpty) return null;
  return (starts.reduce(math.min).clamp(0, p.maxArrangementSteps - 1).toDouble(),
      ends.reduce(math.max).clamp(1, p.maxArrangementSteps).toDouble());
}

/// [BounceAction] on [copy]: the file, its clip on a new track after the source (after a folder's last track inside
/// it; the master's: at the end), and the source muted when it is replaced. As the app's Bounce, a pre-fader bounce's
/// track takes the source's fader, pan, sends and volume lane; a post-fader one plays at unity.
void applyBounce(ProjectDoc copy, BounceAction a) {
  final asset = AudioAssetDoc.fromJson(a.asset);
  if (asset == null) throw ArgumentError('The bounced file has no usable asset');
  final source = a.source == null ? null : copy.layers.where((l) => l.id == a.source).firstOrNull;
  if (a.source != null && source == null) throw ArgumentError('The bounced track is gone');
  final pre = source != null && a.tap == 'pre';
  final track = LayerDoc(
    id: a.trackId, name: a.name, color: source?.color ?? copy.layers.length % LayerDoc.trackColors,
    ownColor: source?.ownColor ?? false, parentId: source?.parentId,
    volume: pre ? source.volume : 1, pan: pre ? source.pan : 0,
    sends: pre ? SendDoc.listFromJson([for (final s in source.sends) s.toJson()]) : null,
    automation: pre ? [for (final l in source.automation) if (l.target == 'volume' || l.target == 'pan') AutomationLaneDoc.fromJson(l.toJson())] : null,
    audioClips: [AudioClipDoc(id: a.clipId, assetId: asset.id, startSteps: a.atStep, lengthSeconds: asset.seconds,
        name: a.name)],
  );
  copy.assets.add(asset);
  var at = copy.layers.length;
  if (source != null) {
    at = copy.layers.indexOf(source) + 1;
    if (source.isFolder) {
      final ids = {source.id};
      while (at < copy.layers.length && ids.contains(copy.layers[at].parentId)) {
        ids.add(copy.layers[at].id);
        at++;
      }
    }
    if (a.replace) source.mute = true;
  }
  copy.layers.insert(at, track);
}

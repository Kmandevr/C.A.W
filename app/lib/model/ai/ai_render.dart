// Rendering and analysis for AI clients (caw_render, caw_analyse): a span of the song (bars, beats or seconds; the mix
// or one track) rendered through the Export sheet's song render (the engine's caw_render_song as a worker-pool job,
// off the UI isolate) into a WAV that lands where the AI asked (the project's audio files, optionally on the timeline,
// or a folder of the file library's sample packs), and measured off the UI isolate: peak, RMS, the engine's own
// integrated loudness (BS.1770, from the render), octave-band levels and onset times. One render at a time, at most
// ten minutes, and a size cap.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../audio_clips.dart';
import '../collab/project_ops.dart' show ProjectOp;
import '../collab/project_tree.dart';
import '../project.dart';
import '../song_export.dart' show SongRenderStarter, startNativeSongRender;
import 'ai_actions.dart';
import 'ai_bounce.dart' show agentBounce;
import 'ai_mix.dart' show AgentMixTools, mixOutcome;
import 'ai_music.dart' show SoundingNote, barBeatOf, soundingNotes, trackSounds;
import 'ai_timing.dart';
import 'music_theory.dart';

/// What the renderer needs from the app.
abstract interface class AgentRenderHost {
  ProjectDoc get project;

  /// The playhead, for "playhead" positions.
  AgentView get view;

  /// The engine's project JSON for [p] (AppState.engineJsonOf).
  String engineJson(ProjectDoc p);
  int get sampleRate;

  /// Returns once the live engine holds the project as it is now (AppState.settleEngine): renders wait for it, so
  /// one right after an AI's edits measures what the user hears.
  Future<void> engineSettled();

  /// The open project's audio folder, and the root of the file library's sample packs (null: none on this device).
  Directory get audioDirectory;
  Directory? get libraryRoot;

  /// Why nothing may be rendered to a file now (a session-only copy), or null.
  String? get renderBlocked;

  /// Whether the open project is a live session's song (a render then can't go onto the timeline: the file stays on
  /// this device).
  bool get liveSession;

  /// Makes [next] the open project as the AI's change (no step of the user's undo).
  void applyAgentProject(ProjectDoc next, Iterable<ProjectOp> touched, AgentIdentity agent);

  /// A new asset's file is written: hash it (the asset's identity beyond this device).
  void assetAdded(AudioAssetDoc asset);
}

/// The limits on an AI's render.
abstract final class AgentRenderLimits {
  static const maxSeconds = 600.0;
  static const maxTailSeconds = 10.0;

  /// A ten-minute stereo 32-bit float file at 96 kHz is about 461 MB; anything bigger is refused before reading.
  static const maxFileBytes = 512 * 1024 * 1024;

  /// caw_analyse's default span (the loop range or the song) is cut to this many seconds of audio, so the reply
  /// comes back well within the tunnel's wait ([Assumption] a phone renders a 20 s mix in well under a minute).
  static const analyseDefaultSeconds = 20.0;
}

/// The span, source and destination an AI's render request names, checked.
class AgentRenderSpec {
  AgentRenderSpec({required this.startStep, required this.endStep, required this.seconds, this.layer, this.tailSeconds = 0,
      this.preRollSteps = 0});
  final double startStep, endStep, seconds;

  /// How far before [startStep] the render starts (then cut off), so delays, reverbs, freezes and compressors are
  /// already running at the span's start (tester, 2026-12-09: a span starting on a delay freeze came back silent).
  final double preRollSteps;

  /// The render's first step, the pre-roll included.
  int get renderStart => (startStep - preRollSteps).floor();

  /// The frames of pre-roll to cut from the front of the file at [rate].
  int skipFrames(ProjectDoc p, int rate) => preRollSteps <= 0
      ? 0
      : ((p.secondsAtStep(startStep.floorToDouble()) - p.secondsAtStep(renderStart.toDouble())) * rate).round();

  /// This span with another end (and its length in [seconds]).
  AgentRenderSpec withEnd(double end, double seconds) => AgentRenderSpec(startStep: startStep, endStep: end,
      seconds: seconds, layer: layer, tailSeconds: tailSeconds, preRollSteps: preRollSteps);

  /// The default pre-roll, in bars, for a span that doesn't start the song.
  static const defaultPreRollBars = 2;

  /// The project id of the track rendered alone (after its effects, volume and pan), or null for the mix.
  final String? layer;
  final double tailSeconds;

  /// Reads `start`, `end` / `length_beats` / `length_seconds`, `track` and `tail_seconds` against [p] and [tree].
  static AgentRenderSpec parse(Map<String, Object?> a, ProjectDoc p, CollabTree tree, AgentView view) {
    final start = a['start'] == null ? 0.0 : resolvePosition(p, AgentPosition.parse(a['start']), view);
    double end;
    final lb = a['length_beats'], ls = a['length_seconds'];
    if (a['end'] != null) {
      end = resolvePosition(p, AgentPosition.parse(a['end']), view);
    } else if (lb != null) {
      if (lb is! num || !lb.isFinite || lb <= 0) throw ArgumentError('length_beats must be above 0');
      end = start + lb * 4;
    } else if (ls != null) {
      if (ls is! num || !ls.isFinite || ls <= 0) throw ArgumentError('length_seconds must be above 0');
      end = p.stepAtSeconds(p.secondsAtStep(start) + ls);
    } else if (p.loopsRange) {
      return parse({...a, 'start': {'steps': p.loopStartSteps}, 'end': {'steps': p.loopEndSteps}}, p, tree, view);
    } else {
      end = p.arrangementEndSteps.toDouble();
    }
    if (end <= start) throw ArgumentError('the span ends before it starts');
    final seconds = p.secondsAtStep(end) - p.secondsAtStep(start);
    final tail = a['tail_seconds'];
    if (tail != null && (tail is! num || !tail.isFinite || tail < 0 || tail > AgentRenderLimits.maxTailSeconds)) {
      throw ArgumentError('tail_seconds must be from 0 to ${AgentRenderLimits.maxTailSeconds}');
    }
    final tailSeconds = (tail as num?)?.toDouble() ?? 0;
    if (seconds + tailSeconds > AgentRenderLimits.maxSeconds) {
      throw ArgumentError('${seconds.toStringAsFixed(1)} s is over the ${AgentRenderLimits.maxSeconds ~/ 60} minutes '
          'one render may take: render a shorter span');
    }
    String? layer;
    final track = a['track'];
    if (track != null) {
      final n = track is String ? tree.node(track) : null;
      if (n == null || n.kind != 'track' || !tree.isVisible(track as String)) throw ArgumentError('No track $track');
      layer = n.fields['id'] as String?;
    }
    final pre = a['pre_roll_bars'];
    if (pre != null && (pre is! num || !pre.isFinite || pre < 0 || pre > 8)) {
      throw ArgumentError('pre_roll_bars must be from 0 to 8');
    }
    final preSteps = math.min(start, ((pre as num?) ?? defaultPreRollBars) * p.stepsPerBar.toDouble());
    return AgentRenderSpec(startStep: start, endStep: end, seconds: seconds, layer: layer, tailSeconds: tailSeconds,
        preRollSteps: preSteps);
  }

  /// The engine's song-render request (docs/engine.md, "Song renders") into [outDir], file name [name].
  Map<String, Object?> request(String outDir, String name, int rate) => {
        'out_dir': outDir,
        'project': 'ai',
        'pattern': name,
        'mix': layer == null,
        if (layer != null) 'layers': [layer],
        'stems_through_master': false,
        'bounds': 'selection',
        'start_steps': renderStart,
        'end_steps': endStep.ceil(),
        'sample_rate': rate,
        'bit_depth': 32,
        'normalize': 'none',
        if (tailSeconds > 0) ...{'tail': 'silence', 'tail_seconds': tailSeconds, 'silence_db': -90} else 'tail': 'none',
      };
}

/// File and folder names an AI gives: letters, digits, space, `. _ - #` and `+` kept, the rest `_`, cut to 64.
String safeFileName(String s) {
  final t = s.replaceAll(RegExp(r'[^A-Za-z0-9 ._#+-]'), '_').trim().replaceAll(RegExp(r'^\.+'), '');
  return t.isEmpty ? 'render' : (t.length > 64 ? t.substring(0, 64) : t);
}

/// [AgentRenderer] over the app's song render.
class AppAgentRenderer implements AgentRenderer, AgentMixer, AgentBouncer, AgentRenderBusy {
  AppAgentRenderer(this.host, {this.agent = AgentIdentity.local, SongRenderStarter? starter, DateTime Function()? clock})
      : _starter = starter ?? startNativeSongRender,
        _clock = clock ?? DateTime.now;

  final AgentRenderHost host;
  final AgentIdentity agent;
  final SongRenderStarter _starter;
  final DateTime Function() _clock;
  /// The render running now (its tool) and when it started, for the busy answer; null while none runs.
  String? _busy;
  DateTime? _busySince;

  @override
  (String, int)? get running => _busy == null ? null : (_busy!, _clock().difference(_busySince!).inSeconds);

  @override
  Future<RenderOutcome> render(Map<String, Object?> a) => _once('caw_render', () => _render(a, keep: true));

  @override
  Future<RenderOutcome> analyse(Map<String, Object?> a) => _once('caw_analyse', () => _render(a, keep: false));

  /// caw_level, caw_master and caw_mix_check (ai_mix.dart), one render at a time like the others.
  @override
  Future<RenderOutcome> mix(String tool, Map<String, Object?> a) =>
      _once(tool, () => mixOutcome(() => AgentMixTools(host, _starter).run(tool, a)));

  /// caw_bounce (ai_bounce.dart), one render at a time like the others.
  @override
  Future<RenderOutcome> bounce(Map<String, Object?> a) => _once('caw_bounce', () => agentBounce(host, _starter, a, now: _clock()));

  Future<RenderOutcome> _once(String tool, Future<RenderOutcome> Function() f) async {
    if (_busy case final running?) {
      // Which job holds the one render, and for how long (AI tester, 2026-12-10: a call it had stopped waiting on held
      // it minutes later, and the answer didn't say so).
      final secs = _clock().difference(_busySince!).inSeconds;
      return RenderOutcome.unavailable('Another render is running ($running, started ${secs}s ago, possibly a call '
          'you stopped waiting on): one at a time, try again when it ends');
    }
    _busy = tool;
    final started = _busySince = _clock();
    try {
      final out = await f();
      if (!out.available) return out;
      // How long the call took in all (renders, re-renders and measuring), so a slow device shows in every answer
      // (AI tester, 2026-12-10: minutes on the phone for what renders in seconds on a desktop).
      final took = _clock().difference(started).inMilliseconds / 1000;
      return RenderOutcome.done({...out.data, 'took_seconds': double.parse(took.toStringAsFixed(1))},
          addToProject: out.addToProject, action: out.action, actionLabel: out.actionLabel);
    } on ArgumentError catch (e) {
      return RenderOutcome.unavailable('${e.message}');
    } on FileSystemException catch (e) {
      return RenderOutcome.unavailable('Could not write the file: ${e.message}');
    } finally {
      _busy = null;
      _busySince = null;
    }
  }

  Future<RenderOutcome> _render(Map<String, Object?> a, {required bool keep, bool retried = false}) async {
    final blocked = host.renderBlocked;
    if (blocked != null) return RenderOutcome.unavailable(blocked);
    await host.engineSettled();
    final p = host.project;
    final tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
    var spec = AgentRenderSpec.parse(a, p, tree, host.view);
    String? shortened;
    final defaultSpan = a['start'] == null && a['end'] == null && a['length_beats'] == null && a['length_seconds'] == null;
    if (!keep && defaultSpan && spec.seconds > AgentRenderLimits.analyseDefaultSeconds) {
      final end = p.stepAtSeconds(p.secondsAtStep(spec.startStep) + AgentRenderLimits.analyseDefaultSeconds);
      shortened = 'The default span (${spec.seconds.toStringAsFixed(1)} s) was cut to its first '
          '${AgentRenderLimits.analyseDefaultSeconds.round()} s so the answer arrives in time: pass start and end to '
          'analyse the rest in pieces';
      spec = spec.withEnd(end, AgentRenderLimits.analyseDefaultSeconds);
    }
    final destination = keep ? (a['destination'] ?? 'project') : 'none';
    if (keep && (destination is! String || !const {'project', 'library'}.contains(destination))) {
      throw ArgumentError('destination must be "project" or "library"');
    }
    // Where it goes on the timeline, checked before anything renders.
    String? placeLayer;
    double? placeStep;
    if (keep && (a['place_track'] != null || a['place_at'] != null)) {
      if (destination != 'project') throw ArgumentError('only a render into the project goes onto the timeline');
      if (host.liveSession) throw ArgumentError('in a live session a render stays on this device: it can\'t go onto the timeline');
      final t = a['place_track'];
      final n = t is String ? tree.node(t) : null;
      if (n == null || n.kind != 'track' || !tree.isVisible(t as String)) {
        throw ArgumentError('place_track must be a track (a new track asks the user: add one with caw_add_track first)');
      }
      placeLayer = n.fields['id'] as String?;
      if (p.layers.firstWhere((l) => l.id == placeLayer).isFolder) throw ArgumentError('a folder track holds no clips');
      placeStep = resolvePosition(p, AgentPosition.parse(a['place_at'] ?? {'steps': spec.startStep}), host.view);
    }
    final stamp = _clock().millisecondsSinceEpoch.toRadixString(36);
    final name = safeFileName(a['name'] is String ? a['name'] as String : 'ai_render_$stamp');
    final Directory dir;
    switch (destination) {
      case 'library':
        final root = host.libraryRoot;
        if (root == null) throw ArgumentError('this device has no file library to save into');
        final folder = a['folder'];
        if (folder is! String || folder.trim().isEmpty) throw ArgumentError('a render into the library needs a "folder"');
        dir = Directory('${root.path}${Platform.pathSeparator}${safeFileName(folder)}');
      case 'project':
        dir = host.audioDirectory;
      default:
        dir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}caw-ai-analyse-$stamp');
    }
    await dir.create(recursive: true);
    final rate = host.sampleRate;
    // timing: each track with notes in the span, as its own stem from the same pass (at most 16).
    final timing = a['timing'];
    if (timing != null && timing is! bool) throw ArgumentError('timing is true or false');
    if (keep && timing == true) throw ArgumentError('timing is caw_analyse\'s');
    final timed = <String, List<SoundingNote>>{};
    if (timing == true) {
      for (final n in soundingNotes(p, spec.startStep, spec.endStep,
          only: spec.layer == null ? null : {spec.layer!}, unpitched: true)) {
        if (n.start < spec.startStep - 1e-9 || n.layer.volume <= 0) continue;
        if (timed.length >= 16 && !timed.containsKey(n.layer.id)) continue;
        timed.putIfAbsent(n.layer.id, () => []).add(n);
      }
    }
    final request = spec.request(dir.path, name, rate);
    if (spec.layer == null && timed.isNotEmpty) request['layers'] = [...timed.keys];
    final handle = _starter(host.engineJson(p), jsonEncode(request));
    final out = await handle.result;
    Object? parsed;
    try {
      parsed = out == null ? null : jsonDecode(out);
    } on FormatException {
      parsed = null;
    }
    if (parsed is! Map || parsed['ok'] != true) {
      if (!keep) await dir.delete(recursive: true).catchError((_) => dir);
      return RenderOutcome.unavailable('The render failed: ${parsed is Map ? parsed['error'] : out ?? 'no result'}');
    }
    final files = [for (final f in (parsed['files'] as List?) ?? const []) if (f is Map) f];
    // The mix (or the one track) is the file measured; with timing the tracks' stems come too.
    final file = files.where((f) => spec.layer == null ? f['kind'] == 'mix' || f['layer'] == null : true).firstOrNull ??
        files.firstOrNull;
    final path = file?['path'], rendered = file?['frames'];
    if (path is! String || rendered is! num) return const RenderOutcome.unavailable('The render wrote no file');
    // The pre-roll is cut off before anything reads the file; the engine's loudness then covers frames that are gone.
    final skip = spec.skipFrames(p, rate);
    if (skip > 0) await Isolate.run(() => trimWavStart(path, skip));
    final frames = math.max(0, rendered - skip);
    final seconds = frames / rate;
    try {
      final f = File(path);
      if (await f.length() > AgentRenderLimits.maxFileBytes) {
        await f.delete();
        return const RenderOutcome.unavailable('The render is over the size cap');
      }
      // Each beat's start, in seconds into the file, for the chromagram.
      final beatSteps = [for (var s = spec.startStep; s < spec.endStep - 1e-9; s += 4) s];
      final t0 = p.secondsAtStep(spec.startStep);
      final beatSeconds = [for (final s in beatSteps) p.secondsAtStep(s) - t0];
      // Each bar's start in the span (the first one the span's start), in seconds into the file.
      final barNumbers = <int>[], barSeconds = <double>[];
      if (!keep) {
        final first = barBeatOf(p, spec.startStep).bar;
        for (var b = first; barNumbers.length < 400; b++) {
          final step = b == first ? spec.startStep : p.bars.beatOfBar(b - 1) * 4;
          if (step >= spec.endStep - 1e-9) break;
          barNumbers.add(b);
          barSeconds.add(p.secondsAtStep(step) - t0);
        }
      }
      final measured = await Isolate.run(() => analyseWavFile(path, full: !keep, beats: beatSeconds, bars: barSeconds));
      final perBar = measured.remove('perBar') as List?;
      Map<String, Object?>? timingOut;
      if (timed.isNotEmpty) {
        final t0s = p.secondsAtStep(spec.startStep);
        final stems = {
          for (final f in files)
            if (f['path'] is String && (spec.layer != null ? identical(f, file) : f['layer'] is String && f['kind'] != 'mix'))
              (spec.layer ?? f['layer'] as String): f['path'] as String,
        };
        final jobs = [
          for (final e in timed.entries)
            if (stems[e.key] case final path?)
              (
                e.key,
                path,
                [for (final n in e.value) p.secondsAtStep(n.start) - t0s],
                [for (final n in e.value) () {
                  final b = barBeatOf(p, n.start);
                  return '${b.bar}:${b.beat}';
                }()],
              ),
        ];
        final skipStems = spec.layer == null ? skip : 0;  // the one track's file is already cut
        final reports = await Isolate.run(() => [
              for (final j in jobs)
                () {
                  if (skipStems > 0) trimWavStart(j.$2, skipStems);
                  final w = readWavMono(j.$2);
                  return timingReport(j.$3, j.$4, attackTimes(w.samples, w.rate, j.$3));
                }(),
            ]);
        final names = {for (final l in p.layers) l.id: l.name};
        timingOut = {
          'tracks': {for (var i = 0; i < jobs.length; i++) names[jobs[i].$1] ?? jobs[i].$1: reports[i]},
          'method': 'each note\'s written start (swing and all, as the pattern holds it) against the 1 ms frame of its '
              'stem where the level rises most within 70 ms; ms are audio minus note (+ late). A steady median is the '
              'sound\'s own attack or latency; spread, early, late and worst (bar:beat, ms) are the feel: a humanize '
              'or a late sample shows there. Held notes without a new attack are not matched.',
        };
      }
      // A render that came back silent while notes or audio play in the span (seen intermittently, 2026-12-08: every
      // value -200 dB, fine on a re-run) is tried once more, then reported rather than measured as silence.
      final expected = expectedSound(p, spec.startStep, spec.endStep, spec.layer);
      if ((measured['peakDb'] as double) <= -199 && expected.isNotEmpty) {
        await f.delete().catchError((_) => f);
        if (!retried) return await _render(a, keep: keep, retried: true);
        return RenderOutcome.unavailable('The render came back silent twice although ${expected.join(', ')} play in this '
            'span: the engine may be busy (playback, loading): try again in a moment');
      }
      final noteOns = <double>{
        for (final n in soundingNotes(p, spec.startStep, spec.endStep, only: spec.layer == null ? null : {spec.layer!}))
          if (n.start >= spec.startStep) _r(p.secondsAtStep(n.start) - p.secondsAtStep(spec.startStep)),
      }.toList()..sort();
      final chroma = measured.remove('chromaByBeat') as List<List<double>>?;
      final bassChroma = measured.remove('bassChroma') as List<double>?;
      final totalChroma = measured.remove('chroma') as List<double>?;
      final lufs = file?['lufs'];
      final engineLufs = skip == 0 && lufs is num && lufs > -200 ? _r(lufs.toDouble()) : null;
      final measuredLufs = measured.remove('measuredLufs') as double?;
      final data = <String, Object?>{
        if (keep) 'path': path,
        'seconds': _r(seconds),
        'sampleRate': rate,
        'source': spec.layer == null ? 'mix' : 'track',
        'span': {'start': agentPosition(p, spec.startStep), 'end': agentPosition(p, spec.endStep), 'tailSeconds': spec.tailSeconds,
          if (spec.preRollSteps > 0) 'preRollBars': _r(spec.preRollSteps / p.stepsPerBar)},
        ...measured,
        'integratedLufs': engineLufs ?? measuredLufs,
        'loudnessBy': engineLufs != null
            ? 'the engine (ITU-R BS.1770-5, as the Export sheet measures)'
            : 'the connector, from the rendered file (ITU-R BS.1770 gating and K-weighting)',
        'span_note': ?shortened,
        if (measured.containsKey('onsetsSeconds'))
          'noteOnsSeconds': noteOns.length > 500 ? noteOns.sublist(0, 500) : noteOns,
        if (chroma != null && totalChroma != null) 'pitch': audioPitch(p, beatSteps, chroma, totalChroma, bassChroma!),
        'timing': ?timingOut,
        if (perBar != null)
          'loudness_by_bar': {
            'columns': ['bar', 'peak_db', 'short_term_lufs_max'],
            'rows': [for (var i = 0; i < perBar.length; i++) [barNumbers[i], ...(perBar[i] as List)]],
            'gain_reduction': 'not measured: the offline render reports no compressor or limiter gain reduction '
                '(the live engine shows it on the device; compare peak_db with the limiter\'s ceiling instead)',
          },
      };
      if (keep && destination == 'project') {
        final asset = AudioAssetDoc(id: newId('a'), path: path, name: name, seconds: seconds, channels: 2, sourceRate: rate);
        final clipId = placeLayer == null ? null : newId('ac');
        host.assetAdded(asset);
        data['asset'] = asset.id;
        if (clipId != null) data['clip'] = clipId;
        return RenderOutcome.done(data, addToProject: RenderedAudio(asset: asset.toJson(), layer: placeLayer,
            atStep: placeStep, clipId: clipId, name: name));
      }
      if (keep && destination == 'library') data['folder'] = dir.path;
      return RenderOutcome.done(data);
    } finally {
      if (!keep) await dir.delete(recursive: true).catchError((_) => dir);
    }
  }
}

double _r(double v) => (v * 100).roundToDouble() / 100;

/// What should sound from [from] to [to] (steps), on track [layer] or the whole mix: "3 notes on Bass", "an audio
/// clip on Vox". Empty when nothing plays there.
List<String> expectedSound(ProjectDoc p, double from, double to, String? layer) {
  final out = <String>[];
  final byTrack = <String, int>{};
  for (final n in soundingNotes(p, from, to, only: layer == null ? null : {layer}, unpitched: true)) {
    if (n.layer.volume <= 0) continue;  // a track with its fader at 0 is rightly silent
    byTrack[n.layer.name] = (byTrack[n.layer.name] ?? 0) + 1;
  }
  for (final e in byTrack.entries) {
    out.add('${e.value} note${e.value == 1 ? '' : 's'} on ${e.key}');
  }
  for (final l in p.layers) {
    if ((layer != null && l.id != layer) || l.volume <= 0 || !trackSounds(p, l)) continue;
    final clips = l.audioClips.where((c) => !c.mute && c.startSteps < to && c.endAt(p.bpm) > from).length;
    if (clips > 0) out.add('$clips audio clip${clips == 1 ? '' : 's'} on ${l.name}');
  }
  return out;
}

/// The octave bands' centres (Hz) the spectrum reports.
const List<double> octaveBands = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];

/// The third-octave bands' nominal centres (Hz, IEC 61260's preferred numbers) the finer spectrum reports.
const List<double> thirdOctaveBands = [
  25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150,
  4000, 5000, 6300, 8000, 10000, 12500, 16000, 20000,
];

/// The width (octaves) of the band a `focusHz` measure reads around its frequency: a sixth of an octave, about
/// +-6 % (each stage of its two-stage band-pass, [analyseWavFile]), narrow enough to see a peaking EQ move at its
/// centre that an octave band blurs with its neighbours.
const double focusBandOctaves = 1 / 6;

/// The frequencies a focus measure accepts (Hz).
const double focusMinHz = 20, focusMaxHz = 20000;

/// Reads a WAV (PCM 16/24/32 or 32-bit float, any channels; the extensible form too) in blocks and measures it:
/// sample peak and RMS (dBFS, all channels), and with [full] also octave-band levels (dB, a band-pass per band on the
/// mono mix) and onset times ([OnsetDetector]: spectral flux with adaptive peak picking). Throws [FormatException] for a file it can't read.
///
/// With [full] and [beats] (each beat's start in seconds into the file), also a chromagram: the energy of each pitch
/// class (a 4096-point FFT per block, 55 Hz to 5 kHz, equal temperament at A4 = 440 Hz) per beat (`chromaByBeat`),
/// over the whole file (`chroma`) and below 260 Hz (`bassChroma`), as raw lists for [audioPitch].
///
/// Always also a true-peak estimate ([TruePeak]); [onsets] false leaves the onsets out (a stem's mix check).
///
/// With [full], [thirdOctave] adds third-octave band levels (`thirdOctaveBandsDb`, [thirdOctaveBands]) and [focusHz]
/// the level in a [focusBandOctaves]-wide band centred there (`focusDb`): the octave bands' band-pass at that width,
/// run twice in a row for steeper skirts. [Assumption] these are this code's own filters, not IEC 61260 class
/// filters: a level read, not a certified measurement.
Map<String, Object?> analyseWavFile(String path, {bool full = true, List<double> beats = const [], bool onsets = true,
    List<double> bars = const [], bool thirdOctave = false, double? focusHz}) {
  final f = File(path).openSync();
  try {
    final head = f.readSync(12);
    if (head.length < 12 || ascii.decode(head.sublist(0, 4)) != 'RIFF' || ascii.decode(head.sublist(8, 12)) != 'WAVE') {
      throw const FormatException('not a WAV file');
    }
    int? format, channels, rate, bits;
    int? dataStart, dataLength;
    while (dataStart == null) {
      final ch = f.readSync(8);
      if (ch.length < 8) throw const FormatException('no data chunk');
      final id = ascii.decode(ch.sublist(0, 4), allowInvalid: true);
      final size = ByteData.sublistView(ch).getUint32(4, Endian.little);
      if (id == 'fmt ') {
        final b = ByteData.sublistView(f.readSync(size));
        format = b.getUint16(0, Endian.little);
        channels = b.getUint16(2, Endian.little);
        rate = b.getUint32(4, Endian.little);
        bits = b.getUint16(14, Endian.little);
        if (format == 0xFFFE && size >= 26) format = b.getUint16(24, Endian.little);
        if (size.isOdd) f.readSync(1);
      } else if (id == 'data') {
        dataStart = f.positionSync();
        dataLength = size;
      } else {
        f.setPositionSync(f.positionSync() + size + (size & 1));
      }
    }
    if (format == null || channels == null || channels < 1 || rate == null || rate < 1 || bits == null) {
      throw const FormatException('no format chunk');
    }
    final float = format == 3 && bits == 32;
    if (!float && !(format == 1 && (bits == 16 || bits == 24 || bits == 32))) throw FormatException('unsupported WAV format $format/$bits');
    final width = bits ~/ 8, frameBytes = width * channels;
    final m = _Meter(rate, full, full ? beats : const [], onsets: onsets, bars: bars, thirdOctave: thirdOctave,
        focusHz: focusHz);
    var left = dataLength! - dataLength % frameBytes;
    const blockFrames = 8192;
    while (left > 0) {
      final want = math.min(left, blockFrames * frameBytes);
      final bytes = f.readSync(want);
      if (bytes.isEmpty) break;
      left -= bytes.length;
      final b = ByteData.sublistView(bytes);
      for (var i = 0; i + frameBytes <= bytes.length; i += frameBytes) {
        var mono = 0.0;
        for (var c = 0; c < channels; c++) {
          final o = i + c * width;
          final double x = float
              ? b.getFloat32(o, Endian.little)
              : switch (width) {
                  2 => b.getInt16(o, Endian.little) / 32768,
                  3 => ((b.getUint8(o) | b.getUint8(o + 1) << 8 | b.getInt8(o + 2) << 16)) / 8388608,
                  _ => b.getInt32(o, Endian.little) / 2147483648,
                };
          m.sample(x, c);
          mono += x;
        }
        m.frame(mono / channels);
      }
    }
    return m.result(channels);
  } finally {
    f.closeSync();
  }
}

/// Cuts the first [frames] frames off the WAV file at [path] (a pre-roll), rewriting it in place with its sizes fixed.
void trimWavStart(String path, int frames) {
  if (frames <= 0) return;
  final f = File(path).openSync();
  final tmp = File('$path.trim');
  final out = tmp.openSync(mode: FileMode.write);
  try {
    final head = f.readSync(12);
    if (head.length < 12 || ascii.decode(head.sublist(0, 4)) != 'RIFF') throw const FormatException('not a WAV file');
    final kept = <int>[...head];
    int? frameBytes;
    while (true) {
      final ch = f.readSync(8);
      if (ch.length < 8) throw const FormatException('no data chunk');
      final id = ascii.decode(ch.sublist(0, 4), allowInvalid: true);
      final size = ByteData.sublistView(ch).getUint32(4, Endian.little);
      if (id == 'data') {
        if (frameBytes == null) throw const FormatException('no format chunk');
        final skip = math.min(size - size % frameBytes, frames * frameBytes);
        final left = size - skip;
        final b = ByteData(8)
          ..setUint8(0, 0x64)..setUint8(1, 0x61)..setUint8(2, 0x74)..setUint8(3, 0x61)
          ..setUint32(4, left, Endian.little);
        kept.addAll(b.buffer.asUint8List());
        final fixed = Uint8List.fromList(kept);
        ByteData.sublistView(fixed).setUint32(4, fixed.length - 8 + left + (left & 1), Endian.little);
        out.writeFromSync(fixed);
        f.setPositionSync(f.positionSync() + skip);
        var rest = left;
        while (rest > 0) {
          final bytes = f.readSync(math.min(rest, 1 << 20));
          if (bytes.isEmpty) break;
          out.writeFromSync(bytes);
          rest -= bytes.length;
        }
        if (left.isOdd) out.writeByteSync(0);
        break;
      }
      final body = f.readSync(size + (size & 1));
      if (id == 'fmt ') {
        final b = ByteData.sublistView(body);
        frameBytes = b.getUint16(2, Endian.little) * (b.getUint16(14, Endian.little) ~/ 8);
      }
      kept..addAll(ch)..addAll(body);
    }
  } finally {
    f.closeSync();
    out.closeSync();
  }
  tmp.renameSync(path);
}

class _Meter {
  _Meter(this.rate, this.full, this.beats, {this.onsets = true, this.bars = const [], bool thirdOctave = false,
      double? focusHz}) {
    _barPeaks = List<double>.filled(bars.length, 0);
    for (final fc in octaveBands) {
      if (fc >= rate / 2.2) continue;
      _bands.add(_Band.pass(fc, 1, rate));
    }
    if (full && thirdOctave) {
      for (final fc in thirdOctaveBands) {
        if (fc >= rate / 2.2) continue;
        _thirds.add(_Band.pass(fc, 1 / 3, rate, twice: true));
      }
    }
    if (full && focusHz != null && focusHz.isFinite && focusHz >= focusMinHz && focusHz <= focusMaxHz &&
        focusHz < rate / 2.2) {
      _focus = _Band.pass(focusHz, focusBandOctaves, rate, twice: true);
    }
  }

  final int rate;
  final bool full, onsets;
  final List<double> beats;

  /// Each bar's start, in seconds into the file: per bar, the sample peak and the loudest short-term loudness.
  final List<double> bars;
  late final List<double> _barPeaks;
  int _frame = 0, _bar = 0;
  final _bands = <_Band>[];
  final _thirds = <_Band>[];
  _Band? _focus;
  final _truePeak = TruePeak();
  late final _chroma = _Chroma(rate, beats);
  late final _onsets = OnsetDetector(rate);
  double _peak = 0, _sum = 0;
  int _samples = 0;

  // Stereo: the first two channels' sums for their correlation and the side-to-mid level.
  double _left = 0, _ll = 0, _rr = 0, _lr = 0, _mid = 0, _side = 0;

  late final _loud = Loudness(rate);
  late final _phone = Loudness(rate, highPassHz: phoneHighPassHz);

  void sample(double x, int channel) {
    _loud.add(x, channel);
    _truePeak.add(x, channel);
    if (full) _phone.add(x, channel);
    final a = x.abs();
    if (a > _peak) _peak = a;
    if (_bar < _barPeaks.length && a > _barPeaks[_bar]) _barPeaks[_bar] = a;
    _sum += x * x;
    _samples++;
    if (channel == 0) {
      _left = x;
    } else if (channel == 1) {
      final l = _left;
      _ll += l * l;
      _rr += x * x;
      _lr += l * x;
      _mid += (l + x) * (l + x) / 4;
      _side += (l - x) * (l - x) / 4;
    }
  }

  /// The stereo picture: correlation from -1 (out of phase) through 0 (unrelated, wide) to 1 (mono), and the side's
  /// level against the mid's in dB (-200: mono). Null with one channel or silence.
  Map<String, Object?>? _stereo(int channels) {
    if (channels < 2 || _ll <= 1e-20 || _rr <= 1e-20) return null;
    return {
      'correlation': (_lr / math.sqrt(_ll * _rr) * 1000).round() / 1000,
      'sideToMidDb': _r(_mid <= 1e-20 ? 200 : _db(math.sqrt(_side / _mid))),
    };
  }

  void frame(double mono) {
    _loud.endFrame();
    if (bars.isNotEmpty) {
      _frame++;
      while (_bar + 1 < bars.length && _frame >= bars[_bar + 1] * rate) {
        _bar++;
      }
    }
    if (full) _phone.endFrame();
    if (!full) return;
    if (beats.isNotEmpty) _chroma.add(mono);
    for (final b in _bands) {
      b.run(mono);
    }
    for (final b in _thirds) {
      b.run(mono);
    }
    _focus?.run(mono);
    if (onsets) _onsets.add(mono);
  }

  static double _db(double v) => v <= 1e-10 ? -200 : 20 * math.log(v) / math.ln10;

  Map<String, Object?> result(int channels) => {
        'channels': channels,
        'peakDb': _r(_db(_peak)),
        'truePeakDb': _r(_db(math.max(_peak, _truePeak.peak))),
        'rmsDb': _r(_db(_samples == 0 ? 0 : math.sqrt(_sum / _samples))),
        // Peak over RMS: about 3 dB for a sine, 12-20 dB for an unmastered mix with clean transients, under 8 dB
        // for a heavily limited master (common mastering guidance, an assumption rather than a standard).
        if (_peak > 1e-10) 'crestDb': _r(_db(_peak) - _db(math.sqrt(_sum / _samples))),
        'stereo': ?_stereo(channels),
        if (full) 'octaveBandsDb': {for (final b in _bands) '${b.fc}': _r(_db(b.rms))},
        if (_thirds.isNotEmpty) 'thirdOctaveBandsDb': {for (final b in _thirds) '${b.fc}': _r(_db(b.rms))},
        if (_focus case final f?) 'focusDb': {'hz': f.fc, 'widthOctaves': _r(focusBandOctaves), 'db': _r(_db(f.rms))},
        if (full && onsets) 'onsetsSeconds': _onsets.onsets(),
        'measuredLufs': _loud.integrated(),
        if (full)
          'phoneSpeaker': {
            'lufs': _phone.integrated(),
            'rmsDb': _r(_db(_phone.rms)),
            'curve': 'a ${phoneHighPassHz.round()} Hz high-pass, 24 dB per octave (two 2nd-order Butterworth stages): '
                'roughly what a phone speaker leaves of the low end',
          },
        if (full && beats.isNotEmpty) ..._chroma.result(),
        if (bars.isNotEmpty)
          'perBar': [
            for (var i = 0; i < bars.length; i++)
              [_r(_db(_barPeaks[i])), _loud.maxShortTerm(bars[i], i + 1 < bars.length ? bars[i + 1] : double.infinity)],
          ],
      };
}

/// A true-peak estimate: the signal 4x oversampled (a 48-tap windowed-sinc interpolator, Hann window, one 12-tap
/// phase per output) and the largest magnitude, as ITU-R BS.1770's Annex 2 describes the method. [Assumption] its
/// filter is this code's own, not the annex's coefficients: within about 0.1 dB of the inter-sample peak of a sine
/// at up to a quarter of the sample rate (the tests).
class TruePeak {
  TruePeak() {
    if (_phases.isEmpty) {
      const n = _taps * 4;
      final h = List<double>.generate(n, (i) {
        final t = (i - (n - 1) / 2) / 4;
        final sinc = t == 0 ? 1.0 : math.sin(math.pi * t) / (math.pi * t);
        return sinc * (0.5 - 0.5 * math.cos(2 * math.pi * (i + 0.5) / n));
      });
      for (var k = 0; k < 4; k++) {
        final p = [for (var j = 0; j < _taps; j++) h[k + 4 * j]];
        final sum = p.reduce((a, b) => a + b);
        _phases.add([for (final c in p) c / sum]);
      }
    }
  }

  static const _taps = 12;
  static final _phases = <List<double>>[];
  final _history = <List<double>>[];
  final _at = <int>[];
  double peak = 0;

  void add(double x, int channel) {
    while (_history.length <= channel) {
      _history.add(List.filled(_taps, 0));
      _at.add(0);
    }
    final h = _history[channel];
    final at = _at[channel] = (_at[channel] + 1) % _taps;
    h[at] = x;
    for (final p in _phases) {
      var y = 0.0;
      for (var j = 0; j < _taps; j++) {
        y += p[j] * h[(at - j + _taps) % _taps];
      }
      if (y.abs() > peak) peak = y.abs();
    }
  }
}

/// Onsets by spectral flux (the half-wave rectified rise of each STFT bin's log magnitude, summed over the bins:
/// Dixon, "Onset Detection Revisited", DAFx-06, checked 2026-12-08), which finds a kick on every beat even while the
/// one before is still ringing (an 808's 1.4 s tail hid them from the energy envelope used before).
///
/// A frame of [size] samples (about 21 ms at 48 kHz, Hann) every 10 ms. Peak picking, adaptive: a frame is an onset
/// when its flux is the largest within 30 ms either side, at least the mean of the 100 ms before and 30 ms after plus
/// 5% of the file's largest flux, over an absolute floor, louder than -60 dBFS and louder than 20 ms before (an
/// abrupt stop splatters too), and 30 ms after the last onset. The file is taken to start after silence, so sound
/// at its very start is an onset at 0.
/// [Assumption] those constants are this detector's own, tuned on synthetic click and kick trains (the tests); the
/// paper's evaluation sets were not run. Its time is the frame's centre. At most 2000 onsets.
class OnsetDetector {
  OnsetDetector(this.rate)
      : size = rate <= 24000 ? 512 : rate <= 50000 ? 1024 : 2048,
        hop = math.max(1, rate ~/ 100) {
    _window = Float64List(size);
    var sum = 0.0;
    for (var i = 0; i < size; i++) {
      _window[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / size);
      sum += _window[i];
    }
    _scale = 2 / sum;  // a full-scale sine's bin reads 1
    _ring = Float64List(size);
    _re = Float64List(size);
    _im = Float64List(size);
    _prev = Float64List(size ~/ 2);
  }

  final int rate, size, hop;
  late final Float64List _window, _ring, _re, _im, _prev;
  late final double _scale;
  int _n = 0, _sinceHop = 0;
  final _flux = <double>[], _level = <double>[];

  /// The log magnitude's compression: log10(1 + gamma * amplitude).
  static const gamma = 1000.0;

  /// The least flux (summed log10 units, per frame) an onset has, whatever the rest of the file is.
  static const floor = 1.0;

  void add(double x) {
    // The ring starts as silence, so a sound at the very start is an onset like any other.
    _ring[_n++ % size] = x;
    if (++_sinceHop < hop) return;
    _sinceHop = 0;
    var energy = 0.0;
    for (var i = 0; i < size; i++) {
      final v = _ring[(_n + i) % size];
      energy += v * v;
      _re[i] = v * _window[i];
      _im[i] = 0;
    }
    fft(_re, _im);
    var flux = 0.0;
    for (var k = 1; k < size ~/ 2; k++) {
      final mag = math.log(1 + gamma * _scale * math.sqrt(_re[k] * _re[k] + _im[k] * _im[k])) / math.ln10;
      if (mag > _prev[k]) flux += mag - _prev[k];
      _prev[k] = mag;
    }
    _flux.add(flux);
    _level.add(energy / size);
    _frameEnd.add(_n);
  }

  final _frameEnd = <int>[];

  /// The onset times in seconds (rounded to the millisecond).
  List<double> onsets() {
    final out = <double>[];
    if (_flux.isEmpty) return out;
    final most = _flux.reduce(math.max);
    final hopS = hop / rate;
    final near = (0.03 / hopS).round(), before = (0.1 / hopS).round();
    var last = -1e9;
    for (var i = 0; i < _flux.length && out.length < 2000; i++) {
      final f = _flux[i];
      if (f < floor || f < 0.05 * most) continue;
      if (_level[i] < 1e-6) continue;  // -60 dBFS
      // A sound that stops abruptly splatters too: an onset adds energy.
      if (i >= 2 && _level[i] <= _level[i - 2]) continue;
      var peak = true;
      for (var j = math.max(0, i - near); j <= math.min(_flux.length - 1, i + near); j++) {
        if (_flux[j] > f || (_flux[j] == f && j < i)) {
          peak = false;
          break;
        }
      }
      if (!peak) continue;
      var sum = 0.0, count = 0;
      for (var j = math.max(0, i - before); j <= math.min(_flux.length - 1, i + near); j++) {
        sum += _flux[j];
        count++;
      }
      if (f < sum / count + 0.05 * most) continue;
      final t = math.max(0, _frameEnd[i] - size / 2) / rate;
      if (t - last < 0.03) continue;
      out.add((t * 1000).roundToDouble() / 1000);
      last = t;
    }
    return out;
  }
}

/// A chromagram: blocks of [size] mono samples, Hann-windowed, through an FFT; each bin from 55 Hz to 5 kHz adds its
/// power to its pitch class (the nearest equal-tempered note, A4 = 440 Hz), per beat by the block's middle.
class _Chroma {
  _Chroma(this.rate, this.beats) {
    for (var i = 0; i < size; i++) {
      _window[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / (size - 1));
    }
  }

  static const size = 4096;
  final int rate;
  final List<double> beats;
  final _power = Float64List(size ~/ 2);
  final _window = Float64List(size);
  final _re = Float64List(size), _im = Float64List(size);
  final _buf = Float64List(size);
  int _n = 0, _blocks = 0;
  late final byBeat = [for (final _ in beats) List<double>.filled(12, 0)];
  final total = List<double>.filled(12, 0), bass = List<double>.filled(12, 0);

  void add(double x) {
    _buf[_n++] = x;
    if (_n < size) return;
    _n = 0;
    final mid = (_blocks++ * size + size / 2) / rate;
    var beat = 0;
    while (beat + 1 < beats.length && beats[beat + 1] <= mid) {
      beat++;
    }
    for (var i = 0; i < size; i++) {
      _re[i] = _buf[i] * _window[i];
      _im[i] = 0;
    }
    fft(_re, _im);
    final into = byBeat.isEmpty ? null : byBeat[beat];
    const half = size ~/ 2;
    for (var k = 0; k < half; k++) {
      _power[k] = _re[k] * _re[k] + _im[k] * _im[k];
    }
    // Each spectral peak's power goes to the pitch class of its interpolated frequency (a parabola through the log
    // power of the peak bin and its neighbours, within a tenth of a bin for a Hann window), not of the bin's centre:
    // a bin is 11.7 Hz at 48 kHz, more than a semitone below about 200 Hz (D2 is 73.4 Hz, C#2 69.3, a bin's centre
    // 70.3), so the centres put a low note on its neighbours (the tester's D2 read as C#, 2026-12-09).
    for (var k = 2; k < half - 1; k++) {
      final b = _power[k];
      if (b <= 0 || b < _power[k - 1] || b <= _power[k + 1]) continue;
      final a = _power[k - 1], c = _power[k + 1];
      final la = math.log(a + 1e-30), lb = math.log(b), lc = math.log(c + 1e-30);
      final den = la - 2 * lb + lc;
      final d = den < 0 ? (0.5 * (la - lc) / den).clamp(-0.5, 0.5) : 0.0;
      final f = (k + d) * rate / size;
      if (f < 55 || f > 5000) continue;
      final pc = ((12 * math.log(f / 440) / math.ln2).round() + 69) % 12;
      final power = a + b + c;
      into?[pc] += power;
      total[pc] += power;
      if (f < 260) bass[pc] += power;
    }
  }

  Map<String, Object?> result() => {'chromaByBeat': byBeat, 'chroma': total, 'bassChroma': bass};
}

/// An in-place radix-2 FFT of [re] and [im] (their length a power of two).
void fft(Float64List re, Float64List im) {
  final n = re.length;
  for (var i = 1, j = 0; i < n; i++) {
    var bit = n >> 1;
    for (; j & bit != 0; bit >>= 1) {
      j ^= bit;
    }
    j ^= bit;
    if (i < j) {
      final tr = re[i], ti = im[i];
      re[i] = re[j];
      im[i] = im[j];
      re[j] = tr;
      im[j] = ti;
    }
  }
  for (var len = 2; len <= n; len <<= 1) {
    final ang = -2 * math.pi / len;
    final wr = math.cos(ang), wi = math.sin(ang);
    for (var i = 0; i < n; i += len) {
      var cr = 1.0, ci = 0.0;
      for (var k = 0; k < len ~/ 2; k++) {
        final a = i + k, b = a + len ~/ 2;
        final xr = re[b] * cr - im[b] * ci, xi = re[b] * ci + im[b] * cr;
        re[b] = re[a] - xr;
        im[b] = im[a] - xi;
        re[a] += xr;
        im[a] += xi;
        final nr = cr * wr - ci * wi;
        ci = cr * wi + ci * wr;
        cr = nr;
      }
    }
  }
}

/// What caw_analyse says about pitch: per beat (bar and beat from [p]) the strongest pitch classes, the root the bass
/// holds most, and the key estimate of the whole chromagram.
Map<String, Object?> audioPitch(ProjectDoc p, List<double> beatSteps, List<List<double>> byBeat, List<double> total,
    List<double> bass) {
  final key = estimateKey(total);
  var root = 0;
  for (var i = 1; i < 12; i++) {
    if (bass[i] > bass[root]) root = i;
  }
  return {
    'per_beat': [
      for (var i = 0; i < byBeat.length && i < beatSteps.length; i++)
        {
          ...() {
            final at = agentPosition(p, beatSteps[i]);
            return {'bar': at['bar'], 'beat': at['beat']};
          }(),
          'strongest': [for (final pc in strongPitchClasses(byBeat[i], floor: 0.35).take(4)) pitchClassNames[pc]],
        },
    ],
    'root': bass.any((x) => x > 0) ? pitchClassNames[root] : null,
    'key': key?.toJson(),
    'method': 'a chromagram of the rendered audio (FFT, each spectral peak at its interpolated frequency, 55 Hz-5 kHz, '
        'A4 = 440 Hz): strongest pitch classes per beat; '
        'the root is the strongest pitch class below 260 Hz; the key correlates the whole chromagram with the '
        'Krumhansl-Kessler profiles. Overtones and drums blur it: caw_harmony reads the notes exactly.',
  };
}

/// Where [Loudness]'s phone-speaker view cuts the lows. [Assumption] a phone's speaker gives little below about
/// 150 Hz (the owner's report, 2026-12-08: a kick inaudible on the phone); the curve is a simple stand-in, not a
/// measured phone response.
const double phoneHighPassHz = 150;

/// Integrated loudness (ITU-R BS.1770: K-weighting, 400 ms blocks overlapping by 75%, the absolute gate at -70 LUFS
/// and the relative gate 10 LU under the gated mean), every channel weighted 1 (mono or stereo files). With
/// [highPassHz], the signal first goes through a 24 dB per octave Butterworth high-pass there. The K-weighting
/// filters are the BS.1770 analogue prototypes (a +4 dB shelf at 1681.97 Hz, Q 0.7072, and a high-pass at
/// 38.14 Hz, Q 0.5003) through the bilinear transform; at 48 kHz they give BS.1770's own coefficient table (a test
/// checks). [Assumption] the prototype values and formulas are Brecht De Man's derivation (as libebur128 and
/// pyloudnorm use them), recalled rather than re-read; the test's match with the 48 kHz table is what vouches for them.
class Loudness {
  Loudness(this.rate, {double? highPassHz}) {
    _stages = [
      if (highPassHz != null) ...[
        _Biquad.highPass(rate, highPassHz, 0.54119610),  // 4th-order Butterworth: Q 0.5412 and 1.3066
        _Biquad.highPass(rate, highPassHz, 1.30656296),
      ],
      ..._kWeighting(rate),
    ];
    _sub = math.max(1, (rate * 0.1).round());
  }

  final int rate;
  late final List<_Biquad> _stages;
  late final int _sub;
  final _state = <int, List<List<double>>>{};
  double _subSum = 0, _allSum = 0;
  int _subFrames = 0, _allFrames = 0;
  final _subs = <double>[];

  /// The two K-weighting stages for [rate]: the shelf, then the high-pass.
  static List<_Biquad> _kWeighting(int rate) {
    // Stage 1, the high shelf.
    const f0 = 1681.974450955533, g = 3.999843853973347, q = 0.7071752369554196;
    final k = math.tan(math.pi * f0 / rate);
    final vh = math.pow(10, g / 20).toDouble(), vb = math.pow(vh, 0.4996667741545416).toDouble();
    final a0 = 1 + k / q + k * k;
    final shelf = _Biquad((vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0,
        2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0);
    // Stage 2, the high-pass.
    const f1 = 38.13547087602444, q1 = 0.5003270373238773;
    final k1 = math.tan(math.pi * f1 / rate);
    final d = 1 + k1 / q1 + k1 * k1;
    final hp = _Biquad(1, -2, 1, 2 * (k1 * k1 - 1) / d, (1 - k1 / q1 + k1 * k1) / d);
    return [shelf, hp];
  }

  /// One sample of [channel] (call [endFrame] after each frame's channels).
  void add(double x, int channel) {
    final st = _state.putIfAbsent(channel, () => [for (final _ in _stages) List<double>.filled(4, 0)]);
    var y = x;
    for (var i = 0; i < _stages.length; i++) {
      y = _stages[i].run(y, st[i]);
    }
    _subSum += y * y;
  }

  void endFrame() {
    _subFrames++;
    if (_subFrames < _sub) return;
    _subs.add(_subSum / _subFrames);
    _allSum += _subSum;
    _allFrames += _subFrames;
    _subSum = 0;
    _subFrames = 0;
  }

  /// The loudest short-term loudness (LUFS, EBU Tech 3341: the mean square over the 3 s window ending at each 100 ms
  /// step) among the windows ending from [from] to [to] seconds into the file (shorter at the file's start); null
  /// when every one is silent (under -70).
  double? maxShortTerm(double from, double to) {
    double? best;
    final first = math.max(1, (from * 10).ceil());
    final last = to.isFinite ? math.min(_subs.length, (to * 10).floor()) : _subs.length;
    for (var end = first; end <= last; end++) {
      final start = math.max(0, end - 30);
      var z = 0.0;
      for (var i = start; i < end; i++) {
        z += _subs[i];
      }
      z /= end - start;
      if (z <= 0) continue;
      final l = -0.691 + 10 * math.log(z) / math.ln10;
      if (l > -70 && (best == null || l > best)) best = l;
    }
    return best == null ? null : _r(best);
  }

  /// The weighted signal's RMS over the whole file, every channel summed (linear).
  double get rms => _allFrames == 0 ? 0 : math.sqrt(_allSum / _allFrames / math.max(1, _state.length));

  /// The integrated loudness in LUFS, or null for a file under 400 ms or silent past the gates.
  double? integrated() {
    final blocks = [for (var i = 0; i + 4 <= _subs.length; i++) (_subs[i] + _subs[i + 1] + _subs[i + 2] + _subs[i + 3]) / 4];
    double lufs(double z) => -0.691 + 10 * math.log(z) / math.ln10;
    final abs = [for (final z in blocks) if (z > 0 && lufs(z) > -70) z];
    if (abs.isEmpty) return null;
    final gate = lufs(abs.reduce((a, b) => a + b) / abs.length) - 10;
    final rel = [for (final z in abs) if (lufs(z) > gate) z];
    if (rel.isEmpty) return null;
    return _r(lufs(rel.reduce((a, b) => a + b) / rel.length));
  }
}

/// A biquad (direct form I); its state lives with the caller, per channel.
class _Biquad {
  _Biquad(this.b0, this.b1, this.b2, this.a1, this.a2);

  /// An RBJ-cookbook high-pass at [fc] with quality [q].
  factory _Biquad.highPass(int rate, double fc, double q) {
    final w = 2 * math.pi * fc / rate, alpha = math.sin(w) / (2 * q), c = math.cos(w), a0 = 1 + alpha;
    return _Biquad((1 + c) / 2 / a0, -(1 + c) / a0, (1 + c) / 2 / a0, -2 * c / a0, (1 - alpha) / a0);
  }

  final double b0, b1, b2, a1, a2;

  /// [s] is x1, x2, y1, y2.
  double run(double x, List<double> s) {
    final y = b0 * x + b1 * s[0] + b2 * s[1] - a1 * s[2] - a2 * s[3];
    s[1] = s[0];
    s[0] = x;
    s[3] = s[2];
    s[2] = y;
    return y;
  }

  List<double> get coefficients => [b0, b1, b2, a1, a2];
}

/// The K-weighting coefficients [Loudness] uses at [rate] (b0, b1, b2, a1, a2 per stage), for tests.
List<List<double>> kWeightingCoefficients(int rate) => [for (final b in Loudness._kWeighting(rate)) b.coefficients];

class _Band {
  _Band(this.fc, this.b0, this.b2, this.a1, this.a2, {this.twice = false});

  /// A constant-skirt band-pass (RBJ cookbook) [octaves] wide around [fc] at [rate]; [twice] runs it two times in a
  /// row (12 dB per octave skirts, not 6) for the narrow bands, so a strong neighbour leaks less into them.
  factory _Band.pass(double fc, double octaves, int rate, {bool twice = false}) {
    final w = 2 * math.pi * fc / rate;
    final alpha = math.sin(w) * _sinh(math.ln2 / 2 * octaves * w / math.sin(w));
    final a0 = 1 + alpha;
    return _Band(fc, alpha / a0, -alpha / a0, -2 * math.cos(w) / a0, (1 - alpha) / a0, twice: twice);
  }

  static double _sinh(double x) => (math.exp(x) - math.exp(-x)) / 2;

  final double fc, b0, b2, a1, a2;
  final bool twice;
  double x1 = 0, x2 = 0, y1 = 0, y2 = 0, sum = 0;
  double u1 = 0, u2 = 0, v1 = 0, v2 = 0;
  int frames = 0;

  double get rms => frames == 0 ? 0 : math.sqrt(sum / frames);

  void run(double x) {
    var y = b0 * x + b2 * x2 - a1 * y1 - a2 * y2;
    x2 = x1;
    x1 = x;
    y2 = y1;
    y1 = y;
    if (twice) {
      final z = b0 * y + b2 * u2 - a1 * v1 - a2 * v2;
      u2 = u1;
      u1 = y;
      v2 = v1;
      v1 = z;
      y = z;
    }
    sum += y * y;
    frames++;
  }
}

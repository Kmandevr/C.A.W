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
import '../collab/project_ops.dart' show ProjectDelete, ProjectOp;
import '../collab/project_tree.dart';
import '../project.dart';
import '../song_export.dart' show SongRenderStarter, startNativeSongRender;
import 'ai_actions.dart';
import 'music_theory.dart';

/// What the renderer needs from the app.
abstract interface class AgentRenderHost {
  ProjectDoc get project;

  /// The playhead, for "playhead" positions.
  AgentView get view;

  /// The engine's project JSON for [p] (AppState.engineJsonOf).
  String engineJson(ProjectDoc p);
  int get sampleRate;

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
  AgentRenderSpec({required this.startStep, required this.endStep, required this.seconds, this.layer, this.tailSeconds = 0});
  final double startStep, endStep, seconds;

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
    return AgentRenderSpec(startStep: start, endStep: end, seconds: seconds, layer: layer, tailSeconds: tailSeconds);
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
        'start_steps': startStep.floor(),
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
class AppAgentRenderer implements AgentRenderer {
  AppAgentRenderer(this.host, {this.agent = AgentIdentity.local, SongRenderStarter? starter, DateTime Function()? clock})
      : _starter = starter ?? startNativeSongRender,
        _clock = clock ?? DateTime.now;

  final AgentRenderHost host;
  final AgentIdentity agent;
  final SongRenderStarter _starter;
  final DateTime Function() _clock;
  bool _busy = false;

  @override
  Future<RenderOutcome> render(Map<String, Object?> a) => _once(() => _render(a, keep: true));

  @override
  Future<RenderOutcome> analyse(Map<String, Object?> a) => _once(() => _render(a, keep: false));

  Future<RenderOutcome> _once(Future<RenderOutcome> Function() f) async {
    if (_busy) return const RenderOutcome.unavailable('Another render is running: one at a time, try again when it ends');
    _busy = true;
    try {
      return await f();
    } on ArgumentError catch (e) {
      return RenderOutcome.unavailable('${e.message}');
    } on FileSystemException catch (e) {
      return RenderOutcome.unavailable('Could not write the file: ${e.message}');
    } finally {
      _busy = false;
    }
  }

  Future<RenderOutcome> _render(Map<String, Object?> a, {required bool keep}) async {
    final blocked = host.renderBlocked;
    if (blocked != null) return RenderOutcome.unavailable(blocked);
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
      spec = AgentRenderSpec(startStep: spec.startStep, endStep: end,
          seconds: AgentRenderLimits.analyseDefaultSeconds, layer: spec.layer, tailSeconds: spec.tailSeconds);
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
    final handle = _starter(host.engineJson(p), jsonEncode(spec.request(dir.path, name, rate)));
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
    final files = parsed['files'];
    final file = files is List && files.isNotEmpty && files.first is Map ? files.first as Map : null;
    final path = file?['path'], frames = file?['frames'];
    if (path is! String || frames is! num) return const RenderOutcome.unavailable('The render wrote no file');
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
      final measured = await Isolate.run(() => analyseWavFile(path, full: !keep, beats: beatSeconds));
      final chroma = measured.remove('chromaByBeat') as List<List<double>>?;
      final bassChroma = measured.remove('bassChroma') as List<double>?;
      final totalChroma = measured.remove('chroma') as List<double>?;
      final lufs = file?['lufs'];
      final data = <String, Object?>{
        if (keep) 'path': path,
        'seconds': _r(seconds),
        'sampleRate': rate,
        'source': spec.layer == null ? 'mix' : 'track',
        'span': {'start': agentPosition(p, spec.startStep), 'end': agentPosition(p, spec.endStep), 'tailSeconds': spec.tailSeconds},
        ...measured,
        'integratedLufs': lufs is num && lufs > -200 ? _r(lufs.toDouble()) : null,
        'loudnessBy': 'the engine (ITU-R BS.1770-5, as the Export sheet measures)',
        'span_note': ?shortened,
        if (chroma != null && totalChroma != null) 'pitch': audioPitch(p, beatSteps, chroma, totalChroma, bassChroma!),
      };
      if (keep && destination == 'project') {
        final asset = AudioAssetDoc(id: newId('a'), path: path, name: name, seconds: seconds, channels: 2, sourceRate: rate);
        final next = ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
        next.assets.add(asset);
        final touched = <ProjectDelete>[];
        if (placeLayer != null) {
          final clip = AudioClipDoc(id: newId('ac'), assetId: asset.id, startSteps: placeStep!, lengthSeconds: seconds, name: name);
          next.layers.firstWhere((l) => l.id == placeLayer).audioClips.add(clip);
          touched.add(ProjectDelete(clip.id));
          data['clip'] = clip.id;
        }
        host.applyAgentProject(next, touched, agent);
        host.assetAdded(asset);
        data['asset'] = asset.id;
      }
      if (keep && destination == 'library') data['folder'] = dir.path;
      return RenderOutcome.done(data);
    } finally {
      if (!keep) await dir.delete(recursive: true).catchError((_) => dir);
    }
  }
}

double _r(double v) => (v * 100).roundToDouble() / 100;

/// The octave bands' centres (Hz) the spectrum reports.
const List<double> octaveBands = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];

/// Reads a WAV (PCM 16/24/32 or 32-bit float, any channels; the extensible form too) in blocks and measures it:
/// sample peak and RMS (dBFS, all channels), and with [full] also octave-band levels (dB, a band-pass per band on the
/// mono mix) and onset times (a 10 ms energy envelope rising 9 dB over the last 50 ms and above -50 dBFS, 50 ms
/// apart, at most 500). Throws [FormatException] for a file it can't read.
///
/// With [full] and [beats] (each beat's start in seconds into the file), also a chromagram: the energy of each pitch
/// class (a 4096-point FFT per block, 55 Hz to 5 kHz, equal temperament at A4 = 440 Hz) per beat (`chromaByBeat`),
/// over the whole file (`chroma`) and below 260 Hz (`bassChroma`), as raw lists for [audioPitch].
Map<String, Object?> analyseWavFile(String path, {bool full = true, List<double> beats = const []}) {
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
    final m = _Meter(rate, full, full ? beats : const []);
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
          m.sample(x);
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

class _Meter {
  _Meter(this.rate, this.full, this.beats) {
    for (final fc in octaveBands) {
      if (fc >= rate / 2.2) continue;
      // A constant-skirt band-pass (RBJ cookbook) one octave wide around fc.
      final w = 2 * math.pi * fc / rate;
      final alpha = math.sin(w) * _sinh(math.ln2 / 2 * 1 * w / math.sin(w));
      final a0 = 1 + alpha;
      _bands.add(_Band(fc, alpha / a0, -alpha / a0, -2 * math.cos(w) / a0, (1 - alpha) / a0));
    }
    _hop = math.max(1, rate ~/ 100);
  }

  static double _sinh(double x) => (math.exp(x) - math.exp(-x)) / 2;

  final int rate;
  final bool full;
  final List<double> beats;
  final _bands = <_Band>[];
  late final _chroma = _Chroma(rate, beats);
  double _peak = 0, _sum = 0;
  int _samples = 0, _frames = 0;
  late final int _hop;
  double _hopSum = 0;
  int _hopN = 0;
  final _recent = <double>[];
  final onsets = <double>[];
  double _lastOnset = -1;

  void sample(double x) {
    final a = x.abs();
    if (a > _peak) _peak = a;
    _sum += x * x;
    _samples++;
  }

  void frame(double mono) {
    _frames++;
    if (!full) return;
    if (beats.isNotEmpty) _chroma.add(mono);
    for (final b in _bands) {
      b.run(mono);
    }
    _hopSum += mono * mono;
    if (++_hopN < _hop) return;
    final db = _db(math.sqrt(_hopSum / _hopN));
    _hopSum = 0;
    _hopN = 0;
    final t = _frames / rate;
    if (_recent.isNotEmpty) {
      final avg = _recent.reduce((x, y) => x + y) / _recent.length;
      if (db > -50 && db - avg >= 9 && t - _lastOnset >= 0.05 && onsets.length < 500) {
        onsets.add(((t - _hop / rate) * 1000).roundToDouble() / 1000);
        _lastOnset = t;
      }
    }
    _recent.add(math.max(db, -120));
    if (_recent.length > 5) _recent.removeAt(0);
  }

  static double _db(double v) => v <= 1e-10 ? -200 : 20 * math.log(v) / math.ln10;

  Map<String, Object?> result(int channels) => {
        'channels': channels,
        'peakDb': _r(_db(_peak)),
        'rmsDb': _r(_db(_samples == 0 ? 0 : math.sqrt(_sum / _samples))),
        if (full) 'octaveBandsDb': {for (final b in _bands) '${b.fc}': _r(_db(b.frames == 0 ? 0 : math.sqrt(b.sum / b.frames)))},
        if (full) 'onsetsSeconds': onsets,
        if (full && beats.isNotEmpty) ..._chroma.result(),
      };
}

/// A chromagram: blocks of [size] mono samples, Hann-windowed, through an FFT; each bin from 55 Hz to 5 kHz adds its
/// power to its pitch class (the nearest equal-tempered note, A4 = 440 Hz), per beat by the block's middle.
class _Chroma {
  _Chroma(this.rate, this.beats) {
    for (var k = 1; k < size ~/ 2; k++) {
      final f = k * rate / size;
      if (f < 55 || f > 5000) {
        _pc[k] = -1;
        continue;
      }
      _pc[k] = ((12 * math.log(f / 440) / math.ln2).round() + 69) % 12;
      _bass[k] = f < 260;
    }
    for (var i = 0; i < size; i++) {
      _window[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / (size - 1));
    }
  }

  static const size = 4096;
  final int rate;
  final List<double> beats;
  final _pc = Int8List(size ~/ 2);
  final _bass = List<bool>.filled(size ~/ 2, false);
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
    for (var k = 1; k < size ~/ 2; k++) {
      final pc = _pc[k];
      if (pc < 0) continue;
      final power = _re[k] * _re[k] + _im[k] * _im[k];
      into?[pc] += power;
      total[pc] += power;
      if (_bass[k]) bass[pc] += power;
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
    'method': 'a chromagram of the rendered audio (FFT, 55 Hz-5 kHz, A4 = 440 Hz): strongest pitch classes per beat; '
        'the root is the strongest pitch class below 260 Hz; the key correlates the whole chromagram with the '
        'Krumhansl-Kessler profiles. Overtones and drums blur it: caw_harmony reads the notes exactly.',
  };
}

class _Band {
  _Band(this.fc, this.b0, this.b2, this.a1, this.a2);
  final double fc, b0, b2, a1, a2;
  double x1 = 0, x2 = 0, y1 = 0, y2 = 0, sum = 0;
  int frames = 0;

  void run(double x) {
    final y = b0 * x + b2 * x2 - a1 * y1 - a2 * y2;
    x2 = x1;
    x1 = x;
    y2 = y1;
    y1 = y;
    sum += y * y;
    frames++;
  }
}

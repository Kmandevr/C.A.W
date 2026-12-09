// caw_audition and caw_compare (packages/caw_collab/lib/mcp/studio_tools.dart): a track's instrument and effects (or
// one component) rendered alone on test notes and measured per note (brightness, attack, decay, T60, the pitch
// heard and the harmonics), and a span measured as a baseline and again later, answered as deltas. Both render
// through the song render like caw_analyse and measure off the UI isolate; nothing is kept.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:caw_collab/mcp.dart';

import '../collab/project_tree.dart';
import '../pattern_doc.dart' show noteNumber;
import '../project.dart';
import '../song_export.dart' show SongRenderStarter;
import '../tempo_map.dart';
import 'ai_actions.dart' show nodeOfProjectId;
import 'ai_mix.dart';
import 'ai_render.dart';

double _r1(double v) => (v * 10).roundToDouble() / 10;
double _db(double v) => v <= 1e-10 ? -200 : 20 * math.log(v) / math.ln10;

// ---------------------------------------------------------------------------------------------------------------
// caw_audition

/// The tempo an audition plays at: a beat is half a second.
const _auditionBpm = 120.0;

/// Silence after each note, in beats, for its release and decay.
const _auditionGapBeats = 4.0;

/// The longest audition, in seconds.
const _auditionMaxSeconds = 90.0;

const _noteNames = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

/// "C4" for MIDI 60.
String midiName(int midi) => '${_noteNames[midi % 12]}${midi ~/ 12 - 1}';

/// caw_audition: the notes through track `track`'s instrument and effects (or `component` with `params`), rendered
/// alone at 120 BPM with [_auditionGapBeats] of silence after each, and measured per note.
Future<RenderOutcome> runAudition(AgentRenderHost host, SongRenderStarter starter, Map<String, Object?> a) async {
  final p = host.project;
  final LayerDoc layer;
  final String source;
  if (a['track'] != null) {
    if (a['component'] != null || a['params'] != null) throw ArgumentError('give track, or component with params');
    final tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
    final t = a['track'];
    final n = t is String ? tree.node(t) : null;
    final l = n?.kind == 'track' ? p.layers.where((l) => l.id == n!.fields['id']).firstOrNull : null;
    if (l == null) throw ArgumentError('No track $t');
    if (l.instrument == null) throw ArgumentError('${l.name} has no instrument to audition');
    // The track alone: its instrument, per-note and track effects; no clips, lanes, sends or buses.
    layer = LayerDoc.fromJson(jsonDecode(jsonEncode(l.toJson())) as Map<String, dynamic>)
      ..clips = []
      ..audioClips = []
      ..automation = []
      ..sends = []
      ..parentId = null
      ..output = null
      ..mute = false
      ..solo = false
      ..volume = 1
      ..pan = 0
      ..frozenAsset = null
      ..midiOut = null;
    source = l.name;
  } else {
    final c = a['component'];
    if (c is! String || c.isEmpty || c.length > 128) throw ArgumentError('give track, or component (an instrument id)');
    final raw = a['params'];
    if (raw != null && (raw is! Map || raw.length > 512 || raw.values.any((v) => v is! num || !v.isFinite))) {
      throw ArgumentError('params is an object of parameter ids to numbers');
    }
    layer = LayerDoc(id: 'audition', name: 'Audition', color: 0,
        instrument: ComponentUseDoc(c, {for (final e in ((raw as Map?) ?? const {}).entries) '${e.key}': (e.value as num).toDouble()}));
    source = c;
  }
  final rawNotes = a['notes'];
  if (rawNotes != null && (rawNotes is! List || rawNotes.isEmpty || rawNotes.length > 16)) {
    throw ArgumentError('notes is a list of 1-16 notes');
  }
  final notes = <({int pitch, double beats, double velocity})>[
    for (final n in (rawNotes as List?) ?? const [{'pitch': 48}, {'pitch': 60}, {'pitch': 72}])
      () {
        if (n is! Map) throw ArgumentError('each note is {pitch, length_beats?, velocity?}');
        // A MIDI number, or a note name as pattern text writes it (C4 is 60; C#4 or Db4), by the same parser.
        final raw = n['pitch'];
        final number = raw is num ? raw.toDouble() : (raw is String ? noteNumber(raw.trim()) : null);
        if (number == null || !number.isFinite) {
          throw ArgumentError('pitch is a MIDI number (60 is middle C) or a note name such as A4, C#3 or Db3');
        }
        final pitch = number.round(), len = n['length_beats'] ?? 2, vel = n['velocity'] ?? 0.8;
        if (pitch < 0 || pitch > 127) throw ArgumentError('pitch is 0 to 127 (C-1 to G9)');
        if (len is! num || len <= 0 || len > 16) throw ArgumentError('length_beats is above 0, at most 16');
        if (vel is! num || vel < 0 || vel > 1) throw ArgumentError('velocity is 0 to 1');
        return (pitch: pitch, beats: len.toDouble(), velocity: vel.toDouble());
      }(),
  ];
  // Each note at its own start, in sixteenth steps.
  final starts = <int>[];
  var at = 0;
  for (final n in notes) {
    starts.add(at);
    at += ((n.beats + _auditionGapBeats) * 4).ceil();
  }
  final total = at;
  final seconds = total / 4 * 60 / _auditionBpm;
  if (seconds > _auditionMaxSeconds) throw ArgumentError('that is ${seconds.round()} s of notes: at most ${_auditionMaxSeconds.round()}');
  final text = StringBuffer('---\ncaw: 1\nkind: pattern\nname: Audition\nlength: $total\n---\n');
  for (var i = 0; i < notes.length; i++) {
    text.writeln('${starts[i]} ${notes[i].pitch} ${(notes[i].beats * 4).toStringAsFixed(2)} ${notes[i].velocity}');
  }
  final module = ModuleDoc(id: 'audition-notes', name: 'Audition', source: text.toString());
  layer.clips = [ClipDoc(id: 'audition-clip', patternId: module.id, startSteps: 0, lengthSteps: total, loop: false)];
  final project = ProjectDoc(id: 'audition', name: 'Audition', bpm: _auditionBpm,
      timeSignatures: const [TimeSignature(0, 0, 4, 4)], modules: [module], layers: [layer],
      cppComponents: p.cppComponents, assets: p.assets);

  final dir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}caw-ai-audition-'
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}');
  await dir.create(recursive: true);
  try {
    final rate = host.sampleRate;
    final spec = AgentRenderSpec(startStep: 0, endStep: total.toDouble(), seconds: seconds);
    final out = await starter(host.engineJson(project), jsonEncode(spec.request(dir.path, 'audition', rate))).result;
    Object? parsed;
    try {
      parsed = out == null ? null : jsonDecode(out);
    } on FormatException {
      parsed = null;
    }
    if (parsed is! Map || parsed['ok'] != true) {
      return RenderOutcome.unavailable('The render failed: ${parsed is Map ? parsed['error'] : out ?? 'no result'}');
    }
    final files = parsed['files'];
    final path = files is List && files.isNotEmpty && files.first is Map ? (files.first as Map)['path'] : null;
    if (path is! String) return const RenderOutcome.unavailable('The render wrote no file');
    if (await File(path).length() > AgentRenderLimits.maxFileBytes) return const RenderOutcome.unavailable('The render is over the size cap');
    final stepSeconds = 60 / _auditionBpm / 4;
    final segments = [
      for (var i = 0; i < notes.length; i++)
        (from: starts[i] * stepSeconds, to: (i + 1 < notes.length ? starts[i + 1] : total) * stepSeconds,
          held: notes[i].beats * 60 / _auditionBpm, pitch: notes[i].pitch),
    ];
    final measured = await Isolate.run(() {
      final (x, r) = readMonoWav(path);
      return [for (final s in segments) measureNote(x, r, (s.from * r).round(), (s.to * r).round(), s.pitch, s.held)];
    });
    return RenderOutcome.done({
      'source': source,
      'notes': measured,
      'method': 'Rendered alone at $_auditionBpm BPM, ${_auditionGapBeats.round()} beats of silence after each note. '
          'brightness is the spectral centroid of the held sound; attack 10-90% of the peak envelope; decay to -20 dB '
          'from the peak; t60 extrapolated from the fall from -5 to -35 dB; harmonics in dB against the first.',
    });
  } finally {
    await dir.delete(recursive: true).catchError((_) => dir);
  }
}

/// A WAV file's samples as mono (the channels' mean) and its rate. Throws [FormatException] for a file it can't read.
(Float64List, int) readMonoWav(String path) {
  final bytes = File(path).readAsBytesSync();
  final b = ByteData.sublistView(bytes);
  if (bytes.length < 12 || ascii.decode(bytes.sublist(0, 4)) != 'RIFF' || ascii.decode(bytes.sublist(8, 12)) != 'WAVE') {
    throw const FormatException('not a WAV file');
  }
  int? format, channels, rate, bits, start, length;
  var o = 12;
  while (o + 8 <= bytes.length && start == null) {
    final id = ascii.decode(bytes.sublist(o, o + 4), allowInvalid: true);
    final size = b.getUint32(o + 4, Endian.little);
    if (id == 'fmt ' && o + 8 + 16 <= bytes.length) {
      format = b.getUint16(o + 8, Endian.little);
      channels = b.getUint16(o + 10, Endian.little);
      rate = b.getUint32(o + 12, Endian.little);
      bits = b.getUint16(o + 22, Endian.little);
      if (format == 0xFFFE && size >= 26) format = b.getUint16(o + 32, Endian.little);
    } else if (id == 'data') {
      start = o + 8;
      length = math.min(size, bytes.length - start);
    }
    o += 8 + size + (size & 1);
  }
  if (format == null || channels == null || channels < 1 || rate == null || rate < 1 || bits == null || start == null) {
    throw const FormatException('no format or data');
  }
  final float = format == 3 && bits == 32;
  if (!float && !(format == 1 && (bits == 16 || bits == 24 || bits == 32))) throw FormatException('unsupported WAV $format/$bits');
  final width = bits ~/ 8, frame = width * channels, frames = length! ~/ frame;
  final out = Float64List(frames);
  for (var i = 0; i < frames; i++) {
    var sum = 0.0;
    for (var c = 0; c < channels; c++) {
      final at = start + i * frame + c * width;
      sum += float
          ? b.getFloat32(at, Endian.little)
          : switch (width) {
              2 => b.getInt16(at, Endian.little) / 32768,
              3 => (b.getUint8(at) | b.getUint8(at + 1) << 8 | b.getInt8(at + 2) << 16) / 8388608,
              _ => b.getInt32(at, Endian.little) / 2147483648,
            };
    }
    out[i] = sum / channels;
  }
  return (out, rate);
}

/// One note of [x] (rate [rate]) from sample [from] to [to], played as MIDI [midi] and held [heldSeconds]: its peak,
/// attack (10% to 90% of the peak envelope), decay (from the peak to -20 dB), T60 (the fall from -5 to -35 dB below
/// the peak, extrapolated to -60), brightness (the spectral centroid of the held sound), the pitch heard (YIN's
/// difference function) and the first eight harmonics' levels against the first.
Map<String, Object?> measureNote(Float64List x, int rate, int from, int to, int midi, double heldSeconds) {
  final expected = 440 * math.pow(2, (midi - 69) / 12).toDouble();
  final base = {'pitch': midi, 'name': midiName(midi), 'expectedHz': _r1(expected)};
  to = math.min(to, x.length);
  if (to - from < rate ~/ 20) return {...base, 'silent': true};
  // The envelope: RMS in 5 ms windows.
  final w = math.max(1, rate ~/ 200);
  final env = <double>[];
  for (var i = from; i + w <= to; i += w) {
    var s = 0.0;
    for (var j = i; j < i + w; j++) {
      s += x[j] * x[j];
    }
    env.add(math.sqrt(s / w));
  }
  var peakAt = 0;
  for (var i = 1; i < env.length; i++) {
    if (env[i] > env[peakAt]) peakAt = i;
  }
  final peak = env.isEmpty ? 0.0 : env[peakAt];
  if (peak < 1e-5) return {...base, 'silent': true};
  final windowMs = w * 1000 / rate;
  final rise10 = env.indexWhere((v) => v >= peak * 0.1), rise90 = env.indexWhere((v) => v >= peak * 0.9);
  final fall20 = env.indexWhere((v) => v < peak * 0.1, peakAt);
  // T60 from a line through the envelope's dB from -5 to -35 below the peak (Schroeder's T30 method on the plain envelope).
  final ts = <double>[], ds = <double>[];
  for (var i = peakAt; i < env.length; i++) {
    final d = _db(env[i]) - _db(peak);
    if (d < -35) break;
    if (d <= -5) {
      ts.add(i * windowMs / 1000);
      ds.add(d);
    }
  }
  double? t60;
  if (ts.length >= 4 && ts.last - ts.first >= 0.05) {
    final mt = ts.reduce((p, q) => p + q) / ts.length, md = ds.reduce((p, q) => p + q) / ds.length;
    var num = 0.0, den = 0.0;
    for (var i = 0; i < ts.length; i++) {
      num += (ts[i] - mt) * (ds[i] - md);
      den += (ts[i] - mt) * (ts[i] - mt);
    }
    final slope = den == 0 ? 0.0 : num / den;
    if (slope < 0) t60 = -60 / slope;
  }
  // The held sound: a window after the attack, inside the note where it can be.
  var n = 8192;
  final settle = from + (math.max(rise90, 0) * w) + rate ~/ 50;
  while (n > 1024 && settle + n > to) {
    n >>= 1;
  }
  final s0 = math.max(from, math.min(settle, to - n));
  Map<String, Object?> spectral = const {};
  if (s0 + n <= to) {
    final re = Float64List(n), im = Float64List(n);
    for (var i = 0; i < n; i++) {
      re[i] = x[s0 + i] * (0.5 - 0.5 * math.cos(2 * math.pi * i / (n - 1)));
    }
    final frame = Float64List.sublistView(x, s0, s0 + n);
    fft(re, im);
    final mag = Float64List(n ~/ 2);
    var sm = 0.0, sfm = 0.0;
    for (var k = 1; k < n ~/ 2; k++) {
      mag[k] = math.sqrt(re[k] * re[k] + im[k] * im[k]);
      final f = k * rate / n;
      if (f < 20) continue;
      sm += mag[k];
      sfm += f * mag[k];
    }
    final f0 = _yin(frame, rate);
    final harmonics = <double>[];
    if (f0 != null) {
      double level(double f) {
        final lo = math.max(1, ((f * 0.97) * n / rate).floor()), hi = math.min(n ~/ 2 - 1, ((f * 1.03) * n / rate).ceil());
        var m = 0.0;
        for (var k = lo; k <= hi; k++) {
          m = math.max(m, mag[k]);
        }
        return m;
      }
      final first = level(f0);
      for (var h = 1; h <= 8 && h * f0 < rate / 2; h++) {
        harmonics.add(first <= 0 ? -200 : _r1(_db(level(h * f0)) - _db(first)));
      }
    }
    final measuredMidi = f0 == null ? null : 69 + 12 * math.log(f0 / 440) / math.ln2;
    spectral = {
      if (sm > 0) 'brightnessHz': (sfm / sm).round(),
      if (f0 != null) 'measuredHz': _r1(f0),
      if (measuredMidi != null) 'heard': midiName(measuredMidi.round().clamp(0, 127)),
      if (measuredMidi != null) 'centsOff': ((measuredMidi - midi) * 100).round(),
      if (harmonics.isNotEmpty) 'harmonicsDb': harmonics,
      if (f0 == null) 'pitch_note': 'no clear pitch (noise, a drum, or a chord)',
    };
  }
  return {
    ...base,
    'peakDb': _r1(_db(env.fold(0.0, (m, v) => math.max(m, v)) * math.sqrt2)),
    if (rise10 >= 0 && rise90 >= rise10) 'attackMs': ((rise90 - rise10) * windowMs).round(),
    'peakAtMs': (peakAt * windowMs).round(),
    if (fall20 > peakAt) 'decayMs': ((fall20 - peakAt) * windowMs).round() else 'decay_note': 'stays within 20 dB of its peak',
    if (t60 != null) 't60Seconds': (t60 * 100).roundToDouble() / 100,
    'heldSeconds': heldSeconds,
    ...spectral,
  };
}

/// The fundamental of [x] by YIN's cumulative mean normalised difference (de Cheveigné and Kawahara, JASA 2002),
/// 30 Hz to 2 kHz, threshold 0.15; null when nothing periodic is there.
double? _yin(Float64List x, int rate) {
  final maxLag = math.min(x.length ~/ 2, rate ~/ 30), minLag = math.max(2, rate ~/ 2000);
  if (maxLag <= minLag + 2) return null;
  final w = x.length - maxLag;
  final d = Float64List(maxLag + 1);
  for (var tau = 1; tau <= maxLag; tau++) {
    var s = 0.0;
    for (var i = 0; i < w; i++) {
      final v = x[i] - x[i + tau];
      s += v * v;
    }
    d[tau] = s;
  }
  var running = 0.0;
  final cm = Float64List(maxLag + 1)..[0] = 1;
  for (var tau = 1; tau <= maxLag; tau++) {
    running += d[tau];
    cm[tau] = running == 0 ? 1 : d[tau] * tau / running;
  }
  for (var tau = minLag; tau < maxLag; tau++) {
    if (cm[tau] < 0.15) {
      while (tau + 1 < maxLag && cm[tau + 1] < cm[tau]) {
        tau++;
      }
      final a = cm[tau - 1], b = cm[tau], c = cm[tau + 1];
      final den = a - 2 * b + c;
      final shift = den == 0 ? 0.0 : 0.5 * (a - c) / den;
      return rate / (tau + shift.clamp(-1.0, 1.0));
    }
  }
  return null;
}

// ---------------------------------------------------------------------------------------------------------------
// caw_compare

/// The baselines caw_compare keeps while the app runs, the latest 16.
final _baselines = <String, ({String project, Map<String, Object?> args, Map<String, Map<String, Object?>> values})>{};
int _baselineSeq = 0;

/// One file's numbers as caw_compare reports and compares them.
Map<String, Object?> _summary((Map<String, Object?>, double?) v) {
  final (m, lufs) = v;
  final stereo = m['stereo'] as Map?;
  return {
    'lufs': ?(lufs == null || lufs <= -70 ? null : _r1(lufs)),
    'truePeakDb': m['truePeakDb'],
    'peakDb': m['peakDb'],
    'crestDb': ?m['crestDb'],
    'correlation': ?stereo?['correlation'],
    'sideToMidDb': ?stereo?['sideToMidDb'],
    'bandsDb': ?(m['thirdOctaveBandsDb'] ?? m['octaveBandsDb']),
    if (m['focusDb'] case {'hz': final num hz, 'db': final num db}) 'focusDb': {'${hz.toDouble()}': db},
  };
}

/// [after] minus [before], key by key (bands band by band), rounded to 0.1.
Map<String, Object?> _delta(Map<String, Object?> before, Map<String, Object?> after) => {
      for (final k in after.keys)
        if (after[k] is num && before[k] is num)
          k: _r1((after[k] as num).toDouble() - (before[k] as num).toDouble())
        else if (after[k] is Map && before[k] is Map)
          k: {
            for (final b in (after[k] as Map).keys)
              if ((after[k] as Map)[b] is num && (before[k] as Map)[b] is num)
                '$b': _r1(((after[k] as Map)[b] as num).toDouble() - ((before[k] as Map)[b] as num).toDouble()),
          },
    };

/// caw_compare: `mark` measures a span (and each track with `per_track`) and keeps it; `against` measures the same
/// again and answers the deltas.
Future<RenderOutcome> runCompare(AgentMixTools tools, Map<String, Object?> a) async {
  final p = tools.host.project;
  final mark = a['mark'] == true, against = a['against'];
  if (mark == (against != null)) throw ArgumentError('give mark: true, or against: a baseline id');
  final tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
  Map<String, Object?> args;
  ({String project, Map<String, Object?> args, Map<String, Map<String, Object?>> values})? base;
  if (mark) {
    args = {for (final k in const ['start', 'end', 'length_beats', 'per_track', 'bands', 'focus_hz']) if (a[k] != null) k: a[k]};
    final bands = args['bands'], focus = args['focus_hz'];
    if (bands != null && bands != 'octave' && bands != 'third') throw ArgumentError('bands is "octave" or "third"');
    if (focus != null && (focus is! num || !focus.isFinite || focus < focusMinHz || focus > focusMaxHz)) {
      throw ArgumentError('focus_hz is a frequency from ${focusMinHz.round()} to ${focusMaxHz.round()} Hz');
    }
  } else {
    if (a.keys.any((k) => k != 'against')) throw ArgumentError('against takes the baseline\'s span: give it alone');
    base = _baselines[against];
    if (base == null) throw ArgumentError('No baseline $against (mark one first; they last while the app runs)');
    if (base.project != p.id) throw ArgumentError('Baseline $against is of another project');
    args = base.args;
  }
  final (spec, note) = tools.spanOf(args, p, tree);
  final layers = args['per_track'] == true ? [for (final l in p.layers) if (!l.isFolder) l.id].take(32).toList() : <String>[];
  final thirds = args['bands'] == 'third', focusHz = (args['focus_hz'] as num?)?.toDouble();
  final measured = await tools.measureSpan(p, spec, layers: layers, thirdOctave: thirds, focusHz: focusHz);
  final values = {for (final e in measured.entries) e.key: _summary(e.value)};
  String label(String key) {
    if (key == 'mix') return 'mix';
    final l = p.layers.where((l) => l.id == key).firstOrNull;
    return l == null ? key : '${l.name} (${nodeOfProjectId(tree, 'track', key) ?? key})';
  }
  if (mark) {
    final id = 'b${++_baselineSeq}';
    _baselines[id] = (project: p.id, args: args, values: values);
    while (_baselines.length > 16) {
      _baselines.remove(_baselines.keys.first);
    }
    return RenderOutcome.done({
      'baseline': id,
      'span': {'start': spec.startStep / 4, 'end': spec.endStep / 4, 'unit': 'beats'},
      'span_note': ?note,
      if (thirds) 'bands': 'third-octave (nominal centres, Hz)',
      if (focusHz != null) 'focus': 'focusDb: the level in a band a sixth of an octave wide around ${_r1(focusHz)} Hz',
      'measured': {for (final e in values.entries) label(e.key): e.value},
      'next': 'Make your change, then call caw_compare with {"against": "$id"}.',
    });
  }
  return RenderOutcome.done({
    'baseline': against,
    'deltas': {
      for (final e in values.entries)
        if (base!.values[e.key] != null) label(e.key): _delta(base.values[e.key]!, e.value),
    },
    'after': {for (final e in values.entries) label(e.key): e.value},
    if (thirds) 'bands': 'third-octave (nominal centres, Hz)',
    'units': 'deltas are after minus before: dB (LUFS, peaks, crest, bands, side to mid) and correlation',
  });
}

// caw_analyse's `timing`: each track's rendered onsets against its notes' written starts (swung where the notes are),
// early and late in ms, and the worst ones. Reads a rendered stem and finds, near each note start, the 1 ms frame
// where the level rises most.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// The mono samples of the WAV file at [path] (16, 24 or 32-bit PCM, or 32-bit float), and its rate.
({Float64List samples, int rate}) readWavMono(String path) {
  final bytes = File(path).readAsBytesSync();
  final b = ByteData.sublistView(bytes);
  if (bytes.length < 12 || ascii.decode(bytes.sublist(0, 4)) != 'RIFF') throw const FormatException('not a WAV file');
  int? format, channels, rate, bits;
  var at = 12;
  while (at + 8 <= bytes.length) {
    final id = ascii.decode(bytes.sublist(at, at + 4), allowInvalid: true);
    final size = b.getUint32(at + 4, Endian.little);
    final body = at + 8;
    if (id == 'fmt ') {
      format = b.getUint16(body, Endian.little);
      channels = b.getUint16(body + 2, Endian.little);
      rate = b.getUint32(body + 4, Endian.little);
      bits = b.getUint16(body + 14, Endian.little);
      if (format == 0xFFFE && size >= 26) format = b.getUint16(body + 24, Endian.little);
    } else if (id == 'data') {
      if (format == null || channels == null || channels < 1 || rate == null || bits == null) {
        throw const FormatException('no format chunk');
      }
      final width = bits ~/ 8, frameBytes = width * channels;
      final end = math.min(bytes.length, body + size);
      final frames = (end - body) ~/ frameBytes;
      final out = Float64List(frames);
      for (var f = 0; f < frames; f++) {
        var sum = 0.0;
        for (var c = 0; c < channels; c++) {
          final o = body + f * frameBytes + c * width;
          sum += format == 3
              ? b.getFloat32(o, Endian.little)
              : switch (width) {
                  2 => b.getInt16(o, Endian.little) / 32768,
                  3 => (b.getUint8(o) | b.getUint8(o + 1) << 8 | b.getInt8(o + 2) << 16) / 8388608,
                  _ => b.getInt32(o, Endian.little) / 2147483648,
                };
        }
        out[f] = sum / channels;
      }
      return (samples: out, rate: rate);
    }
    at = body + size + (size & 1);
  }
  throw const FormatException('no data chunk');
}

/// For each of [starts] (seconds into the audio, ascending), where the sound's attack is: the 1 ms frame within 70 ms
/// of it (and under half-way to its neighbours) where the level rises most over the 3 ms before, or null where
/// nothing rises there (a held note, silence). In seconds.
List<double?> attackTimes(Float64List x, int rate, List<double> starts) {
  final hop = math.max(1, rate ~/ 1000);
  final frames = x.length ~/ hop;
  final env = Float64List(frames);
  var peak = 0.0;
  for (var f = 0; f < frames; f++) {
    var s = 0.0;
    for (var i = f * hop; i < (f + 1) * hop; i++) {
      s += x[i] * x[i];
    }
    env[f] = math.sqrt(s / hop);
    peak = math.max(peak, env[f]);
  }
  final floor = peak * 0.01;  // -40 dB under the stem's loudest millisecond
  final out = <double?>[];
  for (var n = 0; n < starts.length; n++) {
    final t = starts[n];
    final before = n == 0 ? 0.07 : math.min(0.07, (t - starts[n - 1]) / 2);
    final after = n + 1 == starts.length ? 0.07 : math.min(0.07, (starts[n + 1] - t) / 2);
    final lo = math.max(0, ((t - before) * 1000).floor()), hi = math.min(frames - 1, ((t + after) * 1000).ceil());
    var best = 0.0;
    int? at;
    for (var f = lo; f <= hi; f++) {
      if (env[f] < floor) continue;
      var prev = 0.0;  // the file starts after silence
      for (var k = math.max(0, f - 3); k < f; k++) {
        prev = math.max(prev, env[k]);
      }
      final rise = env[f] / (prev + peak * 1e-4);
      if (rise > best) {
        best = rise;
        at = f;
      }
    }
    // A rise under 2x (6 dB) is a held or legato note, not an attack.
    out.add(at == null || best < 2 ? null : at * hop / rate);
  }
  return out;
}

/// One track's timing: [starts] its notes' written starts (seconds into the audio) and [labels] where each is
/// ("bar 3 beat 2.5"); the attacks found against them.
Map<String, Object?> timingReport(List<double> starts, List<String> labels, List<double?> attacks) {
  final offsets = <(int, double)>[
    for (var i = 0; i < starts.length; i++)
      if (attacks[i] case final a?) (i, (a - starts[i]) * 1000),
  ];
  if (offsets.isEmpty) return {'notes': starts.length, 'matched': 0};
  final sorted = [for (final o in offsets) o.$2]..sort();
  final median = sorted[sorted.length ~/ 2];
  double r1(double v) => (v * 10).roundToDouble() / 10;
  final worst = [...offsets]..sort((a, b) => (b.$2 - median).abs().compareTo((a.$2 - median).abs()));
  return {
    'notes': starts.length,
    'matched': offsets.length,
    'median_ms': r1(median),
    'spread_ms': r1(sorted[(sorted.length * 3) ~/ 4] - sorted[sorted.length ~/ 4]),
    'early': offsets.where((o) => o.$2 < median - 10).length,
    'late': offsets.where((o) => o.$2 > median + 10).length,
    'worst': [
      for (final o in worst.take(5))
        if ((o.$2 - median).abs() >= 5) [labels[o.$1], r1(o.$2)],
    ],
  };
}

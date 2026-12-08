// The music theory the AI connector does for the AI, so it never has to guess: note names, a key estimate from
// pitch-class weights (Krumhansl-Kessler profiles), the mode a set of pitch classes makes over a tonic, a chord
// label for sounding pitches, and reading the project's stated key ("A minor").
import 'dart:math' as math;

/// Pitch-class names as C.A.W's pattern text spells them (sharps; `formatPitch`).
const List<String> pitchClassNames = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

/// A whole MIDI note's name as the pattern text writes it: 60 is C4.
String noteName(int midi) => '${pitchClassNames[midi % 12]}${midi ~/ 12 - 1}';

/// A pitch that may be bent or microtonal: its nearest note's name, with the cents off it when over 10.
String pitchName(double pitch) {
  final n = pitch.round();
  final cents = ((pitch - n) * 100).round();
  return cents.abs() <= 10 ? noteName(n) : '${noteName(n)}${cents > 0 ? '+' : ''}${cents}c';
}

/// The Krumhansl-Kessler probe-tone profiles (Krumhansl & Kessler 1982, Psychological Review 89(4); tabulated in
/// Krumhansl 1990, "Cognitive Foundations of Musical Pitch"), tonic first, chromatic upward. [Fact] values checked
/// 2026-12-08 against two reproductions that agree (MuseScore 2.0.3 libmscore/keyfinder.cpp; the AMADS toolkit's
/// key-profile list), not against the paper itself.
const List<double> kkMajor = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88];
const List<double> kkMinor = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17];

/// A key: tonic pitch class (0 = C) and major or minor.
class MusicKey {
  const MusicKey(this.tonic, {required this.minor});
  final int tonic;
  final bool minor;

  static const _majorNames = ['C', 'D♭', 'D', 'E♭', 'E', 'F', 'F#', 'G', 'A♭', 'A', 'B♭', 'B'];
  static const _minorNames = ['C', 'C#', 'D', 'E♭', 'E', 'F', 'F#', 'G', 'G#', 'A', 'B♭', 'B'];

  String get name => '${(minor ? _minorNames : _majorNames)[tonic]} ${minor ? 'minor' : 'major'}';

  /// Reads "A minor", "Am", "F# major", "Bb", "E♭ minor", "c#m"; null for anything else.
  static MusicKey? parse(String? s) {
    if (s == null) return null;
    final m = RegExp(r'^\s*([A-Ga-g])\s*([#♯b♭]?)\s*(major|maj|minor|min|m|M)?\s*$').firstMatch(s);
    if (m == null) return null;
    var pc = const {'c': 0, 'd': 2, 'e': 4, 'f': 5, 'g': 7, 'a': 9, 'b': 11}[m[1]!.toLowerCase()]!;
    if (m[2] == '#' || m[2] == '♯') pc++;
    if (m[2] == 'b' || m[2] == '♭') pc--;
    final q = m[3];
    return MusicKey(pc % 12, minor: q == 'minor' || q == 'min' || q == 'm');
  }

  @override
  bool operator ==(Object other) => other is MusicKey && other.tonic == tonic && other.minor == minor;
  @override
  int get hashCode => Object.hash(tonic, minor);
}

/// A key estimate: the best key, its correlation with the weights, how far ahead of the next it is, and the next few.
class KeyEstimate {
  const KeyEstimate(this.key, this.correlation, this.margin, this.ranked);
  final MusicKey key;
  final double correlation, margin;
  final List<(MusicKey, double)> ranked;

  /// "high" (r ≥ 0.75 and 0.1 ahead), "medium" (r ≥ 0.6 and 0.04 ahead) or "low".
  String get confidence => correlation >= 0.75 && margin >= 0.1
      ? 'high'
      : correlation >= 0.6 && margin >= 0.04
          ? 'medium'
          : 'low';

  /// The correlation [k] reaches.
  double correlationOf(MusicKey k) => ranked.firstWhere((e) => e.$1 == k).$2;

  Map<String, Object?> toJson() => {
        'key': key.name,
        'correlation': _r(correlation),
        'confidence': confidence,
        'nextBest': [for (final e in ranked.skip(1).take(2)) {'key': e.$1.name, 'correlation': _r(e.$2)}],
      };
}

/// The key [weights] (12 pitch-class weights, C first: durations or energies) fit best, by Pearson correlation with
/// each of the 24 rotated Krumhansl-Kessler profiles; null when there is nothing to weigh.
KeyEstimate? estimateKey(List<double> weights) {
  if (weights.length != 12 || weights.every((w) => w <= 0)) return null;
  final ranked = <(MusicKey, double)>[];
  for (var t = 0; t < 12; t++) {
    for (final minor in [false, true]) {
      final p = minor ? kkMinor : kkMajor;
      ranked.add((MusicKey(t, minor: minor), _pearson(weights, [for (var i = 0; i < 12; i++) p[(i - t + 12) % 12]])));
    }
  }
  ranked.sort((a, b) => b.$2.compareTo(a.$2));
  return KeyEstimate(ranked.first.$1, ranked.first.$2, ranked.first.$2 - ranked[1].$2, ranked);
}

double _pearson(List<double> a, List<double> b) {
  final ma = a.reduce((x, y) => x + y) / a.length, mb = b.reduce((x, y) => x + y) / b.length;
  var sab = 0.0, saa = 0.0, sbb = 0.0;
  for (var i = 0; i < a.length; i++) {
    sab += (a[i] - ma) * (b[i] - mb);
    saa += (a[i] - ma) * (a[i] - ma);
    sbb += (b[i] - mb) * (b[i] - mb);
  }
  return saa == 0 || sbb == 0 ? 0 : sab / math.sqrt(saa * sbb);
}

/// The pitch classes that matter in [weights]: each at least [floor] of the strongest, strongest first.
List<int> strongPitchClasses(List<double> weights, {double floor = 0.15}) {
  final most = weights.reduce(math.max);
  if (most <= 0) return const [];
  return [for (var i = 0; i < 12; i++) if (weights[i] >= most * floor) i]..sort((a, b) => weights[b].compareTo(weights[a]));
}

const _modes = {
  'ionian (major)': [0, 2, 4, 5, 7, 9, 11],
  'dorian': [0, 2, 3, 5, 7, 9, 10],
  'phrygian': [0, 1, 3, 5, 7, 8, 10],
  'lydian': [0, 2, 4, 6, 7, 9, 11],
  'mixolydian': [0, 2, 4, 5, 7, 9, 10],
  'aeolian (natural minor)': [0, 2, 3, 5, 7, 8, 10],
  'locrian': [0, 1, 3, 5, 6, 8, 10],
  'harmonic minor': [0, 2, 3, 5, 7, 8, 11],
  'phrygian dominant': [0, 1, 4, 5, 7, 8, 10],
};

/// The scale [pcs] make over [tonic]: a mode's name when the set fits inside one with the tonic (the smallest such
/// mode first: an exact match, else the one that leaves out the fewest), else null.
String? modeOf(int tonic, Iterable<int> pcs) {
  final rel = {for (final p in pcs) (p - tonic + 12) % 12};
  if (!rel.contains(0) || rel.length < 4) return null;
  String? best;
  var bestMissing = 99;
  for (final e in _modes.entries) {
    if (!rel.every(e.value.contains)) continue;
    final missing = e.value.length - rel.length;
    if (missing < bestMissing) {
      best = e.key;
      bestMissing = missing;
    }
  }
  return best == null ? null : '${pitchClassNames[tonic]} $best';
}

const _chords = <String, List<int>>{
  '': [0, 4, 7], 'm': [0, 3, 7], 'dim': [0, 3, 6], 'aug': [0, 4, 8], 'sus2': [0, 2, 7], 'sus4': [0, 5, 7],
  '7': [0, 4, 7, 10], 'maj7': [0, 4, 7, 11], 'm7': [0, 3, 7, 10], 'm7b5': [0, 3, 6, 10], 'dim7': [0, 3, 6, 9],
  'mMaj7': [0, 3, 7, 11], '6': [0, 4, 7, 9], 'm6': [0, 3, 7, 9], 'add9': [0, 2, 4, 7], 'madd9': [0, 2, 3, 7],
  '7sus4': [0, 5, 7, 10], 'm(b9)': [0, 1, 3, 7], '(b9)': [0, 1, 4, 7], '5': [0, 7],
};

const _intervals = ['unison', 'minor 2nd', 'major 2nd', 'minor 3rd', 'major 3rd', 'perfect 4th', 'tritone',
  'perfect 5th', 'minor 6th', 'major 6th', 'minor 7th', 'major 7th'];

/// A chord label for sounding pitches (MIDI numbers, bends included; rounded to the nearest note) with [bass] the
/// lowest: "Em", "C/E", "Fmaj7", "E5", one note's name, an interval, or the pitch classes when no common chord fits.
String chordLabel(List<double> pitches) {
  if (pitches.isEmpty) return 'silence';
  final notes = [for (final p in pitches) p.round()]..sort();
  final bass = notes.first % 12;
  final pcs = {for (final n in notes) n % 12};
  if (pcs.length == 1) return pitchClassNames[bass];
  String? best;
  var bestScore = -1000000;
  for (var root = 0; root < 12; root++) {
    if (!pcs.contains(root)) continue;
    final rel = {for (final p in pcs) (p - root + 12) % 12};
    for (final e in _chords.entries) {
      final tones = e.value.toSet();
      final missing = tones.difference(rel), extra = rel.difference(tones);
      // Every tone but a fifth must sound; a missing fifth costs a little.
      if (missing.any((t) => t != 7)) continue;
      // A chord over its own root reads more simply ("E5 add F" before "Bsus4 add F/E").
      final score = tones.length * 2 - missing.length * 3 - extra.length * 4 + (root == bass ? 3 : 0);
      if (score > bestScore) {
        bestScore = score;
        // The bass names itself after the slash, so it is no "add" note too.
        final adds = [for (final x in extra) if ((root + x) % 12 != bass) pitchClassNames[(root + x) % 12]];
        final extras = adds.isEmpty ? '' : ' add ${adds.join(' ')}';
        best = '${pitchClassNames[root]}${e.key}$extras${root == bass ? '' : '/${pitchClassNames[bass]}'}';
      }
    }
  }
  if (best != null && !best.contains(' add ')) return best;  // a plain chord, or one over another bass
  if (pcs.length == 2) {
    final other = pcs.firstWhere((p) => p != bass);
    final alt = '${pitchClassNames[bass]}+${pitchClassNames[other]} (${_intervals[(other - bass + 12) % 12]})';
    return best ?? alt;
  }
  return best ?? [for (final p in {for (final n in notes) n % 12}) pitchClassNames[p]].join('-');
}

double _r(double v) => (v * 100).roundToDouble() / 100;

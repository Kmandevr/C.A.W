// Swing as a playback setting (song, track, pattern, clip): the setting, its JSON, and where notes play, as the engine places them (engine/src/swing.cpp).
import 'dart:math' as math;

/// How off-grid notes move: [auto] snaps for 1/8 swing at 50 % and more, else proportional (docs/engine.md, Swing).
enum SwingOffGrid { auto, snap, proportional }

/// One swing: [amount] 0..100 % (0 straight, 100 a full triplet feel: the off-beat lands two thirds into its pair)
/// on a 1/8 ([grid] 8: pairs of 8ths, 4 steps) or 1/16 grid ([grid] 16: pairs of 16ths, 2 steps).
class Swing {
  const Swing({this.amount = 0, this.grid = 16, this.offGrid = SwingOffGrid.auto});

  /// Straight. As a part's setting (not null), "off": the part plays straight whatever the song's swing.
  static const straight = Swing();

  final int amount;
  final int grid;
  final SwingOffGrid offGrid;

  bool get on => amount > 0;

  /// The off-grid mode in effect is snap (1/8 swing only).
  bool get snaps => grid == 8 && offGrid != SwingOffGrid.proportional && (offGrid == SwingOffGrid.snap || amount >= 50);

  Swing copyWith({int? amount, int? grid, SwingOffGrid? offGrid}) => Swing(
      amount: (amount ?? this.amount).clamp(0, 100), grid: grid ?? this.grid, offGrid: offGrid ?? this.offGrid);

  /// The project file's and the engine's "swing" field: "off" when straight.
  Object toJson() => !on
      ? 'off'
      : {'amount': amount, 'grid': grid == 8 ? '1/8' : '1/16', if (offGrid != SwingOffGrid.auto) 'offgrid': offGrid.name};

  /// A "swing" field from an untrusted file: null when absent, "follow" or not readable (the part follows).
  static Swing? fromJson(Object? j) {
    if (j == 'off') return straight;
    if (j is! Map) return null;
    final a = j['amount'];
    if (a is! num || !a.isFinite || a < 0 || a > 100 || a != a.roundToDouble()) return null;
    final grid = switch (j['grid'] ?? '1/16') { '1/8' => 8, '1/16' => 16, _ => null };
    if (grid == null) return null;
    final off = switch (j['offgrid'] ?? 'auto') {
      'snap' => SwingOffGrid.snap, 'proportional' => SwingOffGrid.proportional, 'auto' => SwingOffGrid.auto, _ => null,
    };
    if (off == null) return null;
    return Swing(amount: a.toInt(), grid: grid, offGrid: off);
  }

  /// "Straight", "56 % 1/16", "66 % 1/8".
  String get label => on ? '$amount % ${grid == 8 ? '1/8' : '1/16'}' : 'Straight';

  @override
  bool operator ==(Object other) => other is Swing && other.amount == amount && other.grid == grid && other.offGrid == offGrid;

  @override
  int get hashCode => Object.hash(amount, grid, offGrid);
}

/// The swing a part plays with: the first setting given (nearest first: clip, pattern, track, song), else straight.
Swing resolveSwing(Iterable<Swing?> nearestFirst) {
  for (final s in nearestFirst) {
    if (s != null) return s;
  }
  return Swing.straight;
}

double _pair(Swing s) => s.grid == 8 ? 4.0 : 2.0;
double _offBeat(Swing s) => (_pair(s) * (300 + s.amount)) / 600.0;

/// Where straight position [step] (steps from the pattern's start) plays: each half of a pair stretched or squeezed
/// in proportion. A pair that doesn't fit whole below [limit] (the pattern's length; 0 none) stays straight.
double swingStep(double step, Swing s, {double limit = 0}) {
  if (!s.on || !(step >= 0)) return step;
  final pair = _pair(s), half = pair * 0.5, off = _offBeat(s);
  final base = (step / pair).floorToDouble() * pair;
  if (limit > 0 && base + pair > limit) return step;
  final u = step - base;
  if (u < half) return base + u * (off / half);
  return base + off + (u - half) * ((pair - off) / half);
}

/// Where each note (start, length, pitch) plays with [s], as the engine plays it (swingPattern): snapped odd 16ths
/// under 1/8 swing keep their swung length; ends move in proportion; a note sliding into the next ([slideTo], an
/// index or -1) ends where that one starts. The result is in the notes' order.
List<({double at, double len})> swungNotes(List<({double at, double len, double pitch, int slideTo})> notes, Swing s,
    {double limit = 0}) {
  if (!s.on) return [for (final n in notes) (at: n.at, len: n.len)];
  final pair = _pair(s);
  final offBeats = <(double, double)>{};
  if (s.snaps) {
    for (final n in notes) {
      final base = (n.at / pair).floorToDouble() * pair;
      if (n.at - base == 2.0) offBeats.add((base, n.pitch));
    }
  }
  final at = <double>[], end = <double>[];
  for (final n in notes) {
    var a = swingStep(n.at, s, limit: limit);
    var snapped = false;
    if (s.snaps && n.at >= 0) {
      final base = (n.at / pair).floorToDouble() * pair;
      if (!(limit > 0 && base + pair > limit)) {
        final u = n.at - base;
        if (u == 1.0) {
          a = base + 4.0 / 3.0;
          snapped = true;
        } else if (u == 3.0 && !offBeats.contains((base, n.pitch))) {
          a = swingStep(base + 2.0, s, limit: limit);
          snapped = true;
        }
      }
    }
    at.add(a);
    final e = swingStep(n.at + n.len, s, limit: limit);
    end.add(snapped ? a + (e - swingStep(n.at, s, limit: limit)) : e);
  }
  for (var i = 0; i < notes.length; i++) {
    final to = notes[i].slideTo;
    if (to >= 0 && to < notes.length && at[to] > at[i]) end[i] = at[to];
  }
  return [for (var i = 0; i < notes.length; i++) (at: at[i], len: math.max(0.0, end[i] - at[i]))];
}

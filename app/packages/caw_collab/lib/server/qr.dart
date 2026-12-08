// A QR code encoder for short links (ISO/IEC 18004: byte mode, error correction M or L, versions 1-25, the mask
// with the lowest penalty; libraries score penalties a little differently, and any mask reads) and its terminal
// drawing in half-block characters, so caw-server can show its pairing link on a console. Pure Dart, no dependency.
import 'dart:convert';
import 'dart:typed_data';

/// The error correction level: M (about 15 % of the symbol can be lost) or L (about 7 %, more room).
enum QrEcc {
  l(1),
  m(0);

  const QrEcc(this.formatBits);

  /// The two bits the format information carries for this level.
  final int formatBits;
}

/// One block layout row: EC codewords per block, then (count, data codewords) for group 1 and group 2.
typedef _Blocks = (int ec, int n1, int d1, int n2, int d2);

const _blocksL = <_Blocks>[
  (7, 1, 19, 0, 0), (10, 1, 34, 0, 0), (15, 1, 55, 0, 0), (20, 1, 80, 0, 0), (26, 1, 108, 0, 0),
  (18, 2, 68, 0, 0), (20, 2, 78, 0, 0), (24, 2, 97, 0, 0), (30, 2, 116, 0, 0), (18, 2, 68, 2, 69),
  (20, 4, 81, 0, 0), (24, 2, 92, 2, 93), (26, 4, 107, 0, 0), (30, 3, 115, 1, 116), (22, 5, 87, 1, 88),
  (24, 5, 98, 1, 99), (28, 1, 107, 5, 108), (30, 5, 120, 1, 121), (28, 3, 113, 4, 114), (28, 3, 107, 5, 108),
  (28, 4, 116, 4, 117), (28, 2, 111, 7, 112), (30, 4, 121, 5, 122), (30, 6, 117, 4, 118), (26, 8, 106, 4, 107),
];

const _blocksM = <_Blocks>[
  (10, 1, 16, 0, 0), (16, 1, 28, 0, 0), (26, 1, 44, 0, 0), (18, 2, 32, 0, 0), (24, 2, 43, 0, 0),
  (16, 4, 27, 0, 0), (18, 4, 31, 0, 0), (22, 2, 38, 2, 39), (22, 3, 36, 2, 37), (26, 4, 43, 1, 44),
  (30, 1, 50, 4, 51), (22, 6, 36, 2, 37), (22, 8, 37, 1, 38), (24, 4, 40, 5, 41), (24, 5, 41, 5, 42),
  (28, 7, 45, 3, 46), (28, 10, 46, 1, 47), (26, 9, 43, 4, 44), (26, 3, 44, 11, 45), (26, 3, 41, 13, 42),
  (26, 17, 42, 0, 0), (28, 17, 46, 0, 0), (28, 4, 47, 14, 48), (28, 6, 45, 14, 46), (28, 8, 47, 13, 48),
];

const _alignment = <List<int>>[
  [], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34], [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50],
  [6, 30, 54], [6, 32, 58], [6, 34, 62], [6, 26, 46, 66], [6, 26, 48, 70], [6, 26, 50, 74], [6, 30, 54, 78],
  [6, 30, 56, 82], [6, 30, 58, 86], [6, 34, 62, 90], [6, 28, 50, 72, 94], [6, 26, 50, 74, 98],
  [6, 30, 54, 78, 102], [6, 28, 54, 80, 106], [6, 32, 58, 84, 110],
];

/// A finished QR symbol: [size] x [size] modules, dark where [dark] is true.
class QrCode {
  QrCode._(this.version, this.ecc, this.mask, this.size, this._modules);

  /// The highest version this encoder makes.
  static const maxVersion = 25;

  final int version;
  final QrEcc ecc;
  final int mask;
  final int size;
  final Uint8List _modules;

  bool dark(int x, int y) => _modules[y * size + x] == 1;

  /// The smallest symbol holding [text] as UTF-8 bytes at [ecc] (or, when it doesn't fit at version 25, at L);
  /// [mask] forces one mask pattern (0-7) instead of the lowest-penalty one. Throws [ArgumentError] when the text
  /// fits no version up to [maxVersion].
  factory QrCode.encode(String text, {QrEcc ecc = QrEcc.m, int? mask}) {
    final data = utf8.encode(text);
    for (final level in ecc == QrEcc.m ? const [QrEcc.m, QrEcc.l] : const [QrEcc.l]) {
      for (var v = 1; v <= maxVersion; v++) {
        if (_capacityBits(v, level) >= 4 + _countBits(v) + data.length * 8) return _make(data, v, level, mask);
      }
    }
    throw ArgumentError('the text is too long for a version $maxVersion QR code');
  }

  static _Blocks _table(int v, QrEcc ecc) => (ecc == QrEcc.l ? _blocksL : _blocksM)[v - 1];
  static int _countBits(int v) => v < 10 ? 8 : 16;
  static int _capacityBits(int v, QrEcc ecc) {
    final b = _table(v, ecc);
    return (b.$2 * b.$3 + b.$4 * b.$5) * 8;
  }

  static QrCode _make(List<int> data, int v, QrEcc ecc, int? forcedMask) {
    // The data bit stream: mode, count, bytes, terminator, padding to a byte, then the pad codewords.
    final capacity = _capacityBits(v, ecc);
    final bits = <int>[];
    void put(int value, int n) {
      for (var i = n - 1; i >= 0; i--) {
        bits.add((value >> i) & 1);
      }
    }

    put(4, 4);
    put(data.length, _countBits(v));
    for (final b in data) {
      put(b, 8);
    }
    put(0, capacity - bits.length < 4 ? capacity - bits.length : 4);
    while (bits.length % 8 != 0) {
      bits.add(0);
    }
    final codewords = <int>[for (var i = 0; i < bits.length; i += 8) bits.sublist(i, i + 8).fold(0, (a, b) => a << 1 | b)];
    for (var pad = 0xEC; codewords.length < capacity ~/ 8; pad ^= 0xEC ^ 0x11) {
      codewords.add(pad);
    }

    // Split into blocks, add each block's Reed-Solomon codewords, and interleave.
    final t = _table(v, ecc);
    final blocks = <List<int>>[];
    var at = 0;
    for (var i = 0; i < t.$2 + t.$4; i++) {
      final n = i < t.$2 ? t.$3 : t.$5;
      blocks.add(codewords.sublist(at, at + n));
      at += n;
    }
    final gen = _generator(t.$1);
    final ecBlocks = [for (final b in blocks) _remainder(b, gen)];
    final out = <int>[];
    final longest = t.$4 > 0 ? t.$5 : t.$3;
    for (var i = 0; i < longest; i++) {
      for (final b in blocks) {
        if (i < b.length) out.add(b[i]);
      }
    }
    for (var i = 0; i < t.$1; i++) {
      for (final b in ecBlocks) {
        out.add(b[i]);
      }
    }

    final size = v * 4 + 17;
    final base = _Grid(size);
    base.functionPatterns(v);
    base.placeData(out);
    if (forcedMask != null) {
      if (forcedMask < 0 || forcedMask > 7) throw ArgumentError('a mask is 0-7');
      final g = base.masked(forcedMask, ecc, v);
      return QrCode._(v, ecc, forcedMask, size, g.cells);
    }
    _Grid? best;
    var bestMask = 0, bestScore = 1 << 62;
    for (var m = 0; m < 8; m++) {
      final g = base.masked(m, ecc, v);
      final score = g.penalty();
      if (score < bestScore) {
        best = g;
        bestScore = score;
        bestMask = m;
      }
    }
    return QrCode._(v, ecc, bestMask, size, best!.cells);
  }

  // GF(256) with the QR polynomial x^8 + x^4 + x^3 + x^2 + 1.
  static final _exp = Uint8List(512), _log = Uint8List(256);
  static bool _gfReady = false;
  static void _gf() {
    if (_gfReady) return;
    var x = 1;
    for (var i = 0; i < 255; i++) {
      _exp[i] = x;
      _log[x] = i;
      x <<= 1;
      if (x & 0x100 != 0) x ^= 0x11D;
    }
    for (var i = 255; i < 512; i++) {
      _exp[i] = _exp[i - 255];
    }
    _gfReady = true;
  }

  static int _mul(int a, int b) => a == 0 || b == 0 ? 0 : _exp[_log[a] + _log[b]];

  /// The generator polynomial of [degree], highest coefficient first (that one is 1 and left out).
  static List<int> _generator(int degree) {
    _gf();
    var g = <int>[1];
    for (var i = 0; i < degree; i++) {
      final next = List<int>.filled(g.length + 1, 0);
      for (var j = 0; j < g.length; j++) {
        next[j] ^= g[j];
        next[j + 1] ^= _mul(g[j], _exp[i]);
      }
      g = next;
    }
    return g.sublist(1);
  }

  static List<int> _remainder(List<int> data, List<int> gen) {
    final r = List<int>.filled(gen.length, 0, growable: true);
    for (final b in data) {
      final factor = b ^ r[0];
      r.removeAt(0);
      r.add(0);
      for (var i = 0; i < gen.length; i++) {
        r[i] ^= _mul(gen[i], factor);
      }
    }
    return r;
  }

  /// The symbol as text for a terminal, two module rows per line in half-block characters, with a [quiet] zone.
  /// [lightOnDark] (the default) draws the light modules, for the usual light text on a dark background; false
  /// draws the dark ones, for dark text on a light background.
  String toTerminal({bool lightOnDark = true, int quiet = 2}) {
    final n = size + quiet * 2;
    bool on(int x, int y) {
      final inside = x >= quiet && y >= quiet && x < quiet + size && y < quiet + size;
      final isDark = inside && dark(x - quiet, y - quiet);
      return lightOnDark ? !isDark : isDark;
    }

    final b = StringBuffer();
    for (var y = 0; y < n; y += 2) {
      for (var x = 0; x < n; x++) {
        final top = on(x, y), bottom = y + 1 < n && on(x, y + 1);
        b.write(top ? (bottom ? '█' : '▀') : (bottom ? '▄' : ' '));
      }
      b.writeln();
    }
    return b.toString();
  }
}

class _Grid {
  _Grid(this.size)
      : cells = Uint8List(size * size),
        reserved = Uint8List(size * size);
  _Grid._copy(_Grid o)
      : size = o.size,
        cells = Uint8List.fromList(o.cells),
        reserved = o.reserved;

  final int size;
  final Uint8List cells;
  final Uint8List reserved;

  void _set(int x, int y, bool dark) {
    cells[y * size + x] = dark ? 1 : 0;
    reserved[y * size + x] = 1;
  }

  void functionPatterns(int v) {
    for (final (cx, cy) in [(3, 3), (size - 4, 3), (3, size - 4)]) {
      for (var dy = -4; dy <= 4; dy++) {
        for (var dx = -4; dx <= 4; dx++) {
          final x = cx + dx, y = cy + dy;
          if (x < 0 || y < 0 || x >= size || y >= size) continue;
          final d = dx.abs() > dy.abs() ? dx.abs() : dy.abs();
          _set(x, y, d != 2 && d != 4);
        }
      }
    }
    for (var i = 8; i < size - 8; i++) {
      _set(i, 6, i.isEven);
      _set(6, i, i.isEven);
    }
    final pos = _alignment[v - 1];
    for (final ay in pos) {
      for (final ax in pos) {
        final corner = (ax == 6 && ay == 6) || (ax == 6 && ay == pos.last) || (ax == pos.last && ay == 6);
        if (corner) continue;
        for (var dy = -2; dy <= 2; dy++) {
          for (var dx = -2; dx <= 2; dx++) {
            final d = dx.abs() > dy.abs() ? dx.abs() : dy.abs();
            _set(ax + dx, ay + dy, d != 1);
          }
        }
      }
    }
    // Format (written per mask later) and version areas are reserved now; the dark module is fixed.
    for (var i = 0; i < 9; i++) {
      reserved[8 * size + i] = 1;
      reserved[i * size + 8] = 1;
    }
    for (var i = 0; i < 8; i++) {
      reserved[8 * size + size - 1 - i] = 1;
      reserved[(size - 1 - i) * size + 8] = 1;
    }
    _set(8, size - 8, true);
    if (v >= 7) {
      final bits = _versionBits(v);
      for (var i = 0; i < 18; i++) {
        final dark = (bits >> i) & 1 == 1;
        final a = size - 11 + i % 3, b = i ~/ 3;
        _set(a, b, dark);
        _set(b, a, dark);
      }
    }
  }

  void placeData(List<int> codewords) {
    var bit = 0;
    final total = codewords.length * 8;
    var upward = true;
    for (var right = size - 1; right >= 1; right -= 2) {
      if (right == 6) right = 5;
      for (var i = 0; i < size; i++) {
        final y = upward ? size - 1 - i : i;
        for (var j = 0; j < 2; j++) {
          final x = right - j;
          if (reserved[y * size + x] == 1) continue;
          final dark = bit < total && (codewords[bit >> 3] >> (7 - (bit & 7))) & 1 == 1;
          cells[y * size + x] = dark ? 1 : 0;
          bit++;
        }
      }
      upward = !upward;
    }
  }

  static bool _maskBit(int m, int x, int y) => switch (m) {
        0 => (x + y) % 2 == 0,
        1 => y % 2 == 0,
        2 => x % 3 == 0,
        3 => (x + y) % 3 == 0,
        4 => (y ~/ 2 + x ~/ 3) % 2 == 0,
        5 => (x * y) % 2 + (x * y) % 3 == 0,
        6 => ((x * y) % 2 + (x * y) % 3) % 2 == 0,
        _ => ((x + y) % 2 + (x * y) % 3) % 2 == 0,
      };

  _Grid masked(int m, QrEcc ecc, int v) {
    final g = _Grid._copy(this);
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        if (reserved[y * size + x] == 0 && _maskBit(m, x, y)) g.cells[y * size + x] ^= 1;
      }
    }
    final f = _formatBits(ecc.formatBits << 3 | m);
    void put(int x, int y, int i) => g.cells[y * size + x] = (f >> i) & 1;
    for (var i = 0; i < 6; i++) {
      put(8, i, i);
    }
    put(8, 7, 6);
    put(8, 8, 7);
    put(7, 8, 8);
    for (var i = 9; i < 15; i++) {
      put(14 - i, 8, i);
    }
    for (var i = 0; i < 8; i++) {
      put(size - 1 - i, 8, i);
    }
    for (var i = 8; i < 15; i++) {
      put(8, size - 15 + i, i);
    }
    g.cells[(size - 8) * size + 8] = 1;
    return g;
  }

  static int _formatBits(int data) {
    var r = data << 10;
    for (var i = 14; i >= 10; i--) {
      if ((r >> i) & 1 == 1) r ^= 0x537 << (i - 10);
    }
    return ((data << 10) | r) ^ 0x5412;
  }

  static int _versionBits(int v) {
    var r = v << 12;
    for (var i = 17; i >= 12; i--) {
      if ((r >> i) & 1 == 1) r ^= 0x1F25 << (i - 12);
    }
    return (v << 12) | r;
  }

  /// ISO/IEC 18004's four penalty rules: runs, 2x2 blocks, finder-like patterns and the dark proportion.
  int penalty() {
    var score = 0;
    bool at(int x, int y) => cells[y * size + x] == 1;
    for (var pass = 0; pass < 2; pass++) {
      for (var a = 0; a < size; a++) {
        var run = 1;
        for (var b = 1; b < size; b++) {
          final same = pass == 0 ? at(b, a) == at(b - 1, a) : at(a, b) == at(a, b - 1);
          if (same) {
            run++;
          } else {
            if (run >= 5) score += run - 2;
            run = 1;
          }
        }
        if (run >= 5) score += run - 2;
      }
    }
    for (var y = 0; y < size - 1; y++) {
      for (var x = 0; x < size - 1; x++) {
        final c = at(x, y);
        if (c == at(x + 1, y) && c == at(x, y + 1) && c == at(x + 1, y + 1)) score += 3;
      }
    }
    const p1 = [true, false, true, true, true, false, true, false, false, false, false];
    const p2 = [false, false, false, false, true, false, true, true, true, false, true];
    for (var y = 0; y < size; y++) {
      for (var x = 0; x <= size - 11; x++) {
        var h1 = true, h2 = true, v1 = true, v2 = true;
        for (var k = 0; k < 11; k++) {
          final h = at(x + k, y), v = at(y, x + k);
          if (h != p1[k]) h1 = false;
          if (h != p2[k]) h2 = false;
          if (v != p1[k]) v1 = false;
          if (v != p2[k]) v2 = false;
        }
        if (h1) score += 40;
        if (h2) score += 40;
        if (v1) score += 40;
        if (v2) score += 40;
      }
    }
    var dark = 0;
    for (final c in cells) {
      dark += c;
    }
    final percent = dark * 100 ~/ cells.length;
    final prev = percent - percent % 5, next = prev + 5;
    final a = (prev - 50).abs() ~/ 5, b = (next - 50).abs() ~/ 5;
    score += (a < b ? a : b) * 10;
    return score;
  }
}

// A line diff of native source for the approval prompt, and a check for characters that make source read differently
// from what it does (bidirectional controls, zero-width characters): the user approves exactly what will be built.

/// [before] to [after] as unified-diff lines (`  ` same, `- ` removed, `+ ` added), every line of both kept: native
/// source is never cut short. Past [maxCells] of comparison work it is every old line removed, then every new one.
List<String> lineDiff(String? before, String? after, {int maxCells = 4000000}) {
  final a = before == null ? const <String>[] : before.split('\n');
  final b = after == null ? const <String>[] : after.split('\n');
  if (a.length * b.length > maxCells) return [for (final l in a) '- $l', for (final l in b) '+ $l'];
  // Longest common subsequence, then walk it.
  final n = a.length, m = b.length;
  final lcs = List.generate(n + 1, (_) => List<int>.filled(m + 1, 0));
  for (var i = n - 1; i >= 0; i--) {
    for (var j = m - 1; j >= 0; j--) {
      lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : (lcs[i + 1][j] >= lcs[i][j + 1] ? lcs[i + 1][j] : lcs[i][j + 1]);
    }
  }
  final out = <String>[];
  var i = 0, j = 0;
  while (i < n && j < m) {
    if (a[i] == b[j]) {
      out.add('  ${a[i]}');
      i++;
      j++;
    } else if (lcs[i + 1][j] >= lcs[i][j + 1]) {
      out.add('- ${a[i++]}');
    } else {
      out.add('+ ${b[j++]}');
    }
  }
  while (i < n) {
    out.add('- ${a[i++]}');
  }
  while (j < m) {
    out.add('+ ${b[j++]}');
  }
  return out;
}

/// Whether [source] holds a character that can hide what code does: a bidirectional control, a zero-width
/// character, or a control character other than tab, line feed and carriage return.
bool hasHiddenCharacters(String source) {
  for (final r in source.runes) {
    if (r == 0x09 || r == 0x0a || r == 0x0d) continue;
    if (r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || (r >= 0x200b && r <= 0x200f) ||
        (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) || r == 0xfeff) {
      return true;
    }
  }
  return false;
}

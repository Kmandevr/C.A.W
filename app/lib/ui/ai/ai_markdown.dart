// A small markdown subset for the AI's notes (owner, 2026-12-08), with no new dependency: headings, paragraphs
// (single line breaks kept), bulleted and numbered lists, fenced code, small tables (a chord chart), and inline bold,
// italics and code. Anything else shows as plain text; nothing is a link or loads anything.
import 'package:flutter/material.dart';

import '../theme.dart';
import '../tokens.dart';

/// One block of a note.
sealed class MdBlock {
  const MdBlock();
}

class MdHeading extends MdBlock {
  const MdHeading(this.text);
  final String text;
}

class MdParagraph extends MdBlock {
  const MdParagraph(this.text);
  final String text;
}

class MdList extends MdBlock {
  const MdList(this.items, {required this.ordered});
  final List<String> items;
  final bool ordered;
}

class MdCode extends MdBlock {
  const MdCode(this.text);
  final String text;
}

class MdTable extends MdBlock {
  const MdTable(this.rows, {this.header = false});
  final List<List<String>> rows;

  /// Whether the first row is a header (the source had a `|---|` line under it).
  final bool header;
}

/// The tables the panel draws at most this wide and long; more columns or rows show as code.
const int mdMaxTableColumns = 8;
const int mdMaxTableRows = 24;

final _bullet = RegExp(r'^\s*[-*+]\s+(.*)$');
final _numbered = RegExp(r'^\s*\d{1,3}[.)]\s+(.*)$');
final _heading = RegExp(r'^\s*#{1,6}\s+(.*)$');
final _tableRule = RegExp(r'^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$');

List<String> _cells(String line) {
  var t = line.trim();
  if (t.startsWith('|')) t = t.substring(1);
  if (t.endsWith('|')) t = t.substring(0, t.length - 1);
  return [for (final c in t.split('|')) c.trim()];
}

/// [source] as blocks.
List<MdBlock> parseMarkdown(String source) {
  final lines = source.replaceAll('\r\n', '\n').split('\n');
  final out = <MdBlock>[];
  final para = <String>[];
  void flush() {
    if (para.isNotEmpty) out.add(MdParagraph(para.join('\n')));
    para.clear();
  }

  var i = 0;
  while (i < lines.length) {
    final line = lines[i];
    if (line.trimLeft().startsWith('```')) {
      flush();
      final code = <String>[];
      i++;
      while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
        code.add(lines[i++]);
      }
      i++; // the closing fence (or the end)
      out.add(MdCode(code.join('\n')));
      continue;
    }
    if (line.trim().isEmpty) {
      flush();
      i++;
      continue;
    }
    if (_heading.firstMatch(line) case final m?) {
      flush();
      out.add(MdHeading(m.group(1)!.trim()));
      i++;
      continue;
    }
    if (line.trimLeft().startsWith('|')) {
      flush();
      final rows = <List<String>>[];
      var header = false;
      final raw = <String>[];
      while (i < lines.length && lines[i].trimLeft().startsWith('|')) {
        raw.add(lines[i]);
        if (_tableRule.hasMatch(lines[i])) {
          if (rows.length == 1) header = true;
        } else {
          rows.add(_cells(lines[i]));
        }
        i++;
      }
      final cols = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
      if (cols > mdMaxTableColumns || rows.length > mdMaxTableRows) {
        out.add(MdCode(raw.join('\n')));
      } else {
        out.add(MdTable([for (final r in rows) [...r, for (var k = r.length; k < cols; k++) '']], header: header));
      }
      continue;
    }
    final b = _bullet.firstMatch(line), n = _numbered.firstMatch(line);
    if (b != null || n != null) {
      flush();
      final ordered = b == null;
      final items = <String>[];
      while (i < lines.length) {
        final m = (ordered ? _numbered : _bullet).firstMatch(lines[i]);
        if (m != null) {
          items.add(m.group(1)!.trim());
        } else if (items.isNotEmpty && lines[i].startsWith('  ') && lines[i].trim().isNotEmpty) {
          items[items.length - 1] = '${items.last} ${lines[i].trim()}';
        } else {
          break;
        }
        i++;
      }
      out.add(MdList(items, ordered: ordered));
      continue;
    }
    para.add(line.trim());
    i++;
  }
  flush();
  return out;
}

/// [text]'s inline marks as spans on [base]: `**bold**`, `__bold__`, `*italics*`, `_italics_` and `` `code` ``.
List<InlineSpan> parseInline(String text, TextStyle base) {
  final out = <InlineSpan>[];
  final plain = StringBuffer();
  void flush() {
    if (plain.isNotEmpty) out.add(TextSpan(text: plain.toString()));
    plain.clear();
  }

  var i = 0;
  bool wordChar(int at) => at >= 0 && at < text.length && RegExp(r'[A-Za-z0-9]').hasMatch(text[at]);
  while (i < text.length) {
    final ch = text[i];
    if (ch == '`') {
      final end = text.indexOf('`', i + 1);
      if (end > i + 1) {
        flush();
        out.add(TextSpan(text: text.substring(i + 1, end), style: TypeScale.number(size: base.fontSize ?? TypeScale.body, color: Neon.green)));
        i = end + 1;
        continue;
      }
    }
    if ((ch == '*' || ch == '_') && i + 1 < text.length && text[i + 1] == ch) {
      final mark = '$ch$ch';
      final end = text.indexOf(mark, i + 2);
      if (end > i + 2) {
        flush();
        out.add(TextSpan(
            children: parseInline(text.substring(i + 2, end), base), style: const TextStyle(fontWeight: FontWeight.w700)));
        i = end + 2;
        continue;
      }
    }
    // A single * or _ opens italics only at a word's start (so "snake_case" and "2*3" stay as they are).
    if ((ch == '*' || ch == '_') && !wordChar(i - 1) && i + 1 < text.length && text[i + 1] != ' ') {
      var end = text.indexOf(ch, i + 1);
      while (end > 0 && (wordChar(end + 1) || text[end - 1] == ' ')) {
        end = text.indexOf(ch, end + 1);
      }
      if (end > i + 1) {
        flush();
        out.add(TextSpan(
            children: parseInline(text.substring(i + 1, end), base), style: const TextStyle(fontStyle: FontStyle.italic)));
        i = end + 1;
        continue;
      }
    }
    plain.write(ch);
    i++;
  }
  flush();
  return out;
}

/// A note's markdown, drawn in the app's type.
class AiMarkdown extends StatelessWidget {
  const AiMarkdown(this.source, {super.key, this.color});
  final String source;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final base = TextStyle(fontSize: TypeScale.body, color: color ?? Neon.text, height: 1.35);
    Widget rich(String t, [TextStyle? s]) => Text.rich(TextSpan(style: s ?? base, children: parseInline(t, s ?? base)));
    final blocks = parseMarkdown(source);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, b) in blocks.indexed)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : Space.xs),
            child: switch (b) {
              MdHeading(:final text) => rich(text, base.copyWith(fontWeight: FontWeight.w700)),
              MdParagraph(:final text) => rich(text),
              MdList(:final items, :final ordered) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (n, item) in items.indexed)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: ordered ? 22 : 14,
                          child: Text(ordered ? '${n + 1}.' : '•', style: base.copyWith(color: Neon.dim)),
                        ),
                        Expanded(child: rich(item)),
                      ],
                    ),
                ],
              ),
              MdCode(:final text) => Container(
                padding: const EdgeInsets.all(Space.s),
                color: Neon.bg.withValues(alpha: 0.5),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Text(text, style: TypeScale.number(size: TypeScale.caption, color: Neon.text)),
                ),
              ),
              final MdTable t => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Table(
                  defaultColumnWidth: const IntrinsicColumnWidth(),
                  border: TableBorder.all(color: Neon.line),
                  children: [
                    for (final (r, row) in t.rows.indexed)
                      TableRow(
                        decoration: r == 0 && t.header ? BoxDecoration(color: Neon.bg.withValues(alpha: 0.5)) : null,
                        children: [
                          for (final cell in row)
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: Space.s, vertical: 3),
                              child: rich(cell, r == 0 && t.header ? base.copyWith(fontWeight: FontWeight.w700) : base),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            },
          ),
      ],
    );
  }
}

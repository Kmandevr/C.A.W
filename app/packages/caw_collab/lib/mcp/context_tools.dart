// The AI context (owner, 2026-12-08): the music guide every AI shares, and the user's own context kept on the device
// (persona, about me and context files the user writes; the user notes the AI writes): the store's interface, its
// limits, markdown sections, and the tools caw_music_guide, caw_context_files and caw_set_user_notes. The app keeps
// the files (lib/model/ai/ai_context_store.dart); caw-server has none.
import 'messages.dart';
import 'music_guide.dart';
import 'permissions.dart';
import 'tools.dart';

/// What a context file is.
enum ContextKind {
  /// Who the user is, in their words; the AI only reads it.
  aboutMe('about_me', 'about-me.md', 'About me'),

  /// How the user wants the AI to behave; the AI only reads it.
  persona('persona', 'persona.md', 'Persona'),

  /// What the AI learnt about the user's taste and way of working: the AI writes it, the user can edit it.
  userNotes('user_notes', 'notes.md', 'Your AI notes'),

  /// A file the user added (files/); the AI only reads it.
  file('file', null, 'Context file');

  const ContextKind(this.wire, this.fixedName, this.title);
  final String wire;

  /// The file's name for the three single files; null for the user's files.
  final String? fixedName;
  final String title;

  /// The most UTF-8 bytes a file of this kind keeps.
  int get maxBytes => switch (this) {
        ContextKind.userNotes => ContextLimits.notesBytes,
        ContextKind.file => ContextLimits.fileBytes,
        _ => ContextLimits.aboutBytes,
      };
}

/// The store's limits (owner, 2026-12-08: notes about 16 KB, up to 20 files of about 32 KB, about 2 KB inlined).
abstract final class ContextLimits {
  static const notesBytes = 16 * 1024;
  static const fileBytes = 32 * 1024;
  static const aboutBytes = 8 * 1024;
  static const files = 20;

  /// The most characters of the persona and of about me that caw_context carries.
  static const inlineChars = 2000;
}

/// One file of the user's context, as listed.
class ContextEntry {
  const ContextEntry({required this.kind, required this.name, required this.bytes, required this.firstLine});
  final ContextKind kind;
  final String name;
  final int bytes;
  final String firstLine;

  Map<String, Object?> toJson() => {'kind': kind.wire, 'name': name, 'bytes': bytes, 'first_line': firstLine};
}

/// The user's context on the device. The AI reads every file and writes only the user notes.
abstract interface class AgentContextStore {
  /// About me, persona and the user notes (each listed even when empty), then the context files by name.
  Future<List<ContextEntry>> list();

  /// A file's text by its listed name (empty for a missing single file), or null when there is no such file.
  Future<String?> read(String name);

  /// Replaces the user notes with [text], already cleaned and within [ContextLimits.notesBytes].
  Future<void> writeUserNotes(String text);
}

/// What the user notes hold before anything is written (owner, 2026-12-08).
const String userNotesHeader = '# User notes\n\n'
    'What AIs learnt about how you make music, kept on this device. Every AI reads it at the start of a session; '
    'where it differs from the music guide, it wins. Edit it as you like.\n';

/// [text] cleaned like a note to the user (control, bidirectional and zero-width characters dropped).
String cleanContextText(String text) => cleanMessageText(text);

/// Whether [name] is a context file's name: 1-64 letters, digits, spaces, dots, dashes or underscores, ending .md or
/// .txt, not starting with a dot, and not one of the single files' names.
bool validContextFileName(String name) =>
    name.length <= 64 &&
    RegExp(r'^[A-Za-z0-9_\- ][A-Za-z0-9_\-. ]*\.(md|txt)$').hasMatch(name) &&
    !ContextKind.values.any((k) => k.fixedName == name);

/// The first non-empty line of [text] without leading #'s, at most 80 characters.
String firstLineOf(String text) {
  for (final l in text.split('\n')) {
    final t = l.replaceFirst(RegExp(r'^#+\s*'), '').trim();
    if (t.isNotEmpty) return t.length > 80 ? '${t.substring(0, 80)}…' : t;
  }
  return '';
}

/// One `## ` section of a markdown text: its heading's words and its text, heading line included.
typedef MarkdownSection = ({String heading, String text});

/// [text]'s parts: what comes before the first `## ` heading (heading ''), then each `## ` section.
List<MarkdownSection> markdownSections(String text) {
  final out = <MarkdownSection>[];
  var heading = '';
  final b = StringBuffer();
  void flush() {
    out.add((heading: heading, text: b.toString().trimRight()));
    b.clear();
  }

  for (final line in text.split('\n')) {
    if (line.startsWith('## ')) {
      flush();
      heading = line.substring(3).trim();
    }
    b.writeln(line);
  }
  flush();
  return out;
}

/// The section of [text] that [section] names: "0".."9" for a numbered heading ("## 6. Working..."), else the
/// heading equal to it, else the first containing it (case ignored); null when none does.
MarkdownSection? findSection(String text, String section) {
  final want = section.trim().toLowerCase();
  if (want.isEmpty) return null;
  final parts = markdownSections(text).where((s) => s.heading.isNotEmpty).toList();
  for (final s in parts) {
    if (RegExp(r'^(\d+)\.').firstMatch(s.heading)?.group(1) == want) return s;
  }
  for (final s in parts) {
    if (s.heading.toLowerCase() == want) return s;
  }
  for (final s in parts) {
    if (s.heading.toLowerCase().contains(want)) return s;
  }
  return null;
}

/// [doc] with its `## [heading]` section's body set to [body] (added at the end when there is none; removed when
/// [body] is empty). Headings match ignoring case.
String setSection(String doc, String heading, String body) {
  final parts = markdownSections(doc);
  final i = parts.indexWhere((s) => s.heading.toLowerCase() == heading.toLowerCase());
  final b = body.trim();
  final fresh = '## $heading\n\n$b';
  if (i < 0) {
    if (b.isEmpty) return doc;
    return '${doc.trimRight()}\n\n$fresh\n';
  }
  final kept = [
    for (var j = 0; j < parts.length; j++)
      if (j != i) parts[j].text else if (b.isNotEmpty) fresh,
  ].where((t) => t.isNotEmpty);
  return '${kept.join('\n\n')}\n';
}

/// The context tools, with their permission category (null: never asks).
const List<(McpTool, AgentCategory?)> contextToolDefs = [
  (McpTool(name: 'caw_music_guide', title: 'Music guide', description: 'The music guide every AI shares: getting past '
      'a decent song, composition, arrangement, mixing, mastering, the usual mistakes, working in C.A.W and the user '
      'notes. Read it before you compose or mix; section re-reads one part ("0" to "7", or a word of its heading).',
      inputSchema: {
        'type': 'object',
        'properties': {
          'section': {'type': 'string', 'maxLength': 80, 'description': '"0" to "7", or a word of a heading ("mixing")'},
        },
        'additionalProperties': false,
      }, readOnly: true, idempotent: true), null),
  (McpTool(name: 'caw_context_files', title: 'User context', description: 'The user\'s context on this device. '
      'Without arguments: each file\'s kind, name, size and first line (about-me.md, persona.md, notes.md (your user '
      'notes) and the files the user added). With name: that file\'s text, or one section of it.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'name': {'type': 'string', 'maxLength': 64, 'description': 'a listed name, e.g. "persona.md"'},
          'section': {'type': 'string', 'maxLength': 80, 'description': 'with name: a ## heading, or a word of one'},
        },
        'additionalProperties': false,
      }, readOnly: true, idempotent: true), null),
  (McpTool(name: 'caw_set_user_notes', title: 'Write user notes', description: 'Writes your user notes about this '
      'person (notes.md, about 16 KB at most): section and text add or replace that ## section (empty text removes '
      'it); replace_all with text rewrites the whole notes. Applies at once and shows in C.A.W\'s activity panel. Only '
      'what the user stated or confirmed; never secrets. About me, persona and the user\'s files are theirs: read only.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'section': {'type': 'string', 'minLength': 1, 'maxLength': 80, 'description': 'a heading, e.g. "Mixing"'},
          'text': {'type': 'string', 'maxLength': 20000},
          'replace_all': {'type': 'boolean', 'description': 'text is the whole notes'},
        },
        'required': ['text'],
        'additionalProperties': false,
      }, idempotent: true), null),
];

/// Runs [name] when it is a context tool: its data, or null for another tool. Throws [ArgumentError] for bad
/// arguments and [StateError] (the message is for the AI) when it can't be done.
Future<Map<String, Object?>?> contextToolCall(String name, Map<String, Object?> a, AgentContextStore? store,
    AgentMessages messages, {required AgentIdentity agent, required String client}) async {
  switch (name) {
    case 'caw_music_guide':
      final section = a['section'];
      if (section != null && section is! String) throw ArgumentError('section must be a string');
      if (section == null) {
        return {
          'sections': [for (final s in markdownSections(cawMusicGuide)) if (s.heading.isNotEmpty) s.heading],
          'guide': cawMusicGuide,
        };
      }
      final s = findSection(cawMusicGuide, section as String);
      if (s == null) {
        throw ArgumentError('No section "$section": give "0" to "7" or a word of a heading '
            '(${[for (final s in markdownSections(cawMusicGuide)) if (s.heading.isNotEmpty) s.heading].join('; ')})');
      }
      return {'section': s.heading, 'text': s.text};
    case 'caw_context_files':
      if (store == null) throw StateError(_noStore);
      final fileName = a['name'], section = a['section'];
      if (fileName != null && fileName is! String) throw ArgumentError('name must be a string');
      if (section != null && (section is! String || fileName == null)) throw ArgumentError('section goes with name');
      final entries = await store.list();
      if (fileName == null) {
        return {
          'files': [for (final e in entries) e.toJson()],
          'next': 'Read one with {"name": ...}. Precedence: about me and persona, then the user\'s files, then your '
              'user notes, then the music guide.',
        };
      }
      final entry = entries.where((e) => e.name == fileName).firstOrNull;
      final text = entry == null ? null : await store.read(entry.name);
      if (entry == null || text == null) {
        throw ArgumentError('No context file "$fileName" (${entries.map((e) => e.name).join(', ')})');
      }
      if (section == null) return {'kind': entry.kind.wire, 'name': entry.name, 'text': text};
      final s = findSection(text, section as String);
      if (s == null) throw ArgumentError('No section "$section" in $fileName');
      return {'kind': entry.kind.wire, 'name': entry.name, 'section': s.heading, 'text': s.text};
    case 'caw_set_user_notes':
      if (store == null) throw StateError(_noStore);
      for (final k in a.keys) {
        if (!const {'section', 'text', 'replace_all'}.contains(k)) {
          throw ArgumentError('caw_set_user_notes writes only your user notes (section, text, replace_all): about me, '
              'persona and the context files are the user\'s, and you can only read them');
        }
      }
      final text = a['text'], section = a['section'], all = a['replace_all'] ?? false;
      if (text is! String) throw ArgumentError('text must be a string');
      if (all is! bool) throw ArgumentError('replace_all must be true or false');
      if (all == (section != null)) throw ArgumentError('give either section (with text) or replace_all: true');
      final body = cleanContextText(text);
      final String doc;
      final String what;
      if (all) {
        if (body.isEmpty) throw ArgumentError('text must not be empty: to clear a part, set its section to ""');
        doc = '${body.startsWith('# ') ? body : '${userNotesHeader.trimRight()}\n\n$body'}\n';
        what = 'rewrote them';
      } else {
        if (section is! String) throw ArgumentError('section must be a string');
        final heading = plainAiText(section.replaceAll('#', ''), 80).trim();
        if (heading.isEmpty) throw ArgumentError('section must have words');
        final before = await store.read(ContextKind.userNotes.fixedName!) ?? '';
        doc = setSection(before.trim().isEmpty ? userNotesHeader : before, heading, body);
        what = body.isEmpty ? 'removed "$heading"' : 'updated "$heading"';
      }
      final bytes = _utf8Length(doc);
      if (bytes > ContextLimits.notesBytes) {
        throw ArgumentError('The notes would be $bytes bytes, over ${ContextLimits.notesBytes}: shorten them '
            '(replace_all with a tighter version)');
      }
      await store.writeUserNotes(doc);
      // Shown in the activity panel, so the user sees every write (they apply without asking).
      final shown = body.isEmpty ? '' : '\n\n$body';
      messages.add(AgentMessageKind.notes, 'Your AI notes: $what.$shown', agent: agent, client: client);
      return {'saved': true, 'bytes': bytes, 'max_bytes': ContextLimits.notesBytes};
  }
  return null;
}

const _noStore = 'There is no user context here: it lives in the C.A.W app on the user\'s device';

int _utf8Length(String s) {
  var n = 0;
  for (final r in s.runes) {
    n += r < 0x80 ? 1 : r < 0x800 ? 2 : r < 0x10000 ? 3 : 4;
  }
  return n;
}

/// What caw_context carries of the user's context: the persona and about me (cut to [ContextLimits.inlineChars]),
/// the user notes' size and the other files' names; null without a store.
Future<Map<String, Object?>?> userContextBrief(AgentContextStore? store) async {
  if (store == null) return null;
  final entries = await store.list();
  Future<Object?> inline(ContextKind k) async {
    final t = (await store.read(k.fixedName!) ?? '').trim();
    if (t.isEmpty) return null;
    return t.length > ContextLimits.inlineChars
        ? '${t.substring(0, ContextLimits.inlineChars)}… (cut: caw_context_files {"name": "${k.fixedName}"} has it all)'
        : t;
  }

  final notes = entries.where((e) => e.kind == ContextKind.userNotes).firstOrNull;
  return {
    'read_first': 'Follow the persona and about me; read your user notes (caw_context_files {"name": "notes.md"}) and '
        'caw_music_guide before you compose or mix. Where they differ: about me and persona, then the user\'s files, '
        'then your user notes, then the music guide.',
    'persona': await inline(ContextKind.persona) ?? 'None: the user wrote no persona',
    'about_me': await inline(ContextKind.aboutMe) ?? 'None: the user wrote nothing about themselves',
    'user_notes_bytes': notes?.bytes ?? 0,
    'files': [for (final e in entries) if (e.kind == ContextKind.file) e.name],
  };
}

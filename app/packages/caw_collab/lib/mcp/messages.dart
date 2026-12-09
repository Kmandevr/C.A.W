// The AI's notes to the user (owner, 2026-12-08): its short plan before it works, its short reply when done, or a
// question, sent through the `caw_note` tool and shown in the app's AI activity panel. Kept in memory only, cleaned
// of control and bidirectional characters (line breaks stay, for its markdown) and cut to [AgentMessages.maxChars].
import 'dart:async';

import 'permissions.dart';
import 'tools.dart';

/// What a note is for.
enum AgentMessageKind {
  /// What the AI is about to do (chords, bars, steps), sent once before it works.
  plan('plan'),

  /// Its short answer when done.
  reply('reply'),

  /// Something only the user can answer: the app tells the user (a notification while it is in the background).
  question('question'),

  /// A write to the user notes (caw_set_user_notes): it applies without asking, so the panel shows each one.
  notes('notes');

  const AgentMessageKind(this.wire);
  final String wire;

  static AgentMessageKind? byWire(Object? w) {
    for (final k in values) {
      if (k.wire == w) return k;
    }
    return null;
  }
}

/// One note: the AI's own words (markdown), to be shown as the AI's.
class AgentMessage {
  const AgentMessage({required this.id, required this.kind, required this.text, required this.at, required this.agent,
      required this.client, this.cut = false});
  final String id;
  final AgentMessageKind kind;
  final String text;
  final DateTime at;
  final AgentIdentity agent;

  /// The client's self-reported name (display only).
  final String client;

  /// Whether the text was cut to [AgentMessages.maxChars].
  final bool cut;
}

/// The newest notes, in memory only (they are the AI's chat, not the song's history).
class AgentMessages {
  AgentMessages({this.capacity = 50, DateTime Function()? clock}) : clock = clock ?? DateTime.now;

  /// The most characters a note keeps (owner: about 1500).
  static const maxChars = 1500;

  final int capacity;
  /// The time each message carries (the connector sets its own, so messages and requests share one clock).
  DateTime Function() clock;
  final _notes = <AgentMessage>[];
  final _added = StreamController<AgentMessage>.broadcast(sync: true);
  var _next = 0;

  /// Oldest first.
  List<AgentMessage> get all => List.unmodifiable(_notes);

  /// Each note as it is added: the app's activity panel listens.
  Stream<AgentMessage> get added => _added.stream;

  /// Adds a note from [agent] through [client]; [text] is cleaned and cut. Throws [ArgumentError] for an empty one.
  AgentMessage add(AgentMessageKind kind, String text, {required AgentIdentity agent, required String client}) {
    final clean = cleanMessageText(text);
    if (clean.isEmpty) throw ArgumentError('text must not be empty');
    final cut = clean.length > maxChars;
    final n = AgentMessage(
      id: 'n${_next++}',
      kind: kind,
      text: cut ? '${clean.substring(0, maxChars).trimRight()}…' : clean,
      at: clock(),
      agent: agent,
      client: plainAiText(client, 64),
      cut: cut,
    );
    _notes.add(n);
    if (_notes.length > capacity) _notes.removeAt(0);
    _added.add(n);
    return n;
  }

  /// Forgets every note.
  void clear() => _notes.clear();
}

/// [s] with control, bidirectional and zero-width characters dropped (a tab becomes a space), line breaks kept (at
/// most two in a row), and trimmed.
String cleanMessageText(String s) {
  final out = StringBuffer();
  for (final r in s.replaceAll('\r\n', '\n').runes) {
    if (r == 0x0a) {
      out.write('\n');
      continue;
    }
    if (r == 0x09) {
      out.write(' ');
      continue;
    }
    final bad = r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || (r >= 0x200b && r <= 0x200f) ||
        (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) || r == 0xfeff;
    if (!bad) out.writeCharCode(r);
  }
  return out.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

/// The `caw_note` tool: it changes nothing in the song, so it never asks.
const McpTool cawNoteTool = McpTool(
  name: 'caw_note',
  title: 'Note to the user',
  description: 'Shows the user a short note in C.A.W\'s AI panel (markdown: bold, italics, lists, `code`, small '
      'tables such as a chord chart; at most ${AgentMessages.maxChars} characters). Send one "plan" before you work (the '
      'chords, bars or steps you will make) and one short "reply" when done; "question" when you need the user, who '
      'is then notified. Don\'t narrate each step: the app already shows every change you make.',
  inputSchema: {
    'type': 'object',
    'properties': {
      'kind': {'type': 'string', 'enum': ['plan', 'reply', 'question']},
      'text': {'type': 'string', 'minLength': 1, 'maxLength': 4000},
    },
    'required': ['kind', 'text'],
    'additionalProperties': false,
  },
  readOnly: true,
);

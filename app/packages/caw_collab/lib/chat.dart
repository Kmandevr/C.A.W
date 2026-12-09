// Text chat in a live session (owner: text only, no voice or video): the host stamps each message with the member
// it admitted, bounds and rate-limits it, fans it out and keeps the last ones in memory for joiners (ChatHub); the
// member side keeps what arrived and counts the unread (ChatLog). Like presence, chat is never stored: not in the
// log, the snapshot, the project file, the revision log or telemetry; it goes when the session ends.
import 'dart:collection';
import 'dart:math';

import 'host/messages.dart';
import 'ids.dart';
import 'limits.dart' show CollabDecodeError;
import 'presence.dart' show cleanAvatarName, maxAvatarName;

/// The longest message, in characters (Unicode code points), after trimming.
const int maxChatChars = 2000;

/// The most messages the host keeps for joiners, and a member keeps on screen.
const int maxChatHistory = 200;

/// [text] as a member sends it: line breaks made `\n`, trimmed.
String normalizeChatText(String text) => text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();

/// Why [text] (already [normalizeChatText]ed) can't be a chat message, or null when it can: empty, over
/// [maxChatChars], or holding a control character other than a line break, a lone surrogate, or a bidirectional
/// override or isolate (which could make a message read differently from what it is).
String? chatTextProblem(String text) {
  if (text.trim().isEmpty) return 'Write something first.';
  if (text != text.trim()) return 'A message is trimmed before it is sent.';
  var n = 0;
  for (final r in text.runes) {
    if (++n > maxChatChars) return 'A message is at most $maxChatChars characters.';
    if ((r < 0x20 && r != 0x0a) || (r >= 0x7f && r < 0xa0) || (r >= 0xd800 && r <= 0xdfff) || (r >= 0x202a && r <= 0x202e) ||
        (r >= 0x2066 && r <= 0x2069) || r == 0xfeff) {
      return 'A message can\'t hold control or direction characters.';
    }
  }
  return null;
}

final _chatId = RegExp(r'^[0-9a-z]{1,12}-[0-9]{1,15}$');

/// One message as the host stamped it: [id] (unique on this host: its series and a counter), the [member] the host
/// admitted (never the sender's word), the [name] its presence showed then (chosen by the member, unchecked;
/// null before it had one), the [text] and the host's clock [at] (ms since the epoch).
class ChatEntry {
  const ChatEntry({required this.id, required this.member, this.name, required this.text, required this.at});
  final String id;
  final String member;
  final String? name;
  final String text;
  final int at;

  Map<String, Object?> toJson() => {'id': id, 'member': member, if (name != null) 'name': name, 'text': text, 'at': at};

  /// An entry from untrusted JSON: every field checked, the name cleaned ([cleanAvatarName]).
  static ChatEntry fromJson(Object? v) {
    if (v is! Map || v['id'] is! String || v['member'] is! String || v['text'] is! String || v['at'] is! int) {
      throw const CollabDecodeError('a chat message is malformed');
    }
    final id = v['id'] as String, member = v['member'] as String, text = v['text'] as String, at = v['at'] as int;
    if (!_chatId.hasMatch(id) || !AuthorIds.isValid(member) || at < 0) throw const CollabDecodeError('a chat message is malformed');
    if (text.length > maxChatChars * 2 || chatTextProblem(text) != null) throw const CollabDecodeError('a chat message\'s text is malformed');
    final name = v['name'];
    if (name != null && (name is! String || name.length > maxAvatarName * 4)) throw const CollabDecodeError('a chat name is malformed');
    final clean = name == null ? null : cleanAvatarName(name as String);
    return ChatEntry(id: id, member: member, name: clean == null || clean.isEmpty ? null : clean, text: text, at: at);
  }
}

/// The host's chat bounds.
///
/// Assumption: one message a second with a burst of five, and 200 kept for joiners, are this package's own choices;
/// a person typing never reaches them, a flood does.
class ChatSettings {
  const ChatSettings({this.perSecond = 1, this.burst = 5, this.history = maxChatHistory, this.rateMemoryMs = 2 * 60 * 1000});

  /// Each member's messages per second, and how many may go at once: past it a message is refused ([ChatRefused.rate]).
  final num perSecond;
  final int burst;

  /// How many recent messages the host keeps in memory for a member who joins or comes back.
  final int history;

  /// How long a member's rate is remembered after it leaves, so reconnecting doesn't refill it.
  final int rateMemoryMs;
}

/// What a chat message gives the host core to send: the notice for everyone (the sender too: that is its echo), or
/// the refusal for the sender's connection.
class ChatOut {
  const ChatOut({this.notice, this.refused});
  final ChatNotice? notice;
  final ChatRefused? refused;
}

/// The host's chat: each message checked ([chatTextProblem]) and rate-limited per member, stamped with the member
/// the host admitted and its presence name, and the last [ChatSettings.history] kept in memory (never stored; a
/// restarted or new host starts with none). It sends nothing itself: the host core passes on what [post] returns.
class ChatHub {
  ChatHub([this.settings = const ChatSettings(), Random? random]) : series = _series(random ?? Random.secure());
  final ChatSettings settings;

  /// This hub's part of every message id, so a member that hears several hosts (a successor, a recovered host)
  /// never mistakes one host's message for another's.
  final String series;
  final _history = ListQueue<ChatEntry>();
  final _rates = <String, (double, int)>{};
  int _n = 0;

  static String _series(Random r) {
    const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
    return List.generate(8, (_) => digits[r.nextInt(36)]).join();
  }

  /// The messages kept, oldest first.
  List<ChatEntry> get history => List.unmodifiable(_history);

  /// [member]'s message (it may chat: the host core checked), named [name] as its presence shows it now.
  ChatOut post(int epoch, String member, ChatSend m, int now, {String? name}) {
    ChatOut refuse(String reason, String message) =>
        ChatOut(refused: ChatRefused(epoch: epoch, counter: m.counter, reason: reason, message: message));
    final problem = chatTextProblem(m.text);
    if (problem != null) return refuse(ChatRefused.invalid, problem);
    final r = _rates[member];
    var tokens = settings.burst.toDouble();
    if (r != null) tokens = min(tokens, r.$1 + (now - r.$2) * settings.perSecond / 1000);
    if (tokens < 1) {
      _rates[member] = (tokens, now);
      return refuse(ChatRefused.rate, 'You are sending messages too fast: wait a moment.');
    }
    _rates[member] = (tokens - 1, now);
    final e = ChatEntry(id: '$series-${++_n}', member: member, name: name, text: m.text, at: now);
    _history.addLast(e);
    while (_history.length > settings.history) {
      _history.removeFirst();
    }
    return ChatOut(notice: ChatNotice(epoch: epoch, entries: [e]));
  }

  /// The recent messages for a member who just joined or came back, or null when there are none.
  ChatNotice? snapshot(int epoch) => _history.isEmpty ? null : ChatNotice(epoch: epoch, entries: history, history: true);

  /// Forgets rates past their memory.
  void expire(int now) => _rates.removeWhere((_, r) => now - r.$2 >= settings.rateMemoryMs);

  /// Forgets every message and rate (the session ended).
  void clear() {
    _history.clear();
    _rates.clear();
  }
}

// -----------------------------------------------------------------------------------------------------------------
// The member's side

/// The session's chat as this member sees it, from the host's [ChatNotice]s (untrusted: bounded, repeats dropped),
/// in memory only. [unread] counts others' messages since [markRead].
class ChatLog {
  ChatLog({this.self, this.max = maxChatHistory});

  /// This member's own id: its messages (and its AI agents', [ownAgents]) never count as unread.
  final String? self;
  final int max;

  /// The ids of this member's AI agents in the session (their messages are this member's doing).
  bool Function(String member) ownAgents = _none;
  static bool _none(String _) => false;

  final _entries = ListQueue<ChatEntry>();
  final _ids = <String>{};
  int _unread = 0, _sent = 0;

  /// Why the host refused this member's last message, until the next one goes.
  String? problem;

  /// Called after a notice added something, or a refusal arrived.
  void Function()? onChange;

  List<ChatEntry> get entries => List.unmodifiable(_entries);
  int get unread => _unread;

  /// Takes a notice: messages not seen yet go at the end, in order; returns whether any did.
  bool apply(ChatNotice n) {
    var added = false;
    for (final e in n.entries.take(maxChatHistory)) {
      if (!_ids.add(e.id)) continue;
      _entries.addLast(e);
      added = true;
      if (e.member != self && !ownAgents(e.member)) _unread++;
    }
    while (_entries.length > max) {
      _ids.remove(_entries.removeFirst().id);
    }
    _unread = min(_unread, _entries.length);
    if (added) onChange?.call();
    return added;
  }

  /// The host's refusal of one of this member's messages.
  void refused(ChatRefused r) {
    problem = r.message;
    onChange?.call();
  }

  /// The message to send for [text] (already checked), as this member or its agent [as].
  ChatSend send(int epoch, String text, {String? as}) {
    problem = null;
    return ChatSend(epoch: epoch, counter: ++_sent, text: text, as: as);
  }

  void markRead() => _unread = 0;

  /// Forgets everything (the session ended, or this member left).
  void clear() {
    _entries.clear();
    _ids.clear();
    _unread = 0;
    problem = null;
  }
}

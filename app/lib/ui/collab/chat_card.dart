// The live session's text chat (owner: text only, fit the theme, hide no setting, stay digestible): a card in the
// session sheet with the messages, each under its sender's authenticated handle and chosen name in the host-given
// colour, the time and a 48 dp Send beside the field (Enter sends on a keyboard, Shift+Enter breaks the line). The
// chat is in memory only; the card says so when it is empty, and says when an AI member can read it.
import 'package:caw_collab/caw_collab.dart' show ChatEntry, maxChatChars;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/collab/session.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'presence_marks.dart';
import 'session_card.dart';

/// A time of day as the chat shows it, "14:05", in this device's time zone.
String chatTime(int at) {
  final t = DateTime.fromMillisecondsSinceEpoch(at).toLocal();
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

/// The session's chat. While it is on screen, messages count as read ([CollabSession.watchChat]).
class ChatCard extends StatefulWidget {
  const ChatCard({super.key, required this.session, this.time = chatTime, this.maxListHeight = 280});
  final CollabSession session;

  /// How a message's time shows (tests give a fixed one).
  final String Function(int at) time;

  /// The tallest the messages get before they scroll.
  final double maxListHeight;

  @override
  State<ChatCard> createState() => _ChatCardState();
}

class _ChatCardState extends State<ChatCard> {
  final _field = TextEditingController();
  final _focus = FocusNode(debugLabel: 'chat-field');
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.session.watchChat();
    _field.addListener(_typed);
  }

  @override
  void dispose() {
    widget.session.unwatchChat();
    _field.removeListener(_typed);
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _typed() {
    // The Send button and the count follow the text; a refusal's line goes once the user edits.
    setState(() => _error = null);
  }

  void _send() {
    final text = _field.text;
    if (text.trim().isEmpty) return;
    final why = widget.session.sendChat(text);
    if (why != null) {
      setState(() => _error = why);
      return;
    }
    _field.clear();
    _focus.requestFocus();
  }

  void _newLine() {
    final v = _field.value;
    final s = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    _field.value = v.copyWith(
        text: v.text.replaceRange(s.start, s.end, '\n'), selection: TextSelection.collapsed(offset: s.start + 1));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.session,
        builder: (context, _) {
          final s = widget.session;
          final level = Motion.of(context);
          final entries = s.chat;
          final problem = _error ?? s.chatProblem;
          final length = _field.text.runes.length;
          return SessionCard(
            key: const ValueKey('chat-card'),
            title: 'Chat',
            icon: Icons.chat_bubble_outline,
            color: Neon.violet,
            trailing: entries.isEmpty
                ? null
                : Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Text('${entries.length}', style: const TextStyle(fontSize: 11, color: Neon.dim)),
                  ),
            rows: [
              if (!s.chatAvailable)
                const CardNote('The host runs an older C.A.W without chat: ask them to update.',
                    key: ValueKey('chat-unavailable'), icon: Icons.info_outline)
              else ...[
                AnimatedSize(
                  duration: Motion.move(Motion.panel, level),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: entries.isEmpty
                      ? const CardNote(
                          'No messages yet. Chat stays in memory for this session only: it is never saved, and goes '
                          'when the session ends or you leave.',
                          key: ValueKey('chat-empty'),
                          icon: Icons.lock_clock)
                      : ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: widget.maxListHeight),
                          child: SingleChildScrollView(
                            key: const ValueKey('chat-list'),
                            reverse: true,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                              for (final e in entries) _Message(key: ValueKey('chat-${e.id}'), session: s, entry: e, time: widget.time),
                            ]),
                          ),
                        ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Expanded(
                      child: CallbackShortcuts(
                        bindings: {
                          const SingleActivator(LogicalKeyboardKey.enter): _send,
                          const SingleActivator(LogicalKeyboardKey.numpadEnter): _send,
                          const SingleActivator(LogicalKeyboardKey.enter, shift: true): _newLine,
                        },
                        child: TextField(
                          key: const ValueKey('chat-field'),
                          controller: _field,
                          focusNode: _focus,
                          minLines: 1,
                          maxLines: 4,
                          keyboardType: TextInputType.multiline,
                          textInputAction: TextInputAction.send,
                          textCapitalization: TextCapitalization.sentences,
                          inputFormatters: [LengthLimitingTextInputFormatter(maxChatChars * 2)],
                          onSubmitted: (_) => _send(),
                          // Enter sends and the field keeps the focus for the next line.
                          onEditingComplete: () {},
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: 'Message everyone',
                            counterText: length > maxChatChars - 200 ? '$length / $maxChatChars' : null,
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(Radii.m)),
                          ),
                        ),
                      ),
                    ),
                    KitIconButton(
                      key: const ValueKey('chat-send'),
                      icon: Icons.send,
                      tooltip: 'Send',
                      color: Neon.violet,
                      onPressed: _field.text.trim().isEmpty ? null : _send,
                    ),
                  ]),
                ),
                AnimatedSwitcher(
                  duration: Motion.fade(Motion.standard, level),
                  child: problem == null
                      ? const SizedBox(width: double.infinity, key: ValueKey('chat-ok'))
                      : CardNote(problem, key: const ValueKey('chat-problem'), color: Neon.pink, icon: Icons.error_outline),
                ),
                // An AI member reads the chat through its owner's connector, so what is written here leaves C.A.W.
                AnimatedSwitcher(
                  duration: Motion.fade(Motion.standard, level),
                  child: s.link.members.any((m) => m.isAgent)
                      ? const CardNote('An AI is in this session: its owner\'s AI service can read this chat.',
                          key: ValueKey('chat-ai-note'), icon: Icons.smart_toy_outlined)
                      : const SizedBox(width: double.infinity, key: ValueKey('chat-no-ai')),
                ),
              ],
            ],
          );
        },
      );
}

/// One message: the sender (its handle beside the name it chose, in its colour), the time, and the text.
class _Message extends StatelessWidget {
  const _Message({super.key, required this.session, required this.entry, required this.time});
  final CollabSession session;
  final ChatEntry entry;
  final String Function(int at) time;

  @override
  Widget build(BuildContext context) {
    final m = session.chatSender(entry);
    final level = Motion.of(context);
    final body = Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        MemberAvatar(member: m, size: 22),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Flexible(
                // As the members card shows a member: the chosen name in its colour, the authenticated handle beside it
                // (an AI by its owner's name instead).
                child: Text.rich(
                    TextSpan(children: [
                      if (m.isAgent)
                        TextSpan(text: m.label)
                      else ...[
                        if (m.name != null && m.name!.isNotEmpty) TextSpan(text: '${m.name} '),
                        TextSpan(text: m.handle, style: Neon.code(size: 11.5, color: Neon.dim).copyWith(fontWeight: FontWeight.w400)),
                        if (m.isSelf) const TextSpan(text: '  (you)', style: TextStyle(color: Neon.dim, fontWeight: FontWeight.w400)),
                      ],
                    ]),
                    key: ValueKey('chat-from-${entry.id}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: memberColor(m))),
              ),
              const SizedBox(width: 6),
              Text(time(entry.at), style: const TextStyle(fontSize: 11, color: Neon.dim)),
            ]),
            const SizedBox(height: 2),
            SelectableText(entry.text, style: const TextStyle(fontSize: 13.5, color: Neon.text)),
          ]),
        ),
      ]),
    );
    // A new message fades and rises in; one already shown keeps its place (each is keyed by its id).
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Motion.fade(Motion.standard, level),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, level == MotionLevel.full ? (1 - t) * 6 : 0), child: child),
      ),
      child: body,
    );
  }
}

/// The count of chat messages not read yet, for the session's entry points (a small badge; nothing at none).
class ChatUnreadBadge extends StatelessWidget {
  const ChatUnreadBadge({super.key, required this.count});
  final int count;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
        duration: Motion.fade(Motion.standard, Motion.of(context)),
        transitionBuilder: (c, a) => ScaleTransition(scale: a, child: FadeTransition(opacity: a, child: c)),
        child: count <= 0
            ? const SizedBox.shrink(key: ValueKey('chat-unread-none'))
            : Tooltip(
                key: const ValueKey('chat-unread'),
                message: '$count unread chat ${count == 1 ? 'message' : 'messages'}',
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(color: Neon.violet, borderRadius: BorderRadius.circular(9)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.chat_bubble, size: 10, color: Neon.bg),
                    const SizedBox(width: 3),
                    Text(count > 99 ? '99+' : '$count',
                        style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: Neon.bg)),
                  ]),
                ),
              ),
      );
}

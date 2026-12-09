// The live session's chat card (lib/ui/collab/chat_card.dart) over a fake link that echoes like the host: the empty
// state, sending with the 48 dp button and with Enter (Shift+Enter breaks the line), the sender's handle and colour,
// the unread badge on the presence strip that the open card clears, a refusal's line, an older host's note, the
// layout at 360x800 and 1280x800, and the card's golden.
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/ui/collab/chat_card.dart';
import 'package:caw/ui/collab/presence_marks.dart';
import 'package:caw/ui/collab/session_sheet.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/theme.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_session_ui_test.dart' show FakeLink, kimId, me;
import 'golden_util.dart';

/// A fake link with chat: a sent message comes straight back stamped as this member, as the host's echo would.
class ChatFakeLink extends FakeLink implements ChatLink {
  final log = ChatLog(self: me);
  int _n = 0;
  bool hostChats = true;
  String? refuseWith;

  void hear(String member, String text, {String? name, int at = 0}) {
    log.apply(ChatNotice(epoch: 1, entries: [ChatEntry(id: 'h-${++_n}', member: member, name: name, text: text, at: at)]));
    changed();
  }

  @override
  List<ChatEntry> get chat => log.entries;
  @override
  int get chatUnread => log.unread;
  @override
  void markChatRead() => log.markRead();
  @override
  bool get chatAvailable => hostChats;
  @override
  String? get chatProblem => log.problem;
  @override
  String? agentChatProblem(String agent) => log.agentProblem(agent);

  @override
  String? sendChat(String text, {String? as}) {
    final t = normalizeChatText(text);
    final why = chatTextProblem(t);
    if (why != null) return why;
    final m = log.send(1, t);
    if (refuseWith != null) {
      log.refused(ChatRefused(epoch: 1, counter: m.counter, reason: ChatRefused.rate, message: refuseWith!));
    } else {
      hear(me, t);
    }
    changed();
    return null;
  }
}

Future<void> pumpAt(WidgetTester tester, Widget child, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: Neon.theme(), home: Scaffold(body: child)));
  await tester.pumpAndSettle();
}

void main() {
  late ChatFakeLink link;
  late CollabSession session;
  setUp(() async {
    link = ChatFakeLink();
    session = CollabSession(link);
    await link.host(session.draft);
    link.members = [...link.members, SessionMember(id: kimId, name: 'Kim', grants: Role.collaborator.grants)];
  });

  for (final size in const [Size(360, 800), Size(1280, 800)]) {
    testWidgets('the sheet\'s chat at ${size.width.toInt()}x${size.height.toInt()}: empty, then a message sent and one heard',
        (tester) async {
      await pumpAt(tester, SessionSheet(session: session), size);
      await tester.scrollUntilVisible(find.byKey(const ValueKey('chat-field')), 200,
          scrollable: find.descendant(of: find.byKey(const ValueKey('session-sheet')), matching: find.byType(Scrollable)).first);
      expect(find.byKey(const ValueKey('chat-empty')), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey('chat-send'))).height, greaterThanOrEqualTo(48));
      // Nothing typed: Send is off.
      expect(tester.widget<KitIconButton>(find.byKey(const ValueKey('chat-send'))).onPressed, isNull);
      await tester.enterText(find.byKey(const ValueKey('chat-field')), 'Hello band');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chat-send')));
      await tester.pumpAndSettle();
      expect(session.chat.single.text, 'Hello band');
      expect(find.text('Hello band'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(ValueKey('chat-from-${session.chat.single.id}'))).textSpan!.toPlainText(), 'Me @0123-4567  (you)');
      expect(tester.widget<TextField>(find.byKey(const ValueKey('chat-field'))).controller!.text, isEmpty);
      link.hear(kimId, 'Hi!', name: 'Kim');
      await tester.pumpAndSettle();
      final label = tester.widget<Text>(find.byKey(ValueKey('chat-from-${session.chat.last.id}')));
      expect(label.textSpan!.toPlainText(), 'Kim @fedc-ba98');
      expect(label.style!.color, memberColor(session.chatSender(session.chat.last)));
      // On screen, nothing counts as unread.
      expect(session.chatUnread, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Enter sends from a keyboard; Shift+Enter breaks the line', (tester) async {
    await pumpAt(tester, SingleChildScrollView(child: ChatCard(session: session)), const Size(1280, 800));
    await tester.tap(find.byKey(const ValueKey('chat-field')));
    await tester.enterText(find.byKey(const ValueKey('chat-field')), 'one');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    final field = tester.widget<TextField>(find.byKey(const ValueKey('chat-field'))).controller!;
    expect(field.text, 'one\n');
    field.text = 'one\ntwo';
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(session.chat.single.text, 'one\ntwo');
    expect(field.text, isEmpty);
    // A phone keyboard's Send action sends too.
    await tester.enterText(find.byKey(const ValueKey('chat-field')), 'from a phone');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();
    expect(session.chat.last.text, 'from a phone');
  });

  testWidgets('a message heard while the chat is shut shows on the presence strip\'s badge; opening the chat clears it',
      (tester) async {
    await pumpAt(tester, PresenceStrip(session: session), const Size(360, 800));
    expect(find.byKey(const ValueKey('chat-unread')), findsNothing);
    link.hear(kimId, 'You there?', name: 'Kim');
    link.hear(kimId, 'Bar 9', name: 'Kim');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-unread')), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    await pumpAt(tester, SingleChildScrollView(child: ChatCard(session: session)), const Size(360, 800));
    expect(session.chatUnread, 0);
    await pumpAt(tester, PresenceStrip(session: session), const Size(360, 800));
    expect(find.byKey(const ValueKey('chat-unread')), findsNothing);
  });

  testWidgets('the host\'s refusal shows on one line under the field, and an older host gets a note instead', (tester) async {
    link.refuseWith = 'You are sending messages too fast: wait a moment.';
    await pumpAt(tester, SingleChildScrollView(child: ChatCard(session: session)), const Size(360, 800));
    await tester.enterText(find.byKey(const ValueKey('chat-field')), 'spam');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('chat-send')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-problem')), findsOneWidget);
    expect(find.textContaining('too fast'), findsOneWidget);
    link.hostChats = false;
    link.changed();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-unavailable')), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-field')), findsNothing);
  });

  testWidgets('closing the chat brings the badge back for what comes next, without waiting for another change',
      (tester) async {
    final open = ValueNotifier(true);
    addTearDown(open.dispose);
    await pumpAt(
        tester,
        SingleChildScrollView(
          child: Column(children: [
            PresenceStrip(session: session),
            ValueListenableBuilder<bool>(
                valueListenable: open, builder: (_, o, _) => o ? ChatCard(session: session) : const SizedBox.shrink()),
          ]),
        ),
        const Size(360, 800));
    link.hear(kimId, 'While you look', name: 'Kim');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-unread')), findsNothing, reason: 'read while on screen');
    link.log.apply(ChatNotice(epoch: 1, entries: const [ChatEntry(id: 'z-1', member: kimId, text: 'quiet', at: 0)]));
    open.value = false;
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-unread')), findsOneWidget, reason: 'the strip heard the card go');
  });

  testWidgets('with an AI member in the session, the card says its owner\'s AI service can read the chat', (tester) async {
    await pumpAt(tester, SingleChildScrollView(child: ChatCard(session: session)), const Size(360, 800));
    expect(find.byKey(const ValueKey('chat-ai-note')), findsNothing);
    link.members = [...link.members, const SessionMember(id: 'agabc', name: 'Claude', agentOwner: kimId, ownerName: 'Kim')];
    link.changed();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-ai-note')), findsOneWidget);
  });

  testWidgets('a link without chat shows no chat card', (tester) async {
    final plain = FakeLink();
    final s = CollabSession(plain);
    await plain.host(s.draft);
    await pumpAt(tester, SessionSheet(session: s), const Size(360, 1600));
    expect(find.byKey(const ValueKey('chat-card')), findsNothing);
  });

  group('goldens', () {
    testWidgets('the chat card with messages, phone', (tester) async {
      link.hear(kimId, 'Can you try the bass an octave down from bar 9?', name: 'Kim', at: 1);
      link.hear(me, 'On it. Listen from the chorus.', at: 2);
      link.hear('5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a', 'Joined late, sounds great\nKeep the hats!', name: 'Sam', at: 3);
      await pumpGolden(
          tester,
          Scaffold(
              backgroundColor: Colors.transparent,
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(12),
                child: ChatCard(session: session, time: (at) => '14:0$at'),
              )),
          goldenSizes['phone']!);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/session_chat_phone.png'));
    });
  });
}

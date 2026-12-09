// The AI activity panel: caw_note (cleaned, cut, never asking), the timeline of notes and chips with their states,
// when the panel and its button show, the badge and the notification while the app is in the background, the
// markdown subset; the panel at 360x800 (shown, swiped away, brought back) and 1280x800 (the side panel), a waiting
// request allowed from it, and goldens of both.
import 'package:caw/model/ai/ai_activity.dart';
import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_settings_store.dart';
import 'package:caw/platform/ai_attention.dart';
import 'package:caw/ui/ai/ai_activity_panel.dart';
import 'package:caw/ui/ai/ai_markdown.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_screens_fixture.dart';
import 'golden_util.dart';
import 'mcp_fake_workspace.dart';

/// A clock the test moves on.
class _Clock {
  DateTime now = aiTestNow;
  DateTime call() => now;
  void tick([Duration d = const Duration(seconds: 5)]) => now = now.add(d);
}

/// Records what the activity asks the platform's notification to do.
class _Attention implements AiAttention {
  final shown = <(String, String)>[];
  var hidden = 0, asked = 0;
  @override
  Future<bool> requestPermission() async {
    asked++;
    return true;
  }

  @override
  Future<void> show({required String title, required String text}) async => shown.add((title, text));
  @override
  Future<void> hide() async => hidden++;
}

Future<(AiConnector, AiActivity, _Clock, _Attention)> _open(WidgetTester tester, {AutoAllow level = AutoAllow.reads}) async {
  final clock = _Clock();
  final c = (await tester.runAsync(() async {
    final c = await AiConnector.open(store: AiSettingsStore(null), workspace: FakeWorkspace(), appVersion: 'test', clock: clock.call);
    await c.update((s) => s
      ..approvalWaitSeconds = 0
      ..autoAllow = level);
    return c;
  }))!;
  final attention = _Attention();
  final a = AiActivity(c, attention: attention, clock: clock.call);
  _made.add(a);
  addTearDown(c.dispose);
  return (c, a, clock, attention);
}

final _made = <AiActivity>[];

/// A widget test whose activities are disposed (their timers cancelled) before the test's own checks at its end.
void _test(String name, Future<void> Function(WidgetTester tester) body) => testWidgets(name, (tester) async {
  await body(tester);
  await tester.pumpWidget(const SizedBox());
  for (final a in _made) {
    a.dispose();
  }
  _made.clear();
});

/// The ArgumentError a tool call throws, or null.
Future<Object?> _refused(WidgetTester tester, AiConnector c, Map<String, Object?> args) => tester.runAsync<Object?>(() async {
  try {
    await c.tools.call('caw_note', args, aiTestCaller);
    return null;
  } on ArgumentError catch (e) {
    return e;
  }
});

Future<ToolResult> _note(WidgetTester tester, AiConnector c, String kind, String text) async =>
    (await tester.runAsync(() => c.tools.call('caw_note', {'kind': kind, 'text': text}, aiTestCaller)))!;

const _plan = '''**Plan**: a four-bar loop in *A minor*.

| Bar | Chord |
|-----|-------|
| 1 | Am |
| 2 | F |
| 3 | C |
| 4 | G |

1. Bass on `tbass0001`
2. Quieter drums''';

void main() {
  group('caw_note', () {
    _test('keeps the AI\'s markdown, cleaned and cut, and never asks', (tester) async {
      final (c, a, _, _) = await _open(tester, level: AutoAllow.nothing);
      final r = await _note(tester, c, 'plan', 'Line one\u202e\nline\ttwo\n\n\n\nend\u200b');
      expect(r.isError, false);
      expect(c.pending, isEmpty, reason: 'a note changes nothing in the song, so it never asks');
      expect(a.messages.single.kind, AgentMessageKind.plan);
      expect(a.messages.single.text, 'Line one\nline two\n\nend');
      expect(a.messages.single.client, 'Claude');

      final long = await _note(tester, c, 'reply', 'x' * 2000);
      expect(long.structured!['cutTo'], AgentMessages.maxChars);
      expect(a.messages.last.text.length, AgentMessages.maxChars + 1);
      expect(a.messages.last.cut, true);

      expect(await _refused(tester, c, {'kind': 'shout', 'text': 'hi'}), isArgumentError);
      expect(await _refused(tester, c, {'kind': 'reply', 'text': '\u200b \n'}), isArgumentError);
      expect(CawAgentTools.categoryOf('caw_note'), isNull);
    });
  });

  group('the activity model', () {
    _test('chips follow each request: waiting, applied, undone, refused; with notes by time', (tester) async {
      final (c, a, clock, _) = await _open(tester);
      await _note(tester, c, 'plan', 'Quieter drums, then a new pattern.');
      clock.tick();
      final quiet = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      clock.tick();
      final gone = await aiCall(tester, c, 'caw_apply_edit', {'ops': deleteOps, 'label': 'Drop the clip'});
      clock.tick();
      await _note(tester, c, 'reply', 'Done: the drums sit lower.');

      AiChip chip(String id) => a.chips.firstWhere((x) => x.id == id);
      expect(chip(quiet).state, AiChipState.waiting);
      expect(chip(quiet).text, isNot('Quieter drums'), reason: 'the app\'s own summary of the edit');
      expect(chip(quiet).canUndo, false);
      expect([for (final i in a.items) i is AiMessageItem ? i.message.kind.wire : (i as AiChipItem).chip.id],
          ['plan', quiet, gone, 'reply']);

      c.allowOnce(quiet);
      expect(chip(quiet).state, AiChipState.applied);
      expect(chip(quiet).canUndo, true);
      c.deny(gone);
      expect(chip(gone).state, AiChipState.refused);
      a.undo(chip(quiet));
      expect(chip(quiet).state, AiChipState.undone);
      expect(chip(quiet).canUndo, false);
      expect(a.lastClient, 'Claude');
    });

    _test('shows while an AI works or did recently, opening by itself once; hide and show', (tester) async {
      final (c, a, clock, attention) = await _open(tester);
      expect(a.available, false);
      expect(a.showing, false);
      await _note(tester, c, 'plan', 'A bass line.');
      expect(a.available, true);
      expect(a.showing, true, reason: 'an AI starting to work opens the panel');
      expect(attention.asked, 1, reason: 'the notification permission is asked in front, once');
      a.hide();
      expect(a.showing, false);
      await _note(tester, c, 'reply', 'Done.');
      expect(a.showing, false, reason: 'hidden by the user, it stays hidden while the AI keeps working');
      a.show();
      expect(a.showing, true);
      clock.tick(const Duration(minutes: 31));
      expect(a.available, false);
      a.hide();
      expect(a.showing, false);
      a.show();
      expect(a.showing, true, reason: 'the helper\'s Show activity opens it with nothing going on');
      expect(attention.asked, 1);
    });

    _test('the badge counts waiting requests and unseen questions', (tester) async {
      final (c, a, _, _) = await _open(tester);
      await _note(tester, c, 'plan', 'Plan.');
      a.hide();
      final id = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      await _note(tester, c, 'question', 'Keep the hi-hats?');
      expect(a.badge, 2);
      c.deny(id);
      expect(a.badge, 1);
      a.show();
      expect(a.badge, 0, reason: 'seen with the panel open');
    });

    _test('the notification: only in the background, for a question or a waiting request; gone in front',
        (tester) async {
      final (c, a, _, attention) = await _open(tester);
      await _note(tester, c, 'question', 'Which key?');
      expect(attention.shown, isEmpty, reason: 'in front the panel and the badge are enough');

      a.foreground = false;
      await _note(tester, c, 'plan', 'A plan tells nobody.');
      expect(attention.shown, isEmpty);
      await _note(tester, c, 'question', 'Keep the hi-hats?\nOr drop them?');
      expect(attention.shown.last, ('Claude asks', 'Keep the hi-hats?'));
      final id = await aiCall(tester, c, 'caw_apply_edit', {'ops': deleteOps, 'label': 'Drop the clip'});
      expect(attention.shown.last, ('Claude is waiting for you', '“Drop the clip”: allow or deny it in C.A.W'));
      expect(attention.shown, hasLength(2));

      a.foreground = true;
      expect(attention.hidden, 1);
      c.deny(id);
      expect(attention.shown, hasLength(2));
    });
  });

  group('markdown', () {
    test('blocks: headings, paragraphs, lists, code, tables', () {
      final b = parseMarkdown('# Plan\nTwo lines\nkept\n\n- one\n- two\n  more\n\n1. first\n2) second\n\n```\ncode | x\n```\n'
          '| A | B |\n|---|:-:|\n| 1 | 2 |\n| 3 |');
      expect(b.map((x) => x.runtimeType), [MdHeading, MdParagraph, MdList, MdList, MdCode, MdTable]);
      expect((b[1] as MdParagraph).text, 'Two lines\nkept');
      expect((b[2] as MdList).items, ['one', 'two more']);
      expect((b[3] as MdList).ordered, true);
      expect((b[4] as MdCode).text, 'code | x');
      final t = b[5] as MdTable;
      expect(t.header, true);
      expect(t.rows, [['A', 'B'], ['1', '2'], ['3', '']]);
      final wide = parseMarkdown('|${'a|' * 9}');
      expect(wide.single, isA<MdCode>(), reason: 'a table too wide for the panel shows as code');
    });

    test('inline: bold, italics and code; snake_case and sums stay plain', () {
      String flat(List<InlineSpan> spans) => spans.map((s) => s.toPlainText()).join();
      const base = TextStyle(fontSize: 14);
      final s = parseInline('**Am** then *F* and `x_y` in snake_case, 2*3*4', base);
      expect(flat(s), 'Am then F and x_y in snake_case, 2*3*4');
      expect((s[0] as TextSpan).style!.fontWeight, FontWeight.w700);
      expect((s[2] as TextSpan).style!.fontStyle, FontStyle.italic);
      expect(s.whereType<TextSpan>().where((x) => x.style?.fontStyle == FontStyle.italic), hasLength(1));
    });
  });

  group('the panel', () {
    Widget host(AiActivity a, {required bool wide}) => MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Column(
          children: [
            SizedBox(height: 40, child: Row(children: [const Expanded(child: Text('Song')), AiActivityButton(activity: ValueNotifier(a))])),
            Expanded(
              child: AiActivityLayer(
                activity: ValueNotifier(a),
                wide: wide,
                child: const ColoredBox(color: Colors.black, child: SizedBox.expand(key: ValueKey('song'))),
              ),
            ),
          ],
        ),
      ),
    );

    void size(WidgetTester tester, Size s) {
      tester.view.physicalSize = s;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }

    _test('phone 360x800: hidden with nothing going on; rises, swiped down hides it, the button brings it back',
        (tester) async {
      size(tester, const Size(360, 800));
      final (c, a, _, _) = await _open(tester);
      await tester.pumpWidget(host(a, wide: false));
      expect(find.byKey(const ValueKey('ai-activity-button')), findsNothing);
      expect(find.byKey(const ValueKey('ai-panel-title')).hitTestable(), findsNothing);

      await _note(tester, c, 'plan', _plan);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-activity-button')), findsOneWidget);
      expect(find.text('Am'), findsOneWidget);
      final panel = tester.getRect(find.byKey(const ValueKey('ai-phone-panel')));
      expect(panel.bottom, 800);
      expect(panel.width, 360);

      await tester.drag(find.byKey(const ValueKey('ai-panel-handle')), const Offset(0, 300));
      await tester.pumpAndSettle();
      expect(a.showing, false);
      expect(find.byKey(const ValueKey('ai-panel-title')).hitTestable(), findsNothing);
      expect(find.byKey(const ValueKey('ai-activity-button')), findsOneWidget, reason: 'the button stays to bring it back');

      await tester.tap(find.byKey(const ValueKey('ai-activity-button')));
      await tester.pumpAndSettle();
      expect(a.showing, true);
      expect(find.byKey(const ValueKey('ai-panel-title')).hitTestable(), findsOneWidget);

      // A short pull settles back.
      await tester.drag(find.byKey(const ValueKey('ai-panel-handle')), const Offset(0, 30));
      await tester.pumpAndSettle();
      expect(a.showing, true);
    });

    _test('wide 1280x800: a right-hand side panel beside the song, hidden from its header', (tester) async {
      size(tester, const Size(1280, 800));
      final (c, a, _, _) = await _open(tester);
      await tester.pumpWidget(host(a, wide: true));
      expect(tester.getSize(find.byKey(const ValueKey('song'))).width, 1280);
      await _note(tester, c, 'plan', _plan);
      await tester.pumpAndSettle();
      final side = tester.getRect(find.byKey(const ValueKey('ai-side-panel')));
      expect(side.right, 1280);
      expect(side.width, aiSidePanelWidth);
      expect(tester.getSize(find.byKey(const ValueKey('song'))).width, 1280 - aiSidePanelWidth);

      await tester.tap(find.byKey(const ValueKey('ai-panel-hide')));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(const ValueKey('song'))).width, 1280);
      await tester.tap(find.byKey(const ValueKey('ai-activity-button')));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(const ValueKey('song'))).width, 1280 - aiSidePanelWidth);
    });

    _test('a waiting request is answered from its chip, and the badge goes', (tester) async {
      size(tester, const Size(360, 800));
      final (c, a, _, _) = await _open(tester);
      await tester.pumpWidget(host(a, wide: false));
      final id = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-activity-badge')), findsOneWidget);
      expect(a.badge, 1);
      await tester.tap(find.byKey(ValueKey('ai-chip-allow-$id')));
      await tester.pumpAndSettle();
      expect(c.book.byId(id)!.status, RequestStatus.applied);
      expect(a.badge, 0);
      expect(find.byKey(ValueKey('ai-chip-allow-$id')), findsNothing);
      expect(find.byKey(ValueKey('ai-chip-undo-$id')), findsOneWidget);

      await tester.tap(find.byKey(ValueKey('ai-chip-undo-$id')));
      await tester.pumpAndSettle();
      expect(c.book.byId(id)!.status, RequestStatus.undone);
      expect(find.text('Undone'), findsOneWidget);

      // Tapping a settled chip shows its details.
      await tester.tap(find.byKey(ValueKey('ai-chip-$id')));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('ai-chip-details-$id')), findsOneWidget);
      expect(find.text('“Quieter drums”'), findsOneWidget);
    });
  });

  group('goldens', () {
    Future<AiActivity> busy(WidgetTester tester) async {
      final (c, a, clock, _) = await _open(tester);
      await _note(tester, c, 'plan', _plan);
      clock.tick();
      final quiet = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
      c.allowOnce(quiet);
      clock.tick();
      await aiCall(tester, c, 'caw_set_track', {'track': 'tbass0001', 'name': 'Sub'});
      clock.tick();
      await aiCall(tester, c, 'caw_apply_edit', {'ops': deleteOps, 'label': 'Drop the clip'});
      clock.tick();
      await _note(tester, c, 'question', 'Drop the **first clip** too, or keep it?');
      return a;
    }

    Widget stage(AiActivity a, {required bool wide}) => Scaffold(
      backgroundColor: Colors.transparent,
      body: AiActivityLayer(
        activity: ValueNotifier(a),
        wide: wide,
        child: const Center(child: Text('the song')),
      ),
    );

    _test('the phone panel', (tester) async {
      final a = await busy(tester);
      await pumpGolden(tester, stage(a, wide: false), goldenSizes['phone']!);
      await tester.pumpAndSettle();
      await expectLater(goldenScreen, matchesGoldenFile('goldens/ai_activity_phone.png'));
    });

    _test('the wide side panel', (tester) async {
      final a = await busy(tester);
      await pumpGolden(tester, stage(a, wide: true), goldenSizes['desktop']!);
      await tester.pumpAndSettle();
      await expectLater(goldenScreen, matchesGoldenFile('goldens/ai_activity_desktop.png'));
    });
  });
}

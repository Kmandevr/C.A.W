// Play together's screens (lib/ui/collab/play_together_card.dart) over a fake link: the card's states (off, asking,
// asked, leading, following, the host too old, a member too old, why it ended, a refusal) and its buttons sending
// the right messages at 360x800 and 1280x800, the Accept / Decline banner, the transport chip, nothing without
// play together, the real transport (BottomTransport and the shell's) off while following, and goldens of the card, the banner and the chip.
import 'dart:io';

import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/collab/collab_flag.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/live_session.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/ui/collab/play_together_card.dart';
import 'package:caw/ui/feedback.dart';
import 'package:caw/ui/collab/session_entry.dart';
import 'package:caw/ui/collab/session_sheet.dart';
import 'package:caw/ui/frame/frame_widgets.dart';
import 'package:caw/ui/frame/sections.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/shell.dart';
import 'package:caw/ui/theme.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_chat_ui_test.dart' show pumpAt;
import 'collab_session_ui_test.dart' show FakeLink, kimId, me;
import 'golden_util.dart';

const samId = '5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a';
const oldId = '0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f';

/// A fake link with play together: what is sent is recorded; the state is what a test says the host sent.
class PlayFakeLink extends FakeLink implements PlayLink {
  late final client = PlayClient(self: me, nowUs: () => 0)..onChange = changed;
  final sent = <ClientMessage>[];
  bool hostPlays = true;

  void hostSays(PlayState state, {String? why}) => client.receive(PlayNotice(epoch: 1, state: state, why: why));

  @override
  int Function() playClockUs = () => 0;
  @override
  void Function(PlayCommandNotice command)? onPlayCommand;
  @override
  PlayClient? get playClient => hostPlays ? client : null;
  @override
  bool get playKnown => true;
  @override
  bool sendPlay(ClientMessage Function(int epoch) build) {
    sent.add(build(1));
    return true;
  }
}

void main() {
  late PlayFakeLink link;
  late CollabSession session;
  setUp(() async {
    link = PlayFakeLink();
    session = CollabSession(link);
    await link.host(session.draft);
    link.members = [
      ...link.members,
      SessionMember(id: kimId, name: 'Kim', grants: Role.collaborator.grants),
      SessionMember(id: samId, name: 'Sam', grants: Role.collaborator.grants),
      SessionMember(id: oldId, name: 'Ola', grants: Role.viewer.grants),
    ];
  });

  Widget card() => SingleChildScrollView(child: PlayTogetherCard(session: session));

  for (final size in const [Size(360, 800), Size(1280, 800)]) {
    testWidgets('the sheet\'s card at ${size.width.toInt()}x${size.height.toInt()}: off, Ask to lead, asking, then leading',
        (tester) async {
      await pumpAt(tester, SessionSheet(session: session), size);
      await tester.scrollUntilVisible(find.byKey(const ValueKey('play-ask')), 200,
          scrollable: find.descendant(of: find.byKey(const ValueKey('session-sheet')), matching: find.byType(Scrollable)).first);
      expect(find.byKey(const ValueKey('play-state-Off')), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey('play-ask'))).height, greaterThanOrEqualTo(48));
      await tester.tap(find.byKey(const ValueKey('play-ask')));
      await tester.pumpAndSettle();
      expect((link.sent.single as PlaySend).kind, PlayAsk.ask);
      link.hostSays(const PlayState(asker: me, asked: [kimId, samId], unsupported: [oldId]));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('play-asking')), findsOneWidget);
      expect(find.text('Waiting for Kim and Sam to answer.'), findsOneWidget);
      expect(find.text('Not supported by Ola (an older C.A.W).'), findsOneWidget);
      link.hostSays(const PlayState(leader: me, followers: {kimId: 20000, samId: null}, unsupported: [oldId]));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('play-state-Leading')), findsOneWidget);
      expect(find.text('Your Play, Stop and position drive Kim and Sam.'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('play-end')));
      await tester.pumpAndSettle();
      expect((link.sent.last as PlaySend).kind, PlayAsk.end);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('asked: Accept and Decline answer the asker; following shows who leads and how to stop', (tester) async {
    await pumpAt(tester, card(), const Size(360, 800));
    link.hostSays(const PlayState(asker: kimId, asked: [me, samId]));
    await tester.pumpAndSettle();
    expect(find.text('Kim asks to lead playback.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('play-decline')));
    await tester.pumpAndSettle();
    final d = link.sent.last as PlaySend;
    expect([d.kind, d.leader], [PlayAsk.decline, kimId]);
    await tester.tap(find.byKey(const ValueKey('play-accept')));
    await tester.pumpAndSettle();
    expect([(link.sent.last as PlaySend).kind, (link.sent.last as PlaySend).leader], [PlayAsk.accept, kimId]);
    link.hostSays(const PlayState(leader: kimId, followers: {me: null}));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('play-state-Following Kim')), findsOneWidget);
    expect(find.byKey(const ValueKey('play-following')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('play-end')));
    expect((link.sent.last as PlaySend).kind, PlayAsk.end);
  });

  testWidgets('someone else leading greys Ask to lead; an ending says why; a refusal shows in pink', (tester) async {
    await pumpAt(tester, card(), const Size(360, 800));
    link.hostSays(const PlayState(leader: kimId, followers: {samId: null}));
    await tester.pumpAndSettle();
    expect(find.text('Kim leads playback now.'), findsOneWidget);
    expect(tester.widget<KitButton>(find.byKey(const ValueKey('play-ask'))).onPressed, isNull);
    link.hostSays(PlayState.off, why: PlayWhy.left);
    await tester.pumpAndSettle();
    expect(find.text('The leader left the session: play together ended.'), findsOneWidget);
    link.client.receive(const PlayRefused(epoch: 1, counter: 1, reason: PlayRefused.alone, message: 'Nobody else here can follow yet.'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('play-problem')), findsOneWidget);
  });

  testWidgets('a host too old gets a note; a link without play together shows no card', (tester) async {
    link.hostPlays = false;
    await pumpAt(tester, card(), const Size(360, 800));
    expect(find.byKey(const ValueKey('play-unavailable')), findsOneWidget);
    final plain = FakeLink();
    final s = CollabSession(plain);
    await plain.host(s.draft);
    await pumpAt(tester, SessionSheet(session: s), const Size(360, 1600));
    expect(find.byKey(const ValueKey('play-card')), findsNothing);
  });

  testWidgets('the banner comes while this device is asked, and its buttons answer', (tester) async {
    await pumpAt(tester, Column(children: [PlayRequestBanner(session: session), const Spacer()]), const Size(360, 800));
    expect(find.byKey(const ValueKey('play-banner')), findsNothing);
    link.hostSays(const PlayState(asker: kimId, asked: [me]));
    await tester.pumpAndSettle();
    expect(find.text('Kim asks to lead playback'), findsOneWidget);
    expect(tester.getSize(find.byKey(const ValueKey('play-banner-accept'))).height, greaterThanOrEqualTo(48));
    await tester.tap(find.byKey(const ValueKey('play-banner-accept')));
    expect((link.sent.last as PlaySend).kind, PlayAsk.accept);
    link.hostSays(const PlayState(leader: kimId, followers: {me: null}));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('play-banner')), findsNothing);
  });

  testWidgets('the chip says who this device follows, or that it leads, and nothing when off', (tester) async {
    await pumpAt(tester, Center(child: PlayTogetherChip(session: session)), const Size(360, 800));
    expect(find.byKey(const ValueKey('play-chip')), findsNothing);
    link.hostSays(const PlayState(leader: kimId, followers: {me: null}));
    await tester.pumpAndSettle();
    expect(find.text('Following Kim'), findsOneWidget);
    link.hostSays(const PlayState(leader: me, followers: {kimId: null}));
    await tester.pumpAndSettle();
    expect(find.text('Leading'), findsOneWidget);
    link.hostSays(PlayState.off, why: PlayWhy.ended);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('play-chip')), findsNothing);
  });

  group('goldens', () {
    Widget page(Widget child) => Scaffold(
        backgroundColor: Colors.transparent, body: SingleChildScrollView(padding: const EdgeInsets.all(12), child: child));

    testWidgets('the card while leading, phone', (tester) async {
      link.hostSays(const PlayState(leader: me, followers: {kimId: 20000}, asker: me, asked: [samId], unsupported: [oldId]));
      await pumpGolden(tester, page(PlayTogetherCard(session: session)), goldenSizes['phone']!);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/play_card_phone.png'));
    });

    testWidgets('the card while following, desktop', (tester) async {
      link.hostSays(const PlayState(leader: kimId, followers: {me: 20000, samId: null}));
      await pumpGolden(
          tester, page(Center(child: SizedBox(width: 480, child: PlayTogetherCard(session: session)))), goldenSizes['desktop']!);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/play_card_desktop.png'));
    });

    for (final size in ['phone', 'desktop']) {
      testWidgets('the banner and the chips, $size', (tester) async {
        link.hostSays(const PlayState(asker: kimId, asked: [me]));
        final leading = PlayFakeLink();
        final ls = CollabSession(leading);
        await leading.host(ls.draft);
        leading.hostSays(const PlayState(leader: me, followers: {kimId: null}));
        final following = PlayFakeLink();
        final fs = CollabSession(following);
        await following.host(fs.draft);
        following.members = [...following.members, SessionMember(id: kimId, name: 'Kim')];
        following.hostSays(const PlayState(leader: kimId, followers: {me: null}));
        await pumpGolden(
            tester,
            Scaffold(
              backgroundColor: Colors.transparent,
              body: Column(children: [
                PlayRequestBanner(session: session),
                const SizedBox(height: 24),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  PlayTogetherChip(session: fs),
                  const SizedBox(width: 12),
                  PlayTogetherChip(session: ls),
                ]),
              ]),
            ),
            goldenSizes[size]!);
        await expectLater(goldenScreen, matchesGoldenFile('goldens/play_banner_$size.png'));
      });
    }
  });

  group('the real transport while following', () {
    InkResponse tapOf(WidgetTester tester, Finder play) => tester.widget<InkResponse>(
        find.ancestor(of: play, matching: find.byWidgetPredicate((w) => w is InkResponse), matchRoot: true).first);

    void expectOff(WidgetTester tester, Finder play, Finder stop) {
      expect(tapOf(tester, play).onTap, isNull);
      expect(tester.widget<AnimatedOpacity>(find.descendant(of: play, matching: find.byType(AnimatedOpacity)).first).opacity, 0.4);
      if (stop.evaluate().isNotEmpty) expect(tester.widget<IconButton>(stop).onPressed, isNull);
    }

    testWidgets('BottomTransport: Play and Stop off and dimmed', (tester) async {
      final a = AppState();
      addTearDown(a.dispose);
      final lead = _Following();
      a.transportLead = lead;
      a.seekTo(8); // a paused position, so Stop is shown
      await pumpAt(tester, BottomTransport(state: a), const Size(360, 800));
      final play = find.byKey(const ValueKey('transport-play'));
      final stop = find.byKey(const ValueKey('transport-stop'));
      expectOff(tester, play, stop);
      expect(tester.takeException(), isNull);
    });

    final lib = Platform.environment['CAW_LIB'];
    for (final size in const [Size(390, 844), Size(1280, 800)]) {
      testWidgets('the shell at ${size.width.toInt()}x${size.height.toInt()} (needs CAW_LIB): Play off, the chip shown',
          (tester) async {
        CollabFlag.debugOverride = true;
        debugOpenLiveSession = () async => session;
        addTearDown(() {
          CollabFlag.debugOverride = null;
          debugOpenLiveSession = null;
        });
        final a = AppState()
          ..engine = Engine.create()
          ..ready = true
          ..starting = false;
        a.project = a.demoProject();
        addTearDown(a.dispose);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(MaterialApp(theme: Neon.theme(), home: Shell(state: a)));
        await tester.pumpAndSettle();
        SectionController.of(tester.element(find.byType(Scaffold).first)).show(Section.arrange);
        await tester.pumpAndSettle();
        link.hostSays(const PlayState(leader: kimId, followers: {me: null}));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(a.transportFollows, isTrue);
        expect(find.byType(SessionPlayChip), findsWidgets);
        expect(find.byKey(const ValueKey('play-chip')), findsOneWidget);
        expect(find.textContaining('Following Kim'), findsWidgets);
        final play = size.width < 600
            ? find.byKey(const ValueKey('transport-play'))
            : find.descendant(of: find.byTooltip('Play (Space)'), matching: find.byType(Pressable));
        expectOff(tester, play, find.byKey(const ValueKey('transport-stop')));
        link.hostSays(const PlayState());
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(a.transportFollows, isFalse);
        expect(find.byKey(const ValueKey('play-chip')), findsNothing);
        final back = size.width < 600
            ? find.byKey(const ValueKey('transport-play'))
            : find.descendant(of: find.byTooltip('Play (Space)'), matching: find.byType(Pressable));
        expect(tapOf(tester, back).onTap, isNotNull, reason: 'its own transport back');
        expect(tester.takeException(), isNull);
      }, skip: lib == null || lib.isEmpty);
    }
  });
}

class _Following implements TransportLead {
  @override
  bool following = true, leading = false;
  @override
  bool leadStart(double step) => false;
  @override
  void leadStop(double step) {}
  @override
  void leadLocate(double step) {}
}

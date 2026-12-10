// The Live session sheet's network sections and Settings › Collaboration over a fake network link, at 360x800 (a
// phone): who can join (on mobile data, this network only explains how to host instead of failing; an invite hosts
// across networks), the reach while hosting and the STUN question, sharing an invite, joining by address with the
// key check on first use, the saved servers and pairing, the settings' rows saved through the link, and goldens.

import 'package:caw/model/collab/collab_flag.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/network_settings.dart';
import 'package:caw/model/collab/reachability.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/collab/session_sheet.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/settings/settings_deps.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw/ui/theme.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/server.dart' show PairLink;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_session_ui_test.dart' show FakeLink;
import 'golden_util.dart';

final _fp = 'ab12' * 16;

HostStatus status({List<HostSessionStatus>? sessions, String fp = ''}) => HostStatus(
    fingerprint: fp.isEmpty ? _fp : fp,
    appVersion: '1.1.4',
    protocol: collabProtocol,
    fileVersion: 1,
    schemaHash: 'x',
    sessions: sessions ?? const [HostSessionStatus(access: HostAccess.password, sessionId: 'S1', name: 'Jam', members: 2, maxMembers: 8)]);

class FakeNetLink extends FakeLink implements NetworkLink {
  CrossNetworkSettings settings = CrossNetworkSettings();
  bool here = true;
  final saves = <CrossNetworkSettings>[];
  NetAdmission? admission;
  @override
  ReachabilityReport? reachability;
  @override
  bool needsStunConsent = false;
  final stunAnswers = <bool>[];
  final known = KnownHosts();
  HostTrust trust = HostTrust.firstUse;
  HostStatus answer = status();
  final pairs = <PairLink>[];
  (int, String, String?)? addressJoined;

  @override
  Future<CrossNetworkSettings> networkSettings() async => settings;
  @override
  Future<void> setNetworkSettings(CrossNetworkSettings s) async {
    settings = s;
    saves.add(s);
  }

  @override
  Future<bool> canHostThisNetwork() async => here;

  @override
  Future<void> host(HostDraft draft) async {
    admission = draft.admissionWith(settings.admission);
    await super.host(draft);
  }

  @override
  NetAdmission? get hostedAdmission => phase == SessionPhase.hosting ? admission : null;

  @override
  Future<void> answerStun(bool allow) async {
    stunAnswers.add(allow);
    needsStunConsent = false;
    changed();
  }

  @override
  String? get hostFingerprint => phase == SessionPhase.hosting ? formatFingerprint(_fp) : null;

  @override
  Future<List<KnownHost>> savedHosts() async => known.all;
  @override
  Future<void> forgetHost(HostAddress address) async {
    known.forget(address);
    changed();
  }

  @override
  Future<AddressCheck> checkAddress(String text) async {
    final HostAddress a;
    try {
      a = HostAddress.parse(text);
    } on AddressJoinError catch (e) {
      throw CollabLinkError(e.message);
    }
    return AddressCheck(address: a, status: answer, trust: known.check(a, answer.fingerprint));
  }

  @override
  Future<void> trustHost(AddressCheck check) async {
    known.trust(check.address, check.fingerprint);
    changed();
  }

  @override
  Future<void> joinAddress(AddressCheck check, {required String name, String? password, int session = 0}) async {
    addressJoined = (session, name, password);
    phase = SessionPhase.joined;
    changed();
  }

  @override
  Future<String> pairServer(PairLink link, {String name = 'C.A.W device'}) async {
    pairs.add(link);
    final c = link.candidates.first;
    known.trust(HostAddress(c.host, c.port), link.fingerprint, name: 'caw-server');
    changed();
    return 'admin';
  }
}

Future<void> pumpPhone(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: Neon.theme(), home: Scaffold(body: child)));
  await tester.pumpAndSettle();
}

Future<void> tapKey(WidgetTester tester, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Future<void> typeInto(WidgetTester tester, String key, String text) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.enterText(f, text);
  await tester.pumpAndSettle();
}

void main() {
  late FakeNetLink link;
  late CollabSession session;
  setUp(() {
    link = FakeNetLink();
    session = CollabSession(link);
  });

  group('who can join', () {
    testWidgets('on mobile data, this network only explains how to host instead of failing; one tap hosts with an invite',
        (tester) async {
      link.here = false;
      await pumpPhone(tester, SessionSheet(session: session));
      expect(find.byKey(const ValueKey('host-mobile-data')), findsOneWidget);
      expect(find.textContaining('You\'re not on Wi-Fi'), findsOneWidget);
      await tapKey(tester, 'host-use-invites');
      expect(session.draft.who, WhoCanJoin.invite);
      expect(find.text('Works on mobile data: people join over the internet with your invite. '
          'You let each one in, and the sheet shows whether others can reach you once you host.'), findsOneWidget);
      expect(find.byKey(const ValueKey('host-mobile-data')), findsNothing);
      await tapKey(tester, 'host-start');
      expect(link.hosted, isNotNull);
      expect(link.admission, NetAdmission.internetInvited);
      expect(link.hosted!.hostLobby, Lobby.private);
      expect(link.hosted!.hostPassword, '');
    });

    testWidgets('this network only with Wi-Fi gone at Host: nothing starts, the explanation shows', (tester) async {
      await pumpPhone(tester, SessionSheet(session: session));
      expect(find.byKey(const ValueKey('host-mobile-data')), findsNothing);
      expect(find.textContaining('Hosting needs Wi-Fi or Ethernet'), findsOneWidget);
      link.here = false;
      await tapKey(tester, 'host-start');
      expect(link.hosted, isNull, reason: 'no silent failure, no start');
      expect(find.byKey(const ValueKey('host-mobile-data')), findsOneWidget);
    });

    testWidgets('the saved choice is shown; a password choice needs a strong password', (tester) async {
      link.settings = CrossNetworkSettings(admission: NetAdmission.internetInvited);
      await pumpPhone(tester, SessionSheet(session: session));
      expect(session.draft.who, WhoCanJoin.invite, reason: 'remembered from the last session');
      await tester.ensureVisible(find.text('With a password'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('With a password'));
      await tester.pumpAndSettle();
      expect(find.textContaining('with your invite or the password'), findsOneWidget);
      await tapKey(tester, 'host-start');
      expect(find.text('Choose a password, or let people join with an invite.'), findsOneWidget);
      await typeInto(tester, 'host-password', 'short');
      await tapKey(tester, 'host-start');
      expect(find.textContaining('at least 10'), findsOneWidget);
      expect(link.hosted, isNull);
      await typeInto(tester, 'host-password', 'red fox big sky');
      await tapKey(tester, 'host-start');
      expect(link.hosted!.hostPassword, 'red fox big sky');
      expect(link.admission, NetAdmission.internetInvited);
    });
  });

  group('while hosting', () {
    Future<void> hostWith(WhoCanJoin who) => link.host(HostDraft(who: who));

    testWidgets('only on this network', (tester) async {
      await hostWith(WhoCanJoin.thisNetwork);
      await pumpPhone(tester, SessionSheet(session: session));
      expect(find.byKey(const ValueKey('reach-thisNetwork')), findsOneWidget);
      expect(find.text('Only on this network'), findsOneWidget);
    });

    testWidgets('reachable, probably reachable, and not reachable with why; the STUN question is asked and answered',
        (tester) async {
      await hostWith(WhoCanJoin.invite);
      link.needsStunConsent = true;
      link.reachability = ReachabilityReport(const [
        ReachCheck(ReachPath.lan, ReachOutcome.untested, ReachReason.listening),
        ReachCheck(ReachPath.ipv6, ReachOutcome.failed, ReachReason.noGlobalIpv6),
        ReachCheck(ReachPath.routerMapping, ReachOutcome.failed, ReachReason.mobileData),
        ReachCheck(ReachPath.stunAddress, ReachOutcome.untested, ReachReason.stunNotAllowed),
      ]);
      await pumpPhone(tester, SessionSheet(session: session));
      expect(find.byKey(const ValueKey('reach-notReachable')), findsOneWidget);
      expect(find.textContaining(ReachReason.mobileData.text), findsOneWidget);
      expect(find.byKey(const ValueKey('stun-question')), findsOneWidget);
      await tapKey(tester, 'stun-allow');
      expect(link.stunAnswers, [true]);
      expect(find.byKey(const ValueKey('stun-question')), findsNothing);

      link.reachability = ReachabilityReport(const [
        ReachCheck(ReachPath.ipv6, ReachOutcome.untested, ReachReason.ipv6Firewall, address: '2a00::20'),
      ]);
      link.changed();
      await tester.pumpAndSettle();
      expect(find.text('Probably reachable over the internet'), findsOneWidget);

      link.reachability = ReachabilityReport(const [
        ReachCheck(ReachPath.routerMapping, ReachOutcome.worked, ReachReason.selfTestPassed),
      ]);
      link.changed();
      await tester.pumpAndSettle();
      expect(find.text('Reachable over the internet'), findsOneWidget);

      // Advanced: this device's key for joins by address, and each path.
      await tapKey(tester, 'advanced-toggle-Hosting');
      expect(find.byKey(const ValueKey('host-key')), findsOneWidget);
      expect(find.byKey(const ValueKey('reach-path-routerMapping')), findsOneWidget);
    });

    testWidgets('an invite link is made, copied and shared (the clipboard where no share sheet is)', (tester) async {
      await hostWith(WhoCanJoin.invite);
      String? clip;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') clip = (call.arguments as Map)['text'] as String?;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await pumpPhone(tester, SessionSheet(session: session));
      expect(find.text('INVITE LINKS'), findsOneWidget);
      await tapKey(tester, 'invite-make');
      await tapKey(tester, 'invite-share');
      expect(clip, link.invites.single.text);
      expect(find.textContaining('No share sheet here'), findsOneWidget);
    });
  });

  group('join by address and saved servers', () {
    testWidgets('a first-use key is shown to compare and trusted; then a session joins through the consent', (tester) async {
      await pumpPhone(tester, SessionSheet(session: session));
      expect(find.byKey(const ValueKey('address-card')), findsOneWidget);
      await typeInto(tester, 'address-field', 'jam.example.org');
      await tapKey(tester, 'address-check');
      expect(find.byKey(const ValueKey('address-trust-firstUse')), findsOneWidget);
      expect(find.text(formatFingerprint(_fp)), findsOneWidget);
      final join = find.byKey(const ValueKey('address-join-0'));
      await tester.ensureVisible(join);
      expect(tester.widget<KitButton>(join).onPressed, isNull, reason: 'untrusted: no join');
      await tapKey(tester, 'address-trust');
      expect(find.byKey(const ValueKey('address-trust-firstUse')), findsNothing);
      expect(find.byKey(const ValueKey('saved-jam.example.org:7420')), findsOneWidget, reason: 'saved once trusted');
      expect(find.textContaining('Needs its password'), findsOneWidget);
      await tapKey(tester, 'address-join-0');
      expect(find.byKey(const ValueKey('join-consent')), findsOneWidget);
      expect(find.textContaining('jam.example.org:7420'), findsWidgets);
      await tester.enterText(find.byKey(const ValueKey('consent-name')), 'Kim');
      await tester.enterText(find.byKey(const ValueKey('consent-password')), 'red fox big sky');
      await tester.ensureVisible(find.byKey(const ValueKey('consent-agree')));
      await tester.tap(find.byKey(const ValueKey('consent-agree')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('consent-join')));
      await tester.pumpAndSettle();
      expect(link.addressJoined, (0, 'Kim', 'red fox big sky'));
    });

    testWidgets('a changed key warns; an invite-only session can\'t be joined by address; a bad address says why', (tester) async {
      link.known.trust(HostAddress('203.0.113.5'), 'ff' * 32);
      link.answer = status(sessions: const [HostSessionStatus(access: HostAccess.invite)]);
      await pumpPhone(tester, SessionSheet(session: session));
      await typeInto(tester, 'address-field', '203.0.113.5');
      await tapKey(tester, 'address-check');
      expect(find.byKey(const ValueKey('address-trust-changed')), findsOneWidget);
      expect(find.textContaining('key changed'), findsOneWidget);
      expect(find.textContaining('Needs an invite'), findsOneWidget);
      await typeInto(tester, 'address-field', 'bad host:x');
      await tapKey(tester, 'address-check');
      expect(find.byKey(const ValueKey('address-error')), findsOneWidget);
    });

    testWidgets('pairing with the link a QR code carries saves the server; forgetting removes it', (tester) async {
      await pumpPhone(tester, SessionSheet(session: session));
      expect(find.textContaining('Hosts you join by address'), findsOneWidget);
      final pl = PairLink(candidates: [InviteCandidate.inferred('192.168.1.50', 7420)], fingerprint: 'cd' * 32, code: 'ABCDE-FGHJK');
      await typeInto(tester, 'pair-field', pl.encode());
      await tapKey(tester, 'pair-start');
      expect(link.pairs.single.code, 'ABCDE-FGHJK');
      expect(find.byKey(const ValueKey('pair-done')), findsOneWidget);
      expect(find.byKey(const ValueKey('saved-192.168.1.50:7420')), findsOneWidget);
      await tapKey(tester, 'saved-forget-192.168.1.50:7420');
      expect(find.byKey(const ValueKey('saved-192.168.1.50:7420')), findsNothing);
    });

    testWidgets('pairing with a code needs the server checked and trusted first, then pins its key', (tester) async {
      await pumpPhone(tester, SessionSheet(session: session));
      await typeInto(tester, 'pair-field', 'ABCDE-FGHJK');
      await tapKey(tester, 'pair-start');
      expect(find.byKey(const ValueKey('pair-error')), findsOneWidget);
      expect(link.pairs, isEmpty);
      await typeInto(tester, 'address-field', '192.168.1.50');
      await tapKey(tester, 'address-check');
      await tapKey(tester, 'address-trust');
      await typeInto(tester, 'pair-field', 'ABCDE-FGHJK');
      await tapKey(tester, 'pair-start');
      expect(link.pairs.single.fingerprint, _fp);
      expect(link.pairs.single.candidates.single.host, '192.168.1.50');
    });
  });

  group('Settings › Collaboration', () {
    setUp(() => CollabFlag.debugOverride = true);
    tearDown(() => CollabFlag.debugOverride = null);

    testWidgets('port opening, STUN and switching save through the link; the folded group holds the rest', (tester) async {
      await pumpPhone(tester, SettingsPage(settings: Settings(), initial: SettingsSection.collab, collab: session));
      await tester.scrollUntilVisible(find.byKey(const ValueKey('section-collab')), 100,
          scrollable: find.descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable)).first);
      await tester.ensureVisible(find.byKey(const ValueKey('section-collab')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('section-collab')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('card-collabNetwork')), findsOneWidget);
      await tapKey(tester, 'collab.portOpening');
      expect(link.settings.openRouterPort, isFalse);
      // STUN is a choice field: a tap opens its list.
      await tester.tap(find.byKey(const ValueKey('collab.stun')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Never').last);
      await tester.pumpAndSettle();
      expect(link.settings.stun, StunMode.off);
      await tapKey(tester, 'collab.autoSwitch');
      expect(link.settings.seamlessSwitching, isFalse);
      expect(find.byKey(const ValueKey('collab-relay-field')), findsNothing, reason: 'Advanced starts folded');
      await tapKey(tester, 'group-collabAdvanced');
      await typeInto(tester, 'collab-relay-field', 'relay.example.org:7000');
      await tapKey(tester, 'collab-relay-add');
      expect(link.settings.relays.single.key, 'relay.example.org:7000');
      await tapKey(tester, 'collab-limit-outside-less');
      expect(link.settings.maxOffNetworkConnections, 23);
      await tapKey(tester, 'collab-kind-v6');
      expect(link.settings.candidateKinds, isNot(contains(InviteCandidateKind.v6)));
      expect(link.saves, hasLength(6));
    });

    testWidgets('the section shows only behind the flag; without a session it says so', (tester) async {
      await pumpPhone(tester, SettingsPage(settings: Settings()));
      expect(find.byKey(const ValueKey('section-collab'), skipOffstage: false), findsOneWidget);
      expect(searchSettings('stun').keys, [SettingsSection.collab]);
      await tester.scrollUntilVisible(find.byKey(const ValueKey('section-collab')), 100, scrollable: find.descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable)).first);
      await tester.ensureVisible(find.byKey(const ValueKey('section-collab')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('section-collab')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('collab-unavailable')), findsOneWidget);
    });
  });

  group('goldens', () {
    testWidgets('the sheet on mobile data, phone', (tester) async {
      link.here = false;
      await pumpGolden(tester, Scaffold(backgroundColor: Colors.transparent, body: SessionSheet(session: session)), const Size(390, 1500));
      await expectLater(goldenScreen, matchesGoldenFile('goldens/session_mobile_data_phone.png'));
    });

    testWidgets('hosting with an invite: probably reachable and the STUN question, phone', (tester) async {
      await link.host(HostDraft(who: WhoCanJoin.invite));
      await link.makeInvite(role: Role.collaborator, uses: 1);
      link.needsStunConsent = true;
      link.reachability = ReachabilityReport(const [
        ReachCheck(ReachPath.lan, ReachOutcome.untested, ReachReason.kindOff),
        ReachCheck(ReachPath.ipv6, ReachOutcome.untested, ReachReason.ipv6Firewall, address: '2a00:1450:4001::20'),
        ReachCheck(ReachPath.routerMapping, ReachOutcome.failed, ReachReason.mobileData),
      ]);
      await pumpGolden(tester, Scaffold(backgroundColor: Colors.transparent, body: SessionSheet(session: session)), const Size(390, 1300));
      await expectLater(goldenScreen, matchesGoldenFile('goldens/session_hosting_internet_phone.png'));
    });

    testWidgets('Settings › Collaboration, phone', (tester) async {
      CollabFlag.debugOverride = true;
      addTearDown(() => CollabFlag.debugOverride = null);
      await pumpGolden(
          tester, SettingsSectionPage(section: SettingsSection.collab, deps: SettingsDeps(settings: Settings(), collab: session)), goldenSizes['phone']!);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/collab_settings_phone.png'));
    });
  });
}

// The live session's screens (lib/ui/collab/) over a fake link: the host card's settings with their defaults and the
// Advanced fold, invites made, shown, copied and revoked, knocks let in or refused, members' roles, copy grants,
// assignment, lock breaks and removal, the join card's invite checks and the consent before every join, leaving
// (a session-only copy is purged), the presence marks and the downloading chip, the copy rule at save and export,
// the hidden flag, and the sheet's goldens.
import 'dart:async';
import 'dart:math';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/collab/assets.dart';
import 'package:caw/model/collab/collab_flag.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/rights.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/model/project.dart';
import 'package:caw/platform/nsd.dart';
import 'package:caw/ui/collab/collab_scope.dart';
import 'package:caw/ui/collab/consent_sheet.dart';
import 'package:caw/ui/collab/copy_guard.dart';
import 'package:caw/ui/collab/presence_marks.dart';
import 'package:caw/ui/collab/session_sheet.dart';
import 'package:caw/ui/theme.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

const me = '0123456789abcdef0123456789abcdef';
const kimId = 'fedcba9876543210fedcba9876543210';
const samId = 'aaaabbbbccccddddeeeeffff00001111';

class FakeLink implements CollabLink {
  final _changes = StreamController<void>.broadcast();
  void changed() => _changes.add(null);

  @override
  SessionPhase phase = SessionPhase.idle;
  @override
  String? self = me;
  @override
  String? problem;
  @override
  ContributionRights? rights;
  @override
  List<SessionInvite> invites = [];
  @override
  List<SessionKnock> knocks = [];
  @override
  List<SessionMember> members = [];
  @override
  String? address;
  @override
  bool advertised = false;
  @override
  List<DiscoveredSession> nearby = [];
  @override
  List<Grant> myGrants = [];
  @override
  Map<String, CollabAssetStatus> assets = {};

  HostDraft? hosted;
  (InviteLink, String, String?)? joined;
  final access = <(String, List<Grant>)>[];
  final admitted = <String>[], refused = <String>[], broken = <String>[];
  int leaves = 0;
  bool joinFails = false;

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<void> host(HostDraft draft) async {
    hosted = draft;
    phase = SessionPhase.hosting;
    rights = draft.rights;
    address = '192.168.1.20:47100';
    advertised = draft.advertise;
    myGrants = Role.owner.grants;
    members = [SessionMember(id: me, name: 'Me', grants: Role.owner.grants, isOwner: true, isSelf: true)];
    changed();
  }

  @override
  Future<SessionInvite> makeInvite({required Role role, required int uses}) async {
    final inv = SessionInvite(
        link: InviteLink.create(
            addresses: ['192.168.1.20'], port: 47100, sessionId: 'sess1', fingerprint: 'ab' * 32, terms: rights?.wire,
            random: Random(invites.length + 7)),
        role: role, uses: uses, made: DateTime(2026, 12, 4, 10, 30));
    invites = [inv, ...invites];
    changed();
    return inv;
  }

  @override
  Future<bool> revokeInvite(SessionInvite invite) async {
    invites = [for (final i in invites) i.hash == invite.hash ? i.revoke() : i];
    changed();
    return true;
  }

  @override
  void admit(String knockId) {
    admitted.add(knockId);
    knocks = [for (final k in knocks) if (k.id != knockId) k];
    changed();
  }

  @override
  void refuse(String knockId) {
    refused.add(knockId);
    knocks = [for (final k in knocks) if (k.id != knockId) k];
    changed();
  }

  @override
  Future<bool> setAccess(String member, List<Grant> grants) async {
    access.add((member, grants));
    members = [
      for (final m in members)
        if (m.id != member) m
        else if (grants.isNotEmpty)
          SessionMember(id: m.id, name: m.name, grants: grants, connected: m.connected, locks: m.locks,
              recording: m.recording, selection: m.selection),
    ];
    changed();
    return true;
  }

  @override
  void breakLock(String node) => broken.add(node);

  @override
  Future<bool> startDiscovery() async => true;
  @override
  Future<void> stopDiscovery() async {}

  @override
  Future<void> join(InviteLink invite, {required String name, String? password}) async {
    if (joinFails) {
      problem = 'Could not reach 192.168.1.20:47100.';
      changed();
      throw CollabLinkError(problem!);
    }
    joined = (invite, name, password);
    phase = SessionPhase.joined;
    rights = ContributionRights.byWire(invite.terms);
    changed();
  }

  @override
  Future<void> leave() async {
    leaves++;
    phase = SessionPhase.idle;
    members = [];
    changed();
  }
}

List<Grant> grantsOf(Role r, {bool copy = false, List<String> assigned = const []}) =>
    CollabSession.grantsFor(r, copy: copy, assigned: assigned);

Future<void> pumpSheet(WidgetTester tester, CollabSession s, {List<({String id, String name})> tracks = const [], Size size = const Size(390, 1400)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: Neon.theme(),
    home: Scaffold(body: SessionSheet(session: s, tracks: tracks)),
  ));
  await tester.pumpAndSettle();
}

String inviteText({String? terms = 'reserved'}) =>
    InviteLink.create(addresses: ['192.168.1.20'], port: 47100, sessionId: 'sess1', fingerprint: 'cd' * 32, terms: terms).encode();

void main() {
  late FakeLink link;
  late CollabSession session;
  setUp(() {
    link = FakeLink();
    session = CollabSession(link);
  });

  group('the model', () {
    test('roles come from grants; the copy grant is apart from the role; a worker is told by its tracks', () {
      SessionMember m(List<Grant> g) => SessionMember(id: kimId, grants: g);
      expect(CollabSession.roleOf(m(grantsOf(Role.collaborator))), MemberRole.collaborator);
      expect(CollabSession.roleOf(m(Role.collaborator.grants)), MemberRole.collaborator, reason: 'with render_export too');
      expect(CollabSession.roleOf(m(grantsOf(Role.viewer, copy: true))), MemberRole.viewer);
      expect(CollabSession.roleOf(m(grantsOf(Role.worker, assigned: ['lab12cd34']))), MemberRole.worker);
      expect(CollabSession.roleOf(m([const Grant(Capability.editCode, rootId)])), MemberRole.custom);
      expect(CollabSession.roleOf(const SessionMember(id: kimId)), isNull);
      expect(CollabSession.hasCopyGrant(grantsOf(Role.collaborator)), isFalse);
      expect(CollabSession.hasCopyGrant(grantsOf(Role.viewer, copy: true)), isTrue);
      expect(grantsOf(Role.worker, assigned: ['lab12cd34']).where((g) => g.scope == 'lab12cd34').map((g) => g.capability),
          [Capability.editContent, Capability.editCode]);
    });

    test('the host keeps the song; a member only with the copy grant', () async {
      expect(mayKeepSessionCopy(isHost: true, granted: false), isTrue);
      expect(mayKeepSessionCopy(isHost: false, granted: false), isFalse);
      await link.join(InviteLink.parse(inviteText()), name: 'Kim');
      expect(session.mayKeepCopy, isFalse);
      link.myGrants = grantsOf(Role.viewer, copy: true);
      expect(session.mayKeepCopy, isTrue);
      expect(ContributionRights.ownerReserved.membersKeepCopy, isFalse);
      expect(ContributionRights.eachKeepsOwn.membersKeepCopy, isFalse);
      expect(ContributionRights.sharedWithCredit.membersKeepCopy, isTrue);
      for (final r in ContributionRights.values) {
        expect(ContributionRights.byWire(r.wire), r);
      }
    });

    test('the app state keeps its own projects and holds back only a session-only copy', () async {
      final s = AppState()..starting = false;
      addTearDown(s.dispose);
      s.project = ProjectDoc(id: 'song', name: 'Song');
      s.sessionCopy = session;
      expect(s.mayKeepProject, isTrue, reason: 'not the session\'s song');
      session.sessionProjectId = 'song';
      link.phase = SessionPhase.joined;
      expect(s.mayKeepProject, isFalse);
      link.myGrants = grantsOf(Role.collaborator, copy: true);
      expect(s.mayKeepProject, isTrue);
      link.myGrants = const [];
      final before = s.project;
      await s.duplicateProject();
      expect(s.project, same(before), reason: 'a session-only copy is not duplicated');
      expect(await s.createRestorePoint(), isFalse);
    });

    test('leaving without a copy purges; with one it does not', () async {
      var purged = 0;
      session.onPurge = () async => purged++;
      await link.join(InviteLink.parse(inviteText()), name: 'Kim');
      await session.leave();
      expect(purged, 1);
      expect(link.leaves, 1);
      await link.join(InviteLink.parse(inviteText()), name: 'Kim');
      link.myGrants = grantsOf(Role.viewer, copy: true);
      await session.leave();
      expect(purged, 1);
    });
  });

  group('the host card', () {
    testWidgets('shows every setting with its default; Advanced opens the rest in place; Host starts with them', (tester) async {
      await pumpSheet(tester, session);
      expect(find.byKey(const ValueKey('host-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('join-card')), findsOneWidget);
      expect(find.textContaining('Default: invited only.'), findsOneWidget);
      expect(find.textContaining('Default: all rights reserved by the owner.'), findsOneWidget);
      expect(find.textContaining('Default: on.'), findsOneWidget);
      expect(find.textContaining('Wi-Fi'), findsWidgets);
      expect(find.text('Most people at once'), findsNothing, reason: 'advanced settings start folded');
      await tester.tap(find.byKey(const ValueKey('advanced-toggle-Host')));
      await tester.pumpAndSettle();
      expect(find.text('Most people at once'), findsOneWidget);
      expect(find.text('New invites give'), findsOneWidget);
      expect(find.text('Joining without an invite gives'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('session-count-max-members-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('session-count-max-members-more')));
      await tester.enterText(find.byKey(const ValueKey('host-name')), 'Band night');
      await tester.ensureVisible(find.text('Shared with credit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Shared with credit'));
      await tester.pumpAndSettle();
      expect(find.textContaining(ContributionRights.sharedWithCredit.notice), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('session-switch-advertise')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('host-start')));
      await tester.tap(find.byKey(const ValueKey('host-start')));
      await tester.pumpAndSettle();
      final d = link.hosted!;
      expect(d.name, 'Band night');
      expect(d.rights, ContributionRights.sharedWithCredit);
      expect(d.advertise, isFalse);
      expect(d.maxMembers, 9);
      expect(find.byKey(const ValueKey('session-hosting')), findsOneWidget);
      expect(find.textContaining('not listed nearby'), findsOneWidget);
    });

    testWidgets('the password field shows only for an invited-only session', (tester) async {
      await pumpSheet(tester, session);
      expect(find.byKey(const ValueKey('host-password')), findsOneWidget);
      await tester.tap(find.text('Anyone nearby'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('host-password')), findsNothing);
    });
  });

  group('hosting', () {
    setUp(() async => link.host(session.draft));

    testWidgets('an invite is made, shown with its role, copied and revoked', (tester) async {
      await pumpSheet(tester, session);
      await tester.tap(find.byKey(const ValueKey('invite-make')));
      await tester.pumpAndSettle();
      final text = link.invites.single.text;
      expect(find.text(text), findsOneWidget);
      expect(text, contains('&t=reserved'), reason: 'the invite names the session\'s rights');
      expect(find.textContaining('Collaborator · 1 device'), findsOneWidget);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      await tester.tap(find.byKey(const ValueKey('invite-copy')));
      await tester.pump();
      expect(copied, text);
      await tester.tap(find.byKey(const ValueKey('invite-revoke')));
      await tester.pumpAndSettle();
      expect(link.invites.single.revoked, isTrue);
      expect(find.textContaining('revoked'), findsOneWidget);
      expect(find.byKey(const ValueKey('invite-revoke')), findsNothing);
    });

    testWidgets('knocks are let in or refused', (tester) async {
      link.knocks = [
        const SessionKnock(id: 'k1', member: kimId, address: '192.168.1.30'),
        const SessionKnock(id: 'k2', member: samId, address: '192.168.1.31'),
      ];
      await pumpSheet(tester, session);
      expect(find.text('@fedc-ba98'), findsOneWidget, reason: 'the authenticated handle');
      await tester.tap(find.byKey(const ValueKey('knock-admit-k1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('knock-refuse-k2')));
      await tester.pumpAndSettle();
      expect(link.admitted, ['k1']);
      expect(link.refused, ['k2']);
      expect(find.textContaining('No one is waiting'), findsOneWidget);
    });

    testWidgets('a member\'s role, copy grant and tracks change in place; locks break; removal asks first', (tester) async {
      link.members = [
        ...link.members,
        SessionMember(id: kimId, name: 'Kim', grants: grantsOf(Role.collaborator), locks: const ['lab12cd34']),
      ];
      await pumpSheet(tester, session, tracks: [(id: 'lab12cd34', name: 'Bass'), (id: 'lzz98yy76', name: 'Keys')]);
      expect(find.textContaining('Kim'), findsWidgets);
      expect(find.textContaining('@fedc-ba98'), findsWidgets);
      expect(find.textContaining('Collaborator · session-only copy · editing 1'), findsOneWidget);
      await tester.tap(find.textContaining('@fedc-ba98').first);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('session-switch-copy-$kimId')));
      await tester.pumpAndSettle();
      expect(CollabSession.hasCopyGrant(link.access.last.$2), isTrue);
      expect(tester.widget<Text>(find.byKey(const ValueKey('member-status-$kimId'))).data, contains('keeps a copy'));

      final viewer = find.descendant(of: find.byKey(const ValueKey('session-choice-role-$kimId')), matching: find.text('Viewer'));
      await tester.ensureVisible(viewer);
      await tester.pumpAndSettle();
      await tester.tap(viewer);
      await tester.pumpAndSettle();
      expect(CollabSession.roleOf(link.members.last), MemberRole.viewer);
      expect(CollabSession.hasCopyGrant(link.access.last.$2), isTrue, reason: 'a role change keeps the copy grant');

      await tester.tap(find.byKey(ValueKey('assign-$kimId-lab12cd34')));
      await tester.pumpAndSettle();
      expect(CollabSession.assignedOf(link.members.last), ['lab12cd34']);
      expect(CollabSession.roleOf(link.members.last), MemberRole.worker);

      await tester.tap(find.byKey(const ValueKey('break-lock-lab12cd34')));
      expect(link.broken, ['lab12cd34']);
      expect(find.textContaining('Holds the lock on Bass'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const ValueKey('member-remove-$kimId')));
      await tester.tap(find.byKey(const ValueKey('member-remove-$kimId')));
      await tester.pumpAndSettle();
      expect(find.textContaining('can\'t be taken back'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('member-remove-confirm')));
      await tester.pumpAndSettle();
      expect(link.access.last.$2, isEmpty);
      expect(find.byKey(const ValueKey('member-$kimId')), findsNothing);
    });

    testWidgets('the owner and this device are not editable; ending asks first', (tester) async {
      await pumpSheet(tester, session);
      expect(find.byKey(ValueKey('session-switch-copy-$me')), findsNothing);
      await tester.ensureVisible(find.byKey(const ValueKey('session-leave')));
      await tester.tap(find.byKey(const ValueKey('session-leave')));
      await tester.pumpAndSettle();
      expect(find.text('End the session?'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('session-leave-confirm')));
      await tester.pumpAndSettle();
      expect(link.leaves, 1);
      expect(find.byKey(const ValueKey('host-card')), findsOneWidget);
    });
  });

  group('joining', () {
    testWidgets('a pasted text that is not an invite is refused before anything connects', (tester) async {
      await pumpSheet(tester, session);
      await tester.enterText(find.byKey(const ValueKey('join-invite')), 'https://example.com/x');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('join-start')));
      await tester.pumpAndSettle();
      expect(find.textContaining('isn\'t a C.A.W invite'), findsOneWidget);
      expect(link.joined, isNull);
    });

    testWidgets('a nearby name alone never joins: it asks for the invite, and a mismatch is said', (tester) async {
      link.nearby = [
        DiscoveredSession(serviceName: 'Band', address: '192.168.1.99', port: 5000, protocol: collabProtocol, displayName: 'Band'),
      ];
      await pumpSheet(tester, session);
      await tester.tap(find.byKey(const ValueKey('nearby-Band')));
      await tester.pumpAndSettle();
      expect(find.textContaining('can be anyone\'s'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('join-start'))).onPressed, isNull);
      await tester.enterText(find.byKey(const ValueKey('join-invite')), inviteText());
      await tester.pumpAndSettle();
      expect(find.textContaining('another device than the one picked'), findsOneWidget);
    });

    testWidgets('the consent states the rights and the copy rule, and Join waits for agreement and a name', (tester) async {
      await pumpSheet(tester, session);
      await tester.enterText(find.byKey(const ValueKey('join-invite')), inviteText(terms: 'own'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('join-start')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('join-consent')), findsOneWidget);
      expect(find.text('Each keeps their own parts'), findsWidgets);
      expect(find.text(ContributionRights.eachKeepsOwn.notice), findsOneWidget);
      expect(find.text(copyRule), findsOneWidget);
      expect(copyRule, contains('Only the host and people they give a copy to keep the song'));
      FilledButton join() => tester.widget<FilledButton>(find.byKey(const ValueKey('consent-join')));
      expect(join().onPressed, isNull);
      await tester.enterText(find.byKey(const ValueKey('consent-name')), 'Kim');
      await tester.pump();
      expect(join().onPressed, isNull, reason: 'not agreed yet');
      await tester.ensureVisible(find.byKey(const ValueKey('consent-agree')));
      await tester.tap(find.byKey(const ValueKey('consent-agree')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('consent-join')));
      await tester.pumpAndSettle();
      expect(link.joined!.$2, 'Kim');
      expect(link.joined!.$3, isNull);
      expect(find.byKey(const ValueKey('session-joined')), findsOneWidget);
      expect(find.textContaining('Session-only copy'), findsOneWidget);
    });

    testWidgets('an invite naming no rights is shown as all rights reserved, said so', (tester) async {
      tester.view.physicalSize = const Size(390, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
          theme: Neon.theme(), home: Scaffold(body: JoinConsentSheet(invite: InviteLink.parse(inviteText(terms: null))))));
      expect(find.text(ContributionRights.ownerReserved.label), findsOneWidget);
      expect(find.byKey(const ValueKey('consent-unstated')), findsOneWidget);
    });

    testWidgets('a failed join says why on the card', (tester) async {
      link.joinFails = true;
      await pumpSheet(tester, session);
      await tester.enterText(find.byKey(const ValueKey('join-invite')), inviteText());
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('join-start')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('consent-name')), 'Kim');
      await tester.ensureVisible(find.byKey(const ValueKey('consent-agree')));
      await tester.tap(find.byKey(const ValueKey('consent-agree')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('consent-join')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not reach'), findsWidgets);
    });

    testWidgets('leaving a session-only copy says it is removed', (tester) async {
      await link.join(InviteLink.parse(inviteText()), name: 'Kim');
      await pumpSheet(tester, session);
      await tester.ensureVisible(find.byKey(const ValueKey('session-leave')));
      await tester.tap(find.byKey(const ValueKey('session-leave')));
      await tester.pumpAndSettle();
      expect(find.textContaining('session-only copy and the sounds fetched for it are removed'), findsOneWidget);
    });
  });

  group('presence', () {
    testWidgets('the strip shows who is here in host colours with handles, and the downloading chip', (tester) async {
      await link.host(session.draft);
      link.members = [
        ...link.members,
        const SessionMember(id: kimId, name: 'Kim', recording: 'lab12cd34'),
        const SessionMember(id: samId, name: 'Sam', connected: false),
      ];
      link.assets = {
        'a' * 64: const CollabAssetStatus(CollabAssetState.downloading, received: 50, size: 100),
        'b' * 64: const CollabAssetStatus(CollabAssetState.cached, path: '/x', received: 10, size: 10),
      };
      await tester.pumpWidget(MaterialApp(theme: Neon.theme(), home: Scaffold(body: Column(children: [
        PresenceStrip(session: session),
        TrackPresenceMarks(session: session, node: 'lab12cd34'),
        TrackPresenceMarks(session: session, node: 'lzz98yy76'),
      ]))));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('avatar-$kimId')), findsNWidgets(2), reason: 'the strip and the track');
      expect(find.byKey(const ValueKey('avatar-$samId')), findsNothing, reason: 'away members leave the strip');
      expect(find.byKey(const ValueKey('downloading-chip')), findsOneWidget);
      expect(find.text('Downloading 1'), findsOneWidget);
      expect(find.byKey(const ValueKey('track-marks-lab12cd34')), findsOneWidget);
      expect(find.byKey(const ValueKey('track-marks-lzz98yy76')), findsNothing);
      final tip = tester.widget<Tooltip>(find.ancestor(of: find.byKey(const ValueKey('avatar-$kimId')), matching: find.byType(Tooltip)).first);
      expect(tip.message, 'Kim @fedc-ba98');
      expect(memberColor(const SessionMember(id: kimId)), memberColor(const SessionMember(id: kimId, name: 'Other')),
          reason: 'the colour follows the member id, not the name');
    });
  });

  group('the copy rule at the doors and the hidden flag', () {
    testWidgets('export and its siblings refuse a session-only copy with one line', (tester) async {
      final s = AppState()..starting = false;
      addTearDown(s.dispose);
      s.project = ProjectDoc(id: 'song', name: 'Song');
      s.sessionCopy = session;
      session.sessionProjectId = 'song';
      await link.join(InviteLink.parse(inviteText()), name: 'Kim');
      late BuildContext ctx;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      }))));
      expect(refuseSessionCopy(ctx, s), isTrue);
      await tester.pump();
      expect(find.text(sessionOnlyReason), findsOneWidget);
      session.sessionProjectId = null;
      expect(refuseSessionCopy(ctx, s), isFalse);
    });

    testWidgets('with the flag off there is no session; on, the scope carries one', (tester) async {
      final s = AppState();
      addTearDown(s.dispose);
      CollabSession? seen;
      Widget probe() => Builder(builder: (c) {
            seen = CollabScope.of(c);
            return const SizedBox();
          });
      CollabFlag.debugOverride = false;
      addTearDown(() => CollabFlag.debugOverride = null);
      expect(CollabFlag.enabled, isFalse);
      await tester.pumpWidget(CollabHost(state: s, child: probe()));
      expect(seen, isNull);
      expect(s.sessionCopy, isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(CollabHost(state: s, session: session, child: probe()));
      expect(seen, same(session));
      expect(s.sessionCopy, same(session));
    });

    test('the flag is off in a build without the define', () {
      CollabFlag.debugOverride = null;
      expect(CollabFlag.enabled, const bool.fromEnvironment('CAW_COLLAB'));
    });
  });

  group('goldens', () {
    testWidgets('the sheet before a session, phone', (tester) async {
      await pumpGolden(tester, Scaffold(backgroundColor: Colors.transparent, body: SessionSheet(session: session)), goldenSizes['phone']!);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/session_start_phone.png'));
    });

    testWidgets('hosting with a knock, an invite and members, phone', (tester) async {
      await link.host(session.draft);
      await link.makeInvite(role: Role.collaborator, uses: 1);
      link.knocks = [const SessionKnock(id: 'k1', member: samId, address: '192.168.1.31')];
      link.members = [
        ...link.members,
        SessionMember(id: kimId, name: 'Kim', grants: grantsOf(Role.worker, assigned: ['lab12cd34'])),
      ];
      await pumpGolden(tester, Scaffold(backgroundColor: Colors.transparent, body: SessionSheet(session: session)), const Size(390, 1300));
      await expectLater(goldenScreen, matchesGoldenFile('goldens/session_hosting_phone.png'));
    });

    testWidgets('the consent, phone', (tester) async {
      await pumpGolden(
          tester,
          Scaffold(backgroundColor: Colors.transparent, body: JoinConsentSheet(invite: InviteLink.parse(inviteText()))),
          goldenSizes['phone']!);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/session_consent_phone.png'));
    });
  });
}

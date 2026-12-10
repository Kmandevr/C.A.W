// The live session's screens (lib/ui/collab/) over a fake link: the host card's settings with their defaults and the
// Advanced fold, invites made, shown, copied and revoked, knocks let in or refused, members' roles, copy grants,
// assignment, lock breaks and removal, the join card's invite checks and the consent before every join, leaving
// (a session-only copy is purged), the presence marks and the downloading chip, the copy rule at save and export,
// the hidden flag, and the sheet's goldens.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/collab/assets.dart';
import 'package:caw/model/collab/collab_flag.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/live_session.dart';
import 'package:caw/model/collab/project_tree.dart';
import 'package:caw/model/collab/rights.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/model/freeze.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_package.dart';
import 'package:caw/model/templates.dart';
import 'package:caw/platform/nsd.dart';
import 'package:caw/ui/collab/collab_scope.dart';
import 'package:caw/ui/collab/consent_sheet.dart';
import 'package:caw/ui/collab/copy_guard.dart';
import 'package:caw/ui/collab/presence_marks.dart';
import 'package:caw/ui/collab/session_sheet.dart';
import 'package:caw/ui/frame/sections.dart';
import 'package:caw/ui/shell.dart';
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
  ContributionRights? invitedRights;
  @override
  bool rightsFromHost = false;
  @override
  MemberCopies? hostCopies;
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
  int leaves = 0, cancels = 0;
  bool joinFails = false;

  /// setAccess answers false (not connected), or answers true without the host ever confirming it.
  bool accessFails = false, neverConfirms = false;

  /// A join waits on this while it is set (connecting).
  Completer<void>? joinGate;

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<void> host(HostDraft draft) async {
    hosted = draft;
    phase = SessionPhase.hosting;
    rights = draft.rights;
    rightsFromHost = true;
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
    if (accessFails) return false;
    access.add((member, grants));
    if (neverConfirms) return true;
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
    rights = invitedRights = ContributionRights.byWire(invite.terms);
    final gate = joinGate;
    if (gate != null) {
      phase = SessionPhase.connecting;
      changed();
      await gate.future;
      if (phase != SessionPhase.connecting) return; // cancelled
    }
    joined = (invite, name, password);
    phase = SessionPhase.joined;
    changed();
  }

  /// The host's welcome named [terms] and [copies].
  void welcome(ContributionRights terms, MemberCopies copies) {
    rights = terms;
    hostCopies = copies;
    rightsFromHost = true;
    changed();
  }

  @override
  Future<void> cancelJoin() async {
    cancels++;
    phase = SessionPhase.idle;
    changed();
  }

  @override
  Future<void> leave() async {
    leaves++;
    phase = SessionPhase.idle;
    members = [];
    rightsFromHost = false;
    hostCopies = null;
    changed();
  }

  /// The host ended the session or removed this device: the link goes idle by itself.
  void dropped() {
    phase = SessionPhase.idle;
    members = [];
    myGrants = [];
    changed();
  }
}

/// Lets the link's change events reach the session.
Future<void> settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

List<Grant> grantsOf(Role r, {bool copy = false, List<String> assigned = const []}) =>
    CollabSession.grantsFor(r, copy: copy, assigned: assigned);

Future<void> pumpSheet(WidgetTester tester, CollabSession s, {List<({String id, String name})> tracks = const [], Size size = const Size(390, 1700)}) async {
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
      link.myGrants = grantsOf(Role.collaborator); // the host took the copy grant back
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

  group('the review fixes in the model', () {
    test('the host ending the session or removing this device drops a session-only copy, as leaving does', () async {
      var purged = 0;
      session.onPurge = () async => purged++;
      await session.join(InviteLink.parse(inviteText()), name: 'Kim');
      session.sessionProjectId = 'song';
      link.dropped();
      await settle();
      expect(purged, 1);
      expect(session.sessionProjectId, isNull);

      // A copy grant seen before the removal (which empties the grants) is kept: a copy given can't be taken back.
      await session.join(InviteLink.parse(inviteText()), name: 'Kim');
      link.myGrants = grantsOf(Role.viewer, copy: true);
      link.changed();
      await settle();
      session.sessionProjectId = 'song';
      link.dropped();
      await settle();
      expect(purged, 1);
      expect(session.sessionProjectId, isNull);
    });

    test('the owner keeps the song while the session ends, not only while hosting', () async {
      await session.host();
      link.phase = SessionPhase.leaving;
      expect(session.mayKeepCopy, isTrue);
      var purged = 0;
      session.onPurge = () async => purged++;
      await session.leave();
      expect(purged, 0);
      expect(session.ownsSession, isFalse, reason: 'forgotten once the session is over');
    });

    test('shared with credit gives every member the copy grant; a role change keeps it', () async {
      expect(ContributionRights.sharedWithCredit.memberCopies, MemberCopies.everyone);
      expect(ContributionRights.ownerReserved.memberCopies, MemberCopies.none);
      expect(ContributionRights.eachKeepsOwn.memberCopies, MemberCopies.none);
      await link.host(session.draft..rights = ContributionRights.sharedWithCredit);
      final kim = SessionMember(id: kimId, grants: grantsOf(Role.viewer, copy: true));
      link.members = [...link.members, kim];
      expect(await session.setRole(kim, Role.collaborator), isTrue);
      expect(CollabSession.hasCopyGrant(link.access.last.$2), isTrue);
      expect(CollabSession.roleOf(link.members.last), MemberRole.collaborator);
    });

    test('the copy grant and the assignment change only themselves: a custom set stays custom', () async {
      await link.host(session.draft);
      const custom = [Grant(Capability.editCode, rootId), Grant(Capability.manageAccess, rootId)];
      link.members = [...link.members, const SessionMember(id: kimId, grants: custom)];
      SessionMember kim() => link.members.firstWhere((m) => m.id == kimId);
      expect(CollabSession.roleOf(kim()), MemberRole.custom);
      await session.setCopy(kim(), true);
      await session.assign(kim(), ['lab12cd34']);
      final g = {for (final x in link.access.last.$2) '${x.capability.name}@${x.scope}'};
      expect(g, {
        'editCode@$rootId', 'manageAccess@$rootId', 'renderExport@$rootId', 'editContent@lab12cd34', 'editCode@lab12cd34',
      });
      expect(CollabSession.roleOf(kim()), MemberRole.custom);
      await session.setCopy(kim(), false);
      expect(CollabSession.hasCopyGrant(kim().grants!), isFalse);
      expect(CollabSession.assignedOf(kim()), ['lab12cd34']);
    });

    test('the host\'s own rights are checked against the invite\'s unsigned word', () async {
      await session.join(InviteLink.parse(inviteText()), name: 'Kim');
      expect(session.rightsDiffer, isFalse, reason: 'nothing from the host yet');
      link.welcome(ContributionRights.ownerReserved, MemberCopies.none);
      expect(session.rightsDiffer, isFalse);
      link.welcome(ContributionRights.ownerReserved, MemberCopies.everyone);
      expect(session.rightsDiffer, isTrue, reason: 'copies for everyone are not what "reserved" said');
      link.welcome(ContributionRights.sharedWithCredit, MemberCopies.everyone);
      expect(session.needsConsent, isTrue);
      session.acceptRights();
      expect(session.needsConsent, isFalse);
      await session.leave();
      await session.join(InviteLink.parse(inviteText(terms: null)), name: 'Kim');
      link.welcome(ContributionRights.ownerReserved, MemberCopies.none);
      expect(session.needsConsent, isFalse, reason: 'an invite naming none was shown as reserved, and agreed to');
    });

    test('a session-only copy is refused in the model: template, project file, restore and renders', () async {
      final s = AppState()..starting = false;
      addTearDown(s.dispose);
      s.project = ProjectDoc(id: 'song', name: 'Song');
      s.sessionCopy = session;
      session.sessionProjectId = 'song';
      await session.join(InviteLink.parse(inviteText()), name: 'Kim');
      expect(() => s.saveProjectTemplate('Mine'), throwsA(isA<SessionCopyRefused>()));
      await expectLater(s.writeProjectFile(const [], const {}), throwsA(isA<SessionCopyRefused>()));
      expect(await s.restoreProjectVersion('any'), isFalse);
      final layer = LayerDoc(id: 'l1', name: 'Bass', color: 0);
      expect(await s.freezeTrack(layer).done, sessionOnlyReason);
      expect(await s.bounceTrack(layer).done, sessionOnlyReason);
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
      await tester.pumpAndSettle();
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

    testWidgets('quick changes build on each other until the host confirms; an unconfirmed or failed one says so', (tester) async {
      link.neverConfirms = true;
      link.members = [...link.members, SessionMember(id: kimId, name: 'Kim', grants: grantsOf(Role.collaborator))];
      await pumpSheet(tester, session, tracks: [(id: 'lab12cd34', name: 'Bass')]);
      await tester.tap(find.textContaining('@fedc-ba98').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('session-switch-copy-$kimId')));
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('member-status-$kimId'))).data, contains('keeps a copy'),
          reason: 'shown as made while the host confirms');
      await tester.tap(find.byKey(ValueKey('assign-$kimId-lab12cd34')));
      await tester.pump();
      expect(CollabSession.hasCopyGrant(link.access.last.$2), isTrue, reason: 'the second change keeps the first');
      expect(link.access.last.$2.any((g) => g.scope == 'lab12cd34'), isTrue);
      await tester.pump(const Duration(seconds: 11));
      expect(find.byKey(const ValueKey('members-error')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('member-status-$kimId'))).data, contains('session-only copy'),
          reason: 'back to what the host says');

      link.neverConfirms = false;
      link.accessFails = true;
      await tester.tap(find.byKey(const ValueKey('session-switch-copy-$kimId')));
      await tester.pumpAndSettle();
      expect(find.textContaining('isn\'t connected'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('member-status-$kimId'))).data, contains('session-only copy'));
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

    testWidgets('a join can be cancelled while it connects', (tester) async {
      link.joinGate = Completer<void>();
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
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Connecting…'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('join-cancel')));
      await tester.pumpAndSettle();
      expect(link.cancels, 1);
      link.joinGate!.complete();
      await tester.pumpAndSettle();
      expect(link.joined, isNull, reason: 'the cancelled join never became a session');
      expect(find.byKey(const ValueKey('join-cancel')), findsNothing);
      expect(find.byKey(const ValueKey('host-card')), findsOneWidget);
    });

    testWidgets('the host\'s own rights differing from the invite\'s ask again before going on', (tester) async {
      await session.join(InviteLink.parse(inviteText()), name: 'Kim');
      link.welcome(ContributionRights.sharedWithCredit, MemberCopies.everyone);
      await pumpSheet(tester, session);
      expect(find.byKey(const ValueKey('session-rights-changed')), findsOneWidget);
      expect(find.text('Shared with credit'), findsOneWidget);
      expect(find.textContaining('The invite said "All rights reserved by the owner"'), findsOneWidget);
      expect(find.byKey(const ValueKey('session-leave')), findsOneWidget, reason: 'or leave');
      await tester.tap(find.byKey(const ValueKey('rights-accept')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('session-joined')), findsOneWidget);
    });

    testWidgets('the consent shows the whole pinned key on request', (tester) async {
      tester.view.physicalSize = const Size(390, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(theme: Neon.theme(), home: Scaffold(body: JoinConsentSheet(invite: InviteLink.parse(inviteText())))));
      expect(find.byKey(const ValueKey('consent-key')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('consent-key-toggle')));
      await tester.pump();
      final shown = tester.widget<SelectableText>(find.byKey(const ValueKey('consent-key'))).data!;
      expect(shown.replaceAll(RegExp(r'\s'), ''), 'cd' * 32);
      expect(shown, startsWith('cdcd cdcd'));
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

    testWidgets('with the flag off no session opens, whatever would open one', (tester) async {
      final s = AppState();
      addTearDown(s.dispose);
      CollabSession? seen;
      Widget probe() => Builder(builder: (c) {
            seen = CollabScope.of(c);
            return const SizedBox();
          });
      CollabFlag.debugOverride = false;
      debugOpenLiveSession = () async => session;
      addTearDown(() {
        CollabFlag.debugOverride = null;
        debugOpenLiveSession = null;
      });
      expect(await openLiveSession(), isNull);
      await tester.pumpWidget(CollabHost(state: s, child: probe()));
      await tester.pump();
      expect(seen, isNull);
      expect(s.sessionCopy, isNull);
    });

    testWidgets('with the flag on the host opens the session, ties it to the app state and disposes it', (tester) async {
      final s = AppState();
      addTearDown(s.dispose);
      CollabSession? seen;
      var disposed = 0;
      final live = CollabSession(link, onDispose: () async => disposed++);
      CollabFlag.debugOverride = true;
      debugOpenLiveSession = () async => live;
      addTearDown(() {
        CollabFlag.debugOverride = null;
        debugOpenLiveSession = null;
      });
      await tester.pumpWidget(CollabHost(state: s, child: Builder(builder: (c) {
        seen = CollabScope.of(c);
        return const SizedBox();
      })));
      await tester.pump();
      expect(seen, same(live));
      expect(s.sessionCopy, same(live));
      expect(live.onPurge, isNotNull);
      await tester.pumpWidget(const SizedBox());
      expect(disposed, 1);
      expect(s.sessionCopy, isNull);
    });

    testWidgets('a session that opens after the host is gone is disposed, not left listening', (tester) async {
      final s = AppState();
      addTearDown(s.dispose);
      final gate = Completer<CollabSession?>();
      var disposed = 0;
      await tester.pumpWidget(CollabHost(state: s, open: () => gate.future, child: const SizedBox()));
      await tester.pumpWidget(const SizedBox());
      gate.complete(CollabSession(link, onDispose: () async => disposed++));
      await tester.pump();
      expect(disposed, 1);
      expect(s.sessionCopy, isNull);
    });

    test('the flag is off in tests and on only in the Android and Windows release builds', () {
      // Owner, 2026-12-04: collaboration is switched on in the released apps (app.yml's two release builds).
      CollabFlag.debugOverride = null;
      expect(const bool.fromEnvironment('CAW_COLLAB'), isFalse);
      expect(CollabFlag.enabled, isFalse);
      final workflows = Directory('../.github/workflows');
      expect(workflows.existsSync(), isTrue);
      for (final f in workflows.listSync().whereType<File>()) {
        final text = f.readAsStringSync();
        final uses = 'CAW_COLLAB'.allMatches(text).length;
        final isApp = f.uri.pathSegments.last == 'app.yml';
        expect(uses, isApp ? 2 : 0, reason: f.path);
        if (isApp) {
          for (final m in RegExp(r'CAW_COLLAB=(\w+)').allMatches(text)) {
            expect(m.group(1), 'true', reason: f.path);
          }
        }
      }
    });
  });

  group('the shell with the flag off and on (needs CAW_LIB)', () {
    final lib = Platform.environment['CAW_LIB'];
    final skip = lib == null || lib.isEmpty;

    AppState app() {
      final a = AppState();
      a.engine = Engine.create();
      a.project = a.demoProject();
      a.selectedModuleId = a.project.modules.first.id;
      a.ready = true;
      a.starting = false;
      return a;
    }

    Future<void> pumpShell(WidgetTester tester, AppState a) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(theme: Neon.theme(), home: Shell(state: a)));
      await tester.pumpAndSettle();
      SectionController.of(tester.element(find.byType(Scaffold).first)).show(Section.arrange);
      await tester.pumpAndSettle();
    }

    Future<bool> menuHasSession(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('project-menu')).first);
      await tester.pumpAndSettle();
      final has = find.byKey(const ValueKey('menu-item-Live session and AI…')).evaluate().isNotEmpty;
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      return has;
    }

    testWidgets('off: no session entry in the project menu, no avatars in the status row, no track marks', (tester) async {
      CollabFlag.debugOverride = false;
      debugOpenLiveSession = () async => session;
      addTearDown(() {
        CollabFlag.debugOverride = null;
        debugOpenLiveSession = null;
      });
      final a = app();
      addTearDown(a.dispose);
      await pumpShell(tester, a);
      expect(find.byType(PresenceStrip), findsNothing);
      expect(find.byType(TrackPresenceMarks), findsNothing);
      expect(await menuHasSession(tester), isFalse);
    }, skip: skip);

    testWidgets('on: the entry, the avatars and a member\'s mark on its track', (tester) async {
      CollabFlag.debugOverride = true;
      debugOpenLiveSession = () async => session;
      addTearDown(() {
        CollabFlag.debugOverride = null;
        debugOpenLiveSession = null;
      });
      final a = app();
      addTearDown(a.dispose);
      await link.host(session.draft);
      final track = a.project.layers.firstWhere((l) => !l.isFolder);
      final node = ProjectTree.trackNodes(a.project)[track.id]!;
      link.members = [...link.members, SessionMember(id: kimId, name: 'Kim', grants: grantsOf(Role.collaborator), selection: [node])];
      await pumpShell(tester, a);
      expect(find.byType(PresenceStrip), findsWidgets);
      expect(find.byKey(ValueKey('track-marks-$node')), findsWidgets);
      expect(await menuHasSession(tester), isTrue);
    }, skip: skip);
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

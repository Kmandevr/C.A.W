// The live session link (lib/model/collab/live_link.dart) end to end on localhost, with fake host-service and
// discovery platforms: a device hosts (its own client joins as the owner), makes an invite that names the session's
// rights, a second device joins it through the knock and gets the host's own rights in the welcome, the host sees its
// name and grants, gives it a copy and takes its role down, and leaving keeps a copy holder's fetched sounds; a member
// without a copy loses its cache, and its open copy when the host removes it; a join is cancelled while it knocks; a
// crash's leftover cache is swept at start.
import 'dart:io';

import 'package:caw/model/collab/hosting.dart';
import 'package:caw/model/collab/identity.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/live_link.dart';
import 'package:caw/model/collab/rights.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_hosting_test.dart' show FakeDiscovery, FakeService;

Future<void> until(bool Function() f, String what, {Duration within = const Duration(seconds: 20)}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

LiveCollabLink link(Directory root, String name) {
  final discovery = FakeDiscovery();
  final base = Directory('${root.path}/$name')..createSync();
  return LiveCollabLink(
    hosting: SessionHosting(service: FakeService(), discovery: discovery, dataDir: Directory('${base.path}/hosted')),
    discovery: discovery,
    identity: () => CollabIdentity.open(base: base),
    cacheRoot: Directory('${base.path}/cache'),
    appVersion: '1.1.4-test',
  );
}

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('caw_live_link_'));
  tearDown(() => root.deleteSync(recursive: true));

  test('host, invite, knock, admit, grants, copy, leave', () async {
    final host = CollabSession(link(root, 'host'))
      ..draft.name = 'Band'
      ..draft.rights = ContributionRights.ownerReserved;
    final member = CollabSession(link(root, 'kim'));
    addTearDown(() async {
      await member.leave();
      await host.leave();
    });

    await host.host();
    expect(host.phase, SessionPhase.hosting);
    await until(() => host.link.myGrants.isNotEmpty, 'the owner\'s own client joined');
    expect(host.mayKeepCopy, isTrue, reason: 'the host keeps the song');
    expect(host.link.members.single.isOwner, isTrue);

    final invite = await host.link.makeInvite(role: Role.collaborator, uses: 1);
    expect(invite.link.terms, 'reserved');
    final parsed = InviteLink.parse(invite.text);
    expect(ContributionRights.byWire(parsed.terms), ContributionRights.ownerReserved);

    final joining = member.join(parsed, name: 'Kim');
    await until(() => host.link.knocks.isNotEmpty, 'the knock');
    await until(() => member.phase == SessionPhase.knocking, 'kim told she is knocking');
    host.link.admit(host.link.knocks.single.id);
    await joining;
    expect(member.phase, SessionPhase.joined);
    expect(member.link.rights, ContributionRights.ownerReserved);
    await until(() => member.link.myGrants.isNotEmpty, 'kim\'s grants');
    expect(member.link.rightsFromHost, isTrue, reason: 'the welcome named the host\'s own terms');
    expect(member.link.hostCopies, MemberCopies.none);
    expect(member.rightsDiffer, isFalse);
    expect(member.mayKeepCopy, isFalse, reason: 'all rights reserved: no copy until the host gives one');

    SessionMember? kim() => host.link.members.where((m) => m.id == member.link.self).firstOrNull;
    await until(() => kim()?.name == 'Kim' && kim()?.grants != null, 'kim on the host\'s list with her name');
    expect(CollabSession.roleOf(kim()!), MemberRole.collaborator);

    expect(await host.setCopy(kim()!, true), isTrue);
    await until(() => member.mayKeepCopy, 'the copy grant reached kim');
    await until(() => CollabSession.hasCopyGrant(kim()!.grants!), 'the host\'s roster shows it');
    expect(await host.setRole(kim()!, Role.viewer), isTrue);
    await until(() => CollabSession.roleOf(kim()!) == MemberRole.viewer, 'kim is a viewer');
    expect(CollabSession.hasCopyGrant(kim()!.grants!), isTrue, reason: 'a role change keeps the copy grant');
    expect(await host.assign(kim()!, ['lab12cd34']), isTrue);
    await until(() => CollabSession.roleOf(kim()!) == MemberRole.worker, 'kim is a worker on her track');
    expect(CollabSession.assignedOf(kim()!), ['lab12cd34']);

    final cache = Directory('${root.path}/kim/cache/${parsed.sessionId}');
    Directory('${cache.path}/blobs').createSync(recursive: true);
    var purged = 0;
    member.onPurge = () async => purged++;
    await member.leave();
    expect(member.phase, SessionPhase.idle);
    expect(cache.existsSync(), isFalse, reason: 'out of the swept cache');
    expect(Directory('${root.path}/kim/kept/${parsed.sessionId}/blobs').existsSync(), isTrue,
        reason: 'a copy holder keeps the sounds it fetched');
    expect(purged, 0, reason: 'and its copy');
    await until(() => kim()?.connected == false || kim() == null, 'kim gone from the host');

    await host.leave();
    expect(host.phase, SessionPhase.idle);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('removed by the host, a member without a copy loses its cache and its open copy', () async {
    final host = CollabSession(link(root, 'host'))..draft.rights = ContributionRights.ownerReserved;
    final member = CollabSession(link(root, 'kim'));
    addTearDown(() async {
      await member.leave();
      await host.leave();
    });
    await host.host();
    final invite = InviteLink.parse((await host.link.makeInvite(role: Role.collaborator, uses: 1)).text);
    final joining = member.join(invite, name: 'Kim');
    await until(() => host.link.knocks.isNotEmpty, 'the knock');
    host.link.admit(host.link.knocks.single.id);
    await joining;
    await until(() => member.link.myGrants.isNotEmpty, 'kim\'s grants');
    final cache = Directory('${root.path}/kim/cache/${invite.sessionId}');
    Directory('${cache.path}/blobs').createSync(recursive: true);
    var purged = 0;
    member
      ..sessionProjectId = 'song'
      ..onPurge = () async => purged++;
    SessionMember? kim() => host.link.members.where((m) => m.id == member.link.self).firstOrNull;
    await until(() => kim()?.grants != null, 'kim on the host\'s list');
    expect(await host.remove(kim()!), isTrue);
    await until(() => member.phase == SessionPhase.idle, 'kim dropped', within: const Duration(seconds: 30));
    await until(() => purged == 1, 'kim\'s session-only copy dropped');
    expect(member.sessionProjectId, isNull);
    expect(cache.existsSync(), isFalse);
    expect(member.link.problem, contains('removed you'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a join cancelled while it knocks closes its connection and leaves the door empty', () async {
    final host = CollabSession(link(root, 'host'));
    final member = CollabSession(link(root, 'kim'));
    addTearDown(() async {
      await member.leave();
      await host.leave();
    });
    await host.host();
    final invite = InviteLink.parse((await host.link.makeInvite(role: Role.collaborator, uses: 1)).text);
    final joining = member.join(invite, name: 'Kim');
    await until(() => member.phase == SessionPhase.knocking, 'kim knocking');
    await member.cancelJoin();
    expect(member.phase, SessionPhase.idle);
    await joining; // returns without an error: the person gave up
    await until(() => host.link.knocks.isEmpty, 'the knock gone from the host\'s door');
    expect(member.link.problem, isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a cache a crash left behind is swept when the link is made', () {
    final left = Directory('${root.path}/kim/cache/AbCdEfGhIjKlMnOp/blobs')..createSync(recursive: true);
    File('${left.path}/${'a' * 64}').writeAsStringSync('x');
    link(root, 'kim');
    expect(left.parent.existsSync(), isFalse);
  });
}

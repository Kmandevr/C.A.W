// The live session link (lib/model/collab/live_link.dart) end to end on localhost, with fake host-service and
// discovery platforms: a device hosts (its own client joins as the owner), makes an invite that names the session's
// rights, a second device joins it through the knock, the host sees its name and grants, gives it a copy and takes
// its role down, and leaving deletes the member's session cache.
import 'dart:async';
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
    expect(member.phase, SessionPhase.knocking);
    host.link.admit(host.link.knocks.single.id);
    await joining;
    expect(member.phase, SessionPhase.joined);
    expect(member.link.rights, ContributionRights.ownerReserved);
    await until(() => member.link.myGrants.isNotEmpty, 'kim\'s grants');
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
    cache.createSync(recursive: true);
    Directory('${cache.path}/blobs').createSync();
    await member.leave();
    expect(member.phase, SessionPhase.idle);
    expect(cache.existsSync(), isFalse, reason: 'leaving deletes the session\'s fetched sounds');
    await until(() => kim()?.connected == false || kim() == null, 'kim gone from the host');

    await host.leave();
    expect(host.phase, SessionPhase.idle);
  }, timeout: const Timeout(Duration(minutes: 2)));
}

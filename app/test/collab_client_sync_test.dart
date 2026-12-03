// caw_collab's client sync engine: optimistic edits and confirmed shadows, per-change statuses, the host's key
// tie-break, drafts (offline and refused for permission), the persisted queue in memory and in files, resume with
// dedupe after a lost ack, bounds, and malformed host messages that are dropped without harm.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

SyncClient client(HostRig rig, String id, {ClientStore? store, ClientSettings settings = const ClientSettings(), String? invite}) =>
    SyncClient.create(
        schema: hostSchema, member: id, store: store ?? MemoryClientStore(), version: goodVersion(), invite: invite,
        token: id == owner ? ownerToken : null, settings: settings, clock: rig.clock.call, random: Random(id.length));

SyncClient restore(HostRig rig, ClientStore store, {ClientSettings settings = const ClientSettings()}) =>
    SyncClient.restore(schema: hostSchema, store: store, version: goodVersion(), settings: settings, clock: rig.clock.call)!;

Future<MemoryClientLink> join(HostRig rig, SyncClient c) async {
  final l = MemoryClientLink.open(rig.net, c);
  await rig.net.settle();
  return l;
}

InsertOp track(String id, {String parent = rootId, String key = 'V', String name = 'n'}) => InsertOp(
    parent: parent, list: parent == rootId ? 'tracks' : 'items', node: id, key: key, kind: 'track', fields: {'name': name},
    author: 'x', clientSeq: 0, baseSeq: 0);

SetOp setName(String id, String name) => SetOp(node: id, field: 'name', value: name, author: 'x', clientSeq: 0, baseSeq: 0);

String text(CollabTree t) => canonicalJson(t.snapshot());

void main() {
  useTestFloor();

  test('an edit shows at once, is pending, then confirmed with its seq', () async {
    final rig = HostRig();
    final c = client(rig, owner);
    await join(rig, c);
    expect(c.joined && c.hasState, isTrue);
    final seen = <Change>[];
    c.onChange = seen.add;
    final ch = c.edit(track(nid(1)));
    expect(ch.status, ChangeStatus.pending);
    expect(ch.op.author, owner);
    expect(c.view.isVisible(nid(1)), isTrue);
    expect(c.confirmed.node(nid(1)), isNull, reason: 'the shadow holds only what the host confirmed');
    await rig.net.settle();
    expect(c.change(ch.id)!.status, ChangeStatus.confirmed);
    expect(c.change(ch.id)!.seq, 1);
    expect(seen.map((s) => s.status), [ChangeStatus.pending, ChangeStatus.confirmed]);
    expect(c.changes, isEmpty);
    expect(c.confirmedSeq, 1);
    expect(text(c.confirmed), hostText(rig.host));
    expect(text(c.view), hostText(rig.host));
  });

  test('the host\'s key tie-break reaches both members', () async {
    final rig = HostRig();
    final a = client(rig, owner), b = client(rig, 'kim');
    await join(rig, a);
    await join(rig, b);
    a.edit(track(nid(1), key: 'V'));
    b.edit(track(nid(2), key: 'V'));
    await rig.net.settle();
    expect(text(a.view), hostText(rig.host));
    expect(text(b.view), hostText(rig.host));
    final keys = {rig.host.tree.node(nid(1))!.key, rig.host.tree.node(nid(2))!.key};
    expect(keys.length, 2, reason: 'the second insert got a suffixed key');
    final second = [...a.history, ...b.history].firstWhere((c) => c.seq == 2);
    expect((second.op as InsertOp).key, isNot('V'));
  });

  test('a change that no longer fits is rejected with its reason and leaves the view', () async {
    final rig = HostRig();
    final a = client(rig, owner), b = client(rig, 'kim');
    await join(rig, a);
    a.edit(track(nid(1)));
    await rig.net.settle();
    await join(rig, b);
    a.edit(DeleteOp(node: nid(1), author: 'x', clientSeq: 0, baseSeq: 0));
    final late = b.edit(setName(nid(1), 'mine'));
    expect(b.view.node(nid(1))!.fields['name'], 'mine');
    await rig.net.settle();
    final got = b.change(late.id)!;
    expect(got.status, ChangeStatus.rejected);
    expect(got.reason, OpRejected.targetDeleted);
    expect(got.message, isNotEmpty);
    expect(b.view.isVisible(nid(1)), isFalse);
    expect(text(b.view), hostText(rig.host));
  });

  test('an edit that does not apply locally throws and changes nothing', () async {
    final rig = HostRig();
    final c = client(rig, owner);
    await join(rig, c);
    expect(() => c.edit(setName(nid(9), 'x')), throwsA(isA<OpRejected>()));
    expect(() => c.edit(SetOp(node: nid(9), field: 'Bad-name', value: 1, author: 'x', clientSeq: 0, baseSeq: 0)), throwsA(isA<OpRejected>()));
    expect(c.changes, isEmpty);
    expect(() => client(rig, 'kim').edit(track(nid(1))), throwsStateError, reason: 'no state before the first catch-up');
  });

  test('a change refused for permission becomes a draft, later edits join it, and it can be published', () async {
    final rig = HostRig(cfg: config(lobby: Lobby.private, invites: {inviteSecretHash('view-invite'): Role.viewer}));
    final o = client(rig, owner), v = client(rig, 'vic', invite: 'view-invite');
    await join(rig, o);
    o.edit(track(nid(1)));
    await rig.net.settle();
    await join(rig, v);
    expect(v.grants.map((g) => g.capability), [Capability.view]);
    final ch = v.edit(setName(nid(1), 'vic was here'));
    await rig.net.settle();
    final d = v.change(ch.id)!;
    expect(d.status, ChangeStatus.draft);
    expect(d.reason, HostReject.permission);
    expect(v.view.node(nid(1))!.fields['name'], 'vic was here', reason: 'a draft stays in the local view');
    expect(v.confirmed.node(nid(1))!.fields['name'], 'n');
    final next = v.edit(setName(nid(1), 'again'));
    expect(next.status, ChangeStatus.draft, reason: 'edits made while drafts wait are drafts too');
    // The owner grants editing; the drafts go out under new op ids and are confirmed.
    o.edit(AccessOp(member: 'vic', grants: Role.collaborator.grants, author: 'x', clientSeq: 0, baseSeq: 0));
    await rig.net.settle();
    expect(v.grants.length, Role.collaborator.grants.length, reason: 'a confirmed access op updates the grants');
    final sent = v.publishDrafts();
    expect(sent.map((s) => s.status), everyElement(ChangeStatus.pending));
    expect(sent.first.clientSeq, greaterThan(ch.clientSeq!));
    await rig.net.settle();
    expect(v.change(ch.id)!.status, ChangeStatus.confirmed);
    expect(v.change(next.id)!.status, ChangeStatus.confirmed);
    expect(rig.host.tree.node(nid(1))!.fields['name'], 'again');
    expect(text(o.view), hostText(rig.host));
  });

  test('offline edits are drafts by default, and discarding drops them from the view', () async {
    final rig = HostRig();
    final c = client(rig, owner);
    await join(rig, c);
    c.disconnect();
    final ch = c.edit(track(nid(1)));
    expect(ch.status, ChangeStatus.draft);
    await join(rig, c);
    expect(rig.host.seq, 0, reason: 'a draft is not sent at a reconnect');
    c.discardDrafts();
    expect(c.change(ch.id)!.status, ChangeStatus.rejected);
    expect(c.change(ch.id)!.reason, Change.discarded);
    expect(c.view.node(nid(1)), isNull);
    final again = c.edit(track(nid(2)));
    expect(again.status, ChangeStatus.pending);
    await rig.net.settle();
    expect(rig.host.tree.node(nid(2)), isNotNull);
  });

  test('the pending queue survives a restart and is sent at the next join', () async {
    final rig = HostRig();
    final store = MemoryClientStore();
    const s = ClientSettings(holdOfflineEdits: false);
    var c = client(rig, owner, store: store, settings: s);
    await join(rig, c);
    c.edit(track(nid(1)));
    await rig.net.settle();
    c.checkpoint();
    c.disconnect();
    final a = c.edit(track(nid(2)));
    final b = c.edit(setName(nid(2), 'kept'));
    expect(a.status, ChangeStatus.pending);
    // The device restarts: only the store is left.
    c = restore(rig, store, settings: s);
    expect(c.confirmedSeq, 1);
    expect(c.changes.map((x) => x.id), [a.id, b.id]);
    expect(c.view.node(nid(2))!.fields['name'], 'kept');
    await join(rig, c);
    expect(c.changes, isEmpty);
    expect(rig.host.tree.node(nid(2))!.fields['name'], 'kept');
    expect(text(c.confirmed), hostText(rig.host));
    // Op ids keep counting after the restart.
    final next = c.edit(track(nid(3)));
    expect(next.clientSeq, greaterThan(b.clientSeq!));
  });

  test('a file store keeps the queue and the shadow across a restart', () async {
    final dir = Directory.systemTemp.createTempSync('caw_client_store');
    addTearDown(() => dir.deleteSync(recursive: true));
    final rig = HostRig();
    var c = client(rig, owner, store: FileClientStore(dir));
    await join(rig, c);
    c.edit(track(nid(1)));
    await rig.net.settle();
    c.checkpoint();
    c.disconnect();
    final d = c.edit(track(nid(2)));
    c = restore(rig, FileClientStore(dir));
    expect(c.hasState, isTrue);
    expect(c.drafts.single.id, d.id);
    expect(c.view.node(nid(2)), isNotNull);
    expect(() => client(rig, owner, store: FileClientStore(dir)), throwsStateError, reason: 'create never overwrites a member');
    FileClientStore(dir).clear();
    expect(SyncClient.restore(schema: hostSchema, store: FileClientStore(dir), version: goodVersion()), isNull);
  });

  test('after a lost ack the change is sent again under its op id and ordered once', () async {
    final rig = HostRig();
    final c = client(rig, owner);
    final link = await join(rig, c);
    c.edit(track(nid(1)));
    await rig.net.deliver(); // The submit reaches the host; its ack waits on the wire.
    expect(rig.host.seq, 1);
    rig.net.hangUp(link.conn); // The connection drops with the ack.
    c.closed(link, 'lost');
    expect(c.pendingCount, 1);
    await join(rig, c);
    expect(rig.host.seq, 1, reason: 'the resend was deduped');
    expect(c.changes, isEmpty);
    expect(c.history.single.status, ChangeStatus.confirmed);
    expect(c.history.single.seq, 1);
    expect(text(c.confirmed), hostText(rig.host));
  });

  test('an unanswered submit is sent again after the resend time', () async {
    final rig = HostRig(faults: const NetworkFaults(drop: 1));
    final c = client(rig, owner);
    rig.net.faults = NetworkFaults.none;
    await join(rig, c);
    rig.net.faults = const NetworkFaults(drop: 1);
    c.edit(track(nid(1)));
    await rig.net.settle(); // Lost.
    expect(rig.host.seq, 0);
    rig.net.faults = NetworkFaults.none;
    c.tick();
    await rig.net.settle();
    expect(rig.host.seq, 0, reason: 'too soon to resend');
    rig.clock.now += const ClientSettings().resendAfterMs;
    c.tick();
    await rig.net.settle();
    expect(rig.host.seq, 1);
    expect(c.changes, isEmpty);
  });

  test('a gap in the confirmed order is asked for again', () async {
    final rig = HostRig();
    final a = client(rig, owner), b = client(rig, 'kim');
    await join(rig, a);
    await join(rig, b);
    rig.net.faults = const NetworkFaults(drop: 1);
    a.edit(track(nid(1)));
    await rig.net.deliver(); // a's submit is lost too.
    rig.net.faults = NetworkFaults.none;
    a.tick();
    rig.clock.now += 2000;
    a.tick();
    await rig.net.settle();
    expect(rig.host.seq, 1);
    // b missed nothing here; now lose b's copy of the next broadcast and send a third op.
    rig.net.faults = const NetworkFaults(drop: 1);
    a.edit(track(nid(2)));
    await rig.net.deliver(); // submit: dropped
    rig.net.faults = NetworkFaults.none;
    rig.clock.now += 2000;
    a.tick();
    await rig.net.deliver(); // submit arrives
    rig.net.faults = const NetworkFaults(drop: 1);
    await rig.net.deliver(); // a's ack: lost
    await rig.net.deliver(); // b's broadcast: lost
    rig.net.faults = NetworkFaults.none;
    expect(b.confirmedSeq, 1);
    rig.clock.now += const ClientSettings().syncEveryMs;
    b.tick();
    rig.clock.now += 2000;
    a.tick();
    await rig.net.settle();
    expect(b.confirmedSeq, 2);
    expect(a.changes, isEmpty);
    expect(text(a.confirmed), hostText(rig.host));
    expect(text(b.confirmed), hostText(rig.host));
  });

  test('a full queue throws ClientFull', () async {
    final rig = HostRig();
    final c = client(rig, owner, settings: const ClientSettings(maxLocalChanges: 2));
    await join(rig, c);
    c.disconnect();
    c.edit(track(nid(1)));
    c.edit(track(nid(2)));
    expect(() => c.edit(track(nid(3))), throwsA(isA<ClientFull>()));
    expect(c.changes.length, 2);
    expect(const ClientSettings(maxBatchOps: 0).problem, isNotNull);
    expect(() => client(rig, 'kim', settings: const ClientSettings(maxBatchOps: 100000)), throwsArgumentError);
  });

  test('malformed host messages are dropped whole and never throw', () async {
    final rig = HostRig();
    final c = client(rig, owner);
    final link = await join(rig, c);
    c.edit(track(nid(1)));
    await rig.net.settle();
    final before = text(c.confirmed);
    final cs = c.edit(setName(nid(1), 'x')).clientSeq!;
    final inputs = [
      'not json',
      '[' * 5000,
      '{"t":"ops","epoch":1}',
      '{"t":"nope","epoch":1}',
      '{"t":"ack","epoch":1,"clientSeq":-1,"seq":1}',
      jsonEncode({'t': 'ops', 'epoch': 1, 'ops': [setName(nid(1), 'evil').withHeader(author: owner, clientSeq: 1, baseSeq: 0).toJson()]}),
      jsonEncode({'t': 'ack', 'epoch': 1, 'clientSeq': cs, 'seq': 0}),
      jsonEncode({'t': 'ack', 'epoch': 1, 'clientSeq': cs, 'seq': 9, 'key': 'bad key!'}),
      jsonEncode({'t': 'catchup', 'epoch': 1, 'snapshotSeq': 50, 'snapshot': {'schema': 'wrong', 'nodes': {}}, 'ops': []}),
      jsonEncode({'t': 'catchup', 'epoch': 1, 'snapshotSeq': 50, 'snapshot': 'x', 'ops': []}),
      jsonEncode({'t': 'welcome', 'epoch': 1, 'sessionId': 's', 'seq': 1, 'grants': [], 'owner': owner, 'token': 'short'}),
    ];
    for (final t in inputs) {
      c.receiveText(t, link);
    }
    expect(c.malformed, inputs.length - 1, reason: 'the repeated welcome is ignored as a duplicate: ${c.lastProblem}');
    expect(text(c.confirmed), before);
    expect(c.changes.single.status, ChangeStatus.pending);
    // A confirmed op that doesn't apply means the shadow lost the host: the client drops the connection and asks
    // for a whole snapshot next time.
    c.receiveText(jsonEncode({
      't': 'ops',
      'epoch': 1,
      'ops': [setName(nid(7), 'ghost').withHeader(author: 'kim', clientSeq: 1, baseSeq: 0, seq: 2, time: 1).toJson()],
    }), link);
    expect(c.connected, isFalse);
    expect(text(c.confirmed), before);
    await rig.net.settle();
    await join(rig, c);
    expect(c.changes, isEmpty);
    expect(text(c.confirmed), hostText(rig.host));
    // Messages from an older host epoch or an old connection are ignored.
    c.receiveText(jsonEncode({'t': 'ops', 'epoch': 0, 'ops': []}), link);
    expect(c.malformed, inputs.length);
  });

  test('an unreadable store is refused, never half-used', () {
    final store = MemoryClientStore();
    final rig = HostRig();
    client(rig, owner, store: store);
    store.queue.write(utf8.encode('{"v":1,"member":"owner1","token":"t","epoch":0,"nextClientSeq":1,"nextId":1,"entries":[]}'));
    expect(() => restore(rig, store), throwsA(isA<CollabDecodeError>()));
    store.queue.write(utf8.encode('[]'));
    expect(() => restore(rig, store), throwsA(isA<CollabDecodeError>()));
    // A queue that fails its CRC is damaged, not absent: neither restore nor create starts a fresh member over it.
    store.queue.framed![9] ^= 1;
    expect(() => restore(rig, store), throwsA(isA<CollabDecodeError>()));
    expect(() => client(rig, owner, store: store), throwsStateError);
    store.clear();
    expect(SyncClient.restore(schema: hostSchema, store: store, version: goodVersion()), isNull, reason: 'an empty store holds no member');
  });

  group('op ids after a lost store', () {
    test('the welcome carries the highest op id the host handled from the member, also after a recovery', () async {
      final rig = HostRig();
      final c = client(rig, owner);
      await join(rig, c);
      c.edit(track(nid(1)));
      await rig.net.settle();
      c.edit(setName(nid(1), 'a'));
      c.edit(setName(nid(1), 'b'));
      await rig.net.settle();
      c.disconnect();
      final seen = <HostMessage>[];
      final probe = _Probe(seen);
      final conn = rig.net.open(probe);
      rig.net.post(conn, Hello(epoch: 1, member: owner, version: goodVersion(), token: ownerToken));
      await rig.net.settle();
      expect(seen.whereType<Welcome>().single.lastClientSeq, 3);
      rig.recover();
      seen.clear();
      final conn2 = rig.net.open(probe);
      rig.net.post(conn2, Hello(epoch: 1, member: owner, version: goodVersion(), token: ownerToken));
      await rig.net.settle();
      expect(seen.whereType<Welcome>().single.lastClientSeq, 3, reason: 'the dedupe memory is in the snapshot and log');
      // The codec: absent reads as null (an older host), negative is refused.
      final w = decodeHostMessage(encodeMessage(Welcome(epoch: 1, sessionId: 's', seq: 0, grants: const [], owner: owner, lastClientSeq: 7)));
      expect((w as Welcome).lastClientSeq, 7);
      final old = decodeHostMessage(encodeMessage(const Welcome(epoch: 1, sessionId: 's', seq: 0, grants: [], owner: owner)));
      expect((old as Welcome).lastClientSeq, isNull);
      expect(() => decodeHostMessage(jsonEncode({...Welcome(epoch: 1, sessionId: 's', seq: 0, grants: const [], owner: owner).toJson(), 'lastClientSeq': -1})),
          throwsA(isA<CollabDecodeError>()));
    });

    test('a member that lost its store starts above the host\'s op ids, so its edit is not lost', () async {
      // Snapshots after every op, so the fresh member sees none of its old ops in the catch-up: only the welcome
      // tells it how far the host has counted.
      final rig = HostRig(settings: const HostSettings(snapshotEveryOps: 1));
      final old = client(rig, owner);
      await join(rig, old);
      old.edit(track(nid(1)));
      old.edit(track(nid(2)));
      await rig.net.settle();
      old.disconnect();
      // A reinstall: the same member and token over an empty store.
      final fresh = client(rig, owner);
      await join(rig, fresh);
      final ch = fresh.edit(track(nid(3)));
      expect(ch.clientSeq, 3);
      await rig.net.settle();
      expect(rig.host.tree.node(nid(3)), isNotNull, reason: 'the edit reached the host');
      expect(fresh.change(ch.id)!.seq, rig.host.seq);
      expect(text(fresh.view), hostText(rig.host));
    });

    test('a store older than the host\'s view of the member turns its unanswered changes into drafts', () async {
      final rig = HostRig();
      final store = MemoryClientStore();
      const s = ClientSettings(holdOfflineEdits: false);
      var c = client(rig, owner, store: store, settings: s);
      await join(rig, c);
      c.disconnect();
      final kept = c.edit(track(nid(1)));
      final backup = Uint8List.fromList(store.queue.framed!);
      await join(rig, c);
      c.edit(track(nid(2)));
      await rig.net.settle();
      expect(rig.host.seq, 2);
      c.disconnect();
      // The device comes back from the older copy.
      store.queue.framed = backup;
      c = restore(rig, store, settings: s);
      expect(c.change(kept.id)!.status, ChangeStatus.pending);
      await join(rig, c);
      final d = c.change(kept.id)!;
      expect(d.status, ChangeStatus.draft);
      expect(d.reason, Change.storeBehind);
      expect(c.edit(track(nid(3))).status, ChangeStatus.draft, reason: 'edits made while drafts wait are drafts');
      c.publishDrafts();
      await rig.net.settle();
      expect(c.changes, isEmpty);
      expect(rig.host.tree.node(nid(3)), isNotNull);
      expect(c.history.every((x) => x.clientSeq! > 2), isTrue, reason: 'no op id at or below the host\'s is reused');
      expect(text(c.view), hostText(rig.host));
    });

    test('a confirmed op under a reused op id is never taken for another change', () {
      final t = _FakeTransport();
      final c = SyncClient.create(schema: hostSchema, member: owner, store: MemoryClientStore(), version: goodVersion(), token: ownerToken);
      c.connect(t);
      // An older host: no lastClientSeq in its welcome.
      c.receive(const Welcome(epoch: 1, sessionId: 'sess1', seq: 0, grants: [], owner: owner), t);
      c.receive(Catchup(epoch: 1, snapshotSeq: 0, snapshot: CollabTree(hostSchema).snapshot(), ops: const []), t);
      final mine = c.edit(track(nid(1)));
      expect(mine.clientSeq, 1);
      final other = track(nid(9)).withHeader(author: owner, clientSeq: 1, baseSeq: 0, seq: 1, time: 1);
      c.receive(Ops(epoch: 1, ops: [other]), t);
      final got = c.change(mine.id)!;
      expect(got.status, ChangeStatus.draft);
      expect(got.reason, Change.storeBehind);
      expect(c.edit(track(nid(2))).status, ChangeStatus.draft);
      c.publishDrafts();
      expect(c.changes.map((x) => x.clientSeq), everyElement(greaterThan(1)));
    });
  });

  test('an op the host settled long ago and forgot reads as unknown, not confirmed', () async {
    final rig = HostRig(settings: const HostSettings(dedupeMemory: 1));
    final c = client(rig, owner, settings: const ClientSettings(holdOfflineEdits: false));
    final k = client(rig, 'kim');
    await join(rig, c);
    c.edit(track(nid(1)));
    await rig.net.settle();
    await join(rig, k);
    c.disconnect();
    k.edit(DeleteOp(node: nid(1), author: 'x', clientSeq: 0, baseSeq: 0));
    await rig.net.settle();
    // Offline, the owner edits the track it hasn't seen deleted (the host will refuse it), then adds another.
    final refused = c.edit(setName(nid(1), 'late'));
    final added = c.edit(track(nid(2)));
    final link = MemoryClientLink.open(rig.net, c);
    while (rig.host.seq < 3) {
      await rig.net.deliver();
    }
    // Both answers are lost with the connection, and the host's dedupe memory keeps only the newer op id.
    rig.net.hangUp(link.conn);
    c.closed(link, 'lost');
    await join(rig, c);
    expect(c.change(refused.id)!.status, ChangeStatus.unknown, reason: 'it was refused, so "confirmed" would be wrong');
    expect(c.change(refused.id)!.reason, HostReject.duplicate);
    expect(c.change(added.id)!.status, ChangeStatus.confirmed);
    expect(c.changes, isEmpty);
    expect(text(c.view), hostText(rig.host));
  });

  test('a change the host applied before a snapshot is left out of the view until its answer comes', () async {
    final rig = HostRig(settings: const HostSettings(snapshotEveryOps: 1));
    final a = client(rig, owner), b = client(rig, 'kim');
    await join(rig, a);
    a.edit(track(nid(1)));
    await rig.net.settle();
    await join(rig, b);
    a.edit(setName(nid(1), 'a'));
    while (rig.host.seq < 2) {
      await rig.net.deliver();
    }
    a.disconnect(); // The ack is lost.
    b.edit(setName(nid(1), 'b'));
    await rig.net.settle();
    expect(rig.host.tree.node(nid(1))!.fields['name'], 'b');
    MemoryClientLink.open(rig.net, a);
    while (a.confirmedSeq < 3) {
      expect(await rig.net.deliver(), isTrue);
    }
    expect(a.pendingCount, 1, reason: 'the resend is not answered yet');
    expect(a.view.node(nid(1))!.fields['name'], 'b', reason: 'the snapshot already holds a\'s set, and b\'s after it');
    await rig.net.settle();
    expect(a.changes, isEmpty);
    expect(text(a.view), hostText(rig.host));
  });

  test('an acked change a snapshot covers, with nothing after it, is settled', () {
    final t = _FakeTransport();
    final c = SyncClient.create(schema: hostSchema, member: owner, store: MemoryClientStore(), version: goodVersion(), token: ownerToken);
    c.connect(t);
    c.receive(const Welcome(epoch: 1, sessionId: 'sess1', seq: 0, grants: [], owner: owner, lastClientSeq: 0), t);
    c.receive(Catchup(epoch: 1, snapshotSeq: 0, snapshot: CollabTree(hostSchema).snapshot(), ops: const []), t);
    final ch = c.edit(track(nid(1)));
    expect(t.sent.last, isA<Submit>());
    // Its ack names seq 2, so it waits for seq 1; then a snapshot at seq 2 arrives with no ops after it.
    c.receive(Ack(epoch: 1, clientSeq: ch.clientSeq!, seq: 2), t);
    expect(c.settled, isFalse);
    final host = CollabTree(hostSchema)
      ..apply(track(nid(5)).withHeader(author: 'kim', clientSeq: 1, baseSeq: 0, seq: 1))
      ..apply(track(nid(1)).withHeader(author: owner, clientSeq: 1, baseSeq: 0, seq: 2));
    c.receive(Catchup(epoch: 1, snapshotSeq: 2, snapshot: host.snapshot(), ops: const []), t);
    expect(c.confirmedSeq, 2);
    expect(c.changes, isEmpty);
    expect(c.settled, isTrue);
    expect(c.change(ch.id)!.status, ChangeStatus.confirmed);
    expect(text(c.view), text(host));
  });
}

class _FakeTransport implements ClientTransport {
  final sent = <ClientMessage>[];
  @override
  void send(ClientMessage message) => sent.add(message);
  @override
  void close() {}
}

class _Probe implements MemoryEndpoint {
  _Probe(this.seen);
  final List<HostMessage> seen;
  @override
  void onMessage(HostMessage message) => seen.add(message);
  @override
  void onClose(String reason) {}
}

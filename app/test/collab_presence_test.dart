// Presence in a session (caw_collab presence.dart): fan-out, rate limits and coalescing, soft locks (expiry, release
// on leave, text ops refused under another's lock), recording state, permissions, the codec's bounds and the
// member-side view and sender.
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

InsertOp track(TestMember m, int i) =>
    InsertOp(parent: rootId, list: 'tracks', node: nid(i), key: 'V$i', kind: 'track', fields: {'name': 'T$i'}, author: m.id, clientSeq: m.nextCs(), baseSeq: m.applied);

TextOp text(TestMember m, int i, String v, {int lockEpoch = 0}) =>
    TextOp(node: nid(i), field: 'source', value: v, lockEpoch: lockEpoch, author: m.id, clientSeq: m.nextCs(), baseSeq: m.applied);

int _counter = 0;
PresenceSend presence(TestMember m, {Avatar? avatar, List<String>? selection, List<KnobValue> knobs = const [], bool rec = false, String? recording, int? n}) =>
    PresenceSend(epoch: m.epoch, counter: n ?? ++_counter, avatar: avatar, selection: selection, knobs: knobs, setsRecording: rec, recording: recording);

List<PresenceNotice> notices(TestMember m) => m.side.whereType<PresenceNotice>().toList();
List<LockAnswer> answers(TestMember m) => m.side.whereType<LockAnswer>().toList();

/// The owner and kim, joined, with two tracks the owner made.
Future<(HostRig, TestMember, TestMember)> session({HostSettings settings = const HostSettings()}) async {
  final rig = HostRig(settings: settings);
  final o = TestMember(rig.net, owner)..join();
  final k = TestMember(rig.net, 'kim')..join();
  await rig.net.settle();
  o.submit([track(o, 1), track(o, 2)]);
  await rig.net.settle();
  return (rig, o, k);
}

void main() {
  useTestFloor();

  group('fan-out', () {
    test('an update reaches the others, not its sender, with unknown nodes left out', () async {
      final (rig, o, k) = await session();
      rig.net.post(k.conn!, presence(k,
          avatar: const Avatar('Kim', 3), selection: [nid(1), nid(9)], knobs: [KnobValue(nid(1), 'gain', 0.5), KnobValue(nid(9), 'gain', 1)]));
      await rig.net.settle();
      final n = notices(o).single;
      expect(n.member, 'kim');
      // The host sets the colour from the member id, whatever was sent, and names the member it admitted.
      expect(n.avatar, Avatar('Kim', presenceColorOf('kim')));
      expect(presenceColorOf('kim'), presenceColorOf('kim'));
      expect(n.selection, [nid(1)]);
      expect(n.knobs.map((x) => x.key), ['${nid(1)}.gain']);
      expect(notices(k), isEmpty);
    });

    test('a member who joins later gets everyone\'s presence, and a leaver\'s goes', () async {
      final (rig, o, k) = await session();
      rig.net.post(k.conn!, presence(k, avatar: const Avatar('Kim', 1), selection: [nid(2)]));
      await rig.net.settle();
      final s = TestMember(rig.net, 'sam')..join();
      await rig.net.settle();
      expect(notices(s).single.selection, [nid(2)]);
      rig.net.hangUp(k.conn!);
      await rig.net.settle();
      expect(notices(s).last.gone, isTrue);
      expect(notices(o).last.gone, isTrue);
    });

    test('a stale or repeated counter is dropped', () async {
      final (rig, o, k) = await session();
      rig.net.post(k.conn!, presence(k, selection: [nid(1)], n: 5));
      rig.net.post(k.conn!, presence(k, selection: [nid(2)], n: 5));
      rig.net.post(k.conn!, presence(k, selection: [nid(2)], n: 4));
      await rig.net.settle();
      expect(notices(o).map((n) => n.selection), [
        [nid(1)]
      ]);
    });
  });

  group('rate limits', () {
    test('a flood is coalesced to the member\'s rate, keeping each knob\'s newest value', () async {
      final (rig, o, k) = await session();
      for (var i = 0; i < 100; i++) {
        rig.net.post(k.conn!, presence(k, knobs: [KnobValue(nid(1), 'gain', i / 100)]));
      }
      await rig.net.settle();
      final burst = const PresenceSettings().burst;
      expect(notices(o).length, burst);
      rig.clock.now += 1000;
      rig.host.tick();
      await rig.net.settle();
      expect(notices(o).length, burst + 1);
      expect(notices(o).last.knobs.single.value, 0.99);
      // Nothing waits now: a tick sends nothing more.
      rig.clock.now += 1000;
      rig.host.tick();
      await rig.net.settle();
      expect(notices(o).length, burst + 1);
    });

    test('a steady 30 Hz stream goes through whole', () async {
      final (rig, o, k) = await session();
      for (var i = 0; i < 90; i++) {
        rig.clock.now += 34;
        rig.net.post(k.conn!, presence(k, knobs: [KnobValue(nid(1), 'gain', i / 100)]));
        await rig.net.settle();
      }
      expect(notices(o).length, 90);
    });

    test('the sender coalesces to one message per interval with the newest values', () {
      final clock = FakeClock();
      final s = PresenceSender(clock: clock.call);
      expect(s.next(1), isNull);
      s.knob(nid(1), 'gain', 0.1);
      expect(s.next(1)!.knobs.single.value, 0.1);
      s.knob(nid(1), 'gain', 0.2);
      s.knob(nid(1), 'gain', 0.3);
      s.knob(nid(2), 'gain', 0.4);
      expect(s.next(1), isNull);
      clock.now += 34;
      final m = s.next(1)!;
      expect(m.knobs.map((k) => k.value), [0.3, 0.4]);
      expect(m.counter, 2);
      clock.now += 34;
      expect(s.next(1), isNull);
    });

    test('knob values and recording need edit permission at the node; a viewer still shows its selection', () async {
      final (rig, o, k) = await session();
      o.submit([AccessOp(member: 'kim', grants: Role.viewer.grants, author: owner, clientSeq: o.nextCs(), baseSeq: 0)]);
      await rig.net.settle();
      rig.net.post(k.conn!, presence(k, selection: [nid(1)], knobs: [KnobValue(nid(1), 'gain', 1)], rec: true, recording: nid(1)));
      await rig.net.settle();
      final n = notices(o).last;
      expect(n.selection, [nid(1)]);
      expect(n.knobs, isEmpty);
      expect(n.recording, isNull);
    });
  });

  group('soft locks', () {
    test('a lock is the holder\'s until it expires; others are refused and their text ops rejected', () async {
      final (rig, o, k) = await session();
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      await rig.net.settle();
      final a = answers(k).single;
      expect(a.granted, isTrue);
      expect(a.lockEpoch, 1);
      expect(a.leaseMs, 30000);
      expect(notices(o).last.locks, [nid(1)]);

      rig.net.post(o.conn!, LockRequest(epoch: o.epoch, node: nid(1), take: true));
      final cs = o.nextCs();
      o.submit([TextOp(node: nid(1), field: 'source', value: 'mine', lockEpoch: 0, author: owner, clientSeq: cs, baseSeq: o.applied)]);
      k.submit([text(k, 1, 'kims', lockEpoch: 1)]);
      await rig.net.settle();
      expect(answers(o).single.granted, isFalse);
      expect(answers(o).single.holder, 'kim');
      expect(answers(o).single.reason, LockAnswer.held);
      expect(o.rejected[cs], HostReject.locked);
      expect(k.rejected, isEmpty);
      expect(rig.host.tree.node(nid(1))!.fields['source'], 'kims');

      // Renewing keeps it past the first lease; then it runs out.
      rig.clock.now += 20000;
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      await rig.net.settle();
      rig.clock.now += 20000;
      expect(rig.host.presence.lockHolder(nid(1), rig.clock.now), 'kim');
      rig.clock.now += 10001;
      rig.host.tick();
      await rig.net.settle();
      expect(notices(o).last.locks, isEmpty);

      // The owner takes it next (epoch 2): kim's text under its old epoch is refused, the owner's goes through.
      rig.net.post(o.conn!, LockRequest(epoch: o.epoch, node: nid(1), take: true));
      await rig.net.settle();
      expect(answers(o).last.granted, isTrue);
      expect(answers(o).last.lockEpoch, 2);
      rig.net.post(o.conn!, LockRequest(epoch: o.epoch, node: nid(1), take: false));
      await rig.net.settle();
      final late = k.nextCs();
      k.submit([TextOp(node: nid(1), field: 'source', value: 'stale', lockEpoch: 1, author: 'kim', clientSeq: late, baseSeq: k.applied)]);
      o.submit([text(o, 1, 'owners', lockEpoch: 2)]);
      await rig.net.settle();
      expect(k.rejected[late], HostReject.locked);
      expect(rig.host.tree.node(nid(1))!.fields['source'], 'owners');
    });

    test('a leaver\'s locks are released at once', () async {
      final (rig, o, k) = await session();
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(2), take: true));
      await rig.net.settle();
      expect(rig.host.presence.locksOf('kim', rig.clock.now), {nid(1), nid(2)});
      rig.net.hangUp(k.conn!);
      await rig.net.settle();
      expect(rig.host.presence.locksOf('kim', rig.clock.now), isEmpty);
      expect(notices(o).last.gone, isTrue);
      rig.net.post(o.conn!, LockRequest(epoch: o.epoch, node: nid(1), take: true));
      await rig.net.settle();
      expect(answers(o).single.granted, isTrue);
    });

    test('the owner may break another\'s lock; the holder is told; others may not', () async {
      final (rig, o, k) = await session();
      final s = TestMember(rig.net, 'sam')..join();
      await rig.net.settle();
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      await rig.net.settle();
      rig.net.post(s.conn!, LockRequest(epoch: s.epoch, node: nid(1), take: true, force: true));
      await rig.net.settle();
      expect(answers(s).single.reason, LockAnswer.held);
      rig.net.post(o.conn!, LockRequest(epoch: o.epoch, node: nid(1), take: true, force: true));
      await rig.net.settle();
      expect(answers(o).single.granted, isTrue);
      expect(answers(o).single.lockEpoch, 2);
      expect(answers(k).last.reason, LockAnswer.broken);
      expect(answers(k).last.holder, owner);
      expect(notices(s).where((n) => n.member == 'kim').last.locks, isEmpty);
      expect(rig.host.presence.lockHolder(nid(1), rig.clock.now), owner);
    });

    test('a lock is held at most 10 minutes from its first take, then its holder waits 30 s', () async {
      final (rig, o, k) = await session();
      void take(TestMember m) => rig.net.post(m.conn!, LockRequest(epoch: m.epoch, node: nid(1), take: true));

      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      await rig.net.settle();
      for (var t = 0; t < 29; t++) {
        rig.clock.now += 20000;
        rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
        await rig.net.settle();
      }
      // 580 s in: the lease is cut to the 600 s limit.
      expect(answers(k).last.granted, isTrue);
      expect(answers(k).last.leaseMs, 20000);
      rig.clock.now += 20000;
      rig.host.tick();
      await rig.net.settle();
      expect(rig.host.presence.lockHolder(nid(1), rig.clock.now), isNull);
      take(k);
      await rig.net.settle();
      expect(answers(k).last.reason, LockAnswer.cooldown);
      take(o);
      await rig.net.settle();
      expect(answers(o).last.granted, isTrue);
      rig.net.post(o.conn!, LockRequest(epoch: o.epoch, node: nid(1), take: false));
      rig.clock.now += 30000;
      await rig.net.settle();
      take(k);
      await rig.net.settle();
      expect(answers(k).last.granted, isTrue);
    });

    test('lock requests share the member\'s rate: a flood is coalesced to the newest request per node', () async {
      final (rig, o, k) = await session();
      for (var i = 0; i < 50; i++) {
        rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1 + i % 2), take: i < 48));
      }
      await rig.net.settle();
      final burst = const PresenceSettings().burst;
      expect(answers(k).length, burst);
      rig.clock.now += 1000;
      rig.host.tick();
      await rig.net.settle();
      // The waiting requests were the last for each node: both releases.
      expect(answers(k).skip(burst).map((a) => a.reason), [LockAnswer.released, LockAnswer.released]);
      expect(rig.host.presence.locksOf('kim', rig.clock.now), isEmpty);
    });

    test('leaving and coming back does not refill the presence rate', () async {
      final (rig, o, k) = await session();
      for (var i = 0; i < 20; i++) {
        rig.net.post(k.conn!, presence(k, selection: [nid(1)]));
      }
      await rig.net.settle();
      final before = notices(o).length;
      rig.net.hangUp(k.conn!);
      k.joined = false;
      await rig.net.settle();
      k.join();
      await rig.net.settle();
      final after = notices(o).length;
      rig.net.post(k.conn!, presence(k, selection: [nid(2)]));
      await rig.net.settle();
      expect(notices(o).length, after, reason: 'still out of turns: $before sent before');
    });

    test('a removed member\'s locks are released too', () async {
      final (rig, o, k) = await session();
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      await rig.net.settle();
      o.submit([AccessOp(member: 'kim', grants: const [], author: owner, clientSeq: o.nextCs(), baseSeq: 0)]);
      await rig.net.settle();
      expect(rig.host.presence.lockHolder(nid(1), rig.clock.now), isNull);
    });

    test('locks need the node, edit permission and stay within the caps', () async {
      final (rig, o, k) = await session(settings: const HostSettings(presence: PresenceSettings(maxLocksPerMember: 1)));
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(7), take: true));
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(2), take: true));
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(2), take: false));
      await rig.net.settle();
      expect(answers(k).map((a) => a.reason), [LockAnswer.unknownNode, null, LockAnswer.tooMany, LockAnswer.notHeld]);
      o.submit([AccessOp(member: 'kim', grants: Role.viewer.grants, author: owner, clientSeq: o.nextCs(), baseSeq: 0)]);
      await rig.net.settle();
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: false));
      rig.net.post(k.conn!, LockRequest(epoch: k.epoch, node: nid(1), take: true));
      await rig.net.settle();
      expect(answers(k).last.reason, LockAnswer.permission);
    });

    test('the sender keeps its lease and lock epoch, and lists what to renew', () {
      final clock = FakeClock();
      final s = PresenceSender(clock: clock.call);
      s.answer(LockAnswer(epoch: 1, node: nid(1), granted: true, lockEpoch: 4, leaseMs: 30000));
      expect(s.holds(nid(1)), isTrue);
      expect(s.lockEpochFor(nid(1)), 4);
      expect(s.renewDue(), isEmpty);
      clock.now += 25000;
      expect(s.renewDue(), [nid(1)]);
      clock.now += 5000;
      expect(s.holds(nid(1)), isFalse);
      expect(s.lockEpochFor(nid(1)), 0);
    });
  });

  group('recording', () {
    test('recording state reaches the others and clears when stopped', () async {
      final (rig, o, k) = await session();
      final view = PresenceView(self: owner, clock: rig.clock.call);
      rig.net.post(k.conn!, presence(k, rec: true, recording: nid(2)));
      await rig.net.settle();
      notices(o).forEach(view.apply);
      expect(view.recordingOn(nid(2)), ['kim']);
      rig.net.post(k.conn!, presence(k, rec: true));
      await rig.net.settle();
      notices(o).forEach(view.apply);
      expect(view.recordingOn(nid(2)), isEmpty);
    });
  });

  group('member view', () {
    test('older notices and its own are ignored; live knob values expire; gone removes', () {
      final clock = FakeClock();
      final v = PresenceView(self: 'me', clock: clock.call, knobLiveMs: 1000);
      v.apply(PresenceNotice(epoch: 1, member: 'kim', counter: 2, selection: [nid(1)], knobs: [KnobValue(nid(1), 'gain', 0.7)], locks: [nid(1)]));
      v.apply(PresenceNotice(epoch: 1, member: 'kim', counter: 1, selection: [nid(2)]));
      v.apply(PresenceNotice(epoch: 1, member: 'me', counter: 9, selection: [nid(2)]));
      expect(v.selecting(nid(1)), ['kim']);
      expect(v.selecting(nid(2)), isEmpty);
      expect(v.lockHolder(nid(1)), 'kim');
      expect(v.liveValue(nid(1), 'gain'), ('kim', 0.7));
      clock.now += 1000;
      expect(v.liveValue(nid(1), 'gain'), isNull);
      v.apply(PresenceNotice(epoch: 1, member: 'kim', counter: 3, gone: true));
      expect(v.members, isEmpty);
    });

    test('the view holds at most its member cap', () {
      final v = PresenceView(maxMembers: 2);
      for (var i = 0; i < 5; i++) {
        v.apply(PresenceNotice(epoch: 1, member: 'm$i', counter: 1));
      }
      expect(v.members.length, 2);
    });

    test('a SyncClient hands presence to its listener and sends through its connection', () async {
      final rig = HostRig();
      final c = SyncClient.create(schema: hostSchema, member: owner, store: MemoryClientStore(), version: goodVersion(), token: ownerToken, clock: rig.clock.call);
      final got = <HostMessage>[];
      var joined = 0;
      c.onSideMessage = got.add;
      c.onJoined = () => joined++;
      expect(c.sendSide((e) => LockRequest(epoch: e, node: nid(1), take: true)), isFalse);
      MemoryClientLink.open(rig.net, c);
      final k = TestMember(rig.net, 'kim')..join();
      await rig.net.settle();
      expect(joined, 1);
      c.edit(InsertOp(parent: rootId, list: 'tracks', node: nid(1), key: 'V', kind: 'track', fields: {'name': 'a'}, author: owner, clientSeq: 0, baseSeq: 0));
      await rig.net.settle();
      rig.net.post(k.conn!, presence(k, selection: [nid(1)]));
      expect(c.sendSide((e) => LockRequest(epoch: e, node: nid(1), take: true)), isTrue);
      await rig.net.settle();
      expect(got.whereType<PresenceNotice>().single.selection, [nid(1)]);
      expect(got.whereType<LockAnswer>().single.granted, isTrue);
    });
  });

  group('codec bounds', () {
    String msg(Map<String, Object?> m) => '{"t":"presence","epoch":1,"n":1,${m.entries.map((e) => '"${e.key}":${e.value}').join(',')}}';

    test('presence messages over their bounds or malformed are refused', () {
      final ids = List.generate(maxSelection + 1, (i) => '"${nid(i)}"').join(',');
      final knobs = List.generate(maxKnobsPerMessage + 1, (i) => '["${nid(i)}","gain",1]').join(',');
      for (final bad in [
        msg({'selection': '[$ids]'}),
        msg({'selection': '["../x"]'}),
        msg({'knobs': '[$knobs]'}),
        msg({'knobs': '[["${nid(1)}","bad field",1]]'}),
        msg({'rec': '"not an id"'}),
        msg({'avatar': '{"name":"${'x' * 200}","color":1}'}),
        msg({'avatar': '{"name":"a","color":16}'}),
        '{"t":"lock","epoch":1,"node":"x/y","take":true}',
      ]) {
        expect(() => decodeClientMessage(bad), throwsA(isA<CollabDecodeError>()), reason: bad);
      }
    });

    test('an avatar name is cleaned of control and direction characters and cut short', () {
      final a = Avatar.fromJson({'name': ' K\u202eim\u0007${'x' * 60}', 'color': 2});
      expect(a.name, 'Kim${'x' * 29}');
      final m = decodeClientMessage(encodeMessage(presence(TestMember(MemoryNetwork(), 'kim'), avatar: const Avatar('Kim', 2), rec: true)));
      expect(m, isA<PresenceSend>().having((p) => p.setsRecording, 'rec', isTrue).having((p) => p.recording, 'track', isNull));
    });
  });
}

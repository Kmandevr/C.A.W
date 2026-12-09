// AI agents as session members (protocol 1.1, packages/caw_collab/lib/host/agents.dart, host_agents.dart,
// author_undo.dart, client/agents.dart): an agent joins through its owner with a signed attestation, its grants never
// exceed its owner's and the host can cap them, presence names it for its owner, several owners each bring one, undo by
// author for the AI's owner, the AI itself and the host (and not for another member), refusals when a later change
// depends on it, a 1.0 member never hears of agents, a 1.0 host is never sent them, and native code still asks.
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';
import 'mcp_fake_workspace.dart';

DeviceKey? _hostKey, _kimKey, _leeKey;
DeviceKey get hostKey => _hostKey!;
DeviceKey get kimKey => _kimKey!;
DeviceKey get leeKey => _leeKey!;

HostRig newRig() {
  useTestFloor();
  return HostRig(cfg: SessionConfig(sessionId: 'sess1', owner: hostKey.memberId, hostApp: appVersion, fileVersion: 7));
}

class Peer {
  Peer(this.client, this.agents);
  final SyncClient client;
  final AgentMembers agents;
  final notices = <HostMessage>[];
}

Future<void> pump(HostRig rig) async {
  for (var i = 0; i < 8; i++) {
    await rig.net.settle();
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

Future<Peer> join(HostRig rig, DeviceKey key) async {
  final c = SyncClient.create(
      schema: hostSchema, member: key.memberId, store: MemoryClientStore(), version: goodVersion(),
      token: key.memberId == hostKey.memberId ? ownerToken : null, clock: rig.clock.call, random: Random(key.memberId.hashCode));
  final p = Peer(c, AgentMembers(client: c, key: key));
  c.onJoined = () => unawaited(p.agents.joined());
  c.onSideMessage = (m) {
    p.notices.add(m);
    p.agents.receive(m);
  };
  MemoryClientLink.open(rig.net, c);
  await pump(rig);
  return p;
}

InsertOp track(String id, {String name = 'n'}) => InsertOp(
    parent: rootId, list: 'tracks', node: id, key: 'V$id', kind: 'track', fields: {'name': name}, author: 'x', clientSeq: 0, baseSeq: 0);
SetOp rename(String id, String name) => SetOp(node: id, field: 'name', value: name, author: 'x', clientSeq: 0, baseSeq: 0);

void main() {
  setUpAll(() async {
    _hostKey = await DeviceKey.fromSeed(Uint8List.fromList(List.filled(32, 1)));
    _kimKey = await DeviceKey.fromSeed(Uint8List.fromList(List.filled(32, 2)));
    _leeKey = await DeviceKey.fromSeed(Uint8List.fromList(List.filled(32, 3)));
  });

  test('an agent joins through its owner and its ops carry its own author id', () async {
    final rig = newRig();
    final host = await join(rig, hostKey);
    final kim = await join(rig, kimKey);
    final ai = await kim.agents.bring('agent', 'Claude');
    await pump(rig);
    expect(ai.status, AgentStatus.joined);
    expect(ai.id, agentIdOf(kimKey.memberId, 'agent'));
    expect(isAgentId(ai.id), isTrue);
    expect(rig.host.agents.ownerOf(ai.id), kimKey.memberId);
    // Everyone sees it, its attestation checked against Kim's key.
    expect(host.agents.roster[ai.id]?.owner, kimKey.memberId);
    expect(host.agents.roster[ai.id]?.name, 'Claude');
    final ch = kim.client.edit(track(nid(1)), as: ai.id);
    await pump(rig);
    expect(kim.client.change(ch.id)!.status, ChangeStatus.confirmed);
    expect(rig.host.tree.node(nid(1)), isNotNull);
    expect(rig.host.tail.last.author, ai.id, reason: 'the op is the agent\'s, not its owner\'s');
    expect(host.client.recentBy(ai.id), [rig.host.tail.last.seq]);
  });

  test('an agent can\'t be forged: another member\'s attestation, a bad signature, or a hello with its id', () async {
    final rig = newRig();
    await join(rig, hostKey);
    final kim = await join(rig, kimKey);
    final lee = await join(rig, leeKey);
    // Lee sends an attestation Kim signed: refused, it joins only through its owner's connection.
    final att = await AgentAttestation.sign(kimKey, sessionId: 'sess1', localId: 'agent', name: 'Claude');
    lee.client.sendSide((e) => AgentJoin(epoch: e, attestation: att));
    await pump(rig);
    expect(lee.notices.whereType<AgentAnswer>().single.accepted, isFalse);
    // A signature over other bytes.
    final bad = AgentAttestation(
        sessionId: 'sess1', owner: kimKey.memberId, localId: 'agent', name: 'Mallory', publicKey: kimKey.publicKey, signature: att.signature);
    kim.client.sendSide((e) => AgentJoin(epoch: e, attestation: bad));
    await pump(rig);
    expect(kim.notices.whereType<AgentAnswer>().single.reason, AgentAnswer.invalid);
    expect(rig.host.agents.records, isEmpty);
    // An op authored as an agent that isn't registered is refused as the wrong author.
    kim.client.addAgent(att.agent);
    final ch = kim.client.edit(track(nid(1)), as: att.agent);
    await pump(rig);
    expect(kim.client.change(ch.id)!.reason, HostReject.wrongAuthor);
    // Nobody joins under an agent's id.
    final m = TestMember(rig.net, att.agent);
    m.join();
    await pump(rig);
    expect(m.refusals, [Refused.invalid]);
  });

  group('grants', () {
    test('the owner narrows its AI, and it can never do more than its owner', () async {
      final rig = newRig();
      await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      kim.client.edit(track(nid(1)));
      await pump(rig);
      // Content only: no adding tracks.
      final ai = await kim.agents.bring('agent', 'Claude', grants: const [Grant(Capability.view, rootId), Grant(Capability.editContent, rootId)]);
      await pump(rig);
      expect(ai.status, AgentStatus.joined);
      expect(ai.effective.map((g) => g.capability).toSet(), {Capability.view, Capability.editContent});
      final add = kim.client.edit(track(nid(2)), as: ai.id);
      final ren = kim.client.edit(rename(nid(1), 'by ai'), as: ai.id);
      await pump(rig);
      expect(kim.client.change(add.id)!.reason, HostReject.permission);
      expect(rig.host.tree.node(nid(2)), isNull);
      expect(kim.client.change(ren.id)!.status, ChangeStatus.confirmed, reason: 'a content edit is within its grants');
      kim.client.discardDrafts();
      // An attestation asking for more than the owner has is refused.
      final over = await kim.agents.bring('other', 'Greedy', grants: const [Grant(Capability.manageAccess, rootId)]);
      await pump(rig);
      expect(over.status, AgentStatus.refused);
    });

    test('demoting the owner caps its AI at once, and the host can cap or remove the AI', () async {
      final rig = newRig();
      final host = await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      host.client.edit(track(nid(1)));
      await pump(rig);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      // Kim becomes a viewer: the AI can't edit either.
      host.client.edit(AccessOp(member: kimKey.memberId, grants: Role.viewer.grants, author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      final c1 = kim.client.edit(rename(nid(1), 'ai'), as: ai.id);
      await pump(rig);
      expect(kim.client.change(c1.id)!.reason, HostReject.permission);
      kim.client.discardDrafts();
      // Kim is a collaborator again; the host caps the AI to content edits only.
      host.client.edit(AccessOp(member: kimKey.memberId, grants: Role.collaborator.grants, author: 'x', clientSeq: 0, baseSeq: 0));
      host.client.edit(AccessOp(
          member: ai.id, grants: const [Grant(Capability.view, rootId), Grant(Capability.editContent, rootId)], author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      expect(host.agents.roster[ai.id]!.grants.map((g) => g.capability).toSet(), {Capability.view, Capability.editContent});
      final ok = kim.client.edit(rename(nid(1), 'ai'), as: ai.id);
      final no = kim.client.edit(track(nid(2)), as: ai.id);
      await pump(rig);
      expect(kim.client.change(ok.id)!.status, ChangeStatus.confirmed);
      expect(kim.client.change(no.id)!.reason, HostReject.permission);
      kim.client.discardDrafts();
      // A cap without view removes it, and it can't come back.
      host.client.edit(AccessOp(member: ai.id, grants: const [], author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      expect(ai.status, AgentStatus.refused);
      expect(ai.reason, AgentAnswer.removed);
      expect(host.agents.roster.containsKey(ai.id), isFalse);
      await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      expect(kim.agents.mine['agent']!.reason, AgentAnswer.removed);
    });

    test('only a member who manages access caps an AI, and an AI never changes access', () async {
      final rig = newRig();
      await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      final lee = await join(rig, leeKey);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      final c = lee.client.edit(AccessOp(member: ai.id, grants: const [], author: 'x', clientSeq: 0, baseSeq: 0));
      final d = kim.client.edit(AccessOp(member: leeKey.memberId, grants: Role.viewer.grants, author: 'x', clientSeq: 0, baseSeq: 0), as: ai.id);
      await pump(rig);
      expect(lee.client.change(c.id)!.reason, HostReject.permission);
      expect(kim.client.change(d.id)!.reason, HostReject.permission);
    });
  });

  test('presence names an agent for its owner, with its own colour and selection', () async {
    final rig = newRig();
    final host = await join(rig, hostKey);
    final kim = await join(rig, kimKey);
    kim.client.edit(track(nid(1)));
    await pump(rig);
    final ai = await kim.agents.bring('agent', 'Claude');
    await pump(rig);
    ai.presence.select([nid(1)]);
    kim.agents.tick();
    await pump(rig);
    final view = PresenceView(self: hostKey.memberId);
    for (final n in host.notices.whereType<PresenceNotice>()) {
      view.apply(n);
    }
    expect(view.members[ai.id]?.selection, [nid(1)]);
    expect(view.selecting(nid(1)), [ai.id], reason: 'the selection is the agent\'s own, not Kim\'s');
    expect(view.members[ai.id]?.avatar?.name, 'Claude');
    expect(presenceColorOf(ai.id), isNot(presenceColorOf(kimKey.memberId)), reason: 'its own colour (these two differ)');
    expect(agentLabel('Claude', 'Kim'), "Claude (Kim's AI)");
    // Kim leaving takes the agent with it.
    kim.client.disconnect();
    await pump(rig);
    expect(host.agents.roster, isEmpty);
  });

  test('two owners each bring an AI, and each owner may only author as their own', () async {
    final rig = newRig();
    final host = await join(rig, hostKey);
    final kim = await join(rig, kimKey);
    final lee = await join(rig, leeKey);
    final a = await kim.agents.bring('agent', 'Claude');
    final b = await lee.agents.bring('agent', 'Helper');
    await pump(rig);
    expect(a.id, isNot(b.id), reason: 'the same local id under two owners');
    expect(host.agents.roster.keys.toSet(), {a.id, b.id});
    expect({for (final s in host.agents.roster.values) s.name: s.owner}, {'Claude': kimKey.memberId, 'Helper': leeKey.memberId});
    expect(() => kim.client.edit(track(nid(9)), as: b.id), throwsArgumentError);
    final x = kim.client.edit(track(nid(1)), as: a.id);
    final y = lee.client.edit(track(nid(2)), as: b.id);
    await pump(rig);
    expect([kim.client.change(x.id)!.status, lee.client.change(y.id)!.status], [ChangeStatus.confirmed, ChangeStatus.confirmed]);
    expect({for (final o in rig.host.tail) o.node(): o.author}, {nid(1): a.id, nid(2): b.id});
  });

  group('undo by author', () {
    Future<(HostRig, Peer, Peer, Peer, LocalAgent)> setUpAi() async {
      final rig = newRig();
      final host = await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      final lee = await join(rig, leeKey);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      kim.client.edit(track(nid(1), name: 'Drums'), as: ai.id);
      kim.client.edit(rename(nid(1), 'AI drums'), as: ai.id);
      await pump(rig);
      return (rig, host, kim, lee, ai);
    }

    test('the owner undoes its AI\'s edit', () async {
      final (rig, host, kim, _, ai) = await setUpAi();
      final seqs = kim.client.recentBy(ai.id);
      expect(seqs.length, 2);
      final out = kim.agents.undo(author: ai.id, seqs: seqs);
      await pump(rig);
      final r = await out;
      expect(r.done, isTrue, reason: r.message);
      expect(rig.host.tree.isVisible(nid(1)), isFalse);
      expect(rig.host.tail.last.author, kimKey.memberId, reason: 'the owner made the undo');
      expect(canonicalJson(kim.client.view.snapshot()), canonicalJson(rig.host.tree.snapshot()));
      expect(canonicalJson(host.client.view.snapshot()), canonicalJson(rig.host.tree.snapshot()));
    });

    test('the AI undoes its own edit', () async {
      final (rig, _, kim, _, ai) = await setUpAi();
      final out = kim.agents.undo(author: ai.id, seqs: [kim.client.recentBy(ai.id).last], asAgent: ai.id);
      await pump(rig);
      expect((await out).done, isTrue);
      expect(rig.host.tree.node(nid(1))!.fields['name'], 'Drums');
      expect(rig.host.tail.last.author, ai.id);
    });

    test('the session\'s owner undoes another member\'s AI', () async {
      final (rig, host, kim, _, ai) = await setUpAi();
      final out = host.agents.undo(author: ai.id, seqs: host.client.recentBy(ai.id));
      await pump(rig);
      expect((await out).done, isTrue);
      expect(rig.host.tree.isVisible(nid(1)), isFalse);
      expect(canonicalJson(kim.client.view.snapshot()), canonicalJson(rig.host.tree.snapshot()));
    });

    test('another member can\'t undo it without the grant, and can once it manages access', () async {
      final (rig, host, _, lee, ai) = await setUpAi();
      var out = lee.agents.undo(author: ai.id, seqs: lee.client.recentBy(ai.id));
      await pump(rig);
      var r = await out;
      expect(r.done, isFalse);
      expect(r.reason, UndoAnswer.notAllowed);
      expect(rig.host.tree.isVisible(nid(1)), isTrue);
      host.client.edit(AccessOp(
          member: leeKey.memberId, grants: [...Role.collaborator.grants, const Grant(Capability.manageAccess, rootId)],
          author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      out = lee.agents.undo(author: ai.id, seqs: lee.client.recentBy(ai.id));
      await pump(rig);
      r = await out;
      expect(r.done, isTrue, reason: r.message);
    });

    test('an undo a later change depends on is refused with the reason, and changes nothing', () async {
      final (rig, _, kim, lee, ai) = await setUpAi();
      // Lee renames the AI's track: undoing the AI's insert would hide Lee's change.
      lee.client.edit(rename(nid(1), 'Lee\'s name'));
      await pump(rig);
      final before = canonicalJson(rig.host.tree.snapshot());
      final seq = rig.host.seq;
      final out = kim.agents.undo(author: ai.id, seqs: kim.client.recentBy(ai.id));
      await pump(rig);
      final r = await out;
      expect(r.done, isFalse);
      expect(r.reason, UndoAnswer.conflict);
      expect(r.message, contains(leeKey.memberId));
      expect(rig.host.seq, seq);
      expect(canonicalJson(rig.host.tree.snapshot()), before);
    });

    test('an undo answered after a lost answer is not applied twice, and a host restart keeps who owns the AI', () async {
      final (rig, _, kim, _, ai) = await setUpAi();
      final seqs = kim.client.recentBy(ai.id);
      final cs = kim.client.reserveClientSeqs(seqs.length);
      final req = UndoRequest(epoch: kim.client.epoch, author: ai.id, seqs: seqs, clientSeq: cs);
      kim.client.sendSide((_) => req);
      await pump(rig);
      final seq = rig.host.seq;
      kim.client.sendSide((_) => req);
      await pump(rig);
      expect(rig.host.seq, seq, reason: 'the repeat is answered from what the host did');
      expect(kim.notices.whereType<UndoAnswer>().map((a) => a.done), [true, true]);
      rig.host.tick();
      rig.recover();
      expect(rig.host.agents.ownerOf(ai.id), kimKey.memberId);
    });
  });

  group('versions', () {
    test('a 1.0 member is unaffected: no agent messages, yet it follows the AI\'s ops', () async {
      final rig = newRig();
      await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      final old = TestMember(rig.net, 'oldie');
      old.join(version: goodVersion(protocol: const ProtocolVersion(1, 0)));
      await pump(rig);
      expect(old.joined, isTrue);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      ai.presence.select([rootId]);
      kim.agents.tick();
      kim.client.edit(track(nid(1)), as: ai.id);
      await pump(rig);
      expect(old.side.whereType<AgentNotice>(), isEmpty);
      expect(old.side.whereType<PresenceNotice>().where((n) => n.member == ai.id), isEmpty);
      expect(old.tree.node(nid(1)), isNotNull, reason: 'the AI\'s op reaches it as any op does');
      expect(old.welcome!.protocol, collabProtocol, reason: 'an extra welcome field a 1.0 decoder skips');
      // A 1.0 member that sends agent messages anyway is refused them.
      final att = await AgentAttestation.sign(await DeviceKey.fromSeed(Uint8List(32)), sessionId: 'sess1', localId: 'a', name: 'x');
      rig.net.post(old.conn!, AgentJoin(epoch: old.epoch, attestation: att));
      await pump(rig);
      expect(old.side.whereType<AgentAnswer>().single.reason, AgentAnswer.unsupported);
    });

    test('a 1.0 host is never sent agent messages', () async {
      final sent = <ClientMessage>[];
      final c = SyncClient.create(schema: hostSchema, member: kimKey.memberId, store: MemoryClientStore(), version: goodVersion());
      final t = _Recorder(sent);
      c.connect(t);
      // A 1.0 host's welcome names no protocol.
      c.receive(Welcome(epoch: 1, sessionId: 'sess1', seq: 0, grants: Role.collaborator.grants, owner: hostKey.memberId), t);
      c.receive(Catchup(epoch: 1, snapshotSeq: 0, snapshot: CollabTree(hostSchema).snapshot(), ops: const []), t);
      expect(c.hostSupportsAgents, isFalse);
      final agents = AgentMembers(client: c, key: kimKey);
      final ai = await agents.bring('agent', 'Claude');
      expect(ai.status, AgentStatus.unsupported);
      expect((await agents.undo(author: ai.id, seqs: const [1])).done, isFalse);
      expect(sent.where((m) => m is AgentJoin || m is UndoRequest || (m is PresenceSend && m.as != null)), isEmpty);
    });

    test('the codec round-trips the new messages and rejects malformed ones', () {
      final g = [const Grant(Capability.view, rootId)];
      final att = AgentAttestation(
          sessionId: 's', owner: 'o1', localId: 'agent', name: 'Claude', grants: g, publicKey: Uint8List(32), signature: Uint8List(64));
      final j = decodeClientMessage(encodeMessage(AgentJoin(epoch: 1, attestation: att))) as AgentJoin;
      expect([j.attestation.agent, j.attestation.grants!.single.capability], [att.agent, Capability.view]);
      final u = decodeClientMessage(encodeMessage(UndoRequest(epoch: 1, author: 'kim', seqs: const [3, 4], clientSeq: 9, as: att.agent))) as UndoRequest;
      expect([u.seqs, u.clientSeq, u.as], [[3, 4], 9, att.agent]);
      final n = decodeHostMessage(encodeMessage(AgentNotice(epoch: 1, attestation: att, grants: g, gone: true))) as AgentNotice;
      expect([n.gone, n.grants.length], [true, 1]);
      final w = decodeHostMessage(encodeMessage(Welcome(epoch: 1, sessionId: 's', seq: 0, grants: g, owner: 'o', protocol: collabProtocol))) as Welcome;
      expect(w.protocol, collabProtocol);
      expect(() => decodeClientMessage('{"t":"undo","epoch":1,"author":"kim","seqs":[],"clientSeq":1}'), throwsA(isA<CollabDecodeError>()));
      expect(() => decodeClientMessage('{"t":"presence","epoch":1,"n":1,"as":"kim"}'), throwsA(isA<CollabDecodeError>()));
      expect(supportsAgents(const ProtocolVersion(1, 0)), isFalse);
      expect(supportsAgents(collabProtocol), isTrue);
      expect(versionRefusal(goodVersion(), goodVersion(protocol: const ProtocolVersion(1, 0))), isNull, reason: '1.0 and 1.1 admit each other');
    });
  });

  group('bounds and all or nothing', () {
    test('the undo log drops its oldest entries past its byte cap, as well as its entry cap', () {
      expect(maxUndoLogBytes, 64 * 1024 * 1024);
      expect(UndoLog().maxBytes, maxUndoLogBytes);
      expect(newRig().host.undoLog.maxBytes, maxUndoLogBytes, reason: 'the host\'s log has the cap');
      final log = UndoLog(maxBytes: 50000);
      for (var i = 1; i <= 10; i++) {
        log.record(SetOp(node: nid(1), field: 'name', value: 'x' * 10000, author: 'a', clientSeq: i, baseSeq: 0, seq: i, time: 0),
            SetOp(node: nid(1), field: 'name', value: 'y' * 10000, author: 'a', clientSeq: 0, baseSeq: 0));
      }
      expect(log.bytes, lessThanOrEqualTo(50000));
      expect(log.length, lessThan(10));
      expect(log[10], isNotNull, reason: 'the newest stays');
      expect(log[1], isNull, reason: 'the oldest went first');
      expect(log.oldest, 10 - log.length + 1);
    });

    test('a trial puts the tree back exactly, whether every op goes in or one is refused', () {
      final t = CollabTree(hostSchema);
      t.apply(track(nid(1), name: 'a'));
      t.apply(track(nid(2), name: 'b'));
      t.apply(TextOp(node: nid(1), field: 'source', value: 'code', lockEpoch: 1, author: 'x', clientSeq: 0, baseSeq: 0));
      t.apply(DeleteOp(node: nid(2), author: 'x', clientSeq: 0, baseSeq: 0));
      final before = canonicalJson(t.snapshot());
      final ops = <Op>[
        rename(nid(1), 'c'),
        SetOp(node: nid(1), field: 'source', value: null, author: 'x', clientSeq: 0, baseSeq: 0),
        ReviveOp(node: nid(2), author: 'x', clientSeq: 0, baseSeq: 0),
        MoveOp(node: nid(2), parent: nid(1), list: 'items', key: 'V7', author: 'x', clientSeq: 0, baseSeq: 0),
        InsertOp(parent: nid(2), list: 'items', node: nid(3), key: 'V3', kind: 'clip', fields: const {}, author: 'x', clientSeq: 0, baseSeq: 0),
        DeleteOp(node: nid(1), author: 'x', clientSeq: 0, baseSeq: 0),
      ];
      t.trial(ops);
      expect(canonicalJson(t.snapshot()), before);
      expect(() => t.trial([...ops.take(5), rename(nid(9), 'none')]), throwsA(isA<OpRejected>()));
      expect(canonicalJson(t.snapshot()), before);
      expect(() => t.trial(ops, check: (op) {
        if (op is DeleteOp) throw const OpRejected(HostReject.permission, 'no');
      }), throwsA(isA<OpRejected>().having((e) => e.reason, 'reason', HostReject.permission)));
      expect(canonicalJson(t.snapshot()), before);
    });

    test('planning reads the later ops on the nodes involved: a later change elsewhere doesn\'t block an undo', () {
      final log = UndoLog();
      final tree = CollabTree(hostSchema);
      var seq = 0;
      void add(Op op, String author) {
        final s = op.withHeader(author: author, seq: ++seq, time: 0);
        log.record(s, tree.apply(s));
      }

      add(track(nid(1)), 'ai');
      add(rename(nid(1), 'ai name'), 'ai');
      add(track(nid(2)), 'lee');
      add(rename(nid(2), 'lee'), 'lee');
      add(InsertOp(parent: nid(2), list: 'items', node: nid(3), key: 'V3', kind: 'clip', fields: const {}, author: 'x', clientSeq: 0, baseSeq: 0), 'lee');
      expect(log.plan('ai', [1, 2], tree).problem, isNull);
      expect(log.plan('ai', [2], tree).problem, isNull);
      add(InsertOp(parent: nid(1), list: 'items', node: nid(4), key: 'V4', kind: 'clip', fields: const {}, author: 'x', clientSeq: 0, baseSeq: 0), 'lee');
      expect(log.plan('ai', [1, 2], tree).problem, contains('change 6'), reason: 'Lee put a clip inside the AI\'s track');
      expect(log.plan('ai', [2], tree).problem, isNull, reason: 'the rename is not what the clip depends on');
      add(rename(nid(1), 'lee name'), 'lee');
      expect(log.plan('ai', [2], tree).problem, contains('change 7'));
      expect(log.plan('ai', List.generate(maxUndoSeqs + 1, (i) => i + 1), tree).problem, contains('$maxUndoSeqs'));
    });

    test('an undo names at most $maxUndoSeqs changes, and permission is checked before any planning', () async {
      final rig = newRig();
      final host = await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      final lee = await join(rig, leeKey);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      kim.client.edit(track(nid(1)), as: ai.id);
      await pump(rig);
      final many = List.generate(maxUndoSeqs + 1, (i) => i + 1);
      expect((await kim.agents.undo(author: ai.id, seqs: many)).reason, UndoAnswer.invalid, reason: 'the client never sends it');
      final cs = kim.client.reserveClientSeqs(many.length);
      kim.client.sendSide((e) => UndoRequest(epoch: e, author: ai.id, seqs: many, clientSeq: cs));
      await pump(rig);
      final a = kim.notices.whereType<UndoAnswer>().last;
      expect([a.done, a.reason], [false, UndoAnswer.invalid]);
      expect(a.message, contains('$maxUndoSeqs'));
      // Lee renames the AI's track (a later change depends on its insert), and Kim becomes a viewer: the undo is
      // refused for want of permission, before the host plans it.
      lee.client.edit(rename(nid(1), 'Lee'));
      host.client.edit(AccessOp(member: kimKey.memberId, grants: Role.viewer.grants, author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      final r = await () async {
        final out = kim.agents.undo(author: ai.id, seqs: [rig.host.tail.firstWhere((o) => o.author == ai.id).seq!]);
        await pump(rig);
        return out;
      }();
      expect([r.done, r.reason], [false, UndoAnswer.refused], reason: r.message);
    });

    test('an undo goes in whole or not at all: the rate tokens for all of it are taken first, and a refusal pins nothing', () async {
      useTestFloor();
      final rig = HostRig(
          cfg: SessionConfig(sessionId: 'sess1', owner: hostKey.memberId, hostApp: appVersion, fileVersion: 7),
          settings: const HostSettings(opBurst: 4, opsPerSecond: 1));
      await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      kim.client.edit(track(nid(1), name: 'Drums'), as: ai.id);
      kim.client.edit(rename(nid(1), 'one'), as: ai.id);
      kim.client.edit(rename(nid(1), 'two'), as: ai.id);
      await pump(rig);
      expect(rig.host.tree.node(nid(1))!.fields['name'], 'two');
      final seqs = kim.client.recentBy(ai.id).skip(1).toList();
      final cs = kim.client.reserveClientSeqs(seqs.length);
      final req = UndoRequest(epoch: kim.client.epoch, author: ai.id, seqs: seqs, clientSeq: cs);
      // One token left, two inverses: none goes in.
      final seq = rig.host.seq;
      kim.client.sendSide((_) => req);
      await pump(rig);
      var a = kim.notices.whereType<UndoAnswer>().last;
      expect([a.done, a.seqs], [false, isEmpty], reason: a.message);
      expect(rig.host.seq, seq);
      expect(rig.host.tree.node(nid(1))!.fields['name'], 'two', reason: 'not half undone');
      // The same request once the bucket holds two tokens: it was not pinned as refused, and goes in whole (on those
      // two: the pipeline doesn't take them again).
      rig.clock.now += 1000;
      kim.client.sendSide((e) => UndoRequest(epoch: e, author: ai.id, seqs: seqs, clientSeq: cs));
      await pump(rig);
      a = kim.notices.whereType<UndoAnswer>().last;
      expect(a.done, isTrue, reason: a.message);
      expect(a.seqs.length, 2);
      expect(rig.host.tree.node(nid(1))!.fields['name'], 'Drums');
    });

    test('an owner may register at most $maxAgentIdsPerOwner agent ids in a session, ever', () async {
      final rig = newRig();
      await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      for (var i = 0; i < maxAgentIdsPerOwner; i++) {
        final a = await kim.agents.bring('a$i', 'AI $i');
        await pump(rig);
        expect(a.status, AgentStatus.joined, reason: 'agent $i');
        kim.agents.leave('a$i');
        await pump(rig);
      }
      expect(rig.host.agents.idsOf(kimKey.memberId).length, maxAgentIdsPerOwner);
      final over = await kim.agents.bring('more', 'One more');
      await pump(rig);
      expect(over.status, AgentStatus.refused);
      expect(over.reason, AgentAnswer.tooMany);
      expect(rig.host.agents.owners.length, maxAgentIdsPerOwner, reason: 'the host remembers no more');
      // One it had before may come back.
      final again = await kim.agents.bring('a0', 'AI 0');
      await pump(rig);
      expect(again.status, AgentStatus.joined);
    });

    test('an agent can\'t join under an id a member already holds', () async {
      final rig = newRig();
      final squatter = agentIdOf(kimKey.memberId, 'agent');
      final state = SessionState(
          config: SessionConfig(sessionId: 'sess1', owner: hostKey.memberId, hostApp: appVersion, fileVersion: 7),
          grants: {hostKey.memberId: Role.owner.grants, squatter: Role.viewer.grants},
          tokens: {squatter: 'a' * 64},
          epoch: 1,
          seq: 0);
      rig.host = HostCore.continueSession(
          state: state, schema: hostSchema, replica: CollabTree(hostSchema), seq: 0, storage: MemoryHostStorage(), outbox: rig.net,
          hostApp: appVersion, clock: rig.clock.call, passwordCheck: inlineCheck);
      rig.net.attach(rig.host);
      final kim = await join(rig, kimKey);
      expect(kim.client.joined, isTrue);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      expect(ai.status, AgentStatus.refused);
      expect(ai.reason, AgentAnswer.taken);
      expect(rig.host.agents.ownerOf(squatter), isNull);
    });

    test('the host\'s cap and removal hold for every agent of the owner, new local ids included', () async {
      final rig = newRig();
      final host = await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      host.client.edit(track(nid(1)));
      await pump(rig);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      host.client.edit(AccessOp(
          member: ai.id, grants: const [Grant(Capability.view, rootId), Grant(Capability.editContent, rootId)], author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      // A new local id is capped as well.
      final other = await kim.agents.bring('other', 'Other');
      await pump(rig);
      expect(other.status, AgentStatus.joined);
      expect(other.effective.map((g) => g.capability).toSet(), {Capability.view, Capability.editContent});
      final add = kim.client.edit(track(nid(2)), as: other.id);
      await pump(rig);
      expect(kim.client.change(add.id)!.reason, HostReject.permission);
      kim.client.discardDrafts();
      // Removing one removes them all, and a new local id can't come back.
      host.client.edit(AccessOp(member: ai.id, grants: const [], author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      expect([ai.status, other.status], [AgentStatus.refused, AgentStatus.refused]);
      expect(other.reason, AgentAnswer.removed);
      final third = await kim.agents.bring('third', 'Third');
      await pump(rig);
      expect(third.status, AgentStatus.refused);
      expect(third.reason, AgentAnswer.removed);
      expect(host.agents.roster, isEmpty);
    });

    test('an agent breaks another member\'s lock only within its owner\'s grants, whatever its cap says', () async {
      final rig = newRig();
      final host = await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      final ai = await kim.agents.bring('agent', 'Claude');
      await pump(rig);
      // The host's cap names manage access (the host has it to give); Kim, a collaborator, doesn't.
      host.client.edit(AccessOp(
          member: ai.id, grants: [...Role.collaborator.grants, const Grant(Capability.manageAccess, rootId)],
          author: 'x', clientSeq: 0, baseSeq: 0));
      await pump(rig);
      expect(rig.host.permissions.holds(ai.id, Capability.manageAccess, rootId), isTrue);
      expect(rig.host.mayBreakLocks(kimKey.memberId), isFalse);
      expect(rig.host.mayBreakLocks(ai.id), isFalse, reason: 'never more than its owner');
      expect(rig.host.mayBreakLocks(hostKey.memberId), isTrue);
    });

    test('an approved edit whose re-check finds native code in a live session waits again as native code', () {
      final ws = FakeWorkspace()..trustNative = true;
      final settings = ConnectorSettings(approvalWaitSeconds: 0, autoAllow: AutoAllow.nothing);
      final book = AgentEditBook(workspace: ws, settings: () => settings);
      const cpp = [{'op': 'set', 'node': 'root', 'field': 'cpp_components', 'value': <Object?>[]}];
      final r = book.submit(book.preview(cpp), label: 'x', tool: 'caw_apply_edit', agent: AgentIdentity.local, client: 'T');
      expect(r.status, RequestStatus.pending);
      expect(r.category, isNot(AgentCategory.native), reason: 'trusted native code outside a session');
      // A live session began before the user answered.
      ws.live = true;
      book.allowOnce(r.id);
      expect(r.status, RequestStatus.pending, reason: 'the approval was not for native code');
      expect(r.category, AgentCategory.native);
      expect(r.nativeChanges, isNotEmpty, reason: 'the prompt shows the native code now');
      book.allowOnce(r.id);
      expect(r.status, RequestStatus.applied);
    });
  });

  test('in a live session native code still asks, whatever the level, rules or trust say', () async {
    final ws = FakeWorkspace()
      ..live = true
      ..trustNative = true;
    final settings = ConnectorSettings(approvalWaitSeconds: 0, autoAllow: AutoAllow.everything);
    final book = AgentEditBook(workspace: ws, settings: () => settings);
    const cpp = [{'op': 'set', 'node': 'root', 'field': 'cpp_components', 'value': <Object?>[]}];
    var r = book.submit(book.preview(cpp), label: 'x', tool: 'caw_apply_edit', agent: AgentIdentity.local, client: 'T');
    expect(r.status, RequestStatus.pending);
    expect(r.category, AgentCategory.native);
    book.allowAlways(r.id);
    expect(r.status, RequestStatus.applied);
    r = book.submit(book.preview(cpp), label: 'x', tool: 'caw_apply_edit', agent: AgentIdentity.local, client: 'T');
    expect(r.status, RequestStatus.pending, reason: 'an Allow always rule does not cover native code in a session');
    // Outside a session the same rule and trust let it through.
    ws.live = false;
    r = book.submit(book.preview(cpp), label: 'x', tool: 'caw_apply_edit', agent: AgentIdentity.local, client: 'T');
    expect(r.status, RequestStatus.applied);
  });

  group('chat as agents', () {
    test('a member\'s agents share its chat rate, and their refusals go to them, not to the member', () async {
      final rig = newRig();
      final host = await join(rig, hostKey);
      final kim = await join(rig, kimKey);
      final log = ChatLog(self: kimKey.memberId);
      final feed = kim.client.onSideMessage!;
      kim.client.onSideMessage = (m) {
        feed(m);
        if (m is ChatNotice) log.apply(m);
        if (m is ChatRefused) log.refused(m);
      };
      final ais = [for (var i = 0; i < 4; i++) await kim.agents.bring('agent$i', 'AI $i')];
      await pump(rig);
      expect(ais.every((a) => a.status == AgentStatus.joined), isTrue);
      // Four agents, two messages each, within one moment: one bucket of 5 (the default burst), Kim's.
      for (var round = 0; round < 2; round++) {
        for (final a in ais) {
          kim.client.sendSide((e) => log.send(e, 'from ${a.id} $round', as: a.id));
        }
      }
      await pump(rig);
      final heard = [for (final n in host.notices.whereType<ChatNotice>()) ...n.entries];
      expect(heard.length, 5);
      expect(heard.map((e) => e.member).toSet(), ais.map((a) => a.id).toSet(), reason: 'stamped as the agents');
      expect(kim.notices.whereType<ChatRefused>().map((r) => r.reason), List.filled(3, ChatRefused.rate));
      // Kim's own messages share it too: the bucket is empty.
      kim.client.sendSide((e) => log.send(e, 'me'));
      await pump(rig);
      expect(kim.notices.whereType<ChatRefused>().length, 4);
      expect(log.problem, isNotNull, reason: 'Kim\'s own refusal is Kim\'s');
      // The agents' refusals landed on the agents that sent those messages, none on Kim before her own.
      expect([for (final a in ais) if (log.agentProblem(a.id) != null) a.id].length, 3);
      log.send(1, 'next');
      expect(log.problem, isNull);
      expect([for (final a in ais) if (log.agentProblem(a.id) != null) a.id].length, 3);
    });
  });
}

class _Recorder implements ClientTransport {
  _Recorder(this.sent);
  final List<ClientMessage> sent;
  @override
  void send(ClientMessage message) => sent.add(message);
  @override
  void close() {}
}

extension on Op {
  String? node() => switch (this) {
        InsertOp(:final node) => node,
        SetOp(:final node) => node,
        _ => null,
      };
}

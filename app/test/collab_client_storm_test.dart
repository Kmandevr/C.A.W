// caw_collab's client sync engine under seeded random storms: two or three SyncClients edit their optimistic views
// against the in-memory host over a network that drops, duplicates and reorders messages, while clients drop
// off, restart from their stores (or lose them), lose and regain permission and the host crashes; afterwards every client's
// confirmed state and view equal the host's, nothing is left unanswered and no op id was confirmed twice.
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

class Peer {
  Peer(this.id, this.prefix);
  final String id;
  final String prefix;
  final store = MemoryClientStore();
  late SyncClient client;
  int made = 0;
  int restarts = 0;
  int lost = 0;

  String nextId() => '$prefix${(made++).toRadixString(36).padLeft(8, '0')}';
}

/// Visible nodes of [kind] in [t].
List<String> visible(CollabTree t, String kind) {
  final out = <String>[];
  void walk(String id) {
    final n = t.node(id)!;
    for (final list in n.id == rootId ? ['tracks'] : n.kind == 'track' ? ['items'] : const <String>[]) {
      for (final c in t.children(id, list)) {
        if (t.node(c)!.kind == kind) out.add(c);
        walk(c);
      }
    }
  }

  walk(rootId);
  return out;
}

/// A random change against [p]'s view; keys come from a small alphabet so ties (and the host's tie-break) happen.
Op randomEdit(Random r, Peer p, String other) {
  final v = p.client.view;
  final tracks = visible(v, 'track'), clips = visible(v, 'clip');
  String pick(List<String> l, String fallback) => l.isEmpty ? fallback : l[r.nextInt(l.length)];
  final key = FractionalKeys.digits[1 + r.nextInt(8)];
  final t = pick(tracks, rootId);
  const h = (author: 'x', clientSeq: 0, baseSeq: 0);
  return switch (r.nextInt(10)) {
    0 || 1 => InsertOp(parent: t, list: t == rootId ? 'tracks' : 'items', node: p.nextId(), key: key, kind: 'track',
        fields: {'name': 'n${r.nextInt(9)}'}, author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    2 => InsertOp(parent: t, list: 'items', node: p.nextId(), key: key, kind: 'clip', fields: {'json': {'v': r.nextInt(9)}},
        author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    3 => SetOp(node: t, field: r.nextBool() ? 'name' : 'gain', value: r.nextBool() ? 'v${r.nextInt(5)}' : r.nextInt(3),
        author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    4 => MoveOp(node: pick(r.nextBool() ? tracks : clips, t), parent: r.nextInt(3) == 0 ? rootId : t,
        list: r.nextInt(3) == 0 ? 'tracks' : 'items', key: key, author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    5 => DeleteOp(node: pick(r.nextBool() ? tracks : clips, t), author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    6 => ReviveOp(node: '${p.prefix}${r.nextInt(max(1, p.made)).toRadixString(36).padLeft(8, '0')}',
        author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    7 => TextOp(node: t, field: 'source', value: 'x${r.nextInt(9)}', lockEpoch: 0, author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    8 when p.id == owner => AccessOp(member: other, grants: (r.nextBool() ? Role.worker : Role.collaborator).grants,
        author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
    _ => SetOp(node: rootId, field: 'json', value: {'tempo': 60 + r.nextInt(100)}, author: h.author, clientSeq: h.clientSeq, baseSeq: h.baseSeq),
  };
}

Future<void> storm(int seed, {required int clients, bool crashes = false, int steps = 500}) async {
  final r = Random(seed);
  final rig = HostRig(
      seed: seed,
      faults: const NetworkFaults(drop: 0.05, duplicate: 0.08, reorder: 0.25),
      settings: HostSettings(snapshotEveryOps: r.nextBool() ? 100000 : 8 + r.nextInt(30)));
  final names = [owner, 'kim', 'sam'].take(clients).toList();
  final peers = [for (var i = 0; i < clients; i++) Peer(names[i], 'abc'[i])];
  final settings = ClientSettings(holdOfflineEdits: r.nextBool(), shadowEveryOps: 1 + r.nextInt(20), maxBatchOps: 1 + r.nextInt(16));
  SyncClient make(Peer p) => SyncClient.create(
      schema: hostSchema, member: p.id, store: p.store, version: goodVersion(), token: p.id == owner ? ownerToken : null,
      settings: settings, clock: rig.clock.call, random: Random(seed * 31 + p.prefix.codeUnitAt(0)));
  for (final p in peers) {
    p.client = make(p);
    MemoryClientLink.open(rig.net, p.client);
  }
  var crashCount = 0, drafts = 0, rejected = 0;
  for (final p in peers) {
    p.client.onChange = (c) {
      if (c.status == ChangeStatus.draft) drafts++;
      if (c.status == ChangeStatus.rejected) rejected++;
    };
  }

  for (var step = 0; step < steps; step++) {
    rig.clock.now += 20 + r.nextInt(200);
    if (rig.crashed) rig.recover(tornBytes: r.nextInt(40));
    final roll = r.nextInt(100);
    final p = peers[r.nextInt(peers.length)];
    final c = p.client;
    if (roll < 35) {
      if (c.hasState) {
        for (var i = r.nextInt(3); i >= 0; i--) {
          try {
            c.edit(randomEdit(r, p, peers.length > 1 ? peers[1].id : 'kim'));
          } on OpRejected {
            // Doesn't apply to this view: nothing changed.
          }
        }
      }
    } else if (roll < 75) {
      for (var i = r.nextInt(8); i >= 0; i--) {
        await rig.net.deliver();
        if (rig.crashed) break;
      }
    } else if (roll < 82) {
      c.disconnect();
    } else if (roll < 90) {
      if (!c.connected) MemoryClientLink.open(rig.net, c);
    } else if (roll < 94) {
      if (c.joined) r.nextInt(4) == 0 ? c.discardDrafts() : c.publishDrafts();
    } else if (roll < 97) {
      // A restart: the client object is lost and rebuilt from its store; now and then the store is lost too (a
      // reinstall with the same member token), and the fresh client must not reuse an op id the host handled.
      c.disconnect();
      if (r.nextBool()) c.checkpoint();
      if (r.nextInt(4) == 0) {
        p.store.clear();
        p.client = SyncClient.create(
            schema: hostSchema, member: p.id, store: p.store, version: goodVersion(), token: c.token, settings: settings,
            clock: rig.clock.call);
        p.lost++;
      } else {
        p.client = SyncClient.restore(schema: hostSchema, store: p.store, version: goodVersion(), settings: settings, clock: rig.clock.call)!;
      }
      p.client.onChange = c.onChange;
      p.restarts++;
    } else if (crashes) {
      final at = PipelineStep.values[r.nextInt(PipelineStep.values.length)];
      rig.faultHook = (s) {
        if (s == at) {
          rig.faultHook = null;
          crashCount++;
          throw SimulatedCrash(s);
        }
      };
    }
    for (final q in peers) {
      q.client.tick();
    }
  }

  // Calm: no faults; the owner gives everyone their edit rights back, everyone reconnects and publishes drafts.
  rig.faultHook = null;
  if (rig.crashed) rig.recover(tornBytes: r.nextInt(40));
  rig.net.faults = NetworkFaults.none;
  var restored = false;
  for (var round = 0; round < 40; round++) {
    rig.clock.now += 16000;
    for (final p in peers) {
      final c = p.client;
      if (!c.connected) MemoryClientLink.open(rig.net, c);
      c.tick();
      if (!c.joined) continue;
      if (p.id == owner && !restored && c.hasState) {
        c.publishDrafts();
        for (final m in peers.skip(1)) {
          c.edit(AccessOp(member: m.id, grants: Role.collaborator.grants, author: owner, clientSeq: 0, baseSeq: 0));
        }
        restored = true;
      }
      c.publishDrafts();
      c.resync();
    }
    await rig.net.settle();
    if (peers.every((p) => p.client.joined && p.client.settled && p.client.confirmedSeq == rig.host.seq)) break;
  }

  final h = rig.host;
  final want = hostText(h);
  for (final p in peers) {
    final c = p.client;
    expect(c.changes, isEmpty, reason: 'seed $seed: ${p.id} has unanswered changes or drafts');
    expect(c.confirmedSeq, h.seq, reason: 'seed $seed: ${p.id} is behind');
    expect(canonicalJson(c.confirmed.snapshot()), want, reason: 'seed $seed: ${p.id} diverged');
    expect(canonicalJson(c.view.snapshot()), want, reason: 'seed $seed: ${p.id}\'s view diverged');
    // A restart from the store comes back to the same state.
    c.checkpoint();
    final again = SyncClient.restore(schema: hostSchema, store: p.store, version: goodVersion(), settings: settings)!;
    expect(canonicalJson(again.confirmed.snapshot()), want, reason: 'seed $seed: ${p.id}\'s store diverged');
    expect(again.changes, isEmpty);
  }
  // No op id was ordered twice (the tail holds every op when the host never snapshotted).
  if (h.snapshotSeq == 0) {
    final ids = [for (final o in h.tail) '${o.author}#${o.clientSeq}'];
    expect(ids.toSet().length, ids.length, reason: 'seed $seed: an op id was ordered twice');
    expect(ids.length, h.seq);
  }
  expect(h.seq, greaterThan(20), reason: 'seed $seed: the storm confirmed something');
  if (crashes) expect(crashCount, greaterThan(0), reason: 'seed $seed: the host crashed');
  // Exposure, so a storm that stopped exercising a path shows up when tuning.
  expect(peers.map((p) => p.restarts).reduce((a, b) => a + b) + drafts + rejected, greaterThan(0));
}

void main() {
  useTestFloor();
  for (var seed = 1; seed <= 12; seed++) {
    test('two clients converge under a storm (seed $seed)', () => storm(seed, clients: 2));
  }
  for (var seed = 21; seed <= 32; seed++) {
    test('three clients converge under a storm (seed $seed)', () => storm(seed, clients: 3));
  }
  for (var seed = 41; seed <= 48; seed++) {
    test('three clients converge under a storm with host crashes (seed $seed)', () => storm(seed, clients: 3, crashes: true));
  }
  test('the same seed gives the same run', () async {
    Future<String> run() async {
      final r = Random(7);
      final rig = HostRig(seed: 7, faults: const NetworkFaults(drop: 0.05, duplicate: 0.1, reorder: 0.3));
      final p = Peer(owner, 'a')
        ..client = SyncClient.create(
            schema: hostSchema, member: owner, store: MemoryClientStore(), version: goodVersion(), token: ownerToken,
            clock: rig.clock.call, random: Random(1));
      MemoryClientLink.open(rig.net, p.client);
      for (var i = 0; i < 200; i++) {
        rig.clock.now += 100;
        if (p.client.hasState && r.nextBool()) {
          try {
            p.client.edit(randomEdit(r, p, 'kim'));
          } on OpRejected {
            // Skipped.
          }
        }
        await rig.net.deliver();
        p.client.tick();
      }
      return '${rig.host.seq} ${hostText(rig.host)} ${p.client.changes}';
    }

    expect(await run(), await run());
  });
}

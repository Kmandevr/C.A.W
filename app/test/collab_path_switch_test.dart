// Seamless path switching (caw_collab's net/path_switch.dart, NetClientLink and SyncClient's make-before-break
// move): the monitor's hysteresis, the host's candidate announcement and its bounds, and a member moving its
// live connection from one loopback address to another in the middle of a stream of edits with none lost or
// doubled, its old connection closed only after the new one is welcomed.
import 'dart:async';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

const _fast = NetSettings(
  handshakeTimeout: Duration(seconds: 3),
  idleTimeout: Duration(seconds: 5),
  pingInterval: Duration(milliseconds: 200),
  maxHostInboundBytes: 256 * 1024,
  maxUnjoinedPerAddress: 8,
);

class _FakeProber implements PathProber {
  final rtt = <InviteCandidate, Duration?>{};
  final asked = <InviteCandidate>[];
  @override
  Future<Duration?> probe(InviteCandidate c) async {
    asked.add(c);
    return rtt[c];
  }
}

Future<void> until(bool Function() f, {Duration within = const Duration(seconds: 10), String what = 'condition'}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// A second loopback address to move to: ::1 where IPv6 is up, else 127.0.0.2 (all of 127/8 is loopback on
/// Linux); null when neither works.
Future<String?> _secondLoopback() async {
  for (final a in ['::1', '127.0.0.2']) {
    try {
      final s = await ServerSocket.bind(a, 0);
      await s.close();
      return a;
    } on SocketException {
      continue;
    }
  }
  return null;
}

void main() {
  final a = InviteCandidate(InviteCandidateKind.lan, '192.168.1.5', 7420);
  final b = InviteCandidate(InviteCandidateKind.v6, '2a00:1450::5', 7420);
  final r = InviteCandidate(InviteCandidateKind.relay, 'relay.example.org', 443);

  group('the monitor', () {
    test('moves only to a clearly better path, after enough probes, and not again within the hold-down', () async {
      var now = 0;
      final p = _FakeProber()
        ..rtt[a] = const Duration(milliseconds: 80)
        ..rtt[b] = const Duration(milliseconds: 70);
      final m = PathMonitor(candidates: [a, b], current: a, prober: p, clock: () => now);
      final moves = <InviteCandidate>[];
      m.onBetter = moves.add;
      for (var i = 0; i < 5; i++) {
        await m.probeNow();
      }
      expect(moves, isEmpty, reason: '70 against 80 ms is not clearly better (hysteresis)');

      p.rtt[b] = const Duration(milliseconds: 20);
      // The smoothed RTT needs a few probes to fall under the threshold.
      for (var i = 0; i < 20 && moves.isEmpty; i++) {
        await m.probeNow();
      }
      expect(moves, isNotEmpty);
      expect(moves.first, b);
      m.moved(b);
      expect(m.current, b);

      // Now a is far better, but the hold-down keeps the member where it just went.
      moves.clear();
      p.rtt[a] = const Duration(milliseconds: 1);
      p.rtt[b] = const Duration(milliseconds: 300);
      for (var i = 0; i < 10; i++) {
        await m.probeNow();
      }
      expect(moves, isEmpty, reason: 'within the hold-down');
      now += const PathSwitchPolicy().holdDown.inMilliseconds + 1;
      await m.probeNow();
      expect(moves, [a]);
    });

    test('a degraded live path moves to any working one at once; a lossy one is never chosen', () async {
      final p = _FakeProber()
        ..rtt[a] = const Duration(milliseconds: 10)
        ..rtt[b] = const Duration(milliseconds: 40)
        ..rtt[r] = null;
      final m = PathMonitor(candidates: [a, b, r], current: a, prober: p);
      final moves = <InviteCandidate>[];
      m.onBetter = moves.add;
      for (var i = 0; i < 4; i++) {
        await m.probeNow();
      }
      expect(moves, isEmpty);
      expect(m.stats[r]!.loss, greaterThan(0.5));
      p.rtt[a] = null; // the live path stops answering
      for (var i = 0; i < 6 && moves.isEmpty; i++) {
        await m.probeNow();
      }
      expect(moves.first, b, reason: 'the relay loses every probe');
      moves.clear();
      m.moved(b);
      m.liveDegraded();
      await Future<void>.delayed(Duration.zero);
      await m.probeNow();
      expect(moves, isEmpty, reason: 'nothing else works');
    });

    test('new candidates replace old ones; probes are few', () async {
      final p = _FakeProber();
      final m = PathMonitor(candidates: [a], current: a, prober: p);
      await m.probeNow();
      expect(p.asked, [a]);
      m.setCandidates([b, r]);
      p.asked.clear();
      await m.probeNow();
      expect(p.asked.toSet(), {a, b, r}, reason: 'one probe each, the live path included');
      expect(const PathSwitchPolicy().probeInterval, greaterThanOrEqualTo(const Duration(seconds: 15)),
          reason: 'a few pings a minute');
    });
  });

  group('the announcement', () {
    test('round-trips, skips unknown kinds and refuses what is malformed or too long', () {
      final text = netCandidatesMessage([a, b, r]);
      expect(isNetCandidatesMessage(text), isTrue);
      expect(parseNetCandidates(text), [a, b, r]);
      expect(parseNetCandidates('{"t":"net_candidates","v":1,"c":["lan:10.0.0.1:1","warp:x:1"]}'),
          [InviteCandidate(InviteCandidateKind.lan, '10.0.0.1', 1)]);
      expect(parseNetCandidates('{"t":"net_candidates","v":1,"c":["warp:x:1"]}'), isNull);
      expect(parseNetCandidates('{"t":"net_candidates","v":1,"c":["lan:10.0.0.1:99999"]}'), isNull);
      expect(parseNetCandidates('{"t":"net_candidates","v":1,"c":["lan:bad host:1"]}'), isNull);
      expect(parseNetCandidates('{"t":"net_candidates","v":1,"c":[${List.filled(17, '"lan:10.0.0.1:1"').join(',')}]}'), isNull);
      expect(parseNetCandidates('{"t":"net_candidates","v":1,"c":"lan:10.0.0.1:1"}'), isNull);
      expect(parseNetCandidates('{"t":"net_candidates","v":2,"c":["lan:10.0.0.1:1"]}'), isNull);
      expect(parseNetCandidates('x' * 5000), isNull);
      expect(isNetCandidatesMessage('{"t":"welcome","epoch":1}'), isFalse);
    });
  });

  group('a live move', () {
    late HostCertificate cert;
    late DeviceKey key;
    setUpAll(() async {
      cert = HostCertificate.generate();
      key = await DeviceKey.generate();
    });

    test('mid-stream from 127.0.0.1 to another loopback address: every edit lands once, the old connection closes after the welcome', () async {
      final other = await _secondLoopback();
      if (other == null) {
        markTestSkipped('no second loopback address here');
        return;
      }
      useTestFloor();
      // Every interface (dual stack), every peer counted as this device's network.
      final net = NetHost(certificate: cert, settings: _fast, admission: NetAdmission.lan, classify: (_) => NetAddressClass.loopback);
      final cfg = SessionConfig(sessionId: 'sess1', owner: key.memberId, hostApp: appVersion, fileVersion: 7, lobby: Lobby.public);
      final host = HostCore.create(
          config: cfg, schema: hostSchema, storage: MemoryHostStorage(), outbox: net.outboxFor('sess1'), ownerToken: ownerToken,
          passwordCheck: inlineCheck);
      net.attach('sess1', host);
      await net.start();
      addTearDown(net.shutdown);
      final v4 = InviteCandidate(InviteCandidateKind.lan, '127.0.0.1', net.port);
      final v6 = InviteCandidate(InviteCandidateKind.lan, other, net.port);

      final client = SyncClient.create(
          schema: hostSchema, member: key.memberId, store: MemoryClientStore(), version: goodVersion(), token: ownerToken);
      final rejected = <Change>[];
      client.onChange = (c) {
        if (c.status == ChangeStatus.rejected) rejected.add(c);
      };
      final first = await NetClientLink.connect(
          candidates: [v4], sessionId: 'sess1', fingerprint: cert.fingerprint, key: key, client: client, settings: _fast);
      expect(first.via, v4);
      await until(() => client.joined, what: 'joined over 127.0.0.1');
      final ticker = Timer.periodic(const Duration(milliseconds: 20), (_) => client.tick());
      addTearDown(ticker.cancel);

      // Announced candidates reach the link, not the session.
      final heard = <List<InviteCandidate>>[];
      first.onCandidates = heard.add;
      expect(net.announceCandidates('sess1', [v4, v6]), 1);
      await until(() => heard.isNotEmpty, what: 'the announcement');
      expect(heard.single, [v4, v6]);

      // A stream of edits, with the move in the middle of it.
      const total = 60;
      var made = 0;
      Future<void> burst(int n) async {
        for (var i = 0; i < n; i++) {
          client.edit(InsertOp(
              parent: rootId, list: 'tracks', node: nid(++made), key: 'V', kind: 'track', fields: {'name': 'n$made'},
              author: 'x', clientSeq: 0, baseSeq: 0));
          if (i % 5 == 0) await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }

      await burst(25);
      final moving = NetClientLink.connect(
          candidates: [v6], sessionId: 'sess1', fingerprint: cert.fingerprint, key: key, client: client, settings: _fast);
      await burst(10); // while the new connection opens
      final second = await moving;
      expect(second.via, v6);
      expect(first.isClosed, isFalse, reason: 'make before break: the old connection waits for the new welcome');
      await burst(total - made); // in the move window and after
      expect(client.drafts, isEmpty, reason: 'a move is not going offline');
      await until(() => client.joined && client.settled && host.seq == total, what: 'every edit confirmed');
      await until(() => first.isClosed, what: 'the old connection closed');

      expect(rejected, isEmpty, reason: 'nothing doubled (a duplicate insert would be refused)');
      final tracks = host.tree.children(rootId, 'tracks');
      expect(tracks.length, total);
      expect({for (var i = 1; i <= total; i++) nid(i)}, tracks.toSet());
      expect(host.connectedMembers, {key.memberId});
      expect(client.connected, isTrue);
      second.close();
    });
  });
}

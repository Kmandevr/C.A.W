// Play together in a session (caw_collab play.dart, protocol 1.3): requests, answers and ends between three members
// over the in-memory network with the host stamping the sender, the leader's commands reaching only its followers,
// a leader or follower leaving, a request expiring, 1.2 peers left out and named, the rates and the codec's bounds,
// and the clock-offset estimate under simulated delays and jitter.
import 'dart:convert';
import 'dart:math';

import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

/// A member with its play-together side wired to the host's messages.
class PlayMember {
  PlayMember(this.rig, String id, {ProtocolVersion protocol = collabProtocol}) : m = TestMember(rig.net, id) {
    client = PlayClient(self: id, nowUs: () => localUs)..onCommand = commands.add;
    m.onSide = client.receive;
    m.join(version: goodVersion(protocol: protocol));
  }
  final HostRig rig;
  final TestMember m;
  late final PlayClient client;
  final commands = <PlayCommandNotice>[];
  int localUs = 0;

  String get id => m.id;
  void send(ClientMessage Function(int epoch) build) => rig.net.post(m.conn!, build(m.epoch));
  List<PlayRefused> get refused => m.side.whereType<PlayRefused>().toList();
}

Future<(HostRig, PlayMember, PlayMember, PlayMember)> trio({HostSettings settings = const HostSettings()}) async {
  final rig = HostRig(settings: settings);
  final o = PlayMember(rig, owner), k = PlayMember(rig, 'kim'), s = PlayMember(rig, 'sam');
  await rig.net.settle();
  return (rig, o, k, s);
}

void main() {
  useTestFloor();

  group('requests and answers', () {
    test('an ask reaches the others stamped with the asker; accepts make followers, a decline does not', () async {
      final (rig, o, k, s) = await trio();
      k.send(k.client.ask);
      await rig.net.settle();
      expect(o.client.askedBy, 'kim');
      expect(s.client.askedBy, 'kim');
      expect(k.client.asking, isTrue);
      expect(k.client.state.asked.toSet(), {owner, 'sam'});
      o.send((e) => o.client.accept(e, 'kim'));
      await rig.net.settle();
      expect(o.client.following, isTrue);
      expect(o.client.followed, 'kim');
      expect(k.client.leading, isTrue);
      expect(s.client.askedBy, 'kim', reason: 'Sam has not answered yet');
      s.send((e) => s.client.decline(e, 'kim'));
      await rig.net.settle();
      expect(s.client.following, isFalse);
      expect(k.client.state.followers.keys, [owner]);
      expect(k.client.state.declined, ['sam']);
      expect(k.client.state.asker, isNull, reason: 'everyone answered: the request is closed');
    });

    test('the wire names no asker: a forged member field is ignored, the host stamps the connection\'s member', () async {
      final (rig, o, k, _) = await trio();
      await rig.host.receiveText(k.m.conn!, jsonEncode({...k.client.ask(k.m.epoch).toJson(), 'member': owner}));
      await rig.net.settle();
      expect(o.client.askedBy, 'kim');
    });

    test('everyone declining ends it, saying so; answering a request that is over is refused', () async {
      final (rig, o, k, s) = await trio();
      k.send(k.client.ask);
      await rig.net.settle();
      o.send((e) => o.client.decline(e, 'kim'));
      s.send((e) => s.client.decline(e, 'kim'));
      await rig.net.settle();
      expect(k.client.state.active, isFalse);
      expect(k.client.why, PlayWhy.declined);
      o.send((e) => o.client.accept(e, 'kim'));
      await rig.net.settle();
      expect(o.refused.single.reason, PlayRefused.stale);
      expect(o.client.following, isFalse);
    });

    test('a second asker is refused while someone asks or leads; the leader may ask again for the rest', () async {
      final (rig, o, k, s) = await trio();
      k.send(k.client.ask);
      await rig.net.settle();
      s.send(s.client.ask);
      await rig.net.settle();
      expect(s.refused.single.reason, PlayRefused.busy);
      o.send((e) => o.client.accept(e, 'kim'));
      s.send((e) => s.client.decline(e, 'kim'));
      await rig.net.settle();
      o.send(o.client.ask);
      await rig.net.settle();
      expect(o.refused.single.reason, PlayRefused.busy, reason: 'Kim leads');
      k.send(k.client.ask);
      await rig.net.settle();
      expect(s.client.askedBy, 'kim');
      expect(o.client.askedBy, isNull, reason: 'already following');
      s.send((e) => s.client.accept(e, 'kim'));
      await rig.net.settle();
      expect(k.client.state.followers.keys.toSet(), {owner, 'sam'});
    });

    test('an unanswered request expires after its time', () async {
      final (rig, o, k, _) = await trio(settings: const HostSettings(play: PlaySettings(askMs: 5000)));
      k.send(k.client.ask);
      await rig.net.settle();
      expect(o.client.state.askLeftMs, 5000);
      rig.clock.now += 5000;
      rig.host.tick();
      await rig.net.settle();
      expect(o.client.askedBy, isNull);
      expect(k.client.why, PlayWhy.expired);
      expect(k.client.state.active, isFalse);
    });

    test('asking alone is refused', () async {
      final rig = HostRig();
      final o = PlayMember(rig, owner);
      await rig.net.settle();
      o.send(o.client.ask);
      await rig.net.settle();
      expect(o.refused.single.reason, PlayRefused.alone);
    });
  });

  group('ending', () {
    Future<(HostRig, PlayMember, PlayMember, PlayMember)> leading() async {
      final t = await trio();
      final (rig, o, k, s) = t;
      k.send(k.client.ask);
      await rig.net.settle();
      o.send((e) => o.client.accept(e, 'kim'));
      s.send((e) => s.client.accept(e, 'kim'));
      await rig.net.settle();
      return t;
    }

    test('the leader ending stops it for everyone', () async {
      final (rig, o, k, s) = await leading();
      k.send(k.client.end);
      await rig.net.settle();
      for (final p in [o, k, s]) {
        expect(p.client.state.on, isFalse);
        expect(p.client.why, PlayWhy.ended);
      }
    });

    test('the leader leaving the session ends it cleanly', () async {
      final (rig, o, k, s) = await leading();
      k.send((e) => Bye(epoch: e));
      await rig.net.settle();
      expect(o.client.state.on, isFalse);
      expect(o.client.why, PlayWhy.left);
      expect(s.client.following, isFalse);
    });

    test('the leader\'s connection dropping ends it too', () async {
      final (rig, o, k, _) = await leading();
      rig.net.hangUp(k.m.conn!);
      await rig.net.settle();
      expect(o.client.state.on, isFalse);
      expect(o.client.why, PlayWhy.left);
    });

    test('a follower leaving goes from the list; the last one leaving ends it', () async {
      final (rig, o, k, s) = await leading();
      s.send((e) => Bye(epoch: e));
      await rig.net.settle();
      expect(k.client.state.followers.keys, [owner]);
      expect(k.client.leading, isTrue);
      o.send(o.client.end);
      await rig.net.settle();
      expect(k.client.state.on, isFalse);
      expect(k.client.why, PlayWhy.alone);
    });

    test('a member joining later hears the state after its welcome', () async {
      final (rig, _, k, _) = await leading();
      final late = PlayMember(rig, 'lee');
      await rig.net.settle();
      expect(late.client.state.leader, 'kim');
      expect(late.client.following, isFalse);
      expect(k.client.leading, isTrue);
    });
  });

  group('commands', () {
    test('the leader\'s start reaches followers only, stamped with the leader; anyone else\'s is refused', () async {
      final (rig, o, k, s) = await trio();
      const hostUs = 50 * 1000 * 1000;
      rig.host.playClockUs = () => hostUs;
      k.send(k.client.ask);
      await rig.net.settle();
      o.send((e) => o.client.accept(e, 'kim'));
      s.send((e) => s.client.decline(e, 'kim'));
      await rig.net.settle();
      k.send((e) => k.client.start(e, 32, hostUs + 300000));
      k.send((e) => k.client.stop(e, 40.5));
      k.send((e) => k.client.locate(e, 64));
      await rig.net.settle();
      expect(o.commands.map((c) => (c.from, c.kind, c.step, c.at)),
          [('kim', PlayCue.start, 32.0, hostUs + 300000), ('kim', PlayCue.stop, 40.5, null), ('kim', PlayCue.locate, 64.0, null)]);
      expect(s.commands, isEmpty, reason: 'Sam declined');
      expect(k.commands, isEmpty, reason: 'the leader hears no echo');
      o.send((e) => o.client.start(e, 0, hostUs));
      await rig.net.settle();
      expect(o.refused.single.reason, PlayRefused.notLeader);
      expect(k.commands, isEmpty);
      // A start too far ahead, or long gone, is refused.
      k.send((e) => k.client.start(e, 0, hostUs + 11 * 1000 * 1000));
      k.send((e) => k.client.start(e, 0, hostUs - 3 * 1000 * 1000));
      await rig.net.settle();
      expect(k.refused.map((r) => r.reason), [PlayRefused.invalid, PlayRefused.invalid]);
    });

    test('a member\'s client takes commands only from the leader it follows', () {
      final c = PlayClient(self: 'kim', nowUs: () => 0);
      final got = <PlayCommandNotice>[];
      c.onCommand = got.add;
      const cmd = PlayCommandNotice(epoch: 1, from: owner, kind: PlayCue.stop, step: 0);
      c.receive(cmd);
      expect(got, isEmpty, reason: 'not following');
      c.receive(const PlayNotice(epoch: 1, state: PlayState(leader: owner, followers: {'kim': null})));
      c.receive(const PlayCommandNotice(epoch: 1, from: 'sam', kind: PlayCue.stop, step: 0));
      c.receive(cmd);
      expect(got, [cmd]);
    });
  });

  group('limits', () {
    test('requests and commands are rate-limited per member, and refill with time', () async {
      final (rig, o, k, s) = await trio(settings: const HostSettings(play: PlaySettings(perSecond: 1, burst: 2, commandsPerSecond: 1, commandBurst: 2)));
      for (var i = 0; i < 4; i++) {
        s.send(s.client.end);
      }
      await rig.net.settle();
      expect(s.refused.map((r) => r.reason), [PlayRefused.rate, PlayRefused.rate]);
      k.send(k.client.ask);
      await rig.net.settle();
      o.send((e) => o.client.accept(e, 'kim'));
      await rig.net.settle();
      for (var i = 0; i < 4; i++) {
        k.send((e) => k.client.stop(e, i.toDouble()));
      }
      await rig.net.settle();
      expect(o.commands.length, 2);
      expect(k.refused.map((r) => r.reason), [PlayRefused.rate, PlayRefused.rate]);
      rig.clock.now += 1000;
      k.send((e) => k.client.stop(e, 9));
      await rig.net.settle();
      expect(o.commands.last.step, 9);
    });

    test('clock pings past their rate go unanswered', () async {
      final (rig, o, _, _) = await trio(settings: const HostSettings(play: PlaySettings(pingsPerSecond: 1, pingBurst: 3)));
      for (var i = 0; i < 6; i++) {
        o.send(o.client.ping);
      }
      await rig.net.settle();
      expect(o.m.side.whereType<ClockPong>().length, 3);
    });

    test('the codec refuses malformed play messages', () {
      Map<String, Object?> base(String t, Map<String, Object?> rest) => {'t': t, 'epoch': 1, ...rest};
      for (final bad in [
        base('play', {'n': 1, 'k': 'lead'}),
        base('play', {'n': 1, 'k': 'accept'}),
        base('play', {'n': 1, 'k': 'accept', 'leader': 'x y'}),
        base('play', {'n': 1, 'k': 'rtt', 'rtt': -1}),
        base('play_cmd', {'n': 1, 'k': 'start', 'step': 4}),
        base('play_cmd', {'n': 1, 'k': 'stop', 'step': -1}),
        base('play_cmd', {'n': 1, 'k': 'stop', 'step': 1e9}),
        base('clock', {}),
      ]) {
        expect(() => decodeClientMessage(jsonEncode(bad)), throwsA(isA<CollabDecodeError>()), reason: '$bad');
      }
      for (final bad in [
        base('play', {'state': {'leader': 'not an id!'}}),
        base('play', {'state': {'followers': [{'member': 'kim', 'rtt': maxPlayRttUs + 1}]}}),
        base('play', {'state': {'asked': List.filled(maxPlayMembers + 1, 'kim')}}),
        base('play', {'state': <String, Object?>{}, 'why': 'because'}),
        base('play_cmd', {'from': 'kim', 'k': 'start', 'step': 1}),
        base('clock', {'n': 1}),
        base('clock', {'n': 1, 'at': -1}),
        base('clock', {'n': 1, 'at': maxPlayClockUs + 1}),
        base('play_cmd', {'from': 'kim', 'k': 'start', 'step': 1, 'at': maxPlayClockUs + 1}),
      ]) {
        expect(() => decodeHostMessage(jsonEncode(bad)), throwsA(isA<CollabDecodeError>()), reason: '$bad');
      }
      final round = decodeHostMessage(encodeMessage(const PlayNotice(
          epoch: 2, why: PlayWhy.ended, state: PlayState(leader: 'kim', followers: {owner: 1200, 'sam': null}, unsupported: ['old']))));
      expect(round, isA<PlayNotice>());
      final st = (round as PlayNotice).state;
      expect([st.leader, st.followers, st.unsupported, round.why], ['kim', {owner: 1200, 'sam': null}, ['old'], PlayWhy.ended]);
    });
  });

  group('older peers', () {
    test('a 1.2 member is never asked or sent play messages, and is named as unsupported', () async {
      final rig = HostRig();
      final o = PlayMember(rig, owner), k = PlayMember(rig, 'kim');
      final old = PlayMember(rig, 'old', protocol: const ProtocolVersion(1, 2));
      await rig.net.settle();
      expect(old.m.joined, isTrue);
      k.send(k.client.ask);
      await rig.net.settle();
      expect(k.client.state.asked, [owner]);
      expect(k.client.state.unsupported, ['old']);
      expect(old.m.side.whereType<PlayNotice>(), isEmpty);
      old.send(old.client.ask);
      old.send(old.client.ping);
      await rig.net.settle();
      expect(old.m.side.where((m) => m is PlayRefused || m is ClockPong), isEmpty);
      expect(o.client.askedBy, 'kim');
    });

    test('a 1.2 host says so in its welcome, so a member keeps play together hidden', () {
      expect(supportsPlay(const ProtocolVersion(1, 2)), isFalse);
      expect(supportsPlay(collabProtocol), isTrue);
      expect(collabProtocol, const ProtocolVersion(1, 3));
    });
  });

  group('clock', () {
    test('a ping\'s answer gives a sample on this device\'s clock', () async {
      final (rig, o, _, _) = await trio();
      rig.host.playClockUs = () => 9000000;
      o.localUs = 1000;
      o.send(o.client.ping);
      o.localUs = 1400; // the memory network answers within the settle; the answer is read at 1400
      await rig.net.settle();
      final s = o.client.clock.samples.single;
      expect([s.sentUs, s.hostUs, s.backUs], [1000, 9000000, 1400]);
      expect(o.client.clock.offsetUs, 9000000 - 1200);
    });

    // Simulated links: a fixed true offset, each leg a base delay plus exponential queueing jitter, so some round
    // trips are uneven. The minimum-RTT estimate stays within half the shortest round trip, and far nearer than a
    // naive average of every sample.
    for (final (name, baseUs, jitterUs) in [('Wi-Fi', 2000, 6000), ('mobile data', 25000, 40000), ('a quiet LAN', 300, 200)]) {
      test('the estimate over $name stays within half the shortest round trip', () {
        final r = Random(7);
        const trueOffset = 123456789;
        int leg() => baseUs + (-log(1 - r.nextDouble()) * jitterUs).round();
        for (var run = 0; run < 20; run++) {
          final sync = ClockSync();
          var local = 5 * 1000 * 1000 + run;
          final all = <double>[];
          for (var i = 0; i < 12; i++) {
            final up = leg(), down = leg();
            final s = ClockSample(local, local + up + trueOffset, local + up + down);
            sync.add(s);
            all.add(s.offsetUs);
            local += 150000;
          }
          final err = (sync.offsetUs! - trueOffset).abs();
          expect(err, lessThanOrEqualTo(sync.rttUs! / 2 + 1), reason: 'run $run');
          expect(err, lessThanOrEqualTo(jitterUs * 1.5), reason: 'run $run');
        }
      });
    }

    test('old samples age out, so a drifting clock is followed', () {
      final sync = ClockSync(maxAgeUs: 10 * 1000 * 1000);
      for (var t = 0; t < 30; t++) {
        final local = t * 1000 * 1000;
        final offset = 1000 + t * 100; // 100 ppm
        sync.add(ClockSample(local, local + 500 + offset, local + 1000));
      }
      expect((sync.offsetUs! - (1000 + 29 * 100)).abs(), lessThan(1200), reason: 'only the last 10 s count');
      expect(sync.samples.length, lessThanOrEqualTo(11));
    });

    test('negative or absurd round trips are dropped; conversions go both ways', () {
      final sync = ClockSync();
      sync.add(const ClockSample(100, 0, 50));
      sync.add(const ClockSample(0, 0, maxPlayRttUs + 1));
      expect(sync.offsetUs, isNull);
      expect(sync.ready, isFalse);
      sync.add(const ClockSample(1000, 6000, 2000));
      expect(sync.toHost(10000), 14500);
      expect(sync.toLocal(14500), 10000);
    });

    test('times outside the clock\'s range are dropped, and once ready a sample whose offset jumps past its round trip', () {
      final sync = ClockSync();
      expect(sync.add(const ClockSample(0, maxPlayClockUs + 1, 1000)), isFalse);
      expect(sync.add(const ClockSample(-2000, 0, -1000)), isFalse);
      for (var i = 0; i < 3; i++) {
        expect(sync.add(ClockSample(i * 10000, i * 10000 + 5500, i * 10000 + 1000)), isTrue);
      }
      expect(sync.ready, isTrue);
      final before = sync.offsetUs;
      // A forged answer near the clock's end: its offset is far beyond what its 1 ms round trip allows.
      expect(sync.add(const ClockSample(100000, 1 << 52, 101000)), isFalse);
      expect(sync.offsetUs, before);
      expect(sync.add(const ClockSample(100000, 105700, 101000)), isTrue, reason: 'a jitter within the round trip is kept');
    });
  });
}

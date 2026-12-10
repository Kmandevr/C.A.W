// Play together on each device (lib/model/collab/play_together.dart) over a real host core and the in-memory
// network: three members with clocks far apart, the leader's Play scheduled a margin ahead and every follower's
// engine given playAtTime at the same moment on its own clock (less its output latency), a late start caught up,
// stop and locate, a new follower starting in with the song, the leader leaving ending it, and AppState's transport
// gated while following.
import 'dart:async';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/collab/link.dart';
import 'package:caw/model/collab/play_together.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_host_fixture.dart';

/// A link carrying only play together, through a test member's connection to the rig's host.
class RigPlayLink implements PlayLink {
  RigPlayLink(this.rig, String id, {this.protocol = collabProtocol}) : m = TestMember(rig.net, id) {
    _client = PlayClient(self: id, nowUs: () => playClockUs())
      ..onChange = (() => _changes.add(null))
      ..onCommand = ((c) => onPlayCommand?.call(c));
    m.onSide = (msg) => _client.receive(msg);
    m.join(version: goodVersion(protocol: protocol));
  }
  final HostRig rig;
  final TestMember m;
  final ProtocolVersion protocol;
  late final PlayClient _client;
  final _changes = StreamController<void>.broadcast(sync: true);
  Stream<void> get changes => _changes.stream;

  @override
  int Function() playClockUs = () => 0;
  @override
  void Function(PlayCommandNotice command)? onPlayCommand;
  @override
  PlayClient? get playClient => supportsPlay(m.welcome?.protocol) ? _client : null;
  @override
  bool get playKnown => m.welcome != null;
  @override
  bool sendPlay(ClientMessage Function(int epoch) build) {
    if (!m.joined) return false;
    rig.net.post(m.conn!, build(m.epoch));
    return true;
  }
}

/// A transport that records what play together asked of it, on a clock [offsetNs] from the host's.
class FakeTransport implements PlayTransport {
  FakeTransport(this.clock, this.offsetNs, {this.latencyNs = 0});
  final int Function() clock; // the host's ns
  final int offsetNs;
  int latencyNs;
  final starts = <(double, int)>[];
  final stops = <double>[], locates = <double>[];
  @override
  bool transportOn = false;
  double step = 0;
  TransportLead? lead;
  int changedCount = 0;
  bool engine = true, accepts = true;

  @override
  int? get clockNs => engine ? clock() + offsetNs : null;
  @override
  int get outputLatencyNs => latencyNs;
  @override
  double get leadStepNow => step;
  @override
  double get stoppedStep => step;
  // 120 BPM: 8 steps a second.
  @override
  double stepAfter(double s, double seconds) => s + seconds * 8;
  @override
  bool scheduledStart(double s, int timeNs) {
    if (!accepts) return false;
    starts.add((s, timeNs));
    transportOn = true;
    return true;
  }

  @override
  void followStop(double s) {
    stops.add(s);
    transportOn = false;
    step = s;
  }

  @override
  void followLocate(double s) {
    locates.add(s);
    step = s;
  }

  @override
  set transportLead(TransportLead? l) => lead = l;
  @override
  void transportChanged() => changedCount++;
}

final _all = <Device>[];

class Device {
  Device(HostRig rig, String id, int Function() hostNs, int offsetNs, {int latencyNs = 0})
      : link = RigPlayLink(rig, id),
        transport = FakeTransport(hostNs, offsetNs, latencyNs: latencyNs) {
    bridge = PlayTogether(link, transport, changes: link.changes)..attach();
    _all.add(this);
  }
  final RigPlayLink link;
  final FakeTransport transport;
  late final PlayTogether bridge;
  PlayClient get c => link.playClient!;
}

void main() {
  useTestFloor();

  late HostRig rig;
  var hostNs = 0;
  int host() => hostNs;

  setUp(() {
    rig = HostRig();
    hostNs = 100 * 1000 * 1000 * 1000; // every device's steady clock stays positive
    rig.host.playClockUs = () => hostNs ~/ 1000;
  });

  tearDown(() {
    for (final d in _all) {
      d.bridge.dispose();
    }
    _all.clear();
  });

  // Pings answered at once (the memory network has no delay): each device's estimate is its exact offset.
  Future<void> sync(List<Device> ds) async {
    for (var i = 0; i < PlayTogether.burst; i++) {
      for (final d in ds) {
        d.bridge.pingNow();
      }
      await rig.net.settle();
      hostNs += 1000 * 1000;
    }
  }

  Future<(Device, Device, Device)> session() async {
    final o = Device(rig, owner, host, 5 * 1000 * 1000 * 1000, latencyNs: 12 * 1000 * 1000);
    final k = Device(rig, 'kim', host, -77 * 1000 * 1000 * 1000, latencyNs: 30 * 1000 * 1000);
    final s = Device(rig, 'sam', host, 123456789);
    await rig.net.settle();
    o.link.sendPlay(o.c.ask);
    await rig.net.settle();
    await sync([o, k, s]);
    k.link.sendPlay((e) => k.c.accept(e, owner));
    s.link.sendPlay((e) => s.c.accept(e, owner));
    await rig.net.settle();
    return (o, k, s);
  }

  test('the leader\'s Play starts every device at one moment, each on its own clock less its output latency', () async {
    final (o, k, s) = await session();
    expect(o.bridge.leading, isTrue);
    expect([k.bridge.following, s.bridge.following], [true, true]);
    expect(k.transport.stops, allOf(isNotEmpty, everyElement(0.0)), reason: 'joining a stopped leader: stopped where it stands');
    expect(o.bridge.leadStart(16), isTrue);
    await rig.net.settle();
    final (ls, lt) = o.transport.starts.single;
    expect(ls, 16);
    final heardAtHost = lt + o.transport.latencyNs - o.transport.offsetNs;
    final margin = heardAtHost - (hostNs);
    expect(margin, inInclusiveRange(playSafetyUs * 1000, 2000 * 1000 * 1000), reason: 'scheduled a safe margin ahead');
    for (final d in [k, s]) {
      final (fs, ft) = d.transport.starts.single;
      expect(fs, 16);
      // The same heard moment on the host's clock, within a microsecond of rounding.
      expect((ft + d.transport.latencyNs - d.transport.offsetNs - heardAtHost).abs(), lessThanOrEqualTo(2000));
    }
  });

  test('a start that arrives too late starts a moment from now, further into the song by as much', () async {
    final (o, k, _) = await session();
    // The leader's command is held up past its start: simulate by moving the host's clock before delivery.
    final atHost = hostNs ~/ 1000 + 200 * 1000;
    o.link.sendPlay((e) => o.c.start(e, 8, atHost));
    hostNs += 500 * 1000 * 1000; // arrives 300 ms after the start
    await rig.net.settle();
    final (step, t) = k.transport.starts.single;
    final startHostUs = (t + k.transport.latencyNs - k.transport.offsetNs) ~/ 1000;
    expect(startHostUs - hostNs ~/ 1000, PlayTogether.catchUpUs);
    // 8 steps a second: the start moved by (now + catch-up - at) seconds' worth.
    expect(step, closeTo(8 + (startHostUs - atHost) / 1e6 * 8, 1e-3));
  });

  test('stop and locate follow; a follower\'s transport is gated while following', () async {
    final (o, k, s) = await session();
    o.bridge.leadStop(42.5);
    o.bridge.leadLocate(64);
    await rig.net.settle();
    expect(k.transport.stops.last, 42.5);
    expect(s.transport.locates, [64.0]);
    expect(k.transport.lead, same(k.bridge));
    expect(k.transport.lead!.following, isTrue);
    expect(k.bridge.leadStart(0), isFalse, reason: 'a follower never leads');
  });

  test('a follower accepting while the leader plays starts in where the song will be heard', () async {
    final o = Device(rig, owner, host, 0);
    final k = Device(rig, 'kim', host, 1000 * 1000 * 1000);
    final s = Device(rig, 'sam', host, 0);
    await rig.net.settle();
    o.link.sendPlay(o.c.ask);
    await rig.net.settle();
    await sync([o, k, s]);
    k.link.sendPlay((e) => k.c.accept(e, owner));
    await rig.net.settle();
    o.bridge.leadStart(0);
    await rig.net.settle();
    expect(k.transport.starts.length, 1);
    o.transport.step = 40; // playing on
    o.link.sendPlay(o.c.ask);
    await rig.net.settle();
    s.link.sendPlay((e) => s.c.accept(e, owner));
    await rig.net.settle();
    final (step, _) = s.transport.starts.single;
    expect(step, greaterThan(40), reason: 'the step the leader is heard at when Sam starts');
    expect(k.transport.starts.length, 1, reason: 'Kim already plays along: the join start is not for it');
  });

  test('the leader leaving ends it: followers get their own transport back', () async {
    final (o, k, _) = await session();
    final before = k.transport.changedCount;
    o.link.sendPlay((e) => Bye(epoch: e));
    await rig.net.settle();
    expect(k.bridge.following, isFalse);
    expect(k.c.why, PlayWhy.left);
    expect(k.transport.changedCount, greaterThan(before));
  });

  test('an idle member has no timer; one starts while it concerns the device and stops when it ends', () async {
    final o = Device(rig, owner, host, 0);
    final k = Device(rig, 'kim', host, 0);
    await rig.net.settle();
    expect([o.bridge.pinging, k.bridge.pinging], [false, false]);
    o.link.sendPlay(o.c.ask);
    await rig.net.settle();
    expect([o.bridge.pinging, k.bridge.pinging], [true, true]);
    o.link.sendPlay(o.c.end);
    await rig.net.settle();
    expect([o.bridge.pinging, k.bridge.pinging], [false, false]);
  });

  test('without an engine nothing is pinged, so no sample mixes clocks', () async {
    final o = Device(rig, owner, host, 0);
    final k = Device(rig, 'kim', host, 0);
    k.transport.engine = false;
    await rig.net.settle();
    o.link.sendPlay(o.c.ask);
    await rig.net.settle();
    expect(k.bridge.pinging, isFalse);
    k.bridge.pingNow();
    await rig.net.settle();
    expect(k.c.clock.samples, isEmpty);
  });

  test('a follower ignores a start before its clock is ready, and starts on the next join', () async {
    final o = Device(rig, owner, host, 0);
    final k = Device(rig, 'kim', host, 3 * 1000 * 1000 * 1000);
    final s = Device(rig, 'sam', host, 0);
    await rig.net.settle();
    o.link.sendPlay(o.c.ask);
    await rig.net.settle();
    await sync([o, s]);
    k.link.sendPlay((e) => k.c.accept(e, owner));
    await rig.net.settle();
    expect(k.c.clock.ready, isFalse);
    o.link.sendPlay((e) => o.c.start(e, 8, hostNs ~/ 1000 + 300 * 1000));
    await rig.net.settle();
    expect(k.transport.starts, isEmpty);
    await sync([k]);
    o.transport.transportOn = true;
    o.link.sendPlay((e) => o.c.start(e, 24, hostNs ~/ 1000 + 300 * 1000, join: true));
    await rig.net.settle();
    expect(k.transport.starts.single.$1, 24);
  });

  test('a start far ahead of or behind the host\'s clock is dropped', () async {
    final (o, k, _) = await session();
    final nowUs = hostNs ~/ 1000;
    o.link.sendPlay((e) => o.c.start(e, 8, nowUs + PlayTogether.maxAheadUs + 1000 * 1000));
    o.link.sendPlay((e) => o.c.start(e, 8, nowUs - PlayTogether.maxBehindUs - 1000 * 1000));
    o.link.sendPlay((e) => o.c.start(e, 8, maxPlayClockUs));
    await rig.net.settle();
    expect(k.transport.starts, isEmpty);
  });

  test('a start the engine refused leaves the follower waiting, so a join starts it', () async {
    final (o, k, _) = await session();
    k.transport.accepts = false;
    o.link.sendPlay((e) => o.c.start(e, 8, hostNs ~/ 1000 + 300 * 1000));
    await rig.net.settle();
    expect(k.transport.starts, isEmpty);
    k.transport.accepts = true;
    o.link.sendPlay((e) => o.c.start(e, 16, hostNs ~/ 1000 + 300 * 1000, join: true));
    await rig.net.settle();
    expect(k.transport.starts.single.$1, 16);
  });

  test('Play before the leader\'s clock is ready plays here, and the followers join once it is', () async {
    final o = Device(rig, owner, host, 0);
    final k = Device(rig, 'kim', host, 2 * 1000 * 1000 * 1000);
    await rig.net.settle();
    o.link.sendPlay(o.c.ask);
    await rig.net.settle();
    await sync([k]);
    k.link.sendPlay((e) => k.c.accept(e, owner));
    await rig.net.settle();
    expect([o.bridge.leading, o.c.clock.ready], [true, false]);
    expect(o.bridge.leadStart(0), isFalse, reason: 'AppState starts it here as usual');
    o.transport
      ..transportOn = true
      ..step = 12;
    await rig.net.settle();
    expect(k.transport.starts, isEmpty);
    await sync([o]);
    final (step, _) = k.transport.starts.single;
    expect(step, greaterThan(12), reason: 'a join where the leader will be heard');
  });

  test('the margin covers the leader\'s and the slowest follower\'s one-way times plus the safety', () {
    expect(playStartMarginUs(leaderRttUs: 20000, followerRttUs: [40000, 100000]), 10000 + 50000 + playSafetyUs);
    expect(playStartMarginUs(), playUnknownRttUs ~/ 2 + playSafetyUs);
    expect(playStartMarginUs(leaderRttUs: maxPlayRttUs, followerRttUs: [maxPlayRttUs]), 2000000);
  });

  group('AppState\'s transport', () {
    test('following, the scrub does nothing; leading, a scrub while stopped is passed on', () {
      final state = AppState();
      final lead = _Lead();
      state.transportLead = lead;
      lead.following = true;
      state.seekTo(32);
      expect(state.pausedStep, isNull);
      lead
        ..following = false
        ..leading = true;
      state.seekTo(32);
      expect(state.pausedStep, 32);
      expect(lead.located, [32.0]);
      state.stopPlayback();
      expect(lead.stopped, [32.0]);
    });

    test('stepAfter wraps any time into the loop at once, and takes nonsense calmly', () {
      final state = AppState();
      final end = state.project.engineLoopSteps.toDouble();
      for (final seconds in [0.5, 1e6, 1e15, 4.6e12, double.maxFinite]) {
        final s = state.stepAfter(1, seconds);
        expect(s, inInclusiveRange(0, end), reason: '$seconds s');
      }
      expect(state.stepAfter(1, double.infinity), 1);
      expect(state.stepAfter(double.nan, 1), 0);
    });
  });
}

class _Lead implements TransportLead {
  @override
  bool following = false, leading = false;
  final located = <double>[], stopped = <double>[];
  @override
  bool leadStart(double step) => false;
  @override
  void leadStop(double step) => stopped.add(step);
  @override
  void leadLocate(double step) => located.add(step);
}

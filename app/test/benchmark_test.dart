// The Benchmark: its plans, safety stops, memory skips, the app set aside, telemetry, H2 `stress`, the screen at 360 dp.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw/engine/execution.dart';
import 'package:caw/engine/stress.dart';
import 'package:caw/model/stress_result.dart';
import 'package:caw/model/stress_runner.dart';
import 'package:caw_services/telemetry/report_schema.dart';
import 'package:caw/ui/benchmark/benchmark_screen.dart';
import 'package:caw/ui/benchmark/benchmark_summary.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _scenarios = [
  StressScenarioInfo(id: 'first_loop', name: 'First loop (6 tracks)', tier: 'normal', memoryMiB: 32),
  StressScenarioInfo(id: 'song8', name: 'Typical song (8 tracks)', tier: 'normal', memoryMiB: 64),
  StressScenarioInfo(id: 'song16', name: 'Song, 16 tracks', tier: 'heavy', memoryMiB: 128),
  StressScenarioInfo(id: 'song32_heavy', name: 'Song, 32 tracks + heavy FX', tier: 'extreme', memoryMiB: 256),
  StressScenarioInfo(id: 'tail_floor', name: 'Tail project, no notes', tier: 'idle', memoryMiB: 64),
];

/// A fake engine: each plain scenario takes [pct] of the budget; ramps hold up to [limits].
class FakeStress implements StressBackend {
  FakeStress({this.onStart, this.extra = const {}});
  final void Function(StressRequest r)? onStart;
  final Map<String, Object?> extra;
  final List<StressRequest> started = [];
  final pct = {'first_loop': 20.0, 'song8': 40.0, 'song16': 85.0, 'song32_heavy': 160.0, 'tail_floor': 2.0};
  final limits = {StressKind.rampTracks: 23, StressKind.rampVoices: 41, StressKind.rampEffects: 64};

  @override
  List<StressScenarioInfo> scenarios() => _scenarios;

  @override
  StressJob start(StressRequest r) {
    started.add(r);
    onStart?.call(r);
    return _FakeJob(_json(r));
  }

  Map<String, dynamic> _json(StressRequest r) {
    final p = pct[r.scenario] ?? 0;
    final base = {
      'ok': true, 'stop_reason': 'done', 'error': '', 'scenario': r.scenario,
      'mode': r.mode == StressMode.live ? 'live' : 'dsp', 'budget_us': 5333.3, 'frames': 256,
      'mean_us': 53.33 * p * 0.8, 'p99_us': 53.33 * p, 'worst_us': 53.33 * p * 1.3,
      'mean_pct': p * 0.8, 'p99_pct': p, 'worst_pct': p * 1.3, 'callbacks': 280,
      'over_budget': p > 100 ? 30 : 0, 'dropouts': p > 100 ? 30 : 0, 'xruns': r.mode == StressMode.live ? 0 : -1,
      'limit': -1, 'first_failed': -1, 'costs': <Object>[], 'mean_first_us': 2000.0, 'mean_last_us': 2300.0, 'seconds': r.seconds,
      ...extra,
    };
    if (limits.containsKey(r.kind)) {
      final l = limits[r.kind]!;
      return {...base, 'scenario': '', 'limit': l, 'first_failed': l == 64 ? -1 : l + 1, 'stop_reason': l == 64 ? 'done' : 'over_budget'};
    }
    if (r.kind == StressKind.profile) {
      return {
        ...base,
        'costs': [
          {'id': 'org.caw.synth.flagship', 'pct': 41.4, 'ran_pct': 90.0, 'instances': 6},
          {'id': 'host', 'pct': 12.2, 'ran_pct': 100.0, 'instances': 1},
          {'id': 'org.caw.reverb.pro', 'pct': 18.6, 'ran_pct': 100.0, 'instances': 2},
          {'id': 'com.example.mine', 'pct': 3.0, 'ran_pct': 100.0, 'instances': 1},
        ],
        'parts': extra.containsKey('parts') ? extra['parts'] : fakeParts(r.scenario),
      };
    }
    return base;
  }
}

/// A profiled scenario's engine parts (API 30): song8's add up to 100%, others lean on sends or devices.
List<Map<String, Object>> fakeParts(String scenario) {
  final sends = scenario == 'song16' ? 31.0 : 8.0;
  final devices = scenario == 'song16' ? 34.0 : 57.0;
  final rows = {
    'devices': devices, 'mix': 12.0, 'sends': sends, 'routing': 5.0, 'automation': 4.0, 'voices': 3.5, 'samples': 3.0,
    'metering': 2.5, 'mix_pool': 2.0, 'master': 1.5, 'device_io': 0.0, 'other': 1.0,
  };
  return [
    for (final e in rows.entries) {'id': e.key, 'pct': e.value, 'mean_us': 21.3 * e.value, 'p99_us': 30.1 * e.value},
  ];
}

class _FakeJob implements StressJob {
  _FakeJob(Map<String, dynamic> json) : result = Future.value(json);
  @override
  final Future<Map<String, dynamic>> result;
  @override
  StressProgress progress() => const StressProgress(fraction: 0.5, load: 0.4);
  @override
  List<double> takeHistory() => const [0.3, 0.4];
  @override
  void cancel() {}
}

/// [FakeStress]'s numbers, but each job runs until it ends 10 ms later or is cancelled (then 'cancelled').
class _HidingStress extends FakeStress {
  _HidingStress({this.onJob});
  final void Function(StressRequest r, _SlowJob job)? onJob;
  int cancelled = 0;

  @override
  StressJob start(StressRequest r) {
    started.add(r);
    final job = _SlowJob(_json(r), () => cancelled++);
    onJob?.call(r, job);
    return job;
  }
}

class _SlowJob implements StressJob {
  _SlowJob(Map<String, dynamic> json, this._onCancel) {
    _timer = Timer(const Duration(milliseconds: 10), () {
      if (!_done.isCompleted) _done.complete(json);
    });
  }
  final void Function() _onCancel;
  final _done = Completer<Map<String, dynamic>>();
  late final Timer _timer;
  @override
  Future<Map<String, dynamic>> get result => _done.future;
  @override
  StressProgress progress() => const StressProgress(fraction: 0.5, load: 0.4);
  @override
  List<double> takeHistory() => const [];
  @override
  void cancel() {
    if (_done.isCompleted) return;
    _timer.cancel();
    _onCancel();
    _done.complete({'ok': true, 'stop_reason': 'cancelled', 'error': ''});
  }
}

class FakeHost implements StressHost {
  int suspended = 0, resumed = 0;
  @override
  void suspendForStress() => suspended++;
  @override
  void resumeAfterStress() => resumed++;
}

void main() {

  test('a Quick run plays live first, every scenario, the three ramps, a profile and a play-ahead check, then sends H2 stress', () async {
    final fake = FakeStress();
    final host = FakeHost();
    final sent = <Map<String, Object?>>[];
    final runner = StressRunner(backend: fake, host: host, sendTelemetry: (s) async => sent.add(s));
    final res = await runner.run(StressPlanKind.quick);
    expect(host.suspended, 1);
    expect(host.resumed, 1);
    // An untimed second first (its result dropped), then every scenario.
    expect(fake.started.first.seconds, 1);
    expect(fake.started.where((r) => r.kind == StressKind.plain && r.mode == StressMode.dsp).length, _scenarios.length + 1);
    expect(res.scenarios.where((s) => !s.live).length, _scenarios.length);
    // Live (owner, 2026-12-01: live play first): the songs at the playing buffer (Auto while not recording: 1024
    // frames) with play-ahead off, song8 again at Low latency (0: the burst), then the play-ahead check at the end.
    final live = fake.started.where((r) => r.mode == StressMode.live).toList();
    expect([for (final r in live) r.scenario], ['song8', 'song16', 'song8', 'song8']);
    expect([for (final r in live) r.frames], [StressBuffer.playingFrames, StressBuffer.playingFrames, 0, StressBuffer.playingFrames]);
    expect([for (final r in live) r.playAhead], [false, false, false, true]);
    expect(identical(fake.started.last, live.last), isTrue); // the check comes last
    expect([for (final s in res.scenarios.where((s) => s.live)) s.buffer],
        [StressBuffer.playing, StressBuffer.playing, StressBuffer.lowLatency, StressBuffer.playing]);
    expect(res.scenarios.where((s) => s.live).map((s) => s.key).toSet(), hasLength(4));
    expect(res.playAheadRows.single.key, 'song8-true-playing-ahead');
    expect(res.liveRows.map((s) => s.id), ['song8', 'song16']); // the verdict's rows: no Low latency, no check
    expect(fake.started.any((r) => r.kind == StressKind.sustained), isFalse); // Full only
    expect(res.tier('normal'), StressTier.comfortable);
    expect(res.tier('heavy'), StressTier.tight);
    expect(res.tier('extreme'), StressTier.over);
    expect(res.limitsText, 'Holds 23 tracks / 41 voices / all 64 effects');
    expect(res.holdingBack.first.id, 'org.caw.synth.flagship');
    expect(sent, hasLength(1));
    final s = sent.single;
    expect(s['version'], 1);
    expect(s['tiers'], {'normal': 'comfortable', 'heavy': 'tight', 'extreme': 'over'});
    expect(s['limits'], {'tracks': 23, 'voices': 41, 'effects': 64});
    final rows = s['scenarios'] as Map<String, Object?>;
    expect(rows.keys.toSet(), {'first_loop', 'song8', 'song16', 'song32_heavy', 'tail_floor'});
    for (final r in rows.values) {
      for (final v in (r as Map<String, Object?>).values) {
        expect(v, isA<int>()); // whole numbers
      }
    }
    expect((rows['song8'] as Map)['dropouts'], 0); // the live run's (never the play-ahead check's)
    final costs = s['topCosts'] as List;
    expect(costs.length, lessThanOrEqualTo(10));
    expect([for (final c in costs) (c as Map)['component']], ['org.caw.synth.flagship', 'org.caw.reverb.pro']); // built-ins only
    // It passes the relay contract's allow-list unchanged.
    final allow = TelemetryAllowList(isBuiltin: (id) => id.startsWith('org.caw.'));
    expect(allow.stress(s), s);
  });

  test('a Full run adds the sustained run and more profiles', () async {
    final fake = FakeStress();
    final res = await StressRunner(backend: fake).run(StressPlanKind.full);
    expect(fake.started.where((r) => r.kind == StressKind.profile).length, 3);
    expect(fake.started.where((r) => r.kind == StressKind.sustained).single.seconds, 120);
    expect(res.sustained!.driftPct, closeTo(15, 0.01)); // no trend in the result: the last tenth against the first
    // Costs are each profiled scenario's own, not averaged across them; the headline is the typical song's.
    expect(res.costsByScenario.keys.toSet(), {'song8', 'song16', 'flagship_heavy16'});
    expect(res.costsScenario, 'song8');
    expect(res.costs.firstWhere((c) => c.id == 'org.caw.synth.flagship').instances, 6); // the project's, not profiles
    expect((res.toJson()['costs_by_scenario'] as Map).keys, hasLength(3));
  });

  test('the sustained run is live at the playing buffer: its trend, core clock and thermal state', () async {
    final fake = FakeStress(extra: {'slope_pct_per_min': 3.0, 'core_khz_start': 2995200, 'core_khz_end': 2400000});
    var reads = 0;
    // Every measured step reads the thermal state before and after it; the sustained run comes just before the
    // play-ahead check, the last step.
    final res = await StressRunner(backend: fake, readThermal: () async => {'status': reads++, 'headroom': 0.5})
        .run(StressPlanKind.full);
    final r = fake.started.singleWhere((r) => r.kind == StressKind.sustained);
    expect(r.mode, StressMode.live);
    expect(r.frames, StressBuffer.playingFrames);
    expect(r.playAhead, isFalse); // live load: play-ahead off (owner, 2026-12-01)
    final s = res.sustained!;
    expect(s.thermalStart['status'], reads - 4);
    expect(s.thermalEnd['status'], reads - 3);
    expect(s.coreKhzEnd, 2400000);
    // 3% of the budget a minute for two minutes, against a start at 37.5%: 16% slower.
    expect(s.driftPct, closeTo(100 * 3.0 * 2 / (100 * 2000 / 5333.3), 0.01));
    final j = s.toJson();
    expect(j['thermal_end'], {'status': reads - 3, 'headroom': 0.5});
    expect(j['slope_pct_per_min'], 3.0);
    // Each row has its own thermal state around it.
    for (final row in res.scenarios) {
      expect(row.thermalStart, isNotEmpty);
      expect((row.thermalEnd['status'] as int) - (row.thermalStart['status'] as int), 1);
    }
  });

  test('the plan plays live first, then light and heavy DSP, Extreme, the ramps, and the play-ahead check last, '
      'with no pauses to cool', () async {
    final plan = stressPlan(StressPlanKind.full, _scenarios);
    int at(bool Function(StressStep s) f) => plan.indexWhere(f);
    bool isLive(StressStep s) => s.request.mode == StressMode.live && s.request.kind == StressKind.plain && !s.request.playAhead;
    final lastLive = plan.lastIndexWhere(isLive);
    final firstDsp = at((s) => !s.warmUp && s.request.mode == StressMode.dsp);
    final extreme = at((s) => s.request.scenario == 'song32_heavy' && s.request.kind == StressKind.plain);
    final heavy = at((s) => s.request.scenario == 'song16' && s.request.kind == StressKind.plain && s.request.mode == StressMode.dsp);
    final ramp = at((s) => s.request.kind == StressKind.rampTracks);
    expect(plan.first.warmUp, isTrue);
    expect(isLive(plan[1]), isTrue);
    expect(plan[1].request.scenario, 'song8'); // the headline song first
    expect(lastLive, lessThan(firstDsp));
    expect(at((s) => s.request.scenario == 'tail_floor'), greaterThan(lastLive)); // idle: DSP only
    expect(heavy, lessThan(extreme));
    expect(extreme, lessThan(ramp));
    // Every live step outside the check is at the playing buffer but one song at Low latency, play-ahead off.
    expect(plan.where((s) => isLive(s) && s.buffer == StressBuffer.lowLatency).map((s) => s.request.scenario), ['song8']);
    expect(plan[plan.length - 2].request.kind, StressKind.sustained);
    expect(plan.last.request.playAhead, isTrue);
    expect(plan.last.request.mode, StressMode.live);
    expect(plan.last.request.scenario, 'song16');
    expect(plan.last.label, contains('Play-ahead check'));
    expect(plan.where((s) => s.request.playAhead), hasLength(1));
    // ... and only the check restarts, edits and seeks mid-step (API 53).
    expect(plan.last.request.aheadScript, isTrue);
    expect(plan.where((s) => s.request.aheadScript), hasLength(1));
    // Real-world numbers (owner, 2026-11-20): the runner never stops to let the device cool.
    final runner = StressRunner(backend: FakeStress());
    final phases = <String>{};
    runner.addListener(() => phases.add(runner.phase));
    await runner.run(StressPlanKind.quick);
    expect(phases.where((p) => p.contains('cool')), isEmpty);
  });

  test('a row keeps its spikes and its clock (the JSON keeps the top-clock figure; the words say the measured one)', () async {
    final fake = FakeStress(extra: {'spikes': 3, 'core_khz_start': 1000000, 'core_khz_end': 1500000, 'core_max_khz': 2500000});
    final res = await StressRunner(backend: fake).run(StressPlanKind.quick);
    final row = res.scenarios.firstWhere((s) => s.id == 'song8' && !s.live);
    expect(row.spikes, 3);
    expect(row.clockShare, closeTo(0.5, 1e-9));
    expect(row.scaledToTopClock(40), closeTo(20, 1e-9));
    final j = row.toJson();
    expect(j['spikes'], 3);
    expect(j['clock_share'], 0.5);
    expect(j['p99_pct_at_top_clock'], 20.0); // song8's p99 is 40% in the fake
    expect(j['started_at_s'], isA<double>());
    expect(scenarioNumbers(row), contains('3 one-off spikes'));
    // The words give the measured numbers and the clock as context, never the top-clock figure (owner, 2026-11-20).
    expect(scenarioNumbers(row), contains('1.00–1.50 of 2.50 GHz'));
    expect(scenarioNumbers(row), isNot(contains('top clock')));
    expect(res.summary(), isNot(contains('top clock')));
    // An unknown clock leaves the scaled numbers out rather than guessing.
    final unknown = ScenarioResult(id: 'x', name: 'x', tier: 'normal', callbacks: 1, meanPct: 10, p99Pct: 20);
    expect(unknown.clockShare, isNull);
    expect(unknown.toJson().containsKey('p99_pct_at_top_clock'), isFalse);
  });

  test('a live row that dropped out is over budget whatever its p99, and sets its tier', () {
    final res = StressResult(plan: 'quick', startedAt: DateTime(2026, 12, 2));
    final clean = ScenarioResult(id: 'song8', name: 'Typical song', tier: 'normal', live: true,
        buffer: StressBuffer.playing, callbacks: 100, meanPct: 10, p99Pct: 20);
    final dropped = ScenarioResult(id: 'song16', name: 'Song, 16 tracks', tier: 'normal', live: true,
        buffer: StressBuffer.playing, callbacks: 100, meanPct: 10, p99Pct: 20, dropouts: 1);
    final dsp = ScenarioResult(id: 'three_tracks', name: 'Three tracks', tier: 'normal', callbacks: 100, p99Pct: 20);
    expect(clean.rowTier, StressTier.comfortable);
    expect(dropped.rowTier, StressTier.over);
    expect(dsp.rowTier, StressTier.comfortable);
    res.scenarios.addAll([clean, dsp]);
    expect(res.tier('normal'), StressTier.comfortable);
    res.scenarios.add(dropped);
    expect(res.tier('normal'), StressTier.over);
    expect(scenarioNumbers(dropped), startsWith('Over budget'));
  });

  test('a playing-buffer run that took the device\'s own sizes says so (Android 11 and older)', () async {
    final res = await StressRunner(backend: FakeStress(extra: {'device_sizes': true})).run(StressPlanKind.quick);
    final live = res.scenarios.firstWhere((s) => s.live && s.buffer == StressBuffer.playing);
    expect(live.deviceSizes, isTrue);
    expect(live.modeLabel, contains('own sizes'));
    expect(live.toJson()['device_sizes'], isTrue);
    expect(res.scenarios.firstWhere((s) => !s.live).deviceSizes, isFalse); // DSP never
    expect(res.summary(), contains('(live, device\'s own sizes)'));
  });

  test('a run keeps its local numbers in the JSON export and out of H2', () async {
    final fake = FakeStress(extra: {
      'first_callback_us': 812.0, 'worst_at_s': 1.93, 'callback_core': 7, 'core_khz_start': 2995200, 'mix_workers': 3,
      'warmup_s': 1.7,
    });
    final sent = <Map<String, Object?>>[];
    final res = await StressRunner(backend: fake, sendTelemetry: (s) async => sent.add(s)).run(StressPlanKind.quick);
    final row = res.scenarios.firstWhere((s) => s.id == 'song8' && !s.live);
    expect(row.firstCallbackUs, 812.0);
    expect(row.worstAtS, 1.93);
    expect(row.mixWorkers, 3);
    final live = res.scenarios.firstWhere((s) => s.live && s.buffer == StressBuffer.playing);
    expect(live.callbackCore, 7);
    final j = live.toJson();
    expect(j['first_callback_us'], 812.0);
    expect(j['worst_at_s'], 1.93);
    expect(j['budget_basis'], 'callback_length');
    expect(j['device_sizes'], isFalse);
    final allow = TelemetryAllowList(isBuiltin: (id) => id.startsWith('org.caw.'));
    expect(allow.stress(sent.single), sent.single); // H2 unchanged: no new field
    expect('${sent.single}', isNot(contains('first_callback')));
  });

  test('the verdict reads the live rows at the playing buffer; the play-ahead check and H2 stay apart', () {
    ScenarioResult row(String id, String tier, double p99,
            {bool live = false, String? buffer, bool ahead = false, int dropouts = 0}) =>
        ScenarioResult(
            id: id, name: id, tier: tier, live: live, buffer: buffer, playAhead: ahead, callbacks: 100, p99Pct: p99,
            dropouts: dropouts, aheadUnderruns: ahead ? 7 : 0, aheadHandBacks: ahead ? 2 : 0);
    final r = StressResult(plan: 'quick', startedAt: DateTime(2026, 12, 1))
      ..scenarios.addAll([
        row('song8', 'normal', 30, live: true, buffer: StressBuffer.playing),
        row('song8', 'normal', 95, live: true, buffer: StressBuffer.lowLatency, dropouts: 4),
        row('song8', 'normal', 120, live: true, buffer: StressBuffer.playing, ahead: true, dropouts: 9),
        row('song8', 'normal', 80), // DSP: tight
        row('song32_heavy', 'extreme', 160), // DSP only
      ]);
    // Headline: the live row (comfortable), not Low latency's, not the check's (over), not DSP's (tight).
    expect(r.tier('normal'), StressTier.comfortable);
    expect(r.tier('extreme'), StressTier.over); // no live row: DSP's
    expect(r.overall, StressTier.comfortable);
    expect(r.dspTier('normal'), StressTier.tight);
    // H2 keeps its shape and its DSP tiers; dropouts are the live run's, never the check's.
    final h2 = r.toTelemetryStress();
    expect(h2['tiers'], {'normal': 'tight', 'heavy': null, 'extreme': 'over'});
    expect((h2['scenarios'] as Map)['song8'], {'meanPct': 0, 'p99Pct': 80, 'worstPct': 0, 'dropouts': 0});
    expect(jsonEncode(h2), isNot(contains('ahead')));
    // The local JSON keeps both and flags the check's row.
    final j = r.toJson();
    expect(j['tiers'], {'normal': 'comfortable', 'heavy': null, 'extreme': 'over'});
    expect(j['dsp_tiers'], {'normal': 'tight', 'heavy': null, 'extreme': 'over'});
    expect([for (final s in j['scenarios'] as List) (s as Map)['play_ahead'] == true], [false, false, true, false, false]);
    expect(r.scenarios.map((s) => s.key).toSet(), hasLength(5));
    expect(r.playAheadRows.single.aheadText, contains('7 ahead underruns, 2 hand-backs'));
    expect(r.playAheadRows.single.aheadText, isNot(contains('Mid-step')));
    // With the check's scripted events (API 53) the row's text names each.
    final scripted = ScenarioResult.fromEngine({
      'scenario': 'song8',
      'mode': 'live',
      'ok': true,
      'callbacks': 100,
      'ahead_events': [
        {'event': 'restart', 'at_s': 2.0, 're_rendered': 1, 'hand_backs': 8, 'tracks_before': 8, 'tracks_after': 8,
         'worst_pct': 31.4, 'worst_after_ms': 12.2},
        {'event': 'edit', 'at_s': 3.0, 'track': 'Lead', 'track_ahead': true, 'staged': 1, 'muted': 'Pad', 're_rendered': 1,
         'hand_backs': 3, 'leads': 1, 'tracks_before': 8, 'tracks_after': 8, 'worst_pct': 12, 'worst_after_ms': 300},
        {'event': 'seek', 'at_s': 4.0, 'underruns': 1, 'worst_pct': 'bad', 'worst_after_ms': double.nan},
        'not an event',
      ],
    }, name: 'Typical song (8 tracks)', tier: 'normal', buffer: StressBuffer.playing, playAhead: true);
    expect(scenarioEventsText(scripted), [
      'restart at 2.0 s: 1 re-rendered, 8 hand-backs, 0 restart leads, 0 underruns, 8 → 8 ahead, worst callback 31 % (12 ms after)',
      'edit of Lead applied at its device (and Pad muted) at 3.0 s: 1 re-rendered, 3 hand-backs, 1 restart leads, 0 underruns, 8 → 8 ahead, worst callback 12 % (300 ms after)',
      'seek at 4.0 s: 0 re-rendered, 0 hand-backs, 0 restart leads, 1 underruns, 0 → 0 ahead, worst callback 0 % (0 ms after)',
    ]);
    expect(scripted.aheadText, contains('Mid-step: restart at 2.0 s'));
    expect(r.liveRows.single.aheadText, isEmpty);
    expect(r.summary(), contains('(live, play-ahead check)'));
    expect(r.summary(), contains('Play-ahead: 0 tracks ahead'));
  });

  test('heat never stops a run (owner, 2026-11-24: the system throttles, not the app)', () {
    for (final p in [EnginePressure.thermalWarm, EnginePressure.thermalHot, EnginePressure.thermalCritical]) {
      expect(stressStopReason(p), isNull);
    }
    expect(stressStopReason(EnginePressure.batterySaver), isNotNull);
  });

  test('unknowns are null: a run stopped before the ramps sends no limits', () async {
    final pressure = StreamController<EnginePressure>();
    late StressRunner runner;
    var song8 = 0;
    final fake = FakeStress(onStart: (r) {
      if (r.scenario == 'song8' && ++song8 == 2) pressure.add(EnginePressure.batterySaver); // after the warm-up
    });
    final sent = <Map<String, Object?>>[];
    runner = StressRunner(backend: fake, pressure: pressure.stream, sendTelemetry: (s) async => sent.add(s));
    final res = await runner.run(StressPlanKind.quick);
    expect(res.stoppedBecause, contains('Battery saver'));
    expect(fake.started.any((r) => r.kind == StressKind.rampTracks), isFalse);
    expect((sent.single['limits'] as Map).values, everyElement(isNull));
    expect(sent.single['tiers'], containsPair('heavy', null));
    await pressure.close();
  });

  test('closing the screen mid-run cancels it, and the run still ends and is sent', () async {
    final sent = <Map<String, Object?>>[];
    late StressRunner runner;
    var song8 = 0;
    runner = StressRunner(
        backend: FakeStress(onStart: (r) {
          if (r.scenario == 'song8' && ++song8 == 2) runner.dispose(); // after the warm-up
        }),
        sendTelemetry: (s) async => sent.add(s));
    final res = await runner.run(StressPlanKind.quick);
    expect(res.stoppedBecause, 'You stopped it');
    expect(sent, hasLength(1));
  });

  group('the app leaving the foreground (#234)', () {
    test('a step it leaves during is thrown away and run again once it is back, flagged in the JSON', () async {
      final front = StreamController<bool>();
      var song8 = 0;
      final fake = _HidingStress(onJob: (r, job) {
        // song8's timed run (after the warm-up), once: the app goes behind, then comes back.
        if (r.scenario == 'song8' && r.mode == StressMode.dsp && r.kind == StressKind.plain && ++song8 == 2) {
          front.add(false);
          Future<void>.delayed(const Duration(milliseconds: 20), () => front.add(true));
        }
      });
      final sent = <Map<String, Object?>>[];
      final res = await StressRunner(backend: fake, foreground: front.stream, sendTelemetry: (s) async => sent.add(s))
          .run(StressPlanKind.quick);
      expect(res.stoppedBecause, isNull);
      expect(res.backgroundedSteps, 1);
      final rows = res.scenarios.where((s) => s.id == 'song8' && !s.live).toList();
      expect(rows, hasLength(1)); // the cut-short run left nothing behind
      expect(rows.single.ran, isTrue);
      expect(rows.single.backgrounded, isTrue);
      expect(rows.single.toJson()['backgrounded'], isTrue);
      expect(res.toJson()['backgrounded_steps'], 1);
      expect(fake.cancelled, 1);
      expect(fake.started.where((r) => r.scenario == 'song8' && r.mode == StressMode.dsp && r.kind == StressKind.plain),
          hasLength(3)); // the warm-up, the run it left, the run again
      expect(res.scenarios.where((s) => s.id == 'first_loop').single.toJson()['backgrounded'], isFalse); // per scenario
      expect(TelemetryAllowList(isBuiltin: (id) => id.startsWith('org.caw.')).stress(sent.single), sent.single); // H2 unchanged
      await front.close();
    });

    test('a step it keeps leaving is skipped, never measured in the background', () async {
      final front = StreamController<bool>();
      final fake = _HidingStress(onJob: (r, job) {
        if (r.scenario == 'song16' && r.mode == StressMode.dsp && r.kind == StressKind.plain) {
          front.add(false);
          Future<void>.delayed(const Duration(milliseconds: 5), () => front.add(true));
        }
      });
      final res = await StressRunner(backend: fake, foreground: front.stream).run(StressPlanKind.quick);
      final row = res.scenarios.where((s) => s.id == 'song16' && !s.live).single;
      expect(row.ran, isFalse);
      expect(row.backgrounded, isTrue);
      expect(row.skipped, contains('foreground'));
      expect(res.backgroundedSteps, StressRunner.maxBackgroundRedos + 1);
      expect(res.stoppedBecause, isNull);
      await front.close();
    });

    test('the sustained run left for another app runs again in front and says so', () async {
      final front = StreamController<bool>();
      var once = false;
      final fake = _HidingStress(onJob: (r, job) {
        if (r.kind == StressKind.sustained && !once) {
          once = true;
          front.add(false);
          Future<void>.delayed(const Duration(milliseconds: 20), () => front.add(true));
        }
      });
      final res = await StressRunner(backend: fake, foreground: front.stream).run(StressPlanKind.full);
      expect(res.sustained, isNotNull);
      expect(res.sustained!.backgrounded, isTrue);
      expect(res.sustained!.toJson()['backgrounded'], isTrue);
      expect(fake.started.where((r) => r.kind == StressKind.sustained), hasLength(2));
      expect(res.backgroundedSteps, 1);
      await front.close();
    });

    test('a capped ramp (the engine refused the next count) keeps its limit and why', () async {
      final fake = FakeStress(extra: {'capped_by': 'the project uses 355 native components; at most 256 can run'});
      final res = await StressRunner(backend: fake).run(StressPlanKind.quick);
      final effects = res.ramps['effects']!; // the fake's effects ramp holds to its end
      expect(effects.capped, isTrue);
      expect(effects.toJson()['capped_by'], contains('at most 256'));
      expect(res.ramps['tracks']!.cappedBy, isNull); // over budget: not capped
    });

    test('behind at the start, it waits; Stop while it waits ends the run', () async {
      final fake = _HidingStress();
      late StressRunner runner;
      runner = StressRunner(backend: fake, foreground: const Stream<bool>.empty(), inForeground: () => false);
      final done = runner.run(StressPlanKind.quick);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(fake.started, isEmpty);
      expect(runner.phase, contains('background'));
      runner.cancel();
      final res = await done;
      expect(res.stoppedBecause, 'You stopped it');
      expect(res.scenarios, isEmpty);
    });
  });

  test('a live row keeps the engine\'s audio threads and says its parts are unprofiled (#234)', () async {
    final fake = FakeStress(extra: {
      'parts_basis': 'unprofiled',
      'audio_threads': {'hint': false, 'hint_state': 'failed', 'callback_policy': 0, 'core_kind': 'little'},
    });
    final res = await StressRunner(backend: fake).run(StressPlanKind.quick);
    final live = res.scenarios.firstWhere((s) => s.live).toJson();
    expect(live['parts_basis'], 'unprofiled');
    expect((live['audio_threads'] as Map)['hint_state'], 'failed');
  });

  test('battery saver at the start: nothing runs, and it says why', () async {
    final fake = FakeStress();
    final host = FakeHost();
    final res = await StressRunner(backend: fake, host: host, readPressure: () async => EnginePressure.batterySaver)
        .run(StressPlanKind.quick);
    expect(fake.started, isEmpty);
    expect(host.suspended, 0);
    expect(res.stoppedBecause, contains('Battery saver'));
  });

  test('Extreme scenarios needing more than the work budget are skipped', () async {
    final fake = FakeStress();
    final res = await StressRunner(backend: fake, memoryBudgetMiB: 200).run(StressPlanKind.quick);
    expect(fake.started.any((r) => r.scenario == 'song32_heavy' && r.kind == StressKind.plain), isFalse);
    final row = res.scenarios.firstWhere((s) => s.id == 'song32_heavy');
    expect(row.skipped, contains('256 MiB'));
    expect(res.tier('extreme'), isNull);
    expect((res.toTelemetryStress()['scenarios'] as Map).containsKey('song32_heavy'), isFalse);
  });

  testWidgets('a save the system refuses says why', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final runner = StressRunner(backend: FakeStress());
    await tester.pumpWidget(MaterialApp(
        home: BenchmarkScreen(
            runner: runner,
            saveJson: (_) async => throw PlatformException(code: 'failed', message: 'cannot open the destination'),
            share: (_) async => true)));
    await tester.tap(find.byKey(const ValueKey('bench-quick')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('bench-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bench-save')));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text("Couldn't save the benchmark: cannot open the destination"), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets('the screen at 360 dp: Quick run, then tiers, limits, costs, rows, Share and Save', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? saved, shared;
    final runner = StressRunner(backend: FakeStress());
    await tester.pumpWidget(MaterialApp(
        home: BenchmarkScreen(
            runner: runner,
            saveJson: (j) async {
              saved = j;
              return true;
            },
            share: (t) async {
              shared = t;
              return true;
            })));
    expect(find.byKey(const ValueKey('bench-quick')), findsOneWidget);
    expect(find.byKey(const ValueKey('bench-full')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('bench-quick')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('bench-verdict')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('bench-raw-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bench-raw-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('Comfortable'), findsOneWidget);
    expect(find.text('Over budget'), findsOneWidget);
    expect(find.byKey(const ValueKey('bench-limits')), findsOneWidget);
    expect(find.text('What\'s holding it back'), findsOneWidget);
    expect(find.text('Kestrel · Wavetable synth'), findsOneWidget);  // 1.1.2: the device's shown name
    final row = find.byKey(const ValueKey('bench-row-song8-false'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.textContaining('99% of callbacks within 40%'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('bench-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bench-save')));
    await tester.pumpAndSettle();
    expect(saved, contains('"tool": "caw_benchmark"'));
    await tester.tap(find.byKey(const ValueKey('bench-share')));
    await tester.pumpAndSettle();
    expect(shared, startsWith('C.A.W Benchmark (Quick run)'));
  });

  // 1.1.3-alpha.9 (play-ahead in the live steps): a run whose live rows carry the ahead fields finishes, and Save writes
  // a file that reads back with them.
  testWidgets('a run with play-ahead in its live steps saves its result file', (tester) async {
    final fake = FakeStress(extra: {
      'ahead_tracks': 5,
      'ahead_underruns': 1,
      'ahead_load': 812.345,
      'ahead_causes': {'seek': 2, 'edit': 1},
      'ahead_leads': 4,
      'ahead_discarded_frames': 9000,
      'ahead_hand_backs': 3,
      'ahead_events': [
        {'event': 'restart', 'at_s': 2.004, 're_rendered': 1, 'causes': {'stop': 1}, 'leads': 0, 'hand_backs': 10,
         'underruns': 0, 'discarded_frames': 13376, 'tracks_before': 10, 'tracks_after': 10, 'worst_us': 1336.04,
         'worst_pct': 6.26, 'worst_after_ms': 250.7},
        {'event': 'edit', 'at_s': 3.0, 'track': 'Drums', 'muted': 'Bass', 're_rendered': 1, 'causes': {'edit': 1},
         'hand_backs': 10, 'tracks_before': 10, 'tracks_after': 7, 'worst_pct': 3.1, 'worst_after_ms': 506.6},
        {'event': 'seek', 'at_s': 4.0, 're_rendered': 3, 'causes': {'seek': 3}, 'hand_backs': 7, 'tracks_before': 7,
         'tracks_after': 10, 'worst_pct': 4.4, 'worst_after_ms': 5.3, 'live_after': {'held': 1, 'quiet': 2}},
      ],
    });
    final runner = StressRunner(backend: fake);
    final dir = Directory.systemTemp.createTempSync('caw-bench-save');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}${Platform.pathSeparator}caw-benchmark.json');
    String? written;
    await tester.pumpWidget(MaterialApp(
        home: BenchmarkScreen(
            runner: runner,
            saveJson: (j) async {
              written = j;  // the app's own save writes this text to a file (BenchmarkScreen._defaultSave)
              return true;
            })));
    await tester.tap(find.byKey(const ValueKey('bench-quick')));
    await tester.pumpAndSettle();
    expect(runner.running, isFalse);
    // Play-ahead only in the check at the end (owner, 2026-12-01); the live verdict's steps play without it.
    expect(fake.started.where((r) => r.playAhead).map((r) => r.mode), [StressMode.live]);
    expect(identical(fake.started.last, fake.started.singleWhere((r) => r.playAhead)), isTrue);
    await tester.ensureVisible(find.byKey(const ValueKey('bench-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bench-save')));
    await tester.pumpAndSettle();
    expect(find.text('Benchmark saved.'), findsOneWidget);
    expect(written, isNotNull);
    await tester.runAsync(() => file.writeAsString(written!));
    final saved = jsonDecode(await tester.runAsync(() => file.readAsString()) ?? '') as Map<String, dynamic>;
    expect(saved['tool'], 'caw_benchmark');
    final live = (saved['scenarios'] as List).cast<Map<String, dynamic>>().singleWhere((s) => s['play_ahead'] == true);
    expect(live['mode'], 'live');
    expect(live['ahead_tracks'], 5);
    expect(live['ahead_underruns'], 1);
    expect(live['ahead_load'], 812.3);
    expect(live['ahead_causes'], {'seek': 2, 'edit': 1});
    expect(live['ahead_leads'], 4);
    expect(live['ahead_discarded_frames'], 9000);
    expect(live['ahead_hand_backs'], 3);
    // The check's mid-step events (API 53) keep their numbers, and only the check asked for them.
    expect(fake.started.singleWhere((r) => r.aheadScript).playAhead, isTrue);
    final events = (live['ahead_events'] as List).cast<Map<String, dynamic>>();
    expect([for (final e in events) e['event']], ['restart', 'edit', 'seek']);
    expect(events[0]['hand_backs'], 10);
    expect(events[0]['causes'], {'stop': 1});
    expect(events[0]['worst_pct'], 6.3);
    expect(events[1]['track'], 'Drums');
    expect(events[1]['muted'], 'Bass');
    expect(events[1]['track_ahead'], isFalse);  // not in the engine's JSON: read as not ahead
    expect(events[1].containsKey('staged'), isFalse);
    expect(events[2]['tracks_after'], 10);
    expect(events[2]['live_after'], {'held': 1, 'quiet': 2});  // why tracks stay live at the window's end
    expect(events[0].containsKey('live_after'), isFalse);
  });

  test('with the engine: play-ahead runs finish and their result saves (needs CAW_LIB)', () async {
    // The DSP run as the live steps ask it (play-ahead on, paced to real time); a live step here has no device, so
    // it ends with an error row, as a phone without an output would: the run still finishes and saves.
    final r = await const EngineStress()
        .start(const StressRequest(scenario: 'song8', seconds: 1.5, playAhead: true, aheadScript: true))
        .result;
    expect(r['ok'], isTrue);
    expect(r['ahead_tracks'], greaterThan(0));
    // The check's script (API 53): a restart, an edit and a seek, each reported.
    expect([for (final e in r['ahead_events'] as List) (e as Map)['event']], ['restart', 'edit', 'seek']);
    final res = StressResult(plan: 'quick', startedAt: DateTime.now())
      ..scenarios.add(ScenarioResult.fromEngine(r, name: 'Typical song (8 tracks)', tier: 'normal'));
    final live = await const EngineStress()
        .start(const StressRequest(scenario: 'song8', mode: StressMode.live, seconds: 1, frames: 1024, playAhead: true))
        .result;
    res.scenarios.add(ScenarioResult.fromEngine(live, name: 'Typical song (8 tracks)', tier: 'normal'));
    final dir = await Directory.systemTemp.createTemp('caw-bench-engine-save');
    final file = File('${dir.path}${Platform.pathSeparator}caw-benchmark.json');
    await file.writeAsString(res.toJsonText());
    final back = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    await dir.delete(recursive: true);
    expect((back['scenarios'] as List).first['ahead_tracks'], r['ahead_tracks']);
    expect((back['scenarios'] as List).first['ahead_events'], hasLength(3));
  }, timeout: const Timeout(Duration(minutes: 2)),
      skip: Platform.environment['CAW_LIB']?.isNotEmpty != true ? 'set CAW_LIB to the built engine library' : null);

  test('with the engine: a short run through the worker pool (needs CAW_LIB)', () async {
    final scenarios = const EngineStress().scenarios();
    // API 30: the ten telemetry knows first, then the feature scenarios (#197).
    expect([for (final s in scenarios.take(10)) s.id], telemetryScenarioIds.toList());
    expect(scenarios.length, 30);
    expect(scenarios.map((s) => s.id), containsAll(['empty', 'folders_deep', 'sends_many', 'worst_all']));
    final job = const EngineStress().start(const StressRequest(scenario: 'three_tracks', seconds: 0.5));
    final r = await job.result;
    expect(r['ok'], isTrue);
    expect(r['callbacks'], 93);
    final ramp = await const EngineStress()
        .start(const StressRequest(kind: StressKind.rampVoices, seconds: 0.05, frames: 8192))
        .result;
    expect(ramp['limit'], 64);
    final dir = await Directory.systemTemp.createTemp('caw-bench-test');
    final extras = await const EngineStress()
        .start(StressRequest(scenario: 'song8_extras', kind: StressKind.profile, seconds: 0.3, workDir: dir.path))
        .result;
    await dir.delete(recursive: true);
    expect(extras['ok'], isTrue);
    expect((extras['costs'] as List).any((c) => (c as Map)['id'] == 'host'), isTrue);
    final cancelled = const EngineStress().start(const StressRequest(scenario: 'song16', seconds: 600));
    // The timed span starts after the untimed warm-up (1.7 s of audio with the mix pool on Auto).
    for (var i = 0; i < 100 && cancelled.progress().callbacks == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(cancelled.progress().callbacks, greaterThan(0));
    cancelled.cancel();
    expect((await cancelled.result)['stop_reason'], 'cancelled');
  }, skip: Platform.environment['CAW_LIB']?.isNotEmpty != true ? 'set CAW_LIB to the built engine library' : null);
}

List<String> scenarioEventsText(ScenarioResult r) => [for (final e in r.aheadEvents) e.text];

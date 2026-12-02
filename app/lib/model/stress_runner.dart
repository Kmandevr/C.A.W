// Runs the Benchmark's Quick or Full plan step by step: safety stops, memory skips, the app's audio set aside, telemetry after.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../engine/execution.dart';
import '../engine/stress.dart';
import 'stress_result.dart';

/// Quick (about a minute) or Full (about five).
enum StressPlanKind {
  quick('Quick', 'About 4 minutes'),
  full('Full', 'About 10 minutes');

  const StressPlanKind(this.label, this.duration);
  final String label, duration;
}

/// One step of a plan: a request and the words the screen shows for it.
class StressStep {
  const StressStep(this.request, this.label,
      {required this.estimateSeconds, this.warmUp = false, this.buffer});
  final StressRequest request;
  final String label;

  /// Untimed: played before the plan's first measured step (the device's clocks and caches up), its result dropped.
  final bool warmUp;

  /// Live: the buffer it asks for (StressBuffer).
  final String? buffer;

  /// About how long it takes, for the overall progress.
  final double estimateSeconds;
}

/// What the Benchmark sets aside while it runs: the app's own transport and audio device (AppState).
abstract class StressHost {
  void suspendForStress();
  void resumeAfterStress();
}

/// The plans (docs/app.md, "Benchmark"; owner, 2026-12-01: live play first). The headline is live: realistic songs
/// and every feature that uses the CPU (each built-in instrument and effect, sends, folders, modulation, automation,
/// samples, voices) played through the device, muted, in real time at the playing buffer, play-ahead off, so every
/// callback renders its whole mix as live playing does; one song again at Low latency. The DSP steps (timed on a
/// worker at 256-frame callbacks, as the CI bench, with the mix pool on Auto, no play-ahead) follow, shorter, for
/// comparison with earlier runs (and H2), with the Extreme scenarios, the ramps and the profiles. A short Play-ahead
/// check ends the run: a song live with play-ahead on, to find play-ahead's own problems (its numbers stay out of
/// the live verdict). An untimed second comes first; each run also plays 0.5 s untimed after Play (1.7 s with Auto's
/// decision and settle; about 4 s with play-ahead, whose tracks go ahead after 3 s and a lead).
List<StressStep> stressPlan(StressPlanKind kind, List<StressScenarioInfo> scenarios, {String? workDir}) {
  final full = kind == StressPlanKind.full;
  final plain = full ? 3.0 : 1.0, rampStep = full ? 1.5 : 0.5;
  final liveSeconds = full ? 8.0 : 5.0, aheadSeconds = full ? 8.0 : 6.0;
  const warm = 1.7; // the engine's warm-up after Play (stress_run.h, warmupSeconds)
  const aheadWarm = 4.0; // ... with play-ahead on: tracks go ahead after 3 s and a lead
  final first = scenarios.any((s) => s.id == 'song8') ? 'song8' : scenarios.isEmpty ? '' : scenarios.first.id;
  final listed = {for (final s in scenarios) s.id};
  StressStep playing(StressScenarioInfo s) {
    return StressStep(StressRequest(scenario: s.id, seconds: plain, workDir: workDir), 'Playing ${s.name}',
        estimateSeconds: plain + 0.5 + warm);
  }

  StressStep live(String id, {bool lowLatency = false, bool playAhead = false}) {
    final secs = playAhead ? aheadSeconds : liveSeconds;
    return StressStep(
        StressRequest(
            scenario: id,
            mode: StressMode.live,
            seconds: secs,
            frames: lowLatency ? 0 : StressBuffer.playingFrames,
            workDir: workDir,
            playAhead: playAhead,
            aheadScript: playAhead),  // the check restarts, edits and seeks mid-step (API 53)
        playAhead
            ? 'Play-ahead check (muted)'
            : lowLatency
                ? 'Live at Low latency (muted)'
                : 'Live: ${scenarios.where((s) => s.id == id).firstOrNull?.name ?? id} (muted)',
        estimateSeconds: secs + 0.5 + (playAhead ? aheadWarm : warm),
        buffer: lowLatency ? StressBuffer.lowLatency : StressBuffer.playing);
  }

  // Real-world numbers (owner, 2026-11-20): no pauses to cool between steps, so heat that builds shows in the rows
  // that follow, as it would in a session. Each row records its thermal state and core clock as context.
  return [
    if (first.isNotEmpty)
      StressStep(StressRequest(scenario: first, seconds: 1, workDir: workDir), 'Getting ready',
          estimateSeconds: 1 + warm, warmUp: true),
    for (final id in full ? liveFullScenarios : liveQuickScenarios)
      if (listed.contains(id)) live(id),
    if (listed.contains('song8')) live('song8', lowLatency: true),
    for (final s in scenarios)
      if (s.tier != 'extreme') playing(s),
    for (final s in scenarios)
      if (s.tier == 'extreme') playing(s),
    StressStep(StressRequest(kind: StressKind.rampTracks, seconds: rampStep, workDir: workDir), 'Adding tracks',
        estimateSeconds: (rampStep + warm) * 12),
    StressStep(StressRequest(kind: StressKind.rampVoices, seconds: rampStep, workDir: workDir), 'Adding Flagship voices',
        estimateSeconds: (rampStep + warm) * 11),
    StressStep(StressRequest(kind: StressKind.rampEffects, seconds: rampStep, workDir: workDir), 'Adding effects to one track',
        estimateSeconds: (rampStep + warm) * 11),
    for (final id in [
      'song8',
      if (full) ...['song16', 'flagship_heavy16', ...profiledFeatureScenarios.where(listed.contains)] else
        if (listed.contains('worst_all')) 'worst_all',
    ])
      StressStep(StressRequest(scenario: id, kind: StressKind.profile, seconds: full ? 3 : 2, workDir: workDir),
          'Finding what takes the time', estimateSeconds: (full ? 3 : 2) + 1.5),
    // The heat test: live, in real time, at the playing buffer, play-ahead off (live load).
    if (full)
      StressStep(
          StressRequest(
              scenario: 'song16',
              kind: StressKind.sustained,
              mode: StressMode.live,
              seconds: 120,
              frames: StressBuffer.playingFrames,
              workDir: workDir),
          'Holding a heavy song for 2 minutes',
          estimateSeconds: 120 + 0.5 + warm,
          buffer: StressBuffer.playing),
    // The Play-ahead check: its own rows (ahead_*), never in the live verdict.
    if (listed.contains(full ? 'song16' : 'song8')) live(full ? 'song16' : 'song8', playAhead: true),
  ];
}

/// The live steps (at the playing buffer, play-ahead off), the run's headline: the realistic songs first, then a
/// scenario per feature that uses the CPU. Quick takes the songs and the features most projects use; Full adds the
/// rest. Those the engine doesn't list are left out.
const liveQuickScenarios = [
  'song8', 'song16', 'every_instrument', 'every_effect', 'sends_many', 'modulation_dense', 'automation_dense',
  'sample_stream',
];
const liveFullScenarios = [
  'song8', 'song8_extras', 'song16', 'drums_kit', 'flagship_heavy16', 'every_instrument', 'every_effect',
  'sends_many', 'folders_deep', 'modulation_dense', 'automation_dense', 'sample_stream',
];

/// The scenarios a Full run also profiles when the engine lists them (API 30), so the parts' drill-down shows where
/// each part mattered most: one per feature that has a part of its own.
const profiledFeatureScenarios = [
  'folders_deep', 'sends_many', 'automation_dense', 'voice_storm', 'sample_stream', 'every_effect', 'worst_all',
];

/// Pressures that stop a run: battery saver only (beta plan C4). Heat no longer stops it (owner, 2026-11-24: the
/// system throttles, not the app, and the Benchmark measures real-world performance).
String? stressStopReason(EnginePressure p) => switch (p) {
      EnginePressure.batterySaver => 'Battery saver is on, so the Benchmark stopped (it would measure a slowed-down device)',
      _ => null,
    };

class StressRunner extends ChangeNotifier {
  StressRunner({
    StressBackend? backend,
    this.host,
    this.memoryBudgetMiB,
    Stream<EnginePressure>? pressure,
    this.readPressure,
    this.sendTelemetry,
    this.workDir,
    this.device = const {},
    this.readThermal,
    this.readPerformance,
    this.readDeviceName,
    Stream<bool>? foreground,
    this.inForeground,
  })  : backend = backend ?? StressBackend.current,
        _pressureChanges = pressure,
        _foregroundChanges = foreground;

  /// The app in front (true) or not (false), as it changes (#234): a step the app leaves the foreground during is
  /// stopped, its samples thrown away, and run again from the start once the app is back, at most
  /// [maxBackgroundRedos] times; then it is skipped. Null: not watched (tests, the desktop).
  final Stream<bool>? _foregroundChanges;

  /// Whether the app is in front now; null: assumed in front.
  final bool Function()? inForeground;

  /// The redos a step gets when the app leaves the foreground while it runs.
  static const int maxBackgroundRedos = 2;

  final StressBackend backend;
  final StressHost? host;

  /// The engine's work-memory budget: Extreme scenarios that need more are skipped (null: unknown, none skipped).
  final int? memoryBudgetMiB;
  final Stream<EnginePressure>? _pressureChanges;
  final Future<EnginePressure> Function()? readPressure;

  /// Sends H2 `stress` (Telemetry.sendStressReport when telemetry is on); null: not sent.
  final Future<void> Function(Map<String, Object?> stress)? sendTelemetry;

  /// Makes (and later removes) the folder runs may write into; null: none (song8_extras is skipped).
  final Future<Directory?> Function()? workDir;
  final Map<String, Object?> device;

  /// The platform's thermal status and headroom now ({'status', 'headroom'}), read at the sustained run's start
  /// and end; null: not read.
  final Future<Map<String, Object?>> Function()? readThermal;

  /// The platform's performance facts for the device block (1.1.2: API level, Sustained Performance Mode).
  final Future<Map<String, Object?>> Function()? readPerformance;

  /// The device's maker and model in words, for the verdict ("Samsung SM-S906B"); null: not read.
  final Future<String?> Function()? readDeviceName;

  bool _running = false;
  bool get running => _running;
  StressResult? _result;
  StressResult? get result => _result;

  /// What the current step does, in plain words.
  String phase = '';
  double fraction = 0;
  double load = 0;

  /// The load every 100 ms of audio while it runs (a share of the budget), the newest last.
  final List<double> loadPoints = [];
  static const int maxPoints = 600;

  /// Points received so far (the graph repaints when it moves).
  int pointsSeen = 0;

  /// Bumped by the 10 Hz progress poll ([phase] in a ramp, [fraction], [load], [loadPoints]); the runner itself
  /// notifies only when a step starts or ends (1.1.1: the poll rebuilt the whole screen, its results list
  /// included, ten times a second, on the cores the timed scenarios run on).
  final ValueNotifier<int> progress = ValueNotifier(0);

  StressJob? _job;
  bool _cancelled = false;
  String? _safetyStop;
  StreamSubscription<EnginePressure>? _pressureSub;
  StreamSubscription<bool>? _foregroundSub;
  Timer? _poll;
  bool _inFront = true;
  bool _stepBackgrounded = false;
  Completer<void>? _backInFront;

  /// Stops the run (it ends within a step); the result keeps what finished.
  void cancel() {
    if (!_running) return;
    _cancelled = true;
    _job?.cancel();
    _wakeFromWait();
  }

  void _stopFor(String reason) {
    if (!_running || _safetyStop != null) return;
    _safetyStop = reason;
    _job?.cancel();
    _wakeFromWait();
  }

  void _wakeFromWait() {
    final c = _backInFront;
    _backInFront = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  void _foregroundChanged(bool front) {
    _inFront = front;
    if (!front) {
      // Time behind another app is not the engine's load: the step stops now and runs again later.
      if (_job != null) {
        _stepBackgrounded = true;
        _job?.cancel();
      }
    } else {
      _wakeFromWait();
    }
  }

  /// Waits until the app is in front again (or the run is cancelled or stopped).
  Future<void> _waitForFront() async {
    while (!_inFront && !_cancelled && _safetyStop == null) {
      final c = _backInFront = Completer<void>();
      final prev = phase;
      phase = 'Paused while the app is in the background';
      notifyListeners();
      await c.future;
      phase = prev;
    }
  }

  Future<StressResult> run(StressPlanKind kind) async {
    if (_running) throw StateError('a Benchmark is already running');
    _running = true;
    _cancelled = false;
    _safetyStop = null;
    loadPoints.clear();
    pointsSeen = 0;
    fraction = 0;
    load = 0;
    phase = 'Getting ready';
    final result = StressResult(plan: kind == StressPlanKind.full ? 'full' : 'quick', startedAt: DateTime.now())
      ..device = device;
    _result = result;
    notifyListeners();
    final watch = Stopwatch()..start();
    Directory? dir;
    try {
      final now = await readPressure?.call();
      final early = now == null ? null : stressStopReason(now);
      if (early != null) {
        result.stoppedBecause = early;
        return result;
      }
      _pressureSub = _pressureChanges?.listen((p) {
        final why = stressStopReason(p);
        if (why != null) _stopFor(why);
      });
      _inFront = inForeground?.call() ?? true;
      _foregroundSub = _foregroundChanges?.listen(_foregroundChanged);
      try {
        final name = await readDeviceName?.call();
        if (name != null && name.trim().isNotEmpty) result.device = {...result.device, 'name': name.trim()};
      } catch (_) {
        // The verdict says "This device".
      }
      try {
        final perf = await readPerformance?.call();
        if (perf != null && perf.isNotEmpty) result.device = {...result.device, 'performance': perf};
      } catch (_) {
        // Left out.
      }
      host?.suspendForStress();
      dir = await workDir?.call();
      final scenarios = backend.scenarios();
      final names = {for (final s in scenarios) s.id: s};
      final steps = stressPlan(kind, scenarios, workDir: dir?.path);
      final total = steps.fold<double>(0, (a, s) => a + s.estimateSeconds);
      var done = 0.0;
      for (final step in steps) {
        if (_cancelled || _safetyStop != null) break;
        final r = step.request;
        final info = names[r.scenario];
        // Memory: an Extreme scenario that needs more than the work budget is skipped, not run.
        if (r.kind == StressKind.plain && info != null && !step.warmUp) {
          final budget = memoryBudgetMiB;
          if (info.tier == 'extreme' && budget != null && info.memoryMiB > budget) {
            result.scenarios.add(ScenarioResult(
                id: info.id, name: info.name, tier: info.tier, skipped: 'Skipped: needs about ${info.memoryMiB} MiB of memory'));
            done += step.estimateSeconds;
            continue;
          }
          if (info.id == 'song8_extras' && r.workDir == null) {
            result.scenarios.add(ScenarioResult(
                id: info.id,
                name: info.name,
                tier: info.tier,
                live: r.mode == StressMode.live,
                buffer: r.mode == StressMode.live ? step.buffer : null,
                playAhead: r.playAhead,
                skipped: 'Skipped: no folder for its audio files'));
            done += step.estimateSeconds;
            continue;
          }
        }
        phase = step.label;
        notifyListeners();
        // A step the app leaves the foreground during runs again once it is back (#234), so background time never
        // counts as engine load; after maxBackgroundRedos redos it is skipped.
        var redos = 0;
        var gaveUp = false, ran = false;
        Map<String, dynamic> json = const {};
        var thermalStart = const <String, Object?>{}, thermalEnd = const <String, Object?>{};
        var startedAt = 0.0;
        for (;;) {
          await _waitForFront();
          if (_cancelled || _safetyStop != null) break;
          _stepBackgrounded = false;
          // The thermal state around every measured step (2026-11-19): the heat each row ran at.
          thermalStart = step.warmUp ? const <String, Object?>{} : await _thermal();
          startedAt = watch.elapsedMilliseconds / 1000;
          json = await _runStep(step, done / total, step.estimateSeconds / total);
          ran = true;
          thermalEnd = step.warmUp ? const <String, Object?>{} : await _thermal();
          if (!_stepBackgrounded || _cancelled || _safetyStop != null) break;
          result.backgroundedSteps++;
          if (redos++ >= maxBackgroundRedos) {
            gaveUp = true;
            break;
          }
        }
        done += step.estimateSeconds;
        fraction = (done / total).clamp(0.0, 1.0);
        if (gaveUp) {
          if (r.kind == StressKind.plain && info != null && !step.warmUp) {
            result.scenarios.add(ScenarioResult(
                id: info.id,
                name: info.name,
                tier: info.tier,
                live: r.mode == StressMode.live,
                buffer: r.mode == StressMode.live ? step.buffer : null,
                playAhead: r.playAhead,
                backgrounded: true,
                skipped: 'Skipped: the app kept leaving the foreground'));
          }
        } else if (ran && !step.warmUp && !_stepBackgrounded) {
          _take(result, step, json, info,
              thermalStart: thermalStart, thermalEnd: thermalEnd, backgrounded: redos > 0, startedAtS: startedAt);
        }
        notifyListeners();
      }
      result.stoppedBecause = _safetyStop ?? (_cancelled ? 'You stopped it' : null);
      return result;
    } finally {
      watch.stop();
      result.took = watch.elapsed;
      _poll?.cancel();
      await _pressureSub?.cancel();
      _pressureSub = null;
      await _foregroundSub?.cancel();
      _foregroundSub = null;
      _backInFront = null;
      _job = null;
      host?.resumeAfterStress();
      if (dir != null) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {
          // A leftover folder in the app's cache is harmless.
        }
      }
      _running = false;
      phase = result.stoppedBecause ?? 'Done';
      fraction = result.stoppedBecause == null ? 1 : fraction;
      notifyListeners();
      // Every run goes out as telemetry, as far as it got (owner, 2026-11-12): only when telemetry is on.
      if (result.scenarios.any((s) => s.ran) || result.ramps.isNotEmpty) {
        try {
          await sendTelemetry?.call(result.toTelemetryStress());
        } catch (_) {
          // Telemetry never breaks the Benchmark.
        }
      }
    }
  }

  Future<Map<String, dynamic>> _runStep(StressStep step, double from, double span) async {
    final job = backend.start(step.request);
    _job = job;
    if (_cancelled || _safetyStop != null) job.cancel();
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final p = job.progress();
      final pts = job.takeHistory();
      if (pts.isNotEmpty) {
        pointsSeen += pts.length;
        loadPoints.addAll(pts);
        if (loadPoints.length > maxPoints) loadPoints.removeRange(0, loadPoints.length - maxPoints);
      }
      load = p.load;
      fraction = (from + span * p.fraction).clamp(0.0, 1.0);
      if (step.request.kind.index >= StressKind.rampTracks.index && step.request.kind.index <= StressKind.rampEffects.index && p.count > 0) {
        phase = '${step.label}: ${p.count}';
      }
      if (!_disposed) progress.value++;
    });
    try {
      return await job.result;
    } finally {
      _poll?.cancel();
      _poll = null;
      if (identical(_job, job)) _job = null;
      final rest = job.takeHistory();
      pointsSeen += rest.length;
      loadPoints.addAll(rest);
      if (loadPoints.length > maxPoints) loadPoints.removeRange(0, loadPoints.length - maxPoints);
    }
  }

  Future<Map<String, Object?>> _thermal() async {
    try {
      return await readThermal?.call() ?? const {};
    } catch (_) {
      return const {};
    }
  }

  void _take(StressResult result, StressStep step, Map<String, dynamic> json, StressScenarioInfo? info,
      {Map<String, Object?> thermalStart = const {},
      Map<String, Object?> thermalEnd = const {},
      bool backgrounded = false,
      double? startedAtS}) {
    final r = step.request;
    final stop = '${json['stop_reason'] ?? ''}';
    if (stop == 'cancelled') return; // a cut-short step reports nothing
    switch (r.kind) {
      case StressKind.plain:
        result.scenarios.add(ScenarioResult.fromEngine(json,
            name: info?.name ?? r.scenario,
            tier: info?.tier ?? 'normal',
            buffer: step.buffer,
            playAhead: r.playAhead,
            backgrounded: backgrounded,
            thermalStart: thermalStart,
            thermalEnd: thermalEnd,
            startedAtS: startedAtS));
      case StressKind.rampTracks || StressKind.rampVoices || StressKind.rampEffects:
        final kind = switch (r.kind) { StressKind.rampTracks => 'tracks', StressKind.rampVoices => 'voices', _ => 'effects' };
        final failed = (json['first_failed'] as num?)?.toInt() ?? -1;
        final ok = json['ok'] == true;
        result.ramps[kind] = RampResult(
          kind: kind,
          limit: (json['limit'] as num?)?.toInt() ?? 0,
          firstFailed: failed >= 0 ? failed : null,
          capped: ok && failed < 0,
          cappedBy: ok && failed < 0 && '${json['capped_by'] ?? ''}'.isNotEmpty ? '${json['capped_by']}' : null,
          error: ok ? null : '${json['error'] ?? 'failed'}',
        );
      case StressKind.profile:
        _addCosts(result, r.scenario, json);
      case StressKind.sustained:
        final b = (json['budget_us'] as num?)?.toDouble() ?? 0;
        double pct(String k) => b <= 0 ? 0 : 100 * ((json[k] as num?)?.toDouble() ?? 0) / b;
        int k(String key) => (json[key] as num?)?.toInt() ?? -1;
        final xr = k('xruns');
        result.sustained = SustainedResult(
          scenario: r.scenario,
          seconds: (json['seconds'] as num?)?.toDouble() ?? 0,
          firstPct: pct('mean_first_us'),
          lastPct: pct('mean_last_us'),
          slopePctPerMin: (json['slope_pct_per_min'] as num?)?.toDouble(),
          live: json['mode'] == 'live',
          xruns: xr >= 0 ? xr : null,
          coreKhzStart: k('core_khz_start'),
          coreKhzEnd: k('core_khz_end'),
          coreMaxKhz: k('core_max_khz'),
          thermalStart: thermalStart,
          thermalEnd: thermalEnd,
          backgrounded: backgrounded,
        );
    }
  }

  // A profiled scenario's components, as its own: each share is of that song's callback and each instance count
  // that song's (averaging shares across songs mixed songs of different weights).
  void _addCosts(StressResult result, String scenario, Map<String, dynamic> json) {
    final parts = EnginePart.parseList(json['parts']);
    if (parts.isNotEmpty) result.partsByScenario[scenario] = parts;
    final rows = (json['costs'] as List? ?? const []).whereType<Map>().toList();
    if (rows.isEmpty) return;
    result.costsByScenario[scenario] = [
      for (final c in rows)
        StressCost(
          id: '${c['id']}',
          pct: (c['pct'] as num?)?.toDouble() ?? 0,
          ranPct: (c['ran_pct'] as num?)?.toDouble() ?? 100,
          instances: (c['instances'] as num?)?.toInt() ?? 1,
        ),
    ];
  }

  bool _disposed = false;

  // The screen may close mid-run: the run still ends (and is still sent), but tells no one.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelled = true;
    _poll?.cancel();
    progress.dispose();
    _pressureSub?.cancel();
    _foregroundSub?.cancel();
    _job?.cancel();
    _wakeFromWait();
    super.dispose();
  }
}

// The Performance page's data (owner, 2026-12-01): its status line, the suggestions it offers (each one existing action, never applied by itself) and the readings it polls once a second while open.
import 'dart:io' show ProcessInfo;

import '../engine/engine.dart';
import '../engine/execution.dart';
import 'app_state.dart';
import 'arrange_fx.dart';
import 'freeze_hint.dart';
import 'mixer_fx.dart' show engineLayerId;
import 'project.dart';
import 'settings.dart';

/// How long dropouts count as recent: they make the status Struggling and bring the suggestions.
const recentDropoutWindow = Duration(minutes: 2);

/// Dropouts heard within [recentDropoutWindow].
int recentDropouts(AppState s) => s.dropouts.since(s.nowUs - recentDropoutWindow.inMicroseconds);

/// The page's one-line verdict.
enum PerformanceHealth { good, busy, struggling, noEngine }

PerformanceHealth performanceHealth(AppState s) {
  if (s.engine == null && s.engineError != null) return PerformanceHealth.noEngine;
  if (recentDropouts(s) > 0) return PerformanceHealth.struggling;
  if (s.meters.cpu > 0.85) return PerformanceHealth.busy;
  return PerformanceHealth.good;
}

/// "Running well · 4% live", "Struggling · 92% live · 3 dropouts".
String performanceStatusLine(AppState s) {
  final cpu = '${(s.meters.cpu * 100).clamp(0, 999).toStringAsFixed(0)}% live';
  final drops = recentDropouts(s);
  return switch (performanceHealth(s)) {
    PerformanceHealth.noEngine => 'No sound engine',
    PerformanceHealth.struggling => 'Struggling · $cpu · $drops dropout${drops == 1 ? '' : 's'}',
    PerformanceHealth.busy => 'Near the limit · $cpu',
    PerformanceHealth.good => 'Running well · $cpu',
  };
}

enum SuggestionKind { freeze, buffer, lightweight }

/// One suggestion: a short sentence and the one existing action its Do button performs ([layerId] for a freeze,
/// [frames] for a buffer size).
class PerformanceSuggestion {
  const PerformanceSuggestion(this.kind, this.text, {this.layerId, this.frames});
  final SuggestionKind kind;
  final String text;
  final String? layerId;
  final int? frames;
}

/// The next callback size up from what runs now (the device's or the one chosen), up to 2048 frames; null when the
/// size isn't known (Auto with the device closed) or is already that large.
int? nextBufferFrames(AppState s) {
  final now = s.settings.bufferFrames > 0 ? s.settings.bufferFrames : (s.audioStatus?.periodFrames ?? 0);
  if (now <= 0) return null;
  for (final f in Settings.bufferSizes) {
    if (f > now && f <= 2048) return f;
  }
  return null;
}

/// What the page suggests now, most useful first. Only after real trouble (dropouts within [recentDropoutWindow];
/// never the CPU figure alone, owner 2026-11-24): freeze the heaviest track, a larger buffer, the
/// Lightweight profile. [shares] are measured track shares the page read (by layer id), which rank the freeze;
/// without them the components' cost hints do.
List<PerformanceSuggestion> performanceSuggestions(AppState s, {Map<String, double> shares = const {}}) {
  // Smart freeze's own pick (measured when it saw the trouble) names the track; the suggestions last while the
  // dropouts are recent, so the dot goes once playback is clean again.
  if (recentDropouts(s) == 0) return const [];
  final hinted = s.freezeHint.suggestion.value;
  final out = <PerformanceSuggestion>[];
  String pct(double share) => '${(share * 100).toStringAsFixed(share < 0.1 ? 1 : 0)}% of a core';
  if (hinted != null) {
    out.add(PerformanceSuggestion(SuggestionKind.freeze,
        'Freeze ${hinted.name}, the heaviest track${hinted.share == null ? '' : ' (${pct(hinted.share!)})'}, to play it from audio.',
        layerId: hinted.layerId));
  } else {
    LayerDoc? best;
    double? bestShare;
    var bestHint = 0.0;
    for (final l in freezeCandidates(s)) {
      final v = shares[l.id];
      if (v != null && (bestShare == null || v > bestShare)) (best, bestShare) = (l, v);
    }
    if (best == null) {
      for (final l in freezeCandidates(s)) {
        final v = hintedTrackCost(s, l);
        if (v > bestHint) (best, bestHint) = (l, v);
      }
    }
    if (best != null) {
      out.add(PerformanceSuggestion(SuggestionKind.freeze,
          'Freeze ${best.name}, the heaviest track${bestShare == null ? '' : ' (${pct(bestShare)})'}, to play it from audio.',
          layerId: best.id));
    }
  }
  final f = nextBufferFrames(s);
  if (f != null) {
    final device = s.audioStatus?.sampleRate ?? 0;
    final rate = device > 0 ? device : s.settings.sampleRate;
    out.add(PerformanceSuggestion(SuggestionKind.buffer,
        'Raise the buffer to $f frames (${(f * 1000 / rate).toStringAsFixed(1)} ms) so each block has more time.',
        frames: f));
  }
  final m = s.settings.performanceMode;
  if (m == PerformanceMode.fullExperience || m == PerformanceMode.balanced) {
    out.add(const PerformanceSuggestion(SuggestionKind.lightweight,
        'Switch to the Lightweight profile: fewer voices per pattern track and no glow.'));
  }
  return out;
}

/// The settings half of a suggestion's Do (a freeze needs the screen's progress dialog: the page runs it).
void applySettingSuggestion(AppState s, PerformanceSuggestion p) {
  switch (p.kind) {
    case SuggestionKind.buffer:
      s.settings.update((x) => x.bufferFrames = p.frames!);
    case SuggestionKind.lightweight:
      s.settings.update((x) => x
        ..performanceMode = PerformanceMode.lightweight
        ..lightBySelf = false);
    case SuggestionKind.freeze:
      break;
  }
}

/// A track's or device's measured share of one core.
class CostItem {
  const CostItem(this.name, this.share, {this.track = '', this.id = ''});

  /// [id]: a track's layer id ('' for a device); [track]: a device's track name.
  final String name, track, id;
  final double share;
}

/// The audio callback's core (caw_audio_threads): the core it ran on, its kind and clock, the mix pool.
class CoreReading {
  const CoreReading({this.cpu = -1, this.kind = 'unknown', this.clockKhz = -1, this.maxKhz = -1, this.workers = 0,
      this.activeWorkers = 0, this.cores = 0, this.fastCores = 0, this.waitShare});
  final int cpu, clockKhz, maxKhz, workers, activeWorkers, cores, fastCores;
  final String kind;
  final double? waitShare;

  static CoreReading fromJson(Map<String, dynamic> j) {
    int i(String k) => (j[k] as num?)?.toInt() ?? -1;
    return CoreReading(cpu: i('callback_cpu'), kind: j['core_kind'] as String? ?? 'unknown', clockKhz: i('clock_khz'),
        maxKhz: i('max_khz'), workers: i('workers').clamp(0, 999), activeWorkers: i('active_workers').clamp(0, 999),
        cores: i('cores').clamp(0, 999), fastCores: i('fast_cores').clamp(0, 999),
        waitShare: (j['wait_share'] as num?)?.toDouble());
  }
}

/// What the page reads once a second while open (everything but the live CPU, which the app's poll already has).
class PerformanceReading {
  const PerformanceReading({this.audio, this.latencyMs = 0, this.ahead, this.aheadLoad, this.rssBytes,
      this.budgetMiB, this.aheadBytes, this.core, this.tracks = const [], this.devices = const []});
  final AudioStatus? audio;
  final double latencyMs;

  /// Play-ahead's counters and its thread's busy share of one core since the last read (null before two reads).
  final AheadStats? ahead;
  final double? aheadLoad;

  /// The app's resident memory, the engine's memory budget and play-ahead's rings (fixed while it is on).
  final int? rssBytes, budgetMiB, aheadBytes;
  final CoreReading? core;

  /// The heaviest tracks and devices, measured while playing (heaviest first).
  final List<CostItem> tracks, devices;
}

/// Where the page's readings come from (tests pass their own).
abstract class PerformanceSource {
  PerformanceReading read();
}

/// Play-ahead's rings: 8 tracks at most, each 300 ms of stereo float, allocated when it is turned on
/// (docs/engine.md "Play-ahead").
int aheadRingBytes(int sampleRate) => 8 * (sampleRate * 0.3).round() * 2 * 4;

/// The app's readings: a few cheap engine reads (the device, its core, play-ahead's atomics) and, while playing, each
/// track's slot costs (a read keeps the engine timing that chain for 2 s, so only while the page is open).
class AppPerformanceSource implements PerformanceSource {
  AppPerformanceSource(this.s);
  final AppState s;
  AheadStats? _lastAhead;
  int _lastUs = 0;

  @override
  PerformanceReading read() {
    final e = s.engine;
    final now = s.nowUs;
    int? rss;
    try {
      rss = ProcessInfo.currentRss;
    } catch (_) {}
    if (e == null) return PerformanceReading(rssBytes: rss);
    final ahead = e.playAheadStats();
    double? load;
    final last = _lastAhead;
    if (ahead != null && last != null && now > _lastUs) {
      load = ((ahead.workNs - last.workNs) / ((now - _lastUs) * 1000)).clamp(0.0, 9.99);
    }
    _lastAhead = ahead;
    _lastUs = now;
    final audio = e.audioStatus();
    final tracks = <CostItem>[], devices = <CostItem>[];
    if (s.meters.playing) _costs(e, tracks, devices);
    int? budget;
    try {
      budget = s.hardwareProfile?.memoryBudgetMiB ?? EngineExecutionPolicy.hardwareProfile.memoryBudgetMiB;
    } catch (_) {}
    return PerformanceReading(
      audio: audio,
      latencyMs: s.latency.outputMs,
      ahead: ahead,
      aheadLoad: load,
      rssBytes: rss,
      budgetMiB: budget,
      aheadBytes: aheadRingBytes(audio.sampleRate > 0 ? audio.sampleRate : s.settings.sampleRate),
      core: CoreReading.fromJson(e.audioThreads()),
      tracks: tracks..sort((a, b) => b.share.compareTo(a.share)),
      devices: devices..sort((a, b) => b.share.compareTo(a.share)),
    );
  }

  void _costs(Engine e, List<CostItem> tracks, List<CostItem> devices) {
    for (final l in s.project.layers) {
      double? sum;
      void add(String? layer, int index, ComponentUseDoc u) {
        final c = e.componentCost(layer, index)?.cpuShare;
        if (c == null) return;
        sum = (sum ?? 0) + c;
        devices.add(CostItem(s.componentInfo(u.id)?.name ?? u.id, c, track: l.name));
      }

      final inst = l.instrument;
      if (inst != null && s.componentPlayable(inst.id)) add(l.id, ProjectDoc.instrumentIndex, inst);
      for (var k = 0; k < l.components.length; k++) {
        final i = s.engineComponentIndex(l, k);
        if (i != null) add(engineLayerId(l), i, l.components[k]);
      }
      if (sum != null) tracks.add(CostItem(l.name, sum!, id: l.id));
    }
  }
}

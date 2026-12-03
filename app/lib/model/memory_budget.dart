// The RAM budget setting (Settings › App › Performance, the Performance page's Memory): a total split between plug-ins, the engine and play-ahead, with the auto split, the defaults from the device and the divider maths.
import 'dart:math' as math;

/// How much memory C.A.W may use, split into three parts (MiB, plug-ins + engine + play-ahead = total). What the
/// engine enforces is [EngineMemory]'s (engine_memory.dart): play-ahead's part sizes its rings, the engine's part is
/// the audio asset store's budget, and plug-ins' part is the user's setting, shown beside nothing it caps.
class MemoryBudget {
  const MemoryBudget._(this.totalMiB, this.pluginsMiB, this.engineMiB, this.aheadMiB, this.auto);

  final int totalMiB, pluginsMiB, engineMiB, aheadMiB;

  /// The dividers follow [autoShares] (on by default); dragging one turns it off.
  final bool auto;

  /// The least a part may hold, and the total's range ([maxTotalFor] is the device's ceiling).
  static const int minPart = 32, minTotal = 256, step = 16;

  /// The auto split (docs/decisions.md, 2026-12-03): play-ahead half, at most [autoAheadMost] (what its rings can use
  /// at 48 kHz: 20 s of history each); plug-ins a fifth; the engine's decoded samples and clips the rest.
  static const double autoPlugins = 0.2, autoAhead = 0.5;
  static const int autoAheadMost = 256;

  /// The default total's floor: the auto split of it leaves the engine the asset store's old 1 GiB.
  static const int defaultTotalLeast = 1600;

  /// The total when the person has set none: the engine's measured work budget on this device
  /// (CawHardwareProfile.memory_budget_mib, a quarter of the memory available when it started), between
  /// [defaultTotalLeast] (so the engine keeps the asset store's old 1 GiB) and 4 GiB; the floor when unknown.
  static int defaultTotalFor(int? deviceMiB) => deviceMiB == null || deviceMiB <= 0
      ? defaultTotalLeast
      : _round(deviceMiB.clamp(defaultTotalLeast, 4096));

  /// The total slider's top: about the memory available when the engine measured it (four times its budget), between
  /// 2 and 16 GiB; 4 GiB when unknown.
  static int maxTotalFor(int? deviceMiB) =>
      deviceMiB == null || deviceMiB <= 0 ? 4096 : _round((deviceMiB * 4).clamp(2048, 16384));

  static int _round(num mib) => (mib / step).round() * step;

  /// [total] split by the auto shares.
  factory MemoryBudget.autoSplit(int total) {
    final t = math.max(minTotal, total);
    final ahead = math.max(minPart, math.min(autoAheadMost, (t * autoAhead).round()));
    final plugins = math.max(minPart, (t * autoPlugins).round());
    return MemoryBudget._(t, plugins, t - plugins - ahead, ahead, true);
  }

  /// The default for a device ([defaultTotalFor], auto split).
  factory MemoryBudget.forDevice(int? deviceMiB) => MemoryBudget.autoSplit(defaultTotalFor(deviceMiB));

  /// Three parts as given (each at least [minPart]; the total is their sum).
  factory MemoryBudget.parts(int plugins, int engine, int ahead) {
    final p = math.max(minPart, plugins), e = math.max(minPart, engine), a = math.max(minPart, ahead);
    return MemoryBudget._(p + e + a, p, e, a, false);
  }

  /// Where divider 0 (plug-ins | engine) and divider 1 (engine | play-ahead) sit, in MiB from the bar's start.
  int divider(int index) => index == 0 ? pluginsMiB : pluginsMiB + engineMiB;

  /// A new total: the auto split of it with [auto] on; otherwise each part keeps its share (each at least [minPart],
  /// play-ahead taking the rounding).
  MemoryBudget withTotal(int total) {
    final t = math.max(minTotal, total);
    if (auto) return MemoryBudget.autoSplit(t);
    final plugins = math.max(minPart, (pluginsMiB * t / totalMiB).round());
    final engine = math.max(minPart, (engineMiB * t / totalMiB).round());
    final ahead = t - plugins - engine;
    if (ahead >= minPart) return MemoryBudget._(t, plugins, engine, ahead, false);
    // Play-ahead short of its least: the shortfall comes from the larger of the other two (t >= 3 x minPart).
    final short = minPart - ahead;
    return plugins >= engine
        ? MemoryBudget._(t, plugins - short, engine, minPart, false)
        : MemoryBudget._(t, plugins, engine - short, minPart, false);
  }

  /// Divider [index] moved to [atMiB] from the bar's start: MB move between its two neighbours only, each keeping at
  /// least [minPart]. Turns [auto] off.
  MemoryBudget moveDivider(int index, int atMiB) {
    if (index == 0) {
      final at = atMiB.clamp(minPart, pluginsMiB + engineMiB - minPart);
      return MemoryBudget._(totalMiB, at, pluginsMiB + engineMiB - at, aheadMiB, false);
    }
    final at = atMiB.clamp(pluginsMiB + minPart, totalMiB - minPart);
    return MemoryBudget._(totalMiB, pluginsMiB, at - pluginsMiB, totalMiB - at, false);
  }

  /// Auto split on (the parts follow it at once) or off (the parts stay where they are).
  MemoryBudget withAuto(bool on) =>
      on ? MemoryBudget.autoSplit(totalMiB) : MemoryBudget._(totalMiB, pluginsMiB, engineMiB, aheadMiB, false);

  Map<String, dynamic> toJson() => {
        'total_mib': totalMiB,
        'plugins_mib': pluginsMiB,
        'engine_mib': engineMiB,
        'ahead_mib': aheadMiB,
        'auto': auto,
      };

  /// From settings.json: null for anything not a well-formed block (the device's default then applies). Parts that
  /// don't add up to the total, or a part under [minPart], are taken as parts (their sum the total).
  static MemoryBudget? fromJson(Object? raw) {
    if (raw is! Map) return null;
    int? n(String k) {
      final v = raw[k];
      return v is num && v.isFinite ? v.round().clamp(0, 1 << 20) : null;
    }
    final total = n('total_mib');
    if (total == null) return null;
    if (raw['auto'] != false) return MemoryBudget.autoSplit(total);
    final p = n('plugins_mib'), e = n('engine_mib'), a = n('ahead_mib');
    if (p == null || e == null || a == null) return MemoryBudget.autoSplit(total);
    return MemoryBudget.parts(p, e, a);
  }

  @override
  bool operator ==(Object other) =>
      other is MemoryBudget &&
      other.totalMiB == totalMiB &&
      other.pluginsMiB == pluginsMiB &&
      other.engineMiB == engineMiB &&
      other.aheadMiB == aheadMiB &&
      other.auto == auto;

  @override
  int get hashCode => Object.hash(totalMiB, pluginsMiB, engineMiB, aheadMiB, auto);

  @override
  String toString() => 'MemoryBudget($totalMiB: plug-ins $pluginsMiB, engine $engineMiB, play-ahead $aheadMiB'
      '${auto ? ', auto' : ''})';
}

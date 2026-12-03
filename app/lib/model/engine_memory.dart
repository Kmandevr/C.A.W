// The RAM budget's way to the engine: what each part sets there (play-ahead's rings, the audio asset store) and what is measured, behind a small interface the app's engine implements and tests fake, and the listener that applies the setting when it is saved.
import 'dart:io' show ProcessInfo;

import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import 'memory_budget.dart';
import 'settings.dart';

/// What is measured now (null: not known), in bytes.
class MemoryUse {
  const MemoryUse({this.appBytes, this.aheadBytes, this.aheadHistorySeconds, this.engineBytes});

  /// The whole app's resident memory (the process: UI, engine and plug-ins together).
  final int? appBytes;

  /// Play-ahead's rings: the pages written in them, and the history each keeps behind the playhead.
  final int? aheadBytes;
  final double? aheadHistorySeconds;

  /// The audio asset store's decoded clips, sampler zones and previews.
  final int? engineBytes;
}

/// The engine's side of the RAM budget. Facts (docs/app.md "RAM budget"): [apply] sets play-ahead's memory budget
/// (API 54, its rings' size) to play-ahead's part and the audio asset store's budget (API 18) to the engine's part;
/// nothing caps plug-ins (in-process code that allocates its own memory), so their part is the person's setting only.
abstract class EngineMemory {
  /// The app's engine (set when it starts), or null: the setting is kept and applied when one is.
  static EngineMemory? current;

  void apply(MemoryBudget budget);
  MemoryUse read();
}

/// [EngineMemory] over the app's [Engine].
class NativeEngineMemory implements EngineMemory {
  NativeEngineMemory(this.engine, {required this.sampleRate});
  final Engine engine;
  final int Function() sampleRate;

  @override
  void apply(MemoryBudget budget) {
    engine.setPlayAheadMemory(budget.aheadMiB);
    Engine.setAssetBudget(budget.engineMiB << 20);
  }

  @override
  MemoryUse read() {
    int? rss;
    try {
      rss = ProcessInfo.currentRss;
    } catch (_) {}
    final a = engine.playAheadMemory();
    final rate = sampleRate();
    return MemoryUse(
      appBytes: rss,
      aheadBytes: a?.usedBytes,
      aheadHistorySeconds: a == null || rate <= 0 ? null : a.historyFrames / rate,
      engineBytes: Engine.assetStore()?.bytes,
    );
  }
}

/// Applies [Settings]' RAM budget ([Settings.memoryFor] the device's [deviceMiB]) to [sink] at once and whenever it
/// changes, but not while a slider or divider moves ([Settings.adjusting]): rings are resized once, when let go.
class MemoryBudgetSync {
  MemoryBudgetSync(this.settings, this.sink, {this.deviceMiB}) {
    settings.addListener(_changed);
    _changed();
  }
  final Settings settings;
  final EngineMemory sink;
  final int? deviceMiB;
  MemoryBudget? _sent;

  /// What reached the engine last (tests).
  @visibleForTesting
  MemoryBudget? get sent => _sent;

  void _changed() {
    if (settings.adjusting) return;
    final b = settings.memoryFor(deviceMiB);
    if (b == _sent) return;
    _sent = b;
    sink.apply(b);
  }

  void dispose() => settings.removeListener(_changed);
}

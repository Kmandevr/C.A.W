// Native hardware policy and bounded scheduling for non-real-time app work.
import 'dart:async';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'bindings.dart';

enum EngineWorkload {
  interactiveAudition,
  interactivePreview,
  backgroundGeneration,
  offlineRender,
  idle,
}

enum EnginePressure {
  normal,
  batterySaver,
  thermalWarm,
  thermalHot,
  thermalCritical,
  unknown,
}

class EngineHardwareProfile {
  const EngineHardwareProfile({
    required this.logicalCores,
    required this.memoryBudgetMiB,
    required this.supportsSimd,
    required this.supportsGpuCompute,
  });

  final int logicalCores;
  final int memoryBudgetMiB;
  final bool supportsSimd;
  final bool supportsGpuCompute;
}

class EngineExecutionPlan {
  const EngineExecutionPlan({
    required this.workerThreads,
    required this.maxConcurrentJobs,
    required this.preferredBatchFrames,
    required this.latencySensitive,
    required this.useSimd,
    required this.allowGpu,
    required this.yieldToForeground,
  });

  final int workerThreads;
  final int maxConcurrentJobs;
  final int preferredBatchFrames;
  final bool latencySensitive;
  final bool useSimd;
  final bool allowGpu;
  final bool yieldToForeground;
}

/// Calls the engine's single source of truth for hardware detection and workload policy.
class EngineExecutionPolicy {
  EngineExecutionPolicy._();

  static EngineHardwareProfile? _hardwareProfile;
  static EnginePressure _runtimePressure = EnginePressure.unknown;
  static bool _foreground = true;
  static bool _audioActive = false;

  static EnginePressure get runtimePressure => _runtimePressure;
  static bool get foregroundBusy => !_foreground || _audioActive;

  static void updateRuntimeSignals({EnginePressure? pressure, bool? foreground, bool? audioActive}) {
    if (pressure != null) _runtimePressure = pressure;
    if (foreground != null) _foreground = foreground;
    if (audioActive != null) _audioActive = audioActive;
    NativeEngineWorkPool._refreshRuntimePlan();
  }

  static EngineHardwareProfile get hardwareProfile {
    final cached = _hardwareProfile;
    if (cached != null) return cached;

    final b = Bindings.instance;
    final out = calloc<CawHardwareProfileStruct>();
    try {
      final result = b.hardwareProfileDetect(out);
      if (result != 0) throw StateError('engine hardware detection failed ($result)');
      final value = EngineHardwareProfile(
        logicalCores: out.ref.logicalCores,
        memoryBudgetMiB: out.ref.memoryBudgetMiB,
        supportsSimd: out.ref.supportsSimd != 0,
        supportsGpuCompute: out.ref.supportsGpuCompute != 0,
      );
      _hardwareProfile = value;
      return value;
    } finally {
      calloc.free(out);
    }
  }

  static EngineExecutionPlan plan({
    required EngineWorkload workload,
    EnginePressure? pressure,
    bool? foregroundBusy,
    bool allowGpu = false,
  }) {
    final b = Bindings.instance;
    final hardware = hardwareProfile;
    final hw = calloc<CawHardwareProfileStruct>();
    final request = calloc<CawExecutionRequestStruct>();
    final out = calloc<CawExecutionPlanStruct>();
    try {
      hw.ref
        ..logicalCores = hardware.logicalCores
        ..memoryBudgetMiB = hardware.memoryBudgetMiB
        ..supportsSimd = hardware.supportsSimd ? 1 : 0
        ..supportsGpuCompute = hardware.supportsGpuCompute ? 1 : 0;
      request.ref
        ..workload = workload.index
        ..pressure = (pressure ?? runtimePressure).index
        ..foregroundBusy = (foregroundBusy ?? EngineExecutionPolicy.foregroundBusy) ? 1 : 0
        ..allowGpu = allowGpu ? 1 : 0;

      final result = b.executionPlan(hw, request, out);
      if (result != 0) throw ArgumentError('engine rejected execution request ($result)');
      return EngineExecutionPlan(
        workerThreads: out.ref.workerThreads,
        maxConcurrentJobs: out.ref.maxConcurrentJobs,
        preferredBatchFrames: out.ref.preferredBatchFrames,
        latencySensitive: out.ref.latencySensitive != 0,
        useSimd: out.ref.useSimd != 0,
        allowGpu: out.ref.allowGpu != 0,
        yieldToForeground: out.ref.yieldToForeground != 0,
      );
    } finally {
      calloc
        ..free(hw)
        ..free(request)
        ..free(out);
    }
  }
}

enum NativeJobPriority { background, offline, foreground }

/// Owns the engine's bounded native pool. Work is submitted as native job types;
/// Dart callbacks are never invoked from native worker threads.
class NativeEngineWorkPool {
  NativeEngineWorkPool._(this._bindings, this._handle);

  static NativeEngineWorkPool? _shared;
  static NativeEngineWorkPool get shared => _shared ??= NativeEngineWorkPool._create();

  static void _refreshRuntimePlan() => _shared?._applyCurrentWorkload();

  final Bindings _bindings;
  final Pointer<Void> _handle;
  bool _disposed = false;

  /// The live engine whose loaded C++ components every render borrows (API 58; nullptr: built-ins only), and the ids
  /// it may lend (asked at each submit: what the app counts as loaded and trusted for the project). Without it a
  /// render's engine, made from the project JSON alone, would miss them and fail "not loaded" ([Engine] sets it).
  static Pointer<Void> _lender = nullptr;
  static Set<String> Function(Map<String, String>? sources)? _allowed;
  static Map<String, String>? _sources;
  static void lendFrom(Pointer<Void> engine, {required Set<String> Function(Map<String, String>? sources) allowed}) {
    _lender = engine;
    _allowed = allowed;
  }
  static void stopLending(Pointer<Void> engine) {
    if (_lender != engine) return;
    _lender = nullptr;
    _allowed = null;
  }
  static Pointer<Void> get lender => _lender;
  /// The ids a render submitted now may borrow (empty without a lender): for the sources [lendingFor] names, else the
  /// open project's.
  static Set<String> get lendable => _lender == nullptr ? const {} : (_allowed?.call(_sources) ?? const {});

  /// Runs [submit] (which submits a render synchronously) with the allow-list decided for [sources] ({component id:
  /// source fingerprint}, NativeComponentManager.sourcesOf) instead of the open project's: a queued export submitted
  /// after the user switched projects is checked against its own project's code.
  static T lendingFor<T>(Map<String, String> sources, T Function() submit) {
    final before = _sources;
    _sources = sources;
    try {
      return submit();
    } finally {
      _sources = before;
    }
  }

  // The allow-list as C strings (count, array); [_freeAllowList] frees it.
  static (int, Pointer<Pointer<Utf8>>) _allowList() {
    final ids = lendable.toList();
    if (ids.isEmpty) return (0, nullptr);
    final array = calloc<Pointer<Utf8>>(ids.length);
    for (var i = 0; i < ids.length; i++) {
      array[i] = ids[i].toNativeUtf8();
    }
    return (ids.length, array);
  }

  static void _freeAllowList((int, Pointer<Pointer<Utf8>>) list) {
    final (count, array) = list;
    if (array == nullptr) return;
    for (var i = 0; i < count; i++) {
      calloc.free(array[i]);
    }
    calloc.free(array);
  }
  int _previewJobs = 0;
  int _renderJobs = 0;

  factory NativeEngineWorkPool._create() {
    final bindings = Bindings.instance;
    final hardware = EngineExecutionPolicy.hardwareProfile;
    final memoryWorkers = math.max(1, hardware.memoryBudgetMiB ~/ 64);
    final maxWorkers = math.min(16, math.min(hardware.logicalCores, memoryWorkers)).toInt();
    final handle = bindings.workerPoolCreate(maxWorkers);
    if (handle == nullptr) throw StateError('could not create the native worker pool');
    final pool = NativeEngineWorkPool._(bindings, handle);
    try {
      // Keep a second slot available for foreground checks/project compilation while an export runs.
      pool.apply(workload: EngineWorkload.interactivePreview);
      return pool;
    } catch (_) {
      bindings.workerPoolDestroy(handle);
      rethrow;
    }
  }

  EngineExecutionPlan apply({
    required EngineWorkload workload,
    EnginePressure? pressure,
    bool? foregroundBusy,
    bool allowGpu = false,
  }) {
    if (_disposed) throw StateError('native worker pool is disposed');
    final request = calloc<CawExecutionRequestStruct>();
    final out = calloc<CawExecutionPlanStruct>();
    try {
      request.ref
        ..workload = workload.index
        ..pressure = (pressure ?? EngineExecutionPolicy.runtimePressure).index
        ..foregroundBusy = (foregroundBusy ?? EngineExecutionPolicy.foregroundBusy) ? 1 : 0
        ..allowGpu = allowGpu ? 1 : 0;
      final result = _bindings.workerPoolApply(_handle, request, out);
      if (result != 0) throw StateError('native worker pool rejected the execution plan ($result)');
      return EngineExecutionPlan(
        workerThreads: out.ref.workerThreads,
        maxConcurrentJobs: out.ref.maxConcurrentJobs,
        preferredBatchFrames: out.ref.preferredBatchFrames,
        latencySensitive: out.ref.latencySensitive != 0,
        useSimd: out.ref.useSimd != 0,
        allowGpu: out.ref.allowGpu != 0,
        yieldToForeground: out.ref.yieldToForeground != 0,
      );
    } finally {
      calloc
        ..free(request)
        ..free(out);
    }
  }

  NativeEngineJob submitProject(Pointer<Void> engine, String projectJson) {
    final json = projectJson.toNativeUtf8();
    const workload = EngineWorkload.interactivePreview;
    var began = false;
    var tracked = false;
    try {
      _beginWorkload(workload);
      began = true;
      final handle = _bindings.workerPoolSubmitProject(
        _handle, engine, json, NativeJobPriority.foreground.index,
      );
      if (handle == nullptr) throw StateError('native project queue is full or has no available capacity');
      final job = NativeEngineJob._(_bindings, handle, includeResult: true);
      _trackJob(job, workload);
      tracked = true;
      return job;
    } catch (_) {
      if (began && !tracked) _finishWorkload(workload);
      rethrow;
    } finally {
      calloc.free(json);
    }
  }

  NativeEngineJob submitRender({
    required String projectJson,
    required int kind,
    required String outPath,
    required int sampleRate,
    required bool float32,
    required double seconds,
    required int frames,
    String target = '',
    String param = '',
  }) {
    final options = calloc<CawRenderOptionsStruct>();
    final json = projectJson.toNativeUtf8();
    final path = outPath.toNativeUtf8();
    final targetText = target.toNativeUtf8();
    final paramText = param.toNativeUtf8();
    try {
      options.ref
        ..kind = kind
        ..sampleRate = sampleRate
        ..float32 = float32 ? 1 : 0
        ..frames = frames
        ..seconds = seconds
        ..target = targetText
        ..param = param.isEmpty ? nullptr : paramText;
      const workload = EngineWorkload.offlineRender;
      var began = false;
      var tracked = false;
      try {
        _beginWorkload(workload);
        began = true;
        final allowed = _allowList();
        final Pointer<Void> handle;
        try {
          handle = _bindings.workerPoolSubmitRender(
            _handle, _lender, allowed.$2, allowed.$1, json, options, path, NativeJobPriority.offline.index,
          );
        } finally {
          _freeAllowList(allowed);  // the job copied it
        }
        if (handle == nullptr) throw StateError('native render queue is full or has no available capacity');
        final job = NativeEngineJob._(_bindings, handle, includeResult: false);
        _trackJob(job, workload);
        tracked = true;
        return job;
      } catch (_) {
        if (began && !tracked) _finishWorkload(workload);
        rethrow;
      }
    } finally {
      calloc
        ..free(options)
        ..free(json)
        ..free(path)
        ..free(targetText)
        ..free(paramText);
    }
  }

  /// A song render (the Export sheet: the mix and stems, caw_render_song) as an offline job; its result is the
  /// engine's JSON ({"ok", "error", "files": [...]}), or its error message when it fails or is cancelled.
  NativeEngineJob submitSong({required String projectJson, required String requestJson}) {
    final json = projectJson.toNativeUtf8();
    final request = requestJson.toNativeUtf8();
    try {
      const workload = EngineWorkload.offlineRender;
      var began = false;
      var tracked = false;
      try {
        _beginWorkload(workload);
        began = true;
        final allowed = _allowList();
        final Pointer<Void> handle;
        try {
          handle = _bindings.workerPoolSubmitSong(
              _handle, _lender, allowed.$2, allowed.$1, json, request, NativeJobPriority.offline.index);
        } finally {
          _freeAllowList(allowed);  // the job copied it
        }
        if (handle == nullptr) throw StateError('native render queue is full or has no available capacity');
        final job = NativeEngineJob._(_bindings, handle, includeResult: true);
        _trackJob(job, workload);
        tracked = true;
        return job;
      } catch (_) {
        if (began && !tracked) _finishWorkload(workload);
        rethrow;
      }
    } finally {
      calloc
        ..free(json)
        ..free(request);
    }
  }

  /// A Benchmark run (API 29; engine/stress.dart owns the handle it returns, or nullptr when the pool refused it).
  Pointer<Void> submitStressRaw(Pointer<CawStressRequestStruct> request) {
    if (_disposed) return nullptr;
    return _bindings.workerPoolSubmitStress(_handle, request, NativeJobPriority.foreground.index);
  }

  /// A plug-in benchmark (API 30; engine/component_bench.dart owns the handle, or nullptr when the pool refused it).
  Pointer<Void> submitComponentBenchRaw(Pointer<CawComponentBenchRequestStruct> request) {
    if (_disposed) return nullptr;
    return _bindings.workerPoolSubmitComponentBench(_handle, request);
  }

  void _beginWorkload(EngineWorkload workload) {
    if (workload == EngineWorkload.offlineRender) {
      _renderJobs++;
    } else {
      _previewJobs++;
    }
    try {
      _applyCurrentWorkload();
    } catch (_) {
      _decrementWorkload(workload);
      rethrow;
    }
  }

  void _trackJob(NativeEngineJob job, EngineWorkload workload) {
    job.result.then<void>(
      (_) => _finishWorkload(workload),
      onError: (Object _, StackTrace _) => _finishWorkload(workload),
    );
  }

  void _decrementWorkload(EngineWorkload workload) {
    if (workload == EngineWorkload.offlineRender) {
      if (_renderJobs > 0) _renderJobs--;
    } else {
      if (_previewJobs > 0) _previewJobs--;
    }
  }

  void _finishWorkload(EngineWorkload workload) {
    _decrementWorkload(workload);
    if (!_disposed) _applyCurrentWorkload();
  }

  void _applyCurrentWorkload() {
    if (_disposed) return;
    apply(workload: _previewJobs > 0 ? EngineWorkload.interactivePreview :
        (_renderJobs > 0 ? EngineWorkload.offlineRender : EngineWorkload.interactivePreview));
  }

  void waitIdle() {
    if (!_disposed) _bindings.workerPoolWaitIdle(_handle);
  }

  void dispose() {
    if (_disposed) return;
    _bindings.workerPoolDestroy(_handle);
    _disposed = true;
  }
}

/// Dart owner for an opaque native job handle. Native input is copied at submission,
/// and this object releases the handle after reading its terminal result.
class NativeEngineJob {
  NativeEngineJob._(this._bindings, this._handle, {required this._includeResult}) {
    result = _wait();
  }

  static const int _succeeded = 2;
  static const int _cancelled = 4;

  final Bindings _bindings;
  final Pointer<Void> _handle;
  final bool _includeResult;
  final Pointer<CawJobStatusStruct> _status = calloc<CawJobStatusStruct>();
  late final Future<String?> result;
  int _lastState = 0;
  int _lastProgress = 0;
  bool _done = false;

  double get progress {
    if (_done) return _lastProgress / 1000.0;
    _readStatus();
    return _lastProgress / 1000.0;
  }

  void cancel() {
    if (!_done) _bindings.jobCancel(_handle);
  }

  void _readStatus() {
    _status.ref.structSize = sizeOf<CawJobStatusStruct>();
    final code = _bindings.jobGetStatus(_handle, _status);
    if (code != 0) throw StateError('could not read native job status ($code)');
    _lastState = _status.ref.state;
    _lastProgress = _status.ref.progress.clamp(0, 1000).toInt();
  }

  Future<String?> _wait() async {
    try {
      final address = _handle.address;
      final waitCode = await Isolate.run<int>(() {
        final workerBindings = Bindings.instance;
        final workerHandle = Pointer<Void>.fromAddress(address);
        return workerBindings.jobWait(workerHandle, 0xffffffff);
      });
      if (waitCode != 0) throw StateError('native job wait failed ($waitCode)');
      _readStatus();
      if (_lastState == _succeeded) {
        _lastProgress = 1000;
        if (!_includeResult) return null;
        final output = _bindings.jobResult(_handle);
        if (output == nullptr) throw StateError('native job succeeded without a result');
        try {
          return output.toDartString();
        } finally {
          _bindings.free(output);
        }
      }
      final error = _bindings.jobError(_handle);
      if (error == nullptr) return _lastState == _cancelled ? 'cancelled' : 'native job failed';
      try {
        return error.toDartString();
      } finally {
        _bindings.free(error);
      }
    } finally {
      _done = true;
      _bindings.jobRelease(_handle);
      calloc.free(_status);
    }
  }
}

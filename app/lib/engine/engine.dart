// Dart wrapper over the engine: sends projects off the UI isolate, in order, and reads meters and scopes for the screens.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../model/tempo_map.dart' show TempoEngine, TempoPoint, TimeSignature;
import '../model/midi_clock_follow.dart' show MidiClockEngine;
import '../platform/midi_output.dart' show MidiOutEvent, MidiSenderHost;
import 'audio_bindings.dart';
import 'bindings.dart';
import 'component_info.dart';
import 'component_scan.dart';
import 'execution.dart';

export 'component_scan.dart';

/// Explicit, per-component native-code trust. There is intentionally no implicit Trusted default.
enum NativeComponentTrust {
  blocked(0),
  isolated(1),
  trusted(2);

  const NativeComponentTrust(this.nativeValue);
  final int nativeValue;
}

class NativeComponentLoadResult {
  const NativeComponentLoadResult({
    required this.ok,
    this.componentId = '',
    this.error = '',
    this.errorCode = 0,
    this.sha256 = '',
    this.scanVerdict = '',
    this.graceApplied = false,
  });

  final bool ok;
  final String componentId;
  final String error;
  final int errorCode;

  /// The loaded file's SHA-256, the pre-load scan's verdict, and whether legacy grace let it load (API 37).
  final String sha256;
  final String scanVerdict;
  final bool graceApplied;

  /// The pre-load scan refused it (errorCode 11): [error] names each capability it uses without declaring.
  bool get scanBlocked => errorCode == cawLoadErrorScanBlocked;

  static NativeComponentLoadResult fromJson(Map<String, dynamic> json) => NativeComponentLoadResult(
        ok: json['ok'] == true,
        componentId: (json['componentId'] as String?) ?? '',
        error: (json['error'] as String?) ?? '',
        errorCode: (json['errorCode'] as num?)?.toInt() ?? 0,
        sha256: json['sha256'] is String ? json['sha256'] as String : '',
        scanVerdict: json['scan_verdict'] is String ? json['scan_verdict'] as String : '',
        graceApplied: json['grace_applied'] == true,
      );
}

/// A third-party plug-in file's format (API 57): a `.clap` file, a `.vst3` bundle folder or an `.lv2` bundle folder
/// (API 61).
enum PluginFormat {
  clap(cawScanClap),
  vst3(cawScanVst3),
  lv2(cawScanLv2);

  const PluginFormat(this.nativeFlag);
  final int nativeFlag;
}

/// One plug-in a loaded file registered: its component id (a CLAP plug-in's own id, "vst3." and a VST3 class id,
/// "lv2." and an LV2 URI), name, vendor (API 61; '' when the plug-in names none), role ("instrument", "effect",
/// "analyzer", "utility"), format and latency in frames.
class LoadedPlugin {
  const LoadedPlugin({required this.id, required this.name, this.vendor = '', required this.role, required this.format,
      this.latency = 0});
  final String id, name, vendor, role, format;
  final int latency;
}

/// caw_engine_load_plugin's answer (API 57): every plug-in of the file registered, or none and why.
class PluginLoadResult {
  const PluginLoadResult({required this.ok, this.error = '', this.errorCode = 0, this.sha256 = '', this.scanVerdict = '',
      this.plugins = const [], this.skipped = const []});
  final bool ok;
  final String error;
  final int errorCode;  // CAW_PLUGIN_ERROR_* (caw.h)
  final String sha256, scanVerdict;
  final List<LoadedPlugin> plugins;
  final List<String> skipped;

  static PluginLoadResult fromJson(Map<String, dynamic> j) => PluginLoadResult(
        ok: j['ok'] == true,
        error: j['error'] is String ? j['error'] as String : '',
        errorCode: (j['errorCode'] as num?)?.toInt() ?? 0,
        sha256: j['sha256'] is String ? j['sha256'] as String : '',
        scanVerdict: j['scan_verdict'] is String ? j['scan_verdict'] as String : '',
        plugins: [
          for (final p in (j['plugins'] as List? ?? const []).whereType<Map<String, dynamic>>())
            LoadedPlugin(
              id: p['id'] is String ? p['id'] as String : '',
              name: p['name'] is String ? p['name'] as String : '',
              vendor: p['vendor'] is String ? p['vendor'] as String : '',
              role: p['role'] is String ? p['role'] as String : '',
              format: p['format'] is String ? p['format'] as String : '',
              latency: (p['latency'] as num?)?.toInt() ?? 0,
            ),
        ],
        skipped: (j['skipped'] as List? ?? const []).whereType<String>().toList(),
      );
}

/// A layer's per-note FX slots (caw_engine_note_fx_stats, API 22).
class NoteFxStats {
  const NoteFxStats({required this.voices, required this.budget, required this.active, required this.activeMask,
      required this.overflowing, required this.overflowed, required this.stolen});
  final int voices, budget, active, activeMask, overflowed, stolen;
  final bool overflowing;
}

/// An effect slot's output meter since the last read (caw_engine_component_meter, API 39): each side's peak (linear)
/// and whether a sample went over full scale.
class SlotMeter {
  const SlotMeter({required this.peakL, required this.peakR, required this.clipped});
  final double peakL, peakR;
  final bool clipped;
}

/// An effect slot's cost (caw_engine_component_cost, API 44): its share of one core (0.01 = 1 %; null until the
/// engine has measured a block after the first read), the latency it reports now (0 bypassed) and whether it plays
/// its armed, near-zero-delay version now (the header's badge).
class SlotCost {
  const SlotCost({required this.cpuShare, required this.latencyFrames, required this.latencyMs, required this.armed});
  final double? cpuShare;
  final int latencyFrames;
  final double latencyMs;
  final bool armed;
}

/// Play-ahead's counters (caw_engine_play_ahead_stats, API 49): the tracks ahead now, underruns and dropped rings
/// since the engine was made, and the ahead thread's render time ([workNs]) for [workFrames] frames, summed over
/// the tracks.
class AheadStats {
  const AheadStats({this.tracks = 0, this.underruns = 0, this.drops = 0, this.workNs = 0, this.workFrames = 0});
  final int tracks, underruns, drops, workNs, workFrames;
}

/// Play-ahead's memory (API 54, caw_engine_play_ahead_memory): the budget in force, each ring's history under it (in
/// frames), the rings' arrays now and the pages written in them (what play-ahead holds in memory), in bytes.
class AheadMemory {
  const AheadMemory({this.budgetBytes = 0, this.historyFrames = 0, this.ringBytes = 0, this.usedBytes = 0});
  final int budgetBytes, historyFrames, ringBytes, usedBytes;
}

/// Where the transport is (caw_engine_position): its sample, beats, seconds, the tempo there, and the 0-based bar,
/// the beat within it (quarter notes) and the signature.
class EnginePosition {
  const EnginePosition({required this.playing, required this.frame, required this.beat, required this.seconds,
      required this.bpm, required this.bar, required this.beatInBar, required this.num, required this.den});
  final bool playing;
  final int frame, bar, num, den;
  final double beat, seconds, bpm, beatInBar;
}


/// What the engine said about one module (a pattern) after parsing it: the project result's entry.
class ModuleInfo {
  const ModuleInfo({
    required this.ok,
    this.error = '',
    this.line = 0,
    this.col = 0,
    this.kind = 'pattern',
    this.name = '',
    this.summary = '',
    this.warnings = const [],
    this.noteCount = 0,
  });
  final bool ok;
  final String error;
  final int line, col;

  /// Always `pattern` now: the .caw sound modules are gone (#160).
  final String kind;
  bool get isPattern => kind == 'pattern';
  final String name, summary;
  final List<String> warnings;

  /// The pattern's number of notes.
  final int noteCount;

  @override
  bool operator ==(Object other) =>
      other is ModuleInfo && other.ok == ok && other.error == error && other.line == line && other.col == col &&
      other.kind == kind && other.name == name && other.summary == summary && other.noteCount == noteCount &&
      other.warnings.length == warnings.length &&
      Iterable.generate(warnings.length).every((i) => other.warnings[i] == warnings[i]);

  @override
  int get hashCode => Object.hash(ok, error, line, col, kind, name, summary, noteCount, Object.hashAll(warnings));

  static ModuleInfo fromJson(Map<String, dynamic> j) => ModuleInfo(
        ok: j['ok'] == true,
        error: (j['error'] as String?) ?? '',
        line: (j['line'] as num?)?.toInt() ?? 0,
        col: (j['col'] as num?)?.toInt() ?? 0,
        kind: (j['kind'] as String?) ?? 'pattern',
        name: (j['name'] as String?) ?? '',
        summary: (j['summary'] as String?) ?? '',
        warnings: ((j['warnings'] as List?) ?? const []).cast<String>(),
        noteCount: (j['notes'] as num?)?.toInt() ?? 0,
      );
}

class EngineMeters {
  const EngineMeters({
    this.cpu = 0,
    this.peakL = 0,
    this.peakR = 0,
    this.playing = false,
    this.overloaded = 0,
    this.position = 0,
    this.loopLength = 1,
    this.step,
  });
  final double cpu, peakL, peakR;
  final bool playing;
  final int overloaded, position, loopLength;

  /// The transport's song step on the engine's tempo map (caw_engine_position, API 31; null without it).
  final double? step;
}

class LayerMeterValue {
  const LayerMeterValue(
      {this.peak = 0, this.peakL = 0, this.peakR = 0, this.progress = 0, this.active = false, this.overloaded = false});

  /// Sample peaks since the last read, after volume and pan: [peak] is the louder of the left and right.
  final double peak, peakL, peakR, progress;
  final bool active, overloaded;
}

enum ExportKind { loop, free, oneShot, wavetable, midi }

class RenderRequest {
  const RenderRequest({
    required this.projectJson,
    required this.kind,
    required this.outPath,
    this.sampleRate = 48000,
    this.float32 = false,
    this.seconds = 8,
    this.target = '',
    this.param = '',
    this.frames = 64,
  });
  final String projectJson, outPath, target, param;
  final ExportKind kind;
  final int sampleRate, frames;
  final bool float32;
  final double seconds;
}

/// One playback device the audio backend lists ([Engine.audioDevices]).
class AudioDeviceInfo {
  const AudioDeviceInfo(
      {required this.name, this.id = '', this.isDefault = false, this.rates = const [], this.exclusiveRates = const []});
  final String name;

  /// The backend's id ('' where it has none worth keeping): two identical interfaces share a name, not an id.
  final String id;
  final bool isDefault;

  /// Native sample rates in shared and exclusive mode (0: any rate).
  final List<int> rates, exclusiveRates;
}

/// The playback devices, the backend's name and whether it takes an exclusive-mode request (WASAPI, AAudio).
class AudioDeviceList {
  const AudioDeviceList({this.backend = 'none', this.exclusive = false, this.devices = const []});
  final String backend;
  final bool exclusive;
  final List<AudioDeviceInfo> devices;

  static AudioDeviceList fromJson(Map<String, dynamic> j) => AudioDeviceList(
        backend: j['backend'] as String? ?? 'none',
        exclusive: j['exclusive'] == true,
        devices: [
          for (final d in (j['devices'] as List? ?? const []))
            if (d is Map && d['name'] is String)
              AudioDeviceInfo(
                name: d['name'] as String,
                id: d['id'] as String? ?? '',
                isDefault: d['default'] == true,
                rates: [for (final r in (d['rates'] as List? ?? const [])) if (r is num) r.toInt()],
                exclusiveRates: [for (final r in (d['exclusive_rates'] as List? ?? const [])) if (r is num) r.toInt()],
              ),
        ],
      );
}

/// One side of the device's latency (caw_audio_latency): [frames] at the engine's rate, where the figure came from
/// ("timestamp": AAudio's presentation or capture time; "buffers": the queued periods; "none") and AAudio's routed
/// device id (AudioDeviceInfo.getId() on Android; 0 elsewhere). [kind] is the endpoint's link where the backend
/// says (WASAPI's bus and form factor: an AudioDeviceKind name), else 'unknown'.
class SideLatency {
  const SideLatency({this.running = false, this.frames = 0, this.ms = 0, this.source = 'none', this.deviceId = 0,
      this.kind = 'unknown'});
  final bool running;
  final int frames, deviceId;
  final double ms;
  final String source, kind;

  static SideLatency fromJson(Object? o) {
    if (o is! Map) return const SideLatency();
    return SideLatency(running: o['running'] == true, frames: (o['frames'] as num?)?.round() ?? 0,
        ms: (o['ms'] as num?)?.toDouble() ?? 0, source: o['source'] as String? ?? 'none',
        deviceId: (o['device_id'] as num?)?.round() ?? 0, kind: o['kind'] as String? ?? 'unknown');
  }
}

/// The running device's output and input latency as the platform reports it (API 23).
class DeviceLatency {
  const DeviceLatency({this.running = false, this.sampleRate = 0, this.output = const SideLatency(),
      this.input = const SideLatency()});
  final bool running;
  final int sampleRate;
  final SideLatency output, input;

  static DeviceLatency fromJson(Map<String, dynamic> j) => DeviceLatency(running: j['running'] == true,
      sampleRate: (j['sample_rate'] as num?)?.round() ?? 0, output: SideLatency.fromJson(j['output']),
      input: SideLatency.fromJson(j['input']));
}

/// The device as it runs (caw_audio_status). The rate, period and periods are what the device gave, which can differ
/// from what was asked. [exclusive] and [lowLatency] are read from the stream at open on AAudio ([modesReadBack]; a
/// later reroute may change them); on WASAPI [exclusive] is what opened (it refuses rather than share); elsewhere
/// both are what was asked.
class AudioStatus {
  const AudioStatus({
    this.running = false,
    this.backend = '',
    this.device = '',
    this.deviceId = '',
    this.modesReadBack = false,
    this.fallback = false,
    this.fallbackReason = '',
    this.requestedDeviceId = '',
    this.sampleRate = 0,
    this.periodFrames = 0,
    this.periods = 0,
    this.exclusive = false,
    this.lowLatency = false,
    this.requestedDevice = '',
    this.requestedFrames = 0,
    this.exclusiveRequested = false,
    this.routedDeviceId = 0,
  });
  final bool running, exclusive, lowLatency, modesReadBack;

  /// AAudio: the device the stream runs on (AudioDeviceInfo.getId()); 0 elsewhere or unknown (#242).
  final int routedDeviceId;
  final String backend, device, deviceId;
  final int sampleRate, periodFrames, periods;

  /// The chosen device, size or exclusive mode did not open, so the system default runs (shared, its own size).
  final bool fallback;
  final String fallbackReason;

  /// What was asked for (caw_audio_configure), running or not.
  final String requestedDevice, requestedDeviceId;
  final int requestedFrames;
  final bool exclusiveRequested;

  /// The output buffer's length in ms (every period queued), the delay a played note adds before the speaker; the
  /// converter and the speaker add a little more.
  double get bufferMs => sampleRate <= 0 ? 0 : periodFrames * (periods <= 0 ? 1 : periods) * 1000 / sampleRate;

  static AudioStatus fromJson(Map<String, dynamic> j) => AudioStatus(
        running: j['running'] == true,
        backend: j['backend'] as String? ?? '',
        device: j['device'] as String? ?? '',
        deviceId: j['device_id'] as String? ?? '',
        modesReadBack: j['modes_read_back'] == true,
        fallback: j['fallback'] == true,
        fallbackReason: j['fallback_reason'] as String? ?? '',
        requestedDeviceId: j['requested_device_id'] as String? ?? '',
        sampleRate: (j['sample_rate'] as num?)?.toInt() ?? 0,
        periodFrames: (j['period_frames'] as num?)?.toInt() ?? 0,
        periods: (j['periods'] as num?)?.toInt() ?? 0,
        exclusive: j['exclusive'] == true,
        lowLatency: j['low_latency'] == true,
        requestedDevice: j['requested_device'] as String? ?? '',
        requestedFrames: (j['requested_frames'] as num?)?.toInt() ?? 0,
        exclusiveRequested: j['exclusive_requested'] == true,
        routedDeviceId: (j['routed_device_id'] as num?)?.toInt() ?? 0,
      );
}

/// How [Engine.configureAudio] left the device: running as chosen (or not running), running on the system default
/// because the choice did not open, or closed because nothing opened.
enum AudioConfigured { ok, fallback, closed }

/// Live engine plus its audio device. One per app.
class Engine implements TempoEngine, MidiSenderHost, MidiClockEngine {
  Engine._(this._b, this._handle, this.sampleRate);

  /// The rate the engine runs at unless Settings › Audio device chose another (it is fixed when the engine is made).
  static const int defaultSampleRate = 48000;
  static const sampleRates = [44100, 48000, 88200, 96000];
  final int sampleRate;
  static const int auditionIndex = -2;  // CAW_SCOPE_AUDITION: the audition's slot moves when the engine grows
  static const int masterIndex = -1;    // CAW_SCOPE_MASTER

  final Bindings _b;
  final Pointer<Void> _handle;
  Future<void> _queue = Future.value();
  Future<void> _audioQueue = Future.value();  // device reopens, in order
  final Pointer<CawMetersStruct> _meters = calloc<CawMetersStruct>();
  final Pointer<CawPositionStruct> _position = calloc<CawPositionStruct>();
  final Pointer<CawLayerMeterStruct> _layer = calloc<CawLayerMeterStruct>();
  final Pointer<Float> _layerSides = calloc<Float>(2);
  Pointer<CawLayerMeterStereoStruct> _layers = calloc<CawLayerMeterStereoStruct>(16);
  int _layersCapacity = 16;
  final Pointer<Float> _scope = calloc<Float>(1024);
  final Pointer<Float> _display = calloc<Float>(maxDisplayFloats);
  Pointer<Utf8>? _displayLayer;
  String? _displayLayerId;
  bool _audioOn = false;
  bool _disposed = false;
  int _pendingNativeOps = 0;
  bool _destroyRequested = false;
  bool _nativeDestroyed = false;
  List<String> lastProjectWarnings = const [];

  static Engine create({int sampleRate = defaultSampleRate}) {
    final b = Bindings.instance;
    if (b.apiVersion() != cawApiVersion) {
      throw StateError('engine library is API ${b.apiVersion()}, the app needs $cawApiVersion');
    }
    final rate = sampleRates.contains(sampleRate) ? sampleRate : defaultSampleRate;
    final h = b.create(rate);
    if (h == nullptr) throw StateError('could not create the engine');
    return Engine._(b, h, rate);
  }

  /// [create] on a background isolate: loading the library and building the engine take tens of milliseconds at
  /// launch, which would hold up the startup reveal's frames. The engine is plain native memory, usable from the UI
  /// isolate once made (caw_engine_create has no thread of its own to keep).
  static Future<Engine> createOffThread({int sampleRate = defaultSampleRate}) async {
    final rate = sampleRates.contains(sampleRate) ? sampleRate : defaultSampleRate;
    final address = await _createOffThread(rate, cawApiVersion);
    return Engine._(Bindings.instance, Pointer<Void>.fromAddress(address), rate);
  }

  /// The playback devices, read on a background isolate (opening the backend can take tens of milliseconds).
  static Future<AudioDeviceList> audioDevices() => Isolate.run(() {
        final b = Bindings.instance;
        final r = b.audioDevices();
        if (r == nullptr) return const AudioDeviceList();
        final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
        b.free(r);
        return AudioDeviceList.fromJson(j);
      });

  /// How the device opens: [deviceId] (the backend's id), else [device] by name (both '': the default), a callback
  /// of [periodFrames] (0: the buffer mode's) and [exclusive] mode where the backend takes it. A running device
  /// reopens, which stops and opens it under the engine's device lock, so it runs on a background isolate, one call
  /// at a time in order. [audioOn] follows the device afterwards.
  Future<AudioConfigured> configureAudio(
      {String deviceId = '', String device = '', int periodFrames = 0, bool exclusive = false}) {
    if (_disposed) return Future.value(AudioConfigured.closed);
    _pendingNativeOps++;
    final done = Completer<AudioConfigured>();
    final address = _handle.address;
    _audioQueue = _audioQueue.then((_) async {
      try {
        final r = await _configureAudioOffThread(address, deviceId, device, periodFrames, exclusive);
        if (!_nativeDestroyed) _audioOn = _deviceRunning();
        done.complete(switch (r) { 0 => AudioConfigured.ok, 2 => AudioConfigured.fallback, _ => AudioConfigured.closed });
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// Whether the native device runs now (a reopen that failed has closed it, whatever was asked).
  bool _deviceRunning() => audioStatus().running;

  /// The device as it runs now.
  AudioStatus audioStatus() {
    final r = _b.audioStatus(_handle);
    if (r == nullptr) return const AudioStatus();
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    _b.free(r);
    return AudioStatus.fromJson(j);
  }

  /// How late the running device's output and input are (caw_audio_latency, API 23). Takes the device lock: cheap,
  /// but not for every frame (the app reads it every couple of seconds and on a route change).
  DeviceLatency audioLatency() {
    final r = _b.audioLatency(_handle);
    if (r == nullptr) return const DeviceLatency();
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    _b.free(r);
    return DeviceLatency.fromJson(j);
  }

  /// The audio callback's core, its clock and kind, the scheduling the platform gave the callback and the mix pool's
  /// workers, and the pool's size (caw_audio_threads, API 24; docs/engine.md). Reads the core's clock from the
  /// system: about once a second, not per frame. Empty without an engine.
  Map<String, dynamic> audioThreads() {
    final r = _b.audioThreads(_handle);
    if (r == nullptr) return const {};
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    _b.free(r);
    return j;
  }

  /// The device's status as the engine wrote it (API 18 adds its "input" object).
  Map<String, dynamic> audioStatusJson() {
    final r = _b.audioStatus(_handle);
    if (r == nullptr) return const {};
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    _b.free(r);
    return j;
  }

  /// The metronome's click: [volume] 0..1 and its sound (CAW_CLICK_*: 0 Classic, 1 Wood, 2 Tick).
  void setMetronomeSound(double volume, int sound) => _b.setMetronomeSound(_handle, volume, sound);

  /// [seconds] of a 440 Hz test tone at -12 dBFS, playing or not; 0 ends it.
  void testTone(double seconds) => _b.testTone(_handle, seconds);
  bool get testToneSounding => _b.testToneSounding(_handle) != 0;

  /// Sends a whole project. Calls run one at a time on the native worker pool, off the UI isolate.
  Future<Map<String, ModuleInfo>> setProject(String json) {
    if (_disposed) return Future.error(StateError('engine is disposed'));
    final done = Completer<Map<String, ModuleInfo>>();
    _queue = _queue.then((_) async {
      try {
        if (_disposed) throw StateError('engine is disposed');
        final result = await NativeEngineWorkPool.shared
            .submitProject(_handle, json)
            .result;
        if (result == null) throw StateError('native project job returned no result');
        final j = jsonDecode(result) as Map<String, dynamic>;
        lastProjectWarnings = const [];
        final projectError = j['error'] as String?;
        if (projectError != null && projectError.isNotEmpty) throw StateError(projectError);
        final warnings = j['warnings'] as Map<String, dynamic>? ?? const {};
        lastProjectWarnings = ((warnings['project'] as List?) ?? const []).whereType<String>().toList();
        final mods = (j['modules'] as Map<String, dynamic>? ?? {})
            .map((k, v) => MapEntry(k, ModuleInfo.fromJson(v as Map<String, dynamic>)));
        done.complete(mods);
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    return done.future;
  }

  /// Loads a built component only after the caller supplies its explicit trust decision.
  /// The blocking library load runs on a background isolate, never on the UI or audio thread.
  ///
  /// With [reload], the artifact is a rebuild of a component already loaded (a new file): every chain using it
  /// switches to the new build while playing, crossfaded, keeping its values and, if the new build takes it, state.
  ///
  /// [legacyGraceSha256]: the SHA-256 of this exact file as the user trusted it before 1.0.7 (NativeTrustStore
  /// .legacyTrusted); it loads with CAW_LOAD_LEGACY_GRACE, its undeclared capabilities warning instead of
  /// blocking. Null for everything else. A reload never gets grace (the engine's reload takes no flags).
  Future<NativeComponentLoadResult> loadNativeComponent({
    required String artifactPath,
    required String expectedComponentId,
    required NativeComponentTrust trust,
    bool reload = false,
    String? legacyGraceSha256,
  }) {
    if (_disposed) return Future.error(StateError('engine is disposed'));
    if (Platform.isIOS) {
      return Future.value(NativeComponentLoadResult(
        ok: false,
        componentId: expectedComponentId,
        error: 'Dynamic native components are not supported on iOS.',
        errorCode: -1,
      ));
    }
    _pendingNativeOps++;
    final done = Completer<NativeComponentLoadResult>();
    final engineAddress = _handle.address;
    final trustValue = trust.nativeValue;
    _queue = _queue.then((_) async {
      try {
        final text = await _loadComponentOffThread(
            engineAddress, artifactPath, expectedComponentId, trustValue, reload, reload ? null : legacyGraceSha256);
        done.complete(NativeComponentLoadResult.fromJson(jsonDecode(text) as Map<String, dynamic>));
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// The pre-load scan of [artifactPath] without loading it (for the trust sheet), off the UI isolate.
  /// [legacyGraceSha256] as for [loadNativeComponent]: the verdict then says what a load with grace would do.
  Future<ComponentScan> scanNativeComponent(String artifactPath, {String? expectedComponentId, String? legacyGraceSha256}) =>
      scanComponentFile(artifactPath, expectedComponentId: expectedComponentId, legacyGraceSha256: legacyGraceSha256);

  /// The user withdrew loaded component [componentId] (Blocked or forgot it): the engine lends it to no render that
  /// starts after this lands, including one submitted before but not started yet, and a render that borrowed it makes
  /// no new instance of it (API 58, caw_engine_withhold_component). A render that started before it lands may still
  /// use it. Playback keeps it until its project stops using it; a reload makes it lendable again. Queued with the
  /// loads ([loadNativeComponent]), so a reload after it always wins. False when nothing loaded has that id.
  Future<bool> withholdNativeComponent(String componentId) {
    if (_disposed || Platform.isIOS) return Future.value(false);
    _pendingNativeOps++;
    final done = Completer<bool>();
    final engineAddress = _handle.address;
    _queue = _queue.then((_) async {
      try {
        done.complete(await _withholdComponentOffThread(engineAddress, componentId));
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// Returns false when the component is not loaded or a live processor still retains its library.
  Future<bool> unloadNativeComponent(String componentId) {
    if (_disposed) return Future.error(StateError('engine is disposed'));
    if (Platform.isIOS) return Future.value(false);
    _pendingNativeOps++;
    final done = Completer<bool>();
    final engineAddress = _handle.address;
    _queue = _queue.then((_) async {
      try {
        final unloaded = await _unloadComponentOffThread(engineAddress, componentId);
        done.complete(unloaded);
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// Runs [work] (given the engine's address) in order with the native loads, unloads and listings.
  Future<T> _queuedNative<T>(Future<T> Function(int engineAddress) work) {
    if (_disposed) return Future.error(StateError('engine is disposed'));
    _pendingNativeOps++;
    final done = Completer<T>();
    final engineAddress = _handle.address;
    _queue = _queue.then((_) async {
      try {
        done.complete(await work(engineAddress));
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// Loads a third-party CLAP (`.clap`) or VST3 (`.vst3` bundle) plug-in file under the user's explicit [trust]
  /// (API 57; there is no default): Blocked reads nothing, Isolated runs its plug-ins in the separate
  /// caw_plugin_host process, Trusted in this one. Every plug-in in the file registers as a component a project names
  /// by [LoadedPlugin.id]. Off the UI isolate, in order with the component loads. While plug-ins are loaded, call
  /// [pluginIdle] every 50-100 ms. [sha256]: the SHA-256 of the [scanPlugin] the user's choice was made on (API 59,
  /// caw_engine_load_plugin_expect): a file whose bytes hash otherwise now is refused before anything of it runs.
  /// Without it nothing is checked (caw_engine_load_plugin).
  Future<PluginLoadResult> loadPlugin(String path,
      {required PluginFormat format, required NativeComponentTrust trust, String? sha256}) {
    if (Platform.isIOS) {
      return Future.value(const PluginLoadResult(ok: false, error: 'Plug-ins are not supported on iOS.', errorCode: -1));
    }
    final flag = format.nativeFlag, level = trust.nativeValue;
    return _queuedNative((address) async =>
        PluginLoadResult.fromJson(jsonDecode(await _loadPluginOffThread(address, path, level, flag, sha256)) as Map<String, dynamic>));
  }

  /// The static scan of a plug-in file (nothing of it runs), for the trust sheet. Off the UI isolate.
  Future<ComponentScan> scanPlugin(String path, {required PluginFormat format}) {
    final flag = format.nativeFlag;
    return Isolate.run(() => _pluginJson((b, p) => b.scanPlugin(nullptr, p, flag), path))
        .then(ComponentScan.fromJsonText);
  }

  /// Removes every plug-in of a loaded file (by the path it was loaded from, or its SHA-256): refused while a
  /// project still plays one. JSON {"ok","error","errorCode","removed":[ids]}.
  Future<Map<String, dynamic>> unloadPlugin(String pathOrSha256) =>
      _queuedNative((address) => Isolate.run(() => jsonDecode(
          _pluginJson((b, p) => b.unloadPlugin(Pointer<Void>.fromAddress(address), p), pathOrSha256)) as Map<String, dynamic>));

  /// The plug-ins' control-thread pump (API 57): each live plug-in's idle work and, when one reported a new latency,
  /// the delay compensation again. How many plug-ins' latency changed; -1 in an engine without plug-in hosting.
  /// It runs on one long-lived helper isolate (made on first use, ended with the engine), not the UI isolate: the call
  /// waits for the plug-in thread and the loader's lock, which a load holds for as long as it takes, and an isolated
  /// host's latency poll. Queued with the loads, unloads and listings.
  Future<int> pluginIdle() => _queuedNative((address) => (_idlePump ??= _IdlePump()).call(address));
  _IdlePump? _idlePump;

  /// The descriptors of the loaded native components (ports, parameters with choices and capability
  /// flags, UI controls). Runs off the UI isolate, in order with loads and unloads.
  Future<List<NativeComponentInfo>> nativeComponents() {
    if (_disposed) return Future.error(StateError('engine is disposed'));
    if (Platform.isIOS) return Future.value(const <NativeComponentInfo>[]);
    _pendingNativeOps++;
    final done = Completer<List<NativeComponentInfo>>();
    final engineAddress = _handle.address;
    _queue = _queue.then((_) async {
      try {
        final text = await _componentsOffThread(engineAddress);
        done.complete(NativeComponentInfo.listFromJson(jsonDecode(text) as Map<String, dynamic>));
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// A playing native component's parameter: component [index] of the layer's components, or of the
  /// master chain when [layerId] is null. It ramps over the parameter's smoothing; false if there is no
  /// such component or parameter. Store the value in the project too, so the next update keeps it.
  bool setComponentParam(String? layerId, int index, String param, double value) {
    final l = (layerId ?? '').toNativeUtf8(), p = param.toNativeUtf8();
    try {
      return _b.setComponentParam(_handle, l, index, p, value) == 1;
    } finally {
      calloc.free(l);
      calloc.free(p);
    }
  }

  /// A playing send (API version 9): send [index] of the layer's project `sends` gets [level] (linear), pre or post
  /// fader and mute, ramped; false if there is no such send. Store it in the project too.
  bool setSend(String layerId, int index, double level, {required bool pre, required bool mute}) {
    final l = layerId.toNativeUtf8();
    try {
      return _b.setSend(_handle, l, index, level, pre ? 1 : 0, mute ? 1 : 0) == 1;
    } finally {
      calloc.free(l);
    }
  }

  /// Project modulation (API 19, #161): a running modulator's knob (by its project id), ramped like a component's.
  /// Store it in the project too, so the next update keeps it.
  bool setModulatorParam(String modulatorId, String param, double value) {
    final m = modulatorId.toNativeUtf8(), p = param.toNativeUtf8();
    try {
      return _b.setModulatorParam(_handle, m, p, value) == 1;
    } finally {
      calloc.free(m);
      calloc.free(p);
    }
  }

  bool setModulatorBypass(String modulatorId, bool bypass) {
    final m = modulatorId.toNativeUtf8();
    try {
      return _b.setModulatorBypass(_handle, m, bypass ? 1 : 0) == 1;
    } finally {
      calloc.free(m);
    }
  }

  /// A link's amount while it plays (a ring drag), −1..1 of its target's travel.
  bool setModulationAmount(int linkId, double amount) => _b.setModulationAmount(_handle, linkId, amount) == 1;

  Pointer<Float>? _modOut;

  /// A modulator's outputs (0..1) at the last audio chunk, or null for an unknown one or while the engine is busy.
  /// Cheap and never blocks: a modulator's UI polls it once per frame.
  List<double>? modulatorOutputs(String modulatorId) {
    if (_nativeDestroyed) return null;
    final out = _modOut ??= calloc<Float>(8);
    final m = modulatorId.toNativeUtf8();
    try {
      final n = _b.modulatorOutputs(_handle, m, out, 8);
      return n <= 0 ? null : [for (var i = 0; i < n; i++) out[i]];
    } finally {
      calloc.free(m);
    }
  }

  /// Link [linkId]'s target's summed offset (normalized travel) at the last chunk, or null.
  double? modulationOffset(int linkId) {
    if (_nativeDestroyed) return null;
    final out = _modOut ??= calloc<Float>(8);
    return _b.modulationOffset(_handle, linkId, out) == 1 ? out[0] : null;
  }

  /// A component index with this bit names one of the layer's per-note components (CAW_NOTE_COMPONENT, #127):
  /// knob moves and bypass reach every slot, the display shows the newest note's slot.
  static const int noteComponentFlag = 0x40000000;

  /// A component index with this bit names one of the layer's MIDI effects (CAW_MIDI_COMPONENT, API 41): its
  /// "midiComponents", run on the notes before the instrument.
  static const int midiComponentFlag = 0x20000000;

  /// What a layer's per-note FX slots are doing now (CawNoteFxStats), or null (none there, or the engine is busy).
  /// Cheap and never blocks: the voice-budget chip polls it.
  NoteFxStats? noteFxStats(String layerId) {
    if (_nativeDestroyed) return null;
    final out = calloc<CawNoteFxStatsStruct>();
    final l = layerId.toNativeUtf8();
    try {
      out.ref.structSize = sizeOf<CawNoteFxStatsStruct>();
      if (_b.noteFxStats(_handle, l, out) != 1) return null;
      final r = out.ref;
      return NoteFxStats(voices: r.voices, budget: r.budget, active: r.active, activeMask: r.activeMask,
          overflowing: r.overflowing != 0, overflowed: r.overflowed, stolen: r.stolen);
    } finally {
      calloc.free(l);
      calloc.free(out);
    }
  }

  /// Bypasses (or brings back) a playing native component, crossfaded; null [layerId] is the master chain.
  bool setComponentBypass(String? layerId, int index, bool bypass) {
    final l = (layerId ?? '').toNativeUtf8();
    try {
      return _b.setComponentBypass(_handle, l, index, bypass ? 1 : 0) == 1;
    } finally {
      calloc.free(l);
    }
  }

  /// Each playing component's state in a chain (null [layerId]: the master), by chain index, as its save_state
  /// writes it now. Stored in [ComponentUseDoc.state] it makes a reload or an export start from it.
  Map<int, ({String state, int version})> componentStates(String? layerId) {
    final l = (layerId ?? '').toNativeUtf8();
    final r = _b.componentStates(_handle, l);
    calloc.free(l);
    if (r == nullptr) return const {};
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    _b.free(r);
    return {
      for (final c in (j['components'] as List? ?? const []).cast<Map<String, dynamic>>())
        if (c['ok'] == true) (c['index'] as num).toInt(): (state: c['state'] as String, version: (c['version'] as num).toInt()),
    };
  }

  /// Gives a playing component a new saved state ([bytes] as its save_state writes them, at [version]; the
  /// convolver also takes a WAV file's bytes: its impulse). The engine rebuilds the chain off the UI isolate, in order
  /// with loads and unloads. False when there is no such component or it refused the state.
  Future<bool> setComponentState(String? layerId, int index, Uint8List bytes, int version) {
    if (_disposed) return Future.error(StateError('engine is disposed'));
    _pendingNativeOps++;
    final done = Completer<bool>();
    final engineAddress = _handle.address;
    _queue = _queue.then((_) async {
      try {
        done.complete(await _setComponentStateOffThread(engineAddress, layerId ?? '', index, bytes, version));
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// The most floats a component's display block holds (kMaxDisplayFloats in engine/include/caw/display.hpp).
  static const int maxDisplayFloats = 1024;

  /// Live display data (#173): the latest floats component [index] of a layer's chain published for its UI
  /// (null [layerId]: the master chain; [index] CAW_INSTRUMENT_INDEX, 0xFFFFFFFF: the layer's instrument), copied
  /// into [out] (at most its length). Returns the count; 0 when it has none yet or the engine is busy with a
  /// project update (keep the last picture), -1 when there is no such component. Cheap and never blocks: call
  /// it once per frame. The float layout of each built-in is in docs/engine.md ("Display data").
  int componentDisplay(String? layerId, int index, Float32List out) {
    if (_nativeDestroyed) return -1;
    final id = layerId ?? '';
    if (_displayLayerId != id) {  // the layer id stays in native memory while the same device polls
      final old = _displayLayer;
      if (old != null) calloc.free(old);
      _displayLayer = id.toNativeUtf8();
      _displayLayerId = id;
    }
    final max = out.length < maxDisplayFloats ? out.length : maxDisplayFloats;
    if (max == 0) return 0;
    final n = _b.componentDisplay(_handle, _displayLayer!, index, _display, max);
    if (n > 0) out.setRange(0, n, _display.asTypedList(n));
    return n;
  }

  /// Per-slot auto gain (API 39): turns on or off the trim after effect [index] of a layer's chain (null [layerId]:
  /// the master) that matches its output's loudness to its input's, for comparing with its bypass by ear. The
  /// project entry's "auto_gain" sets it again on the next update, so store it there too. False when there is no
  /// such effect (the instrument has none).
  bool setComponentAutoGain(String? layerId, int index, bool on) {
    final l = (layerId ?? '').toNativeUtf8();
    try {
      return _b.setComponentAutoGain(_handle, l, index, on ? 1 : 0) == 1;
    } finally {
      calloc.free(l);
    }
  }

  /// The trim auto gain applies after effect [index] now, in dB (0 while off); null when the engine is busy with a
  /// project update (keep the last value) or there is no such effect. Never blocks.
  double? componentAutoGain(String? layerId, int index) {
    if (_nativeDestroyed) return null;
    final l = (layerId ?? '').toNativeUtf8();
    final out = calloc<Float>();
    try {
      return _b.componentAutoGain(_handle, l, index, out) == 1 ? out.value : null;
    } finally {
      calloc.free(l);
      calloc.free(out);
    }
  }

  /// Effect slot [index]'s output meter (API 39; [index] CAW_INSTRUMENT_INDEX: the instrument), read and reset: the
  /// peaks and clip flag since the last call. Null when the engine is busy (try next frame) or there is no such slot.
  SlotMeter? componentMeter(String? layerId, int index) {
    if (_nativeDestroyed) return null;
    final l = (layerId ?? '').toNativeUtf8();
    final out = calloc<CawSlotMeterStruct>();
    try {
      if (_b.componentMeter(_handle, l, index, out) != 1) return null;
      final r = out.ref;
      return SlotMeter(peakL: r.peakL, peakR: r.peakR, clipped: r.clipped != 0);
    } finally {
      calloc.free(l);
      calloc.free(out);
    }
  }

  /// Effect slot [index]'s cost (API 44; [index] CAW_INSTRUMENT_INDEX: the instrument). A read keeps the engine timing
  /// that chain's slots for 2 s, so poll it a few times a second only while a header shows it. Null when the engine
  /// is busy (try again) or there is no such slot. Never blocks.
  SlotCost? componentCost(String? layerId, int index) {
    if (_nativeDestroyed) return null;
    final l = (layerId ?? '').toNativeUtf8();
    final out = calloc<CawSlotCostStruct>();
    try {
      out.ref.structSize = sizeOf<CawSlotCostStruct>();
      if (_b.componentCost(_handle, l, index, out) != 1) return null;
      final r = out.ref;
      return SlotCost(cpuShare: r.cpuShare < 0 || !r.cpuShare.isFinite ? null : r.cpuShare,
        latencyFrames: r.latencyFrames, latencyMs: r.latencyMs.isFinite ? r.latencyMs : 0, armed: r.armed == 1);
    } finally {
      calloc.free(l);
      calloc.free(out);
    }
  }

  void setLayerMix(String layerId, double volume, double pan, bool mute, bool solo) {
    final id = layerId.toNativeUtf8();
    _b.setLayerMix(_handle, id, volume, pan, mute ? 1 : 0, solo ? 1 : 0);
    calloc.free(id);
  }

  /// The live controls below return false when the engine's command queue stayed full and the command was dropped
  /// (API 40); callers may ignore it.
  bool setMaster(double volume) => _b.setMaster(_handle, volume) == 1;

  /// A VCA group's fader (linear, 0..+12 dB), mute and solo while it plays (API 47): false when the project the
  /// engine has holds no group [groupId].
  bool setVca(String groupId, double volume, bool mute, bool solo) {
    final id = groupId.toNativeUtf8();
    try {
      return _b.setVca(_handle, id, volume, mute ? 1 : 0, solo ? 1 : 0) == 1;
    } finally {
      calloc.free(id);
    }
  }

  /// Note previews: a held note on a layer's instrument, through its effects and mix, playing or stopped. A second
  /// [noteOn] with the same [id] ends the first; [notePitch] glides a held one without a new attack.
  /// Each returns false only when the command queue stayed full (no such layer or held note is not a failure).
  bool noteOn(String layerId, int id, double pitch, double velocity) {
    final l = layerId.toNativeUtf8();
    final r = _b.noteOn(_handle, l, id, pitch, velocity);
    calloc.free(l);
    return r != 0;
  }

  bool notePitch(int id, double pitch) => _b.notePitch(_handle, id, pitch) != 0;
  bool noteOff(int id) => _b.noteOff(_handle, id) != 0;
  bool notesOff() => _b.notesOff(_handle) != 0;

  /// MIDI from a device (caw.h, API 15): MIDI 1.0 [bytes] for [layerId]'s instrument, played at [timeNs] on
  /// [midiClockNs] (0: now), so the engine places each message at the frame it was played. Returns the messages
  /// queued.
  int midiBytes(String layerId, List<int> bytes, int timeNs) {
    if (bytes.isEmpty) return 0;
    final l = layerId.toNativeUtf8();
    final p = calloc<Uint8>(bytes.length);
    p.asTypedList(bytes.length).setAll(0, bytes);
    final n = _b.midiBytes(_handle, l, p, bytes.length, timeNs);
    calloc.free(p);
    calloc.free(l);
    return n;
  }

  /// The same for Universal MIDI Packet [words] (MIDI 1.0 and 2.0 Channel Voice messages play).
  int midiUmp(String layerId, List<int> words, int timeNs) {
    if (words.isEmpty) return 0;
    final l = layerId.toNativeUtf8();
    final p = calloc<Uint32>(words.length);
    p.asTypedList(words.length).setAll(0, words);
    final n = _b.midiUmp(_handle, l, p, words.length, timeNs);
    calloc.free(p);
    calloc.free(l);
    return n;
  }

  /// Ends every device note on [layerId] (null: on every track): a device went away with keys down.
  void midiRelease([String? layerId]) {
    final l = (layerId ?? '').toNativeUtf8();
    _b.midiRelease(_handle, l);
    calloc.free(l);
  }

  /// MPE on or off, the channel and per-note bend ranges (semitones) and a steady-timing delay (ms).
  void setMidiOptions({bool mpe = false, double bendRange = 2, double noteBendRange = 48, double delayMs = 0}) =>
      _b.setMidiOptions(_handle, mpe ? 1 : 0, bendRange, noteBendRange, delayMs);

  /// Device messages dropped (a full queue) since the engine was made.
  int get midiDropped => _b.midiDropped(_handle);

  /// The transport position (samples into the project loop, unwrapped) at [timeNs] on the MIDI clock; -1 stopped.
  int positionAt(int timeNs) => _b.positionAt(_handle, timeNs);

  /// The MIDI clock (monotonic ns; Android's System.nanoTime) that device timestamps are on.
  int get midiClockNs => _b.midiClockNs();

  /// MIDI out (caw.h, API 47): up to [capacity] timed messages the audio thread queued for MIDI-out layers and the
  /// clock, oldest first, for a platform sender ([MidiOutput]) to send at each one's time. One caller at a time.
  List<MidiOutEvent> midiOutDrain([int capacity = 256]) {
    if (capacity <= 0) return const [];
    final p = calloc<CawMidiOutEventStruct>(capacity);
    try {
      final n = _b.midiOutDrain(_handle, p, capacity);
      return [
        for (var k = 0; k < n; k++)
          MidiOutEvent((p + k).ref.timeNs, (p + k).ref.port, [for (var j = 0; j < (p + k).ref.size; j++) (p + k).ref.data[j]]),
      ];
    } finally {
      calloc.free(p);
    }
  }

  /// A MIDI-out sender attaches (true: messages are queued from now, from an empty queue) or goes (false).
  void setMidiOutActive(bool on) => _b.setMidiOutActive(_handle, on ? 1 : 0);

  /// Outbound MIDI messages dropped (a full queue, or a starting one too late) since the engine was made.
  int get midiOutDropped => _b.midiOutDropped(_handle);

  /// A MIDI-out port's own delay offset in nanoseconds (-1 s..+1 s), added to each of its messages.
  void setMidiOutPortOffset(int port, int offsetNs) => _b.setMidiOutPort(_handle, port, offsetNs);

  /// MIDI clock out on the ports in [portMask] (bit k: port k; 0 off).
  void setMidiClockOut(int portMask) => _b.setMidiClockOut(_handle, portMask);

  /// Following an incoming MIDI clock: its transport and tempo drive the engine's (the project's map stays).
  @override
  void setMidiClockFollow(bool on) => _b.setMidiClockFollow(_handle, on ? 1 : 0);

  /// [MidiSenderHost] (API 48): attaches the process's MIDI-out sender to this engine (Windows starts its thread;
  /// Android's Kotlin thread then drains it); false where there is no sender or another engine has it. Disposing the
  /// engine detaches it.
  @override
  bool startMidiSender() => _b.midiOutStart(_handle) == 1;

  /// Detaches the sender: CC 123 on every channel each port used.
  @override
  void stopMidiSender() => _b.midiOutStop();

  /// Incoming clock bytes (0xF8, 0xFA, 0xFB, 0xFC, 0xF2 and its data) at [timeNs] on [midiClockNs] (0: now); returns
  /// the messages recognised.
  @override
  int midiClockIn(List<int> bytes, int timeNs) {
    if (bytes.isEmpty) return 0;
    final p = calloc<Uint8>(bytes.length);
    p.asTypedList(bytes.length).setAll(0, bytes);
    final n = _b.midiClockIn(_handle, p, bytes.length, timeNs);
    calloc.free(p);
    return n;
  }

  /// The followed clock's tempo (0: none yet, or not following).
  double get midiClockInBpm => _b.midiClockInBpm(_handle);

  /// [TempoEngine]: replaces the tempo map (API 31) until the next project update sets the project's "tempo_map" again. False when
  /// the engine refuses it (1..4096 points, BPM 1..999, the first at beat 0); nothing changes then.
  @override
  bool setTempoMap(List<TempoPoint> points) {
    final p = calloc<CawTempoPointStruct>(points.isEmpty ? 1 : points.length);
    try {
      for (var i = 0; i < points.length; i++) {
        p[i]
          ..beat = points[i].beat
          ..bpm = points[i].bpm
          ..ramp = points[i].ramp ? 1 : 0;
      }
      return _b.setTempoMap(_handle, p, points.length) == 0;
    } finally {
      calloc.free(p);
    }
  }

  /// [TempoEngine]: replaces the time signatures (by beat, each on a bar line of the one before; the first at beat 0;
  /// the engine works out the bars); false if refused.
  @override
  bool setTimeSignatures(List<TimeSignature> sigs) {
    final p = calloc<CawTimeSigStruct>(sigs.isEmpty ? 1 : sigs.length);
    try {
      for (var i = 0; i < sigs.length; i++) {
        p[i]
          ..beat = sigs[i].beat
          ..num = sigs[i].num
          ..den = sigs[i].den;
      }
      return _b.setTimeSignatures(_handle, p, sigs.length) == 0;
    } finally {
      calloc.free(p);
    }
  }

  /// One tempo for the whole song (the map becomes one point); false if refused (1..999 BPM).
  bool setBpm(double bpm) => _b.setBpm(_handle, bpm) == 0;

  /// Where the transport is, in samples, beats, seconds and bars (null once the engine is gone).
  EnginePosition? position() {
    if (_nativeDestroyed) return null;
    final out = calloc<CawPositionStruct>();
    try {
      out.ref.structSize = sizeOf<CawPositionStruct>();
      if (_b.position(_handle, out) != 0) return null;
      final r = out.ref;
      return EnginePosition(playing: r.playing != 0, frame: r.frame, beat: r.beat, seconds: r.seconds, bpm: r.bpm,
          bar: r.bar, beatInBar: r.beatInBar, num: r.num, den: r.den);
    } finally {
      calloc.free(out);
    }
  }

  /// play, playAt, playCountIn, playCountInBars and stop return whether the command reached the audio thread (API
  /// 40; false: its queue stayed full and nothing changed). Callers may ignore it.
  bool play() => _b.play(_handle) == 1;

  /// Plays from [step] sixteenth steps into the project loop (fractions allowed); outside it, from 0.
  bool playAt(double step) => _b.playAt(_handle, step) == 1;

  /// A scheduled start (API 56): plays from [step] (as [playAt]) at the first sample whose time on [midiClockNs]
  /// (each callback's start, smoothed; without the output latency) is at or after [timeNs]; silent until then. A time
  /// already reached starts at once ([playAtTimeLate] says by how much). While playing it first stops as [stop] does.
  /// A stop, pause or another play before the time cancels it.
  bool playAtTime(double step, int timeNs) => _b.playAtTime(_handle, step, timeNs) == 1;

  /// How late (ns) the last [playAtTime] sent was when the audio thread took it, or when a stall made it late (0: on
  /// time); -1 before the audio thread has taken that one.
  int get playAtTimeLate => _b.playAtTimeLate(_handle);

  /// Clicks [beats] beats at the tempo, then plays from [step] (the recording count-in); a stop cancels it.
  bool playCountIn(double step, int beats) => _b.playCountIn(_handle, step, beats) == 1;

  /// Clicks [bars] (0..16) whole bars of the time signature where [step] is (its ticks, 1/den notes, at the tempo
  /// there; API 31), so the count-in starts on an accent, then plays from [step].
  bool playCountInBars(double step, int bars) => _b.playCountInBars(_handle, step, bars) == 1;

  /// The engine's built-in metronome click on every beat while playing.
  bool setMetronome(bool on) => _b.setMetronome(_handle, on ? 1 : 0) == 1;

  /// The live output's last stage (API 35, #244), in the device callback only (renders and exports never run it):
  /// [limiter], a gentle safety limiter that keeps what plays under -1 dBFS, and [mono], both sides as their mean.
  void setOutputSafety({required bool limiter, required bool mono}) =>
      _b.setOutputSafety(_handle, (limiter ? 1 : 0) | (mono ? 2 : 0));

  /// Sound quality (CAW_QUALITY_*: 0 Eco, 1 Normal, 2 High): what the built-ins spend on oversampling, unison
  /// copies, reverb density and display updates.
  void setQuality(int quality) => _b.setQuality(_handle, quality);

  /// The device buffer (CAW_BUFFER_*: 0 Auto, 1 Low latency, 2 Battery) and whether a recording is running (Auto
  /// uses the small buffer only then). A running device reopens when the size changes.
  void setBufferMode(int mode, {required bool recording}) {
    _b.audioSetBufferMode(_handle, mode, recording ? 1 : 0);
    if (_audioOn) _audioOn = _deviceRunning();  // a failed reopen leaves it closed, so the next play opens it again
  }

  /// The device's callback size in frames while it plays (0 when stopped).
  int get bufferFrames => _b.audioBufferFrames(_handle);

  /// Behind the app with nothing monitoring: a larger output buffer (AAudio, no reopen); false restores it (API 26).
  /// Returns the buffer size now in frames (0 where there is none).
  int setAudioBackground(bool background) => _b.audioSetBackground(_handle, background ? 1 : 0);

  /// The platform's heat for the device callback's load stabilizer (API 45): warm and hot let its core's clock settle
  /// lower, critical stops it (the [EnginePressure] index is the engine's CAW_PRESSURE_* code).
  void setAudioThermal(EnginePressure pressure) => _b.audioSetThermal(_handle, pressure.index);

  /// The AAudio output's buffer sized automatically (API 34, #236): call about once a second while the device runs;
  /// a new stream starts at [startFrames] (0: two bursts). Returns the buffer size now in frames (0: none).
  int tuneAudioBuffer(int startFrames) => _b.audioTuneBuffer(_handle, startFrames);

  /// An instrument entry ({"id", "params", "preset"}) as the engine plays it (caw_migrate_instrument): a retired
  /// synth becomes Flagship with its preset and knobs mapped ("migrated": true, "lanes": old knob to new), and an
  /// entry naming a preset gets the preset's values under its own. Null when the engine refuses it.
  static Map<String, dynamic>? resolveInstrument(Map<String, dynamic> entry) {
    final b = Bindings.instance;
    final s = jsonEncode(entry).toNativeUtf8();
    final r = b.migrateInstrument(s);
    calloc.free(s);
    if (r == nullptr) return null;
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    b.free(r);
    return j['ok'] == true ? j : null;
  }

  /// An effect entry ({"id", "params", "preset"}) in its merged form (caw_migrate_component, FX consolidation): a
  /// retired effect id becomes its merged device with its `variant`, a rack older than the merged devices its current
  /// layout; `"migrated"`, `"renamed"` ({old parameter: new}), `"dropped"` and `"keeps_state"` say what moved. Null
  /// when the engine refuses it.
  static Map<String, dynamic>? resolveComponent(Map<String, dynamic> entry) {
    final b = Bindings.instance;
    final s = jsonEncode(entry).toNativeUtf8();
    final r = b.migrateComponent(s);
    calloc.free(s);
    if (r == nullptr) return null;
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    b.free(r);
    return j['ok'] == true ? j : null;
  }

  /// The drums' layout (`caw_drums_info`: layers, sounds, kits, built-in samples, the GM map, the display layout).
  static Map<String, dynamic>? drumsInfo() => _drumsJson((b) => b.drumsInfo());

  /// A random ([current] null) or mutated sound of drum [type] (an index of the info's types, −1: the current
  /// sound's) for pad [pad] 0..63: `{"ok", "type", "pad", "params": {"<pad>_<suffix>": value}}` (`caw_drums_randomize`).
  static Map<String, dynamic>? drumsRandomize(int type, int seed, double amount, int pad, Map<String, dynamic>? current) {
    final s = current == null ? nullptr : jsonEncode(current).toNativeUtf8();
    try {
      return _drumsJson((b) => b.drumsRandomize(type, seed & 0xFFFFFFFF, amount, pad, s));
    } finally {
      if (s != nullptr) calloc.free(s);
    }
  }

  /// One Single-mode Drums track per used pad of Drums entry [entry] (`caw_drums_explode`).
  static Map<String, dynamic>? drumsExplode(Map<String, dynamic> entry) {
    final s = jsonEncode(entry).toNativeUtf8();
    try {
      return _drumsJson((b) => b.drumsExplode(s));
    } finally {
      calloc.free(s);
    }
  }

  /// A whole kit of [kind] (0 Synth, 1 Produced, 2 Acoustic) in [style], from [seed], in [key] (0..11, −1 none), an
  /// Acoustic kit's pads on e-drum [map] (0 GM, 1 Roland, 2 Alesis): `{"ok", "name", "description", "params"}`
  /// (`caw_drums_kit_build`).
  static Map<String, dynamic>? drumsKitBuild(int kind, int style, int seed, int key, int map) =>
      _drumsJson((b) => b.drumsKitBuild(kind, style, seed & 0xFFFFFFFF, key, map));

  /// A kit tool on an entry's values: `{"tool", "entry": {"params"}, ...}` → `{"ok", "params"}` (`caw_drums_kit_tool`).
  static Map<String, dynamic>? drumsKitTool(Map<String, dynamic> request) {
    final s = jsonEncode(request).toNativeUtf8();
    try {
      return _drumsJson((b) => b.drumsKitTool(s));
    } finally {
      calloc.free(s);
    }
  }

  static Map<String, dynamic>? _drumsJson(Pointer<Utf8> Function(Bindings b) call) {
    final b = Bindings.instance;
    final r = call(b);
    if (r == nullptr) return null;
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    b.free(r);
    return j['ok'] == true ? j : null;
  }

  /// Ends every knob touch, so automation lanes rule again without a restart (Touch mode letting go).
  bool releaseTouches() => _b.releaseTouches(_handle) == 1;

  /// Overload shedding (API 51): on, the engine mutes the newest layer while the device can't keep up. The app turns
  /// it off at start (owner, 2026-12-01: nothing changes on its own for load).
  void setShedding(bool on) {
    if (!_nativeDestroyed) _b.setShedding(_handle, on ? 1 : 0);
  }

  /// Play-ahead (docs/engine.md "Play-ahead"): untouched tracks render ahead on the engine's own thread. The app turns
  /// it on at start; exports and offline renders make engines of their own, with it off.
  void setPlayAhead(bool on) {
    if (!_nativeDestroyed) _b.setPlayAhead(_handle, on ? 1 : 0);
  }

  /// The app's intent on [layerId] (API 50; through [PlayAheadIntent], never directly): [AheadIntent.hold] while a
  /// finger is down on one of its controls or its page is open (counted; one [AheadIntent.release] each), and
  /// [AheadIntent.edit] before an edit, so the track is live before the value changes.
  void playAheadIntent(String layerId, AheadIntent intent) {
    if (_nativeDestroyed) return;  // a page or hold let go after the engine closed
    final l = layerId.toNativeUtf8();
    try {
      _b.playAheadIntent(_handle, l, intent.index);
    } finally {
      calloc.free(l);
    }
  }

  /// The same for one device of [layerId] (API 52; [component] as [setComponentParam] takes it): a track playing
  /// ahead alone stays ahead, with that device and those after it kept near the playhead while held or just edited.
  void playAheadDeviceIntent(String layerId, int component, AheadIntent intent) {
    if (_nativeDestroyed) return;
    final l = layerId.toNativeUtf8();
    try {
      _b.playAheadDeviceIntent(_handle, l, component, intent.index);
    } finally {
      calloc.free(l);
    }
  }

  /// Play-ahead's counters (API 49; null without an engine). Cheap atomics: the Performance page reads them once a
  /// second while it is open.
  AheadStats? playAheadStats() {
    if (_nativeDestroyed) return null;
    final out = calloc<CawAheadStatsStruct>();
    try {
      if (_b.playAheadStats(_handle, out) != 1) return null;
      final r = out.ref;
      return AheadStats(tracks: r.tracks, underruns: r.underruns, drops: r.drops, workNs: r.workNs,
          workFrames: r.workFrames);
    } finally {
      calloc.free(out);
    }
  }

  /// Play-ahead's memory budget in MiB (API 54; 256 on a new engine): its rings' depth and, with what is left, each
  /// ring's history behind the playhead (at most 20 s). Takes effect while playing: each ring takes its new size
  /// while no track plays from it.
  void setPlayAheadMemory(int mib) {
    if (!_nativeDestroyed) _b.setPlayAheadMemory(_handle, mib.clamp(0, 0xFFFFFFFF));
  }

  /// What play-ahead's rings hold (API 54; null without an engine). Cheap atomics.
  AheadMemory? playAheadMemory() {
    if (_nativeDestroyed) return null;
    final out = calloc<CawAheadMemoryStruct>();
    try {
      if (_b.playAheadMemory(_handle, out) != 1) return null;
      final r = out.ref;
      return AheadMemory(budgetBytes: r.budgetBytes, historyFrames: r.historyFrames, ringBytes: r.ringBytes,
          usedBytes: r.usedBytes);
    } finally {
      calloc.free(out);
    }
  }

  /// The audio asset store's budget in bytes (API 18, caw_asset_store_set_budget; 1 GiB by default; one store for the
  /// whole process): decoded clips, sampler zones and previewed samples together. A file that would not fit fails to
  /// load with an error naming the budget; assets nothing plays are dropped first, least recently used.
  static void setAssetBudget(int bytes) => AudioBindings.instance.assetStoreSetBudget(bytes);

  /// The asset store's bytes held now and its budget (null if the library can't say).
  static ({int bytes, int budget})? assetStore() {
    try {
      final b = AudioBindings.instance;
      final j = jsonDecode(b.take(b.assetStoreStatus()));
      if (j is! Map<String, dynamic>) return null;
      return (bytes: (j['bytes'] as num?)?.toInt() ?? 0, budget: (j['budget'] as num?)?.toInt() ?? 0);
    } catch (_) {
      return null;
    }
  }

  /// Runs [frames] of audio with no device and returns the left channel: for tests, which play the transport without
  /// a sound card. Never call it while the device is on.
  Float32List pullForTest(int frames) {
    final l = calloc<Float>(frames), r = calloc<Float>(frames);
    try {
      for (var i = 0; i < frames; i += 512) {
        final n = frames - i < 512 ? frames - i : 512;
        _b.process(_handle, l + i, r + i, n);
      }
      return Float32List.fromList(l.asTypedList(frames));
    } finally {
      calloc.free(l);
      calloc.free(r);
    }
  }
  /// Stops at the next audio block (API 55): the position stays where it stopped, and what still sounds rings out.
  /// While paused it ends the pause silently.
  bool stop() => _b.stop(_handle) == 1;

  /// Pause (API 55): a ~2 ms fade out, then the engine freezes (silence, every voice and effect held).
  bool pause() => _b.pause(_handle) == 1;

  /// Resumes a pause from its frozen sample; with nothing paused (a pause the engine never took), plays from [step].
  bool resume(double step) => _b.resume(_handle, step) == 1;

  /// Whether the engine is frozen by a pause (as of its last audio block).
  bool get paused => _b.paused(_handle) == 1;
  bool clearOverload() => _b.clearOverload(_handle) == 1;

  EngineMeters meters() {
    _b.meters(_handle, _meters);
    final m = _meters.ref;
    _position.ref.structSize = sizeOf<CawPositionStruct>();
    final step = _b.position(_handle, _position) == 0 ? _position.ref.beat * 4 : null;
    return EngineMeters(
      step: step,
      cpu: m.cpu,
      peakL: m.peakL,
      peakR: m.peakR,
      playing: m.playing != 0,
      overloaded: m.overloaded,
      position: m.position,
      loopLength: m.loopLength <= 0 ? 1 : m.loopLength,
    );
  }

  LayerMeterValue layerMeter(int index) {
    _layerSides[0] = 0;
    _layerSides[1] = 0;
    _b.layerMeterStereo(_handle, index, _layer, _layerSides, _layerSides + 1);
    final m = _layer.ref;
    return LayerMeterValue(
        peak: m.peak,
        peakL: _layerSides[0],
        peakR: _layerSides[1],
        progress: m.progress,
        active: m.active != 0,
        overloaded: m.overloaded != 0);
  }

  /// The meters of project layers 0 to [count] - 1 in one C API call (API 25) into a native buffer that is kept
  /// and grows only when the project does; each reads and resets as [layerMeter] does. A layer the engine doesn't
  /// have (yet) reads as silent and inactive.
  List<LayerMeterValue> layerMeters(int count) {
    if (count <= 0) return const [];
    if (count > _layersCapacity) {
      calloc.free(_layers);
      _layersCapacity = count + 8;
      _layers = calloc<CawLayerMeterStereoStruct>(_layersCapacity);
    }
    final have = _b.layerMeters(_handle, _layers, count);
    return List.generate(count, (i) {
      if (i >= have) return const LayerMeterValue();
      final m = (_layers + i).ref;
      return LayerMeterValue(
          peak: m.peak,
          peakL: m.peakL,
          peakR: m.peakR,
          progress: m.progress,
          active: m.active != 0,
          overloaded: m.overloaded != 0);
    }, growable: false);
  }

  /// Copies the latest samples of a layer (project index), the audition or the master into [out].
  void scope(int index, Float32List out) {
    final n = out.length > 1024 ? 1024 : out.length;
    _b.scope(_handle, index, _scope, n);
    out.setRange(0, n, _scope.asTypedList(n));
  }

  /// Opens the audio device; returns an error message, or null when sound is running (perhaps on the default
  /// device instead of the chosen one: [AudioStatus.fallback]).
  String? startAudio() {
    if (_audioOn && _deviceRunning()) return null;
    final err = calloc<Uint8>(256).cast<Utf8>();
    final r = _b.audioStart(_handle, err, 256);
    final msg = r == 0 ? null : err.toDartString();
    calloc.free(err);
    _audioOn = r == 0;
    return msg;
  }

  /// [startAudio] on a background isolate (opening a device can take tens of milliseconds), after any device
  /// choice still on its way ([configureAudio]); the engine's device lock keeps the two apart.
  Future<String?> startAudioOffThread() {
    if (_disposed) return Future.value('The sound engine is closed');
    _pendingNativeOps++;
    final done = Completer<String?>();
    final address = _handle.address;
    _audioQueue = _audioQueue.then((_) async {
      try {
        if (_audioOn && _deviceRunning()) return done.complete(null);
        final msg = await _startAudioOffThread(address);
        _audioOn = msg == null;
        done.complete(msg);
      } catch (error, stack) {
        done.completeError(error, stack);
      } finally {
        _pendingNativeOps--;
        if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
      }
    });
    return done.future;
  }

  /// Closes the device. Always asks the native side (a no-op when closed), so a device reopened behind a stale
  /// [audioOn] still closes.
  void stopAudio() {
    if (_nativeDestroyed) return;
    _b.audioStop(_handle);
    _audioOn = false;
  }

  bool get audioOn => _audioOn;

  /// The native engine's address for a quick call on this isolate (API 18 meters, statuses), or null once disposed.
  int? get nativeAddress => _disposed || _nativeDestroyed ? null : _handle.address;

  /// Runs [op] (usually an [Isolate.run]) with the native engine's address, keeping the engine alive until it ends
  /// (the API 18 calls in audio_engine.dart). Null when the engine is already disposed.
  Future<T?> withNative<T>(Future<T> Function(int address) op) async {
    if (_disposed) return null;
    _pendingNativeOps++;
    try {
      return await op(_handle.address);
    } finally {
      _pendingNativeOps--;
      if (_destroyRequested && _pendingNativeOps == 0) _destroyNative();
    }
  }

  /// `caw_asset_tempo` (C API 32) on a worker isolate: the file's tempo from its onsets, as the engine's JSON
  /// (`{"ok", "error", "bpm" (null when unsure), "confidence", "onsets", "candidates"}`); null once disposed. Matches
  /// `AssetTempoCall` (`lib/model/audio_analysis.dart`).
  Future<Map<String, dynamic>?> assetTempo(String path,
          {double startSeconds = 0, double endSeconds = 0, double minBpm = 70, double maxBpm = 180}) =>
      withNative((a) => _assetAnalysis(a, path, false, jsonEncode({
            'min_bpm': minBpm, 'max_bpm': maxBpm, 'start_seconds': startSeconds, 'end_seconds': endSeconds,
          })));

  /// `caw_asset_slices` (C API 32) on a worker isolate: the transients in [startSeconds]..[endSeconds] (0: the
  /// file's end), as the engine's JSON (`{"ok", "error", "seconds", "slices": [{"seconds", "frame", "strength"}]}`);
  /// null once disposed. Matches `AssetSlicesCall`.
  Future<Map<String, dynamic>?> assetSlices(String path,
          {double sensitivity = 0.5, double startSeconds = 0, double endSeconds = 0, int maxSlices = 64,
          double minGapSeconds = 0.05}) =>
      withNative((a) => _assetAnalysis(a, path, true, jsonEncode({
            'sensitivity': sensitivity, 'start_seconds': startSeconds, 'end_seconds': endSeconds,
            'max_slices': maxSlices, 'min_gap_seconds': minGapSeconds,
          })));

  /// Makes this the engine whose loaded C++ components every export, stem, freeze, bounce and AI render borrows (API
  /// 58), under the trust the user gave each: those renders' own engines are made from the project JSON alone and
  /// would otherwise miss them. [allowed] gives, at each submit, the ids the app counts as loaded and trusted for the
  /// render's sources (NativeEngineWorkPool.lendingFor's, else null: the open project's; never a Blocked one); the engine lends only those, and only the ones the render's project names. The
  /// app's live engine calls it once (AppState.engine); [dispose] ends it.
  void lendComponentsToRenders({required Set<String> Function(Map<String, String>? sources) allowed}) {
    if (!_disposed) NativeEngineWorkPool.lendFrom(_handle, allowed: allowed);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    NativeEngineWorkPool.stopLending(_handle);
    stopAudio();
    _destroyRequested = true;
    if (_pendingNativeOps == 0) _destroyNative();
  }

  void _destroyNative() {
    if (_nativeDestroyed) return;
    _nativeDestroyed = true;
    _idlePump?.close();  // no idle call is pending: it is one of the native ops this waited for
    _idlePump = null;
    _b.destroy(_handle);
    calloc.free(_meters);
    calloc.free(_position);
    calloc.free(_layer);
    calloc.free(_layerSides);
    calloc.free(_layers);
    calloc.free(_scope);
    calloc.free(_display);
    final displayLayer = _displayLayer;
    if (displayLayer != null) calloc.free(displayLayer);
    final modOut = _modOut;
    if (modOut != null) calloc.free(modOut);
  }

  /// Turns a MIDI file (.mid or MIDI 2.0 Clip) into pattern module text; throws a [FormatException] if it can't.
  static String patternFromMidi(Uint8List bytes) {
    final b = Bindings.instance;
    final data = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    final r = b.patternFromMidi(data, bytes.length);
    calloc.free(data);
    final j = jsonDecode(r.toDartString()) as Map<String, dynamic>;
    b.free(r);
    if (j['ok'] != true) throw FormatException((j['error'] as String?) ?? 'not a MIDI file');
    return j['pattern'] as String;
  }

  /// Writes pattern module text to [path] as a .mid ([clip] false) or a MIDI 2.0 Clip File; returns an error or null.
  static String? exportPattern(String source, String path, {double bpm = 120, int beatsPerBar = 4, bool clip = false}) {
    final b = Bindings.instance;
    final src = source.toNativeUtf8(), out = path.toNativeUtf8();
    final err = calloc<Uint8>(512).cast<Utf8>();
    final rc = b.patternExport(src, bpm, beatsPerBar, clip ? 1 : 0, out, err, 512);
    final msg = rc == 0 ? null : err.toDartString();
    calloc.free(src);
    calloc.free(out);
    calloc.free(err);
    return msg;
  }
}

/// A running export. Poll [progress] (0..1); [cancel] stops the native job.
class RenderJob {
  RenderJob._(this._job) : result = _job.result;

  final NativeEngineJob _job;
  final Future<String?> result;

  double get progress => _job.progress;
  void cancel() => _job.cancel();

  static RenderJob start(RenderRequest req) {
    final job = NativeEngineWorkPool.shared.submitRender(
      projectJson: req.projectJson,
      kind: req.kind.index,
      outPath: req.outPath,
      sampleRate: req.sampleRate,
      float32: req.float32,
      seconds: req.seconds,
      frames: req.frames,
      target: req.target,
      param: req.param,
    );
    return RenderJob._(job);
  }
}

// Isolate.run sends its closure's whole captured context to the new isolate. These top-level
// helpers keep that context to sendable values only (the Engine method's Completer is not).
Future<String> _loadComponentOffThread(
        int engineAddress, String artifactPath, String componentId, int trust, bool reload, String? graceSha256) =>
    Isolate.run(() {
      final bindings = Bindings.instance;
      final engine = Pointer<Void>.fromAddress(engineAddress);
      final path = artifactPath.toNativeUtf8();
      final id = componentId.toNativeUtf8();
      try {
        final result = reload
            ? bindings.reloadComponent(engine, path, id, trust)
            : graceSha256 != null
                ? _loadWithLegacyGrace(bindings, engine, path, id, trust, graceSha256)
                : bindings.loadComponent(engine, path, id, trust);
        if (result == nullptr) throw StateError('native component loader returned no result');
        try {
          return result.toDartString();
        } finally {
          bindings.free(result);
        }
      } finally {
        calloc.free(path);
        calloc.free(id);
      }
    });

Future<String> _loadPluginOffThread(int engineAddress, String path, int trust, int format, String? sha256) =>
    Isolate.run(() => _pluginJson((b, p) {
          final engine = Pointer<Void>.fromAddress(engineAddress);
          if (sha256 == null || sha256.isEmpty) return b.loadPlugin(engine, p, trust, format);
          return _withUtf8(sha256, (h) => b.loadPluginExpect(engine, p, trust, format, h));
        }, path));

/// One helper isolate that runs caw_engine_plugin_idle for [Engine.pluginIdle], so the pump spawns nothing per tick.
/// Calls are one at a time (Engine's native queue), answered in order.
class _IdlePump {
  _IdlePump() {
    _replies.listen((m) {
      if (m is SendPort) {
        _send.complete(m);
      } else if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete(m is int ? m : -1);
      }
    });
    _isolate = Isolate.spawn(_idleMain, _replies.sendPort);
  }

  final _replies = ReceivePort();
  final _send = Completer<SendPort>();
  final _waiting = <Completer<int>>[];
  late final Future<Isolate> _isolate;

  Future<int> call(int engineAddress) async {
    final done = Completer<int>();
    _waiting.add(done);
    (await _send.future).send(engineAddress);
    return done.future;
  }

  void close() {
    _replies.close();
    _isolate.then((i) => i.kill(priority: Isolate.immediate), onError: (Object _) {});
  }
}

void _idleMain(SendPort replies) {
  final inbox = ReceivePort();
  replies.send(inbox.sendPort);
  inbox.listen((address) {
    int changed;
    try {
      changed = Bindings.instance.pluginIdle(Pointer<Void>.fromAddress(address as int));
    } catch (_) {
      changed = -1;
    }
    replies.send(changed);
  });
}

// A plug-in call that takes a path and answers JSON (freed here).
String _pluginJson(Pointer<Utf8> Function(Bindings b, Pointer<Utf8> path) call, String path) {
  final b = Bindings.instance;
  final r = _withUtf8(path, (p) => call(b, p));
  if (r == nullptr) throw StateError('the plug-in call returned no result');
  try {
    return r.toDartString();
  } finally {
    b.free(r);
  }
}

// The one place that asks the engine for legacy grace. [sha256] is the file's hash as the user trusted it; the
// engine checks the file itself, and (from its security fix) is to take this hash too and refuse grace on a
// mismatch: the call changes here only.
Pointer<Utf8> _loadWithLegacyGrace(
        Bindings b, Pointer<Void> engine, Pointer<Utf8> path, Pointer<Utf8> id, int trust, String sha256) =>
    _withUtf8(sha256, (hash) => b.loadComponentEx(engine, path, id, trust, cawLoadLegacyGrace, hash));

T _withUtf8<T>(String s, T Function(Pointer<Utf8>) use) {
  final p = s.toNativeUtf8();
  try {
    return use(p);
  } finally {
    calloc.free(p);
  }
}

/// The pre-load scan of a file as the engine's loader would see it, nothing loaded (no engine needed), on a
/// background isolate. Needs the engine library (API 37).
Future<ComponentScan> scanComponentFile(String artifactPath, {String? expectedComponentId, String? legacyGraceSha256}) =>
    Isolate.run(() {
      final b = Bindings.instance;
      final path = artifactPath.toNativeUtf8();
      final id = expectedComponentId?.toNativeUtf8() ?? nullptr;
      try {
        final r = b.scanComponent(nullptr, path, id, legacyGraceSha256 != null ? cawLoadLegacyGrace : 0);
        if (r == nullptr) return const ComponentScan(ok: false, error: 'the scan returned no result');
        try {
          return ComponentScan.fromJsonText(r.toDartString());
        } finally {
          b.free(r);
        }
      } finally {
        calloc.free(path);
        if (id != nullptr) calloc.free(id);
      }
    });

Future<int> _createOffThread(int rate, int apiVersion) => Isolate.run(() {
      final b = Bindings.instance;
      if (b.apiVersion() != apiVersion) {
        throw StateError('engine library is API ${b.apiVersion()}, the app needs $apiVersion');
      }
      final h = b.create(rate);
      if (h == nullptr) throw StateError('could not create the engine');
      return h.address;
    });

Future<String?> _startAudioOffThread(int engineAddress) => Isolate.run(() {
      final b = Bindings.instance;
      final err = calloc<Uint8>(256).cast<Utf8>();
      try {
        final r = b.audioStart(Pointer<Void>.fromAddress(engineAddress), err, 256);
        return r == 0 ? null : err.toDartString();
      } finally {
        calloc.free(err);
      }
    });

Future<bool> _withholdComponentOffThread(int engineAddress, String componentId) => Isolate.run(() {
      final bindings = Bindings.instance;
      final engine = Pointer<Void>.fromAddress(engineAddress);
      final id = componentId.toNativeUtf8();
      try {
        return bindings.withholdComponent(engine, id) == 1;
      } finally {
        calloc.free(id);
      }
    });

Future<bool> _unloadComponentOffThread(int engineAddress, String componentId) => Isolate.run(() {
      final bindings = Bindings.instance;
      final engine = Pointer<Void>.fromAddress(engineAddress);
      final id = componentId.toNativeUtf8();
      try {
        return bindings.unloadComponent(engine, id) == 1;
      } finally {
        calloc.free(id);
      }
    });

Future<bool> _setComponentStateOffThread(int engineAddress, String layerId, int index, Uint8List bytes, int version) =>
    Isolate.run(() {
      final bindings = Bindings.instance;
      final layer = layerId.toNativeUtf8();
      final data = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
      try {
        data.asTypedList(bytes.length).setAll(0, bytes);
        return bindings.setComponentState(Pointer<Void>.fromAddress(engineAddress), layer, index, data, bytes.length, version) == 1;
      } finally {
        calloc.free(layer);
        calloc.free(data);
      }
    });

Future<String> _componentsOffThread(int engineAddress) => Isolate.run(() {
      final bindings = Bindings.instance;
      final result = bindings.components(Pointer<Void>.fromAddress(engineAddress));
      if (result == nullptr) throw StateError('native component listing returned no result');
      try {
        return result.toDartString();
      } finally {
        bindings.free(result);
      }
    });

Future<int> _configureAudioOffThread(int engineAddress, String deviceId, String device, int periodFrames, bool exclusive) =>
    Isolate.run(() {
      final b = Bindings.instance;
      final id = deviceId.toNativeUtf8(), name = device.toNativeUtf8();
      try {
        return b.audioConfigure(Pointer<Void>.fromAddress(engineAddress), id, name, periodFrames, exclusive ? 1 : 0);
      } finally {
        calloc.free(id);
        calloc.free(name);
      }
    });

// Top-level, so the isolate's closure carries only sendable values.
Future<Map<String, dynamic>> _assetAnalysis(int address, String path, bool slices, String options) =>
    Isolate.run(() {
      final b = AudioBindings.instance;
      final p = path.toNativeUtf8();
      final o = options.toNativeUtf8();
      try {
        final e = Pointer<Void>.fromAddress(address);
        final text = b.take(slices ? b.assetSlices(e, p, o) : b.assetTempo(e, p, o));
        final j = jsonDecode(text);
        return j is Map<String, dynamic> ? j : <String, dynamic>{'ok': false, 'error': 'bad answer'};
      } catch (_) {
        return <String, dynamic>{'ok': false, 'error': 'bad answer'};
      } finally {
        calloc.free(p);
        calloc.free(o);
      }
    });

/// caw_engine_play_ahead_intent's intents, in CAW_AHEAD_RELEASE, _HOLD, _EDIT order.
enum AheadIntent { release, hold, edit }

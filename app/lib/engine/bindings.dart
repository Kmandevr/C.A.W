// Raw dart:ffi bindings to the engine's C API (engine/include/caw.h; its version is cawApiVersion below).
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

const int cawApiVersion = 61;  // must equal CAW_API_VERSION in engine/include/caw.h (checked by scripts/number-lists.js and a test)

/// caw_engine_load_component_ex and caw_engine_scan_component flags (caw.h, API 37).
const int cawLoadLegacyGrace = 1;
const int cawScanPlugin = 2;

/// The plug-in format flag of caw_engine_scan_plugin and caw_engine_load_plugin (API 57): CAW_SCAN_CLAP (the .clap
/// file), CAW_SCAN_VST3 (the .vst3 bundle folder) or CAW_SCAN_LV2 (the .lv2 bundle folder, API 61).
const int cawScanClap = 2;
const int cawScanVst3 = 4;
const int cawScanLv2 = 8;

/// The load error code of a component the pre-load scan blocked (CAW_LOAD_ERROR_SCAN_BLOCKED).
const int cawLoadErrorScanBlocked = 11;

/// CawNoteFxStats (API 22, #127): a layer's per-note FX slots.
final class CawNoteFxStatsStruct extends Struct {
  @Uint32()
  external int structSize;
  @Uint32()
  external int voices;
  @Uint32()
  external int budget;
  @Uint32()
  external int active;
  @Uint32()
  external int activeMask;
  @Uint32()
  external int overflowing;
  @Uint32()
  external int overflowed;
  @Uint32()
  external int stolen;
}

/// CawTempoPoint (API 31, #207): a tempo map point (beats, BPM, ramp from the point before).
final class CawTempoPointStruct extends Struct {
  @Double()
  external double beat;
  @Double()
  external double bpm;
  @Int32()
  external int ramp;
}

/// CawTimeSig (API 31): a time signature from a beat on a bar line.
final class CawTimeSigStruct extends Struct {
  @Double()
  external double beat;
  @Int32()
  external int num;
  @Int32()
  external int den;
}

/// CawPosition (API 31): where the transport is in samples, beats, seconds and bars.
/// One timed outbound MIDI message (caw.h CawMidiOutEvent, API 47): 16 bytes.
final class CawMidiOutEventStruct extends Struct {
  @Int64()
  external int timeNs;
  @Uint8()
  external int port;
  @Uint8()
  external int size;
  @Array(3)
  external Array<Uint8> data;
  @Array(3)
  external Array<Uint8> reserved;
}

final class CawPositionStruct extends Struct {
  @Uint32()
  external int structSize;
  @Int32()
  external int playing;
  @Int64()
  external int frame;
  @Double()
  external double beat;
  @Double()
  external double seconds;
  @Double()
  external double bpm;
  @Int64()
  external int bar;
  @Double()
  external double beatInBar;
  @Int32()
  external int num;
  @Int32()
  external int den;
}

/// CawSlotMeter (API 39): an effect slot's output peaks and clip flag, as caw_engine_component_meter fills them.
final class CawSlotMeterStruct extends Struct {
  @Float()
  external double peakL;
  @Float()
  external double peakR;
  @Int32()
  external int clipped;
}

/// CawSlotCost (API 44): an effect slot's CPU share, latency now and armed flag, as caw_engine_component_cost fills
/// them. Versioned: the caller sets [structSize] (fields are only ever appended).
final class CawSlotCostStruct extends Struct {
  @Uint32()
  external int structSize;
  @Float()
  external double cpuShare;
  @Uint32()
  external int latencyFrames;
  @Float()
  external double latencyMs;
  @Int32()
  external int armed;
}

/// CawAheadStats (API 49): play-ahead's counters, as caw_engine_play_ahead_stats fills them.
final class CawAheadStatsStruct extends Struct {
  @Int32()
  external int tracks;
  @Uint64()
  external int underruns;
  @Uint64()
  external int drops;
  @Uint64()
  external int workNs;
  @Uint64()
  external int workFrames;
}

/// CawAheadMemory (API 54): play-ahead's memory budget and what its rings hold, as caw_engine_play_ahead_memory fills it.
final class CawAheadMemoryStruct extends Struct {
  @Uint64()
  external int budgetBytes;
  @Uint64()
  external int historyFrames;
  @Uint64()
  external int ringBytes;
  @Uint64()
  external int usedBytes;
}

/// CawLayerMeterStereo (API 25): one layer's meter with each side's peak, as caw_engine_layer_meters fills them.
final class CawLayerMeterStereoStruct extends Struct {
  @Float()
  external double peak;
  @Float()
  external double peakL;
  @Float()
  external double peakR;
  @Float()
  external double progress;
  @Int32()
  external int active;
  @Int32()
  external int overloaded;
}

/// CawStressRequest (API 29): one Benchmark run (caw_worker_pool_submit_stress).
final class CawStressRequestStruct extends Struct {
  @Uint32()
  external int structSize;
  external Pointer<Utf8> scenario;
  @Int32()
  external int kind;
  @Int32()
  external int mode;
  @Double()
  external double seconds;
  @Int32()
  external int frames;
  @Int32()
  external int threads;
  @Int32()
  external int quality;
  external Pointer<Utf8> workDir;
  @Int32()
  external int playAhead;  // API 49
  @Int32()
  external int aheadScript;  // API 53
  @Int32()
  external int reserved;  // API 53: 0 (the struct grows past API 49-52's, whose padding held ahead_script's place)
}

/// CawComponentBenchRequest (API 30, #197): one plug-in benchmark (caw_worker_pool_submit_component_bench).
final class CawComponentBenchRequestStruct extends Struct {
  @Uint32()
  external int structSize;
  external Pointer<Utf8> componentId;
  external Pointer<Utf8> library;
  @Int32()
  external int trustLevel;
  @Double()
  external double seconds;
}

/// CawStressProgress (API 29): what a Benchmark run shows while it goes.
final class CawStressProgressStruct extends Struct {
  @Uint32()
  external int structSize;
  @Int32()
  external int permille;
  @Int32()
  external int step;
  @Int32()
  external int count;
  @Int32()
  external int held;
  @Float()
  external double load;
  @Int64()
  external int callbacks;
  @Int64()
  external int overBudget;
}

final class CawMetersStruct extends Struct {
  @Float()
  external double cpu;
  @Float()
  external double peakL;
  @Float()
  external double peakR;
  @Int32()
  external int playing;
  @Int32()
  external int overloaded;
  @Int64()
  external int position;
  @Int64()
  external int loopLength;
}

final class CawLayerMeterStruct extends Struct {
  @Float()
  external double peak;
  @Float()
  external double progress;
  @Int32()
  external int active;
  @Int32()
  external int overloaded;
}

final class CawHardwareProfileStruct extends Struct {
  @Uint16()
  external int logicalCores;
  @Uint32()
  external int memoryBudgetMiB;
  @Int32()
  external int supportsSimd;
  @Int32()
  external int supportsGpuCompute;
}

final class CawExecutionRequestStruct extends Struct {
  @Int32()
  external int workload;
  @Int32()
  external int pressure;
  @Int32()
  external int foregroundBusy;
  @Int32()
  external int allowGpu;
}

final class CawExecutionPlanStruct extends Struct {
  @Uint16()
  external int workerThreads;
  @Uint16()
  external int maxConcurrentJobs;
  @Uint32()
  external int preferredBatchFrames;
  @Int32()
  external int latencySensitive;
  @Int32()
  external int useSimd;
  @Int32()
  external int allowGpu;
  @Int32()
  external int yieldToForeground;
}

final class CawJobStatusStruct extends Struct {
  @Uint32()
  external int structSize;
  @Int32()
  external int state;
  @Int32()
  external int progress;
  @Int32()
  external int resultCode;
}

final class CawRenderOptionsStruct extends Struct {
  @Int32()
  external int kind;
  @Int32()
  external int sampleRate;
  @Int32()
  external int float32;
  @Int32()
  external int frames;
  @Double()
  external double seconds;
  external Pointer<Utf8> target;
  external Pointer<Utf8> param;
}

/// The engine library's file name on each platform. CAW_LIB overrides it (tests on a desktop build).
String engineLibraryPath() {
  final override = Platform.environment['CAW_LIB'];
  if (override != null && override.isNotEmpty) return override;
  if (Platform.isWindows) return 'caw.dll';
  if (Platform.isMacOS || Platform.isIOS) return 'libcaw.dylib';
  return 'libcaw.so';
}

class Bindings {
  Bindings._(DynamicLibrary lib)
      : _lib = lib,
        apiVersion = lib.lookupFunction<Int32 Function(), int Function()>('caw_api_version'),
        free = lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>('caw_free'),
        create = lib.lookupFunction<Pointer<Void> Function(Int32), Pointer<Void> Function(int)>('caw_engine_create'),
        destroy = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('caw_engine_destroy'),
        setProject = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)>('caw_engine_set_project'),
        loadComponent = lib.lookupFunction<
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Int32),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int)>('caw_engine_load_component'),
        reloadComponent = lib.lookupFunction<
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Int32),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int)>('caw_engine_reload_component'),
        loadComponentEx = lib.lookupFunction<
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Int32, Uint32, Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int, int, Pointer<Utf8>)>(
            'caw_engine_load_component_ex'),
        scanComponent = lib.lookupFunction<
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Uint32),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int)>('caw_engine_scan_component'),
        unloadComponent = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Utf8>),
            int Function(Pointer<Void>, Pointer<Utf8>)>('caw_engine_unload_component'),
        // API 57: third-party CLAP and VST3 plug-ins, under the user's explicit trust (caw.h).
        scanPlugin = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Uint32),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, int)>('caw_engine_scan_plugin'),
        loadPlugin = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Int32, Uint32),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, int, int)>('caw_engine_load_plugin'),
        unloadPlugin = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)>('caw_engine_unload_plugin'),
        pluginIdle = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'caw_engine_plugin_idle'),
        // API 59: a plug-in load for the exact file (its scan's SHA-256) the user's choice was made on.
        loadPluginExpect = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Int32, Uint32, Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, int, int, Pointer<Utf8>)>('caw_engine_load_plugin_expect'),
        // API 58: the user withdrew a loaded component; the engine lends it to no render again.
        withholdComponent = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Utf8>),
            int Function(Pointer<Void>, Pointer<Utf8>)>('caw_engine_withhold_component'),
        components = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>), Pointer<Utf8> Function(Pointer<Void>)>(
            'caw_engine_components'),
        setComponentParam = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Pointer<Utf8>, Double),
            int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Utf8>, double)>('caw_engine_set_component_param'),
        setShedding = lib.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>(
            'caw_engine_set_shedding'),
        setPlayAhead = lib.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>(
            'caw_engine_set_play_ahead'),
        playAheadIntent = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, int)>('caw_engine_play_ahead_intent'),
        playAheadDeviceIntent = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, int, int)>('caw_engine_play_ahead_device_intent'),
        playAheadStats = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<CawAheadStatsStruct>),
            int Function(Pointer<Void>, Pointer<CawAheadStatsStruct>)>('caw_engine_play_ahead_stats'),
        setPlayAheadMemory = lib.lookupFunction<Void Function(Pointer<Void>, Uint32), void Function(Pointer<Void>, int)>(
            'caw_engine_set_play_ahead_memory'),
        playAheadMemory = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<CawAheadMemoryStruct>),
            int Function(Pointer<Void>, Pointer<CawAheadMemoryStruct>)>('caw_engine_play_ahead_memory'),
        setSend = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Double, Int32, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, int, double, int, int)>('caw_engine_set_send'),
        setComponentBypass = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, int, int)>('caw_engine_set_component_bypass'),
        componentStates = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)>('caw_engine_component_states'),
        setComponentState = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Pointer<Uint8>, Int32, Uint32),
            int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Uint8>, int, int)>('caw_engine_set_component_state'),
        componentDisplay = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Pointer<Float>, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Float>, int)>('caw_engine_component_display'),
        setComponentAutoGain = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, int, int)>('caw_engine_set_component_auto_gain'),
        componentAutoGain = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Pointer<Float>),
            int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Float>)>('caw_engine_component_auto_gain'),
        componentMeter = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Pointer<CawSlotMeterStruct>),
            int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<CawSlotMeterStruct>)>('caw_engine_component_meter'),
        componentCost = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Uint32, Pointer<CawSlotCostStruct>),
            int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<CawSlotCostStruct>)>('caw_engine_component_cost'),
        setLayerMix = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<Utf8>, Double, Double, Int32, Int32),
            void Function(Pointer<Void>, Pointer<Utf8>, double, double, int, int)>('caw_engine_set_layer_mix'),
        setMaster = lib.lookupFunction<Int32 Function(Pointer<Void>, Double),
            int Function(Pointer<Void>, double)>('caw_engine_set_master'),
        setVca = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Double, Int32, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, double, int, int)>('caw_engine_set_vca'),
        noteOn = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Double, Double),
            int Function(Pointer<Void>, Pointer<Utf8>, int, double, double)>('caw_engine_note_on'),
        notePitch = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32, Double),
            int Function(Pointer<Void>, int, double)>('caw_engine_note_pitch'),
        noteOff = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>(
            'caw_engine_note_off'),
        notesOff = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('caw_engine_notes_off'),
        play = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('caw_engine_play'),
        playAt = lib.lookupFunction<Int32 Function(Pointer<Void>, Double), int Function(Pointer<Void>, double)>(
            'caw_engine_play_at'),
        playAtTime = lib.lookupFunction<Int32 Function(Pointer<Void>, Double, Int64), int Function(Pointer<Void>, double, int)>(
            'caw_engine_play_at_time'),
        playAtTimeLate = lib.lookupFunction<Int64 Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'caw_engine_play_at_time_late'),
        playCountIn = lib.lookupFunction<Int32 Function(Pointer<Void>, Double, Int32), int Function(Pointer<Void>, double, int)>(
            'caw_engine_play_count_in'),
        setMetronome = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>(
            'caw_engine_set_metronome'),
        releaseTouches = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'caw_engine_release_touches'),
        migrateInstrument = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
            'caw_migrate_instrument'),
        migrateComponent = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
            'caw_migrate_component'),
        drumsInfo = lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('caw_drums_info'),
        drumsRandomize = lib.lookupFunction<Pointer<Utf8> Function(Int32, Uint32, Double, Int32, Pointer<Utf8>),
            Pointer<Utf8> Function(int, int, double, int, Pointer<Utf8>)>('caw_drums_randomize'),
        drumsExplode = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
            'caw_drums_explode'),
        drumsKitBuild = lib.lookupFunction<Pointer<Utf8> Function(Int32, Int32, Uint32, Int32, Int32),
            Pointer<Utf8> Function(int, int, int, int, int)>('caw_drums_kit_build'),
        drumsKitTool = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
            'caw_drums_kit_tool'),
        setQuality = lib.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>(
            'caw_engine_set_quality'),
        audioSetBufferMode = lib.lookupFunction<Void Function(Pointer<Void>, Int32, Int32),
            void Function(Pointer<Void>, int, int)>('caw_audio_set_buffer_mode'),
        audioBufferFrames = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'caw_audio_buffer_frames'),
        audioSetBackground = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>(
            'caw_audio_set_background'),
        audioTuneBuffer = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>(
            'caw_audio_tune_buffer'),
        audioSetThermal = lib.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>(
            'caw_audio_set_thermal'),
        stop = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('caw_engine_stop'),
        pause = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('caw_engine_pause'),
        resume = lib.lookupFunction<Int32 Function(Pointer<Void>, Double), int Function(Pointer<Void>, double)>(
            'caw_engine_resume'),
        paused = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('caw_engine_paused'),
        clearOverload = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'caw_engine_clear_overload'),
        meters = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<CawMetersStruct>),
            void Function(Pointer<Void>, Pointer<CawMetersStruct>)>('caw_engine_meters'),
        layerMeter = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32, Pointer<CawLayerMeterStruct>),
            int Function(Pointer<Void>, int, Pointer<CawLayerMeterStruct>)>('caw_engine_layer_meter'),
        layerMeterStereo = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Pointer<CawLayerMeterStruct>, Pointer<Float>, Pointer<Float>),
            int Function(Pointer<Void>, int, Pointer<CawLayerMeterStruct>, Pointer<Float>, Pointer<Float>)>(
            'caw_engine_layer_meter_stereo'),
        layerMeters = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<CawLayerMeterStereoStruct>, Int32),
            int Function(Pointer<Void>, Pointer<CawLayerMeterStereoStruct>, int)>('caw_engine_layer_meters'),
        scope = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32, Pointer<Float>, Int32),
            int Function(Pointer<Void>, int, Pointer<Float>, int)>('caw_engine_scope'),
        process = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<Float>, Pointer<Float>, Int32),
            void Function(Pointer<Void>, Pointer<Float>, Pointer<Float>, int)>('caw_engine_process'),
        audioStart = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, int)>('caw_audio_start'),
        audioStop = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('caw_audio_stop'),
        render = lib.lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<CawRenderOptionsStruct>, Pointer<Utf8>, Pointer<Int32>,
                Pointer<Int32>, Pointer<Utf8>, Int32),
            int Function(Pointer<Utf8>, Pointer<CawRenderOptionsStruct>, Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>,
                Pointer<Utf8>, int)>('caw_render'),
        patternFromMidi = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Uint8>, Int32),
            Pointer<Utf8> Function(Pointer<Uint8>, int)>('caw_pattern_from_midi'),
        patternExport = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Double, Int32, Int32, Pointer<Utf8>, Pointer<Utf8>, Int32),
            int Function(Pointer<Utf8>, double, int, int, Pointer<Utf8>, Pointer<Utf8>, int)>('caw_pattern_export'),
        hardwareProfileDetect = lib.lookupFunction<
            Int32 Function(Pointer<CawHardwareProfileStruct>),
            int Function(Pointer<CawHardwareProfileStruct>)>('caw_hardware_profile_detect'),
        executionPlan = lib.lookupFunction<
            Int32 Function(Pointer<CawHardwareProfileStruct>, Pointer<CawExecutionRequestStruct>,
                Pointer<CawExecutionPlanStruct>),
            int Function(Pointer<CawHardwareProfileStruct>, Pointer<CawExecutionRequestStruct>,
                Pointer<CawExecutionPlanStruct>)>('caw_execution_plan'),
        workerPoolCreate = lib.lookupFunction<Pointer<Void> Function(Uint32), Pointer<Void> Function(int)>(
            'caw_worker_pool_create'),
        workerPoolDestroy = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
            'caw_worker_pool_destroy'),
        workerPoolApply = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<CawExecutionRequestStruct>, Pointer<CawExecutionPlanStruct>),
            int Function(Pointer<Void>, Pointer<CawExecutionRequestStruct>, Pointer<CawExecutionPlanStruct>)>(
            'caw_worker_pool_apply'),
        workerPoolSubmitProject = lib.lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>, Int32),
            Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>, int)>('caw_worker_pool_submit_project'),
        // API 58: with the live engine and the ids it may lend (the render borrows those its project names; nullptr:
        // built-ins only).
        workerPoolSubmitRender = lib.lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Utf8>>, Int32, Pointer<Utf8>,
                Pointer<CawRenderOptionsStruct>, Pointer<Utf8>, Int32),
            Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Utf8>>, int, Pointer<Utf8>,
                Pointer<CawRenderOptionsStruct>, Pointer<Utf8>, int)>('caw_worker_pool_submit_render_with_engine'),
        jobWait = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint32), int Function(Pointer<Void>, int)>(
            'caw_job_wait'),
        jobGetStatus = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<CawJobStatusStruct>),
            int Function(Pointer<Void>, Pointer<CawJobStatusStruct>)>('caw_job_get_status'),
        jobResult = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>), Pointer<Utf8> Function(Pointer<Void>)>(
            'caw_job_result'),
        jobError = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>), Pointer<Utf8> Function(Pointer<Void>)>(
            'caw_job_error'),
        jobCancel = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('caw_job_cancel'),
        jobRelease = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('caw_job_release'),
        workerPoolWaitIdle = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
            'caw_worker_pool_wait_idle'),
        // API 10: the audio device's choice and state, the click's sound and a test tone.
        audioDevices = lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('caw_audio_devices'),
        audioConfigure = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Int32, Int32),
            int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int, int)>('caw_audio_configure'),
        audioStatus = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>), Pointer<Utf8> Function(Pointer<Void>)>(
            'caw_audio_status'),
        // API 23: the running device's output and input latency.
        audioLatency = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>), Pointer<Utf8> Function(Pointer<Void>)>(
            'caw_audio_latency'),
        // API 24: the audio thread's core, clock and scheduling, and the mix pool (speed phase 5d).
        audioThreads = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>), Pointer<Utf8> Function(Pointer<Void>)>(
            'caw_audio_threads'),
        // API 35 (#244): the live output's mono check and safety limiter.
        setOutputSafety = lib.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>(
            'caw_engine_set_output_safety'),
        setMetronomeSound = lib.lookupFunction<Void Function(Pointer<Void>, Double, Int32),
            void Function(Pointer<Void>, double, int)>('caw_engine_set_metronome_sound'),
        testTone = lib.lookupFunction<Void Function(Pointer<Void>, Double), void Function(Pointer<Void>, double)>(
            'caw_engine_test_tone'),
        testToneSounding = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'caw_engine_test_tone_sounding'),
        // API 15: MIDI from devices, frame-accurate.
        midiClockNs = lib.lookupFunction<Int64 Function(), int Function()>('caw_midi_clock_ns'),
        midiUmp = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Uint32>, Int32, Int64),
            int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Uint32>, int, int)>('caw_engine_midi_ump'),
        midiBytes = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Uint8>, Int32, Int64),
            int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Uint8>, int, int)>('caw_engine_midi_bytes'),
        midiRelease = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<Utf8>),
            void Function(Pointer<Void>, Pointer<Utf8>)>('caw_engine_midi_release'),
        setMidiOptions = lib.lookupFunction<Void Function(Pointer<Void>, Int32, Double, Double, Double),
            void Function(Pointer<Void>, int, double, double, double)>('caw_engine_set_midi_options'),
        midiDropped = lib.lookupFunction<Int64 Function(Pointer<Void>), int Function(Pointer<Void>)>(
            'caw_engine_midi_dropped'),
        positionAt = lib.lookupFunction<Int64 Function(Pointer<Void>, Int64), int Function(Pointer<Void>, int)>(
            'caw_engine_position_at'),
        // The Build tools (#163, #164): the testing suite and the sample-pack maker; both block, so call them off
        // the UI isolate.
        componentTest = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>, Int32, Pointer<Utf8>, Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Utf8>, int, Pointer<Utf8>, Pointer<Utf8>)>('caw_component_test'),
        samplePackRender = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>, Int32, Pointer<Int32>, Pointer<Int32>),
            Pointer<Utf8> Function(Pointer<Utf8>, int, Pointer<Int32>, Pointer<Int32>)>('caw_sample_pack_render'),
        // Song renders (API 15): the mix and stems; it blocks, so it runs as a worker-pool job.
        renderSong = lib.lookupFunction<
            Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>),
            Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>)>('caw_render_song'),
        workerPoolSubmitSong = lib.lookupFunction<
            Pointer<Void> Function(
                Pointer<Void>, Pointer<Void>, Pointer<Pointer<Utf8>>, Int32, Pointer<Utf8>, Pointer<Utf8>, Int32),
            Pointer<Void> Function(
                Pointer<Void>, Pointer<Void>, Pointer<Pointer<Utf8>>, int, Pointer<Utf8>, Pointer<Utf8>, int)>(
            'caw_worker_pool_submit_song_with_engine');

  static Bindings? _instance;

  /// Loads the engine library once per isolate.
  final DynamicLibrary _lib;

  // The Benchmark (API 29, beta plan C; caw.h).
  late final Pointer<Utf8> Function() stressScenarios =
      _lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('caw_stress_scenarios');
  late final Pointer<Void> Function(Pointer<Void>, Pointer<CawStressRequestStruct>, int) workerPoolSubmitStress =
      _lib.lookupFunction<Pointer<Void> Function(Pointer<Void>, Pointer<CawStressRequestStruct>, Int32),
          Pointer<Void> Function(Pointer<Void>, Pointer<CawStressRequestStruct>, int)>('caw_worker_pool_submit_stress');
  late final int Function(Pointer<Void>, Pointer<CawStressProgressStruct>) stressProgress = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<CawStressProgressStruct>),
      int Function(Pointer<Void>, Pointer<CawStressProgressStruct>)>('caw_stress_progress');
  late final int Function(Pointer<Void>, int, Pointer<Float>, int, Pointer<Uint32>) stressHistory = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Float>, Int32, Pointer<Uint32>),
      int Function(Pointer<Void>, int, Pointer<Float>, int, Pointer<Uint32>)>('caw_stress_history');

  // The plug-in benchmark (API 30, #197; caw.h). Its job's status, cancel, wait, result and release are every job's.
  late final Pointer<Void> Function(Pointer<Void>, Pointer<CawComponentBenchRequestStruct>) workerPoolSubmitComponentBench =
      _lib.lookupFunction<Pointer<Void> Function(Pointer<Void>, Pointer<CawComponentBenchRequestStruct>),
          Pointer<Void> Function(Pointer<Void>, Pointer<CawComponentBenchRequestStruct>)>(
          'caw_worker_pool_submit_component_bench');

  // Project modulation (API 19, #161; caw.h).
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, double) setModulatorParam = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Double),
      int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, double)>('caw_engine_set_modulator_param');
  late final int Function(Pointer<Void>, Pointer<Utf8>, int) setModulatorBypass = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32), int Function(Pointer<Void>, Pointer<Utf8>, int)>(
      'caw_engine_set_modulator_bypass');
  late final int Function(Pointer<Void>, int, double) setModulationAmount = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Double), int Function(Pointer<Void>, int, double)>(
      'caw_engine_set_modulation_amount');
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Float>, int) modulatorOutputs = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Float>, Int32),
      int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Float>, int)>('caw_engine_modulator_outputs');
  late final int Function(Pointer<Void>, int, Pointer<Float>) modulationOffset = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Float>), int Function(Pointer<Void>, int, Pointer<Float>)>(
      'caw_engine_modulation_offset');

  // Per-note FX (API 22, #127; caw.h).
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<CawNoteFxStatsStruct>) noteFxStats = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<CawNoteFxStatsStruct>),
      int Function(Pointer<Void>, Pointer<Utf8>, Pointer<CawNoteFxStatsStruct>)>('caw_engine_note_fx_stats');

  // MIDI out and the MIDI clock (API 47; caw.h).
  late final int Function(Pointer<Void>, Pointer<CawMidiOutEventStruct>, int) midiOutDrain = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<CawMidiOutEventStruct>, Int32),
      int Function(Pointer<Void>, Pointer<CawMidiOutEventStruct>, int)>('caw_engine_midi_out_drain');
  late final void Function(Pointer<Void>, int) setMidiOutActive = _lib.lookupFunction<
      Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>('caw_engine_set_midi_out_active');
  late final int Function(Pointer<Void>) midiOutDropped = _lib.lookupFunction<Int64 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('caw_engine_midi_out_dropped');
  late final void Function(Pointer<Void>, int, int) setMidiOutPort = _lib.lookupFunction<
      Void Function(Pointer<Void>, Int32, Int64), void Function(Pointer<Void>, int, int)>('caw_engine_set_midi_out_port');
  late final void Function(Pointer<Void>, int) setMidiClockOut = _lib.lookupFunction<Void Function(Pointer<Void>, Int32),
      void Function(Pointer<Void>, int)>('caw_engine_set_midi_clock_out');
  late final void Function(Pointer<Void>, int) setMidiClockFollow = _lib.lookupFunction<
      Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>('caw_engine_set_midi_clock_follow');
  late final int Function(Pointer<Void>, Pointer<Uint8>, int, int) midiClockIn = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Int64),
      int Function(Pointer<Void>, Pointer<Uint8>, int, int)>('caw_engine_midi_clock_in');
  late final double Function(Pointer<Void>) midiClockInBpm = _lib.lookupFunction<Double Function(Pointer<Void>),
      double Function(Pointer<Void>)>('caw_engine_midi_clock_in_bpm');

  // The platform MIDI-out sender (API 48; caw.h): one per process, attached to one engine.
  late final int Function(Pointer<Void>) midiOutStart =
      _lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('caw_midi_out_start');
  late final void Function() midiOutStop = _lib.lookupFunction<Void Function(), void Function()>('caw_midi_out_stop');
  late final Pointer<Utf8> Function() midiOutDevices =
      _lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('caw_midi_out_devices');
  late final int Function(int, int) midiOutOpen =
      _lib.lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>('caw_midi_out_open');
  late final void Function(int) midiOutClose =
      _lib.lookupFunction<Void Function(Int32), void Function(int)>('caw_midi_out_close');
  late final int Function() midiSenderDropped =
      _lib.lookupFunction<Int64 Function(), int Function()>('caw_midi_out_dropped');

  // The tempo map and time signatures (API 31, #207; caw.h).
  late final int Function(Pointer<Void>, Pointer<CawTempoPointStruct>, int) setTempoMap = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<CawTempoPointStruct>, Int32),
      int Function(Pointer<Void>, Pointer<CawTempoPointStruct>, int)>('caw_engine_set_tempo_map');
  late final int Function(Pointer<Void>, Pointer<CawTimeSigStruct>, int) setTimeSignatures = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<CawTimeSigStruct>, Int32),
      int Function(Pointer<Void>, Pointer<CawTimeSigStruct>, int)>('caw_engine_set_time_signatures');
  late final int Function(Pointer<Void>, double, int) playCountInBars = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Double, Int32), int Function(Pointer<Void>, double, int)>('caw_engine_play_count_in_bars');
  late final int Function(Pointer<Void>, double) setBpm = _lib.lookupFunction<Int32 Function(Pointer<Void>, Double),
      int Function(Pointer<Void>, double)>('caw_engine_set_bpm');
  late final int Function(Pointer<Void>, Pointer<CawPositionStruct>) position = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<CawPositionStruct>), int Function(Pointer<Void>, Pointer<CawPositionStruct>)>(
      'caw_engine_position');
  late final int Function(Pointer<Utf8>, Pointer<CawTempoPointStruct>, int, Pointer<CawTimeSigStruct>, int, int,
      Pointer<Utf8>, Pointer<Utf8>, int) patternExportSong = _lib.lookupFunction<
      Int32 Function(Pointer<Utf8>, Pointer<CawTempoPointStruct>, Int32, Pointer<CawTimeSigStruct>, Int32, Int32,
          Pointer<Utf8>, Pointer<Utf8>, Int32),
      int Function(Pointer<Utf8>, Pointer<CawTempoPointStruct>, int, Pointer<CawTimeSigStruct>, int, int, Pointer<Utf8>,
          Pointer<Utf8>, int)>('caw_pattern_export_song');

  // API 42: the clip pitch editor's engine (Chirp; caw.h). Call these off the UI isolate (Isolate.run): they
  // allocate and work through a whole clip. The clip pitch editor uses them (lib/engine/pitch_clip_engine.dart).
  /// caw_pitch_clip_analyse(left, right or null, frames, sample_rate, options JSON or null, out clip): the notes as
  /// JSON (free with [free]); `*out` is the clip handle, or null on failure.
  late final Pointer<Utf8> Function(Pointer<Float>, Pointer<Float>, int, int, Pointer<Utf8>, Pointer<Pointer<Void>>)
      pitchClipAnalyse = _lib.lookupFunction<
          Pointer<Utf8> Function(Pointer<Float>, Pointer<Float>, Int64, Int32, Pointer<Utf8>, Pointer<Pointer<Void>>),
          Pointer<Utf8> Function(Pointer<Float>, Pointer<Float>, int, int, Pointer<Utf8>, Pointer<Pointer<Void>>)>(
          'caw_pitch_clip_analyse');
  /// caw_pitch_clip_curve(clip, midi, voicing, rms_db, max): copies up to max hops (any pointer may be null) and
  /// returns the hop count (-1: no clip).
  late final int Function(Pointer<Void>, Pointer<Float>, Pointer<Float>, Pointer<Float>, int) pitchClipCurve =
      _lib.lookupFunction<Int64 Function(Pointer<Void>, Pointer<Float>, Pointer<Float>, Pointer<Float>, Int64),
          int Function(Pointer<Void>, Pointer<Float>, Pointer<Float>, Pointer<Float>, int)>('caw_pitch_clip_curve');
  /// caw_pitch_clip_render(clip, left, right or null, frames, edits JSON or null, out_left, out_right): the result
  /// JSON (free with [free]).
  late final Pointer<Utf8> Function(
          Pointer<Void>, Pointer<Float>, Pointer<Float>, int, Pointer<Utf8>, Pointer<Float>, Pointer<Float>)
      pitchClipRender = _lib.lookupFunction<
          Pointer<Utf8> Function(
              Pointer<Void>, Pointer<Float>, Pointer<Float>, Int64, Pointer<Utf8>, Pointer<Float>, Pointer<Float>),
          Pointer<Utf8> Function(Pointer<Void>, Pointer<Float>, Pointer<Float>, int, Pointer<Utf8>, Pointer<Float>,
              Pointer<Float>)>('caw_pitch_clip_render');
  /// caw_pitch_clip_free(clip).
  late final void Function(Pointer<Void>) pitchClipFree =
      _lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('caw_pitch_clip_free');

  static Bindings get instance => _instance ??= Bindings._(DynamicLibrary.open(engineLibraryPath()));

  final int Function() apiVersion;
  final void Function(Pointer<Utf8>) free;
  final Pointer<Void> Function(int) create;
  final void Function(Pointer<Void>) destroy;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>) setProject;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int) loadComponent;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int) reloadComponent;
  /// caw_engine_load_component_ex (API 37): a load with flags ([cawLoadLegacyGrace], which needs the trusted file's
  /// SHA-256 as the last argument; the engine refuses grace when the file's hash differs).
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int, int, Pointer<Utf8>) loadComponentEx;
  /// caw_engine_scan_component (API 37): the pre-load scan as JSON, nothing loaded (the engine may be null).
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int) scanComponent;
  final int Function(Pointer<Void>, Pointer<Utf8>) unloadComponent;
  final int Function(Pointer<Void>, Pointer<Utf8>) withholdComponent;
  /// caw_engine_scan_plugin, caw_engine_load_plugin, caw_engine_unload_plugin and caw_engine_plugin_idle (API 57).
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, int) scanPlugin;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, int, int) loadPlugin;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>) unloadPlugin;
  final int Function(Pointer<Void>) pluginIdle;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, int, int, Pointer<Utf8>) loadPluginExpect;
  final Pointer<Utf8> Function(Pointer<Void>) components;
  final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Utf8>, double) setComponentParam;
  /// caw_engine_set_shedding (API 51).
  final void Function(Pointer<Void>, int) setShedding;
  /// caw_engine_set_play_ahead (API 49) and caw_engine_play_ahead_intent (API 50, CAW_AHEAD_RELEASE/HOLD/EDIT).
  final void Function(Pointer<Void>, int) setPlayAhead;
  final int Function(Pointer<Void>, Pointer<Utf8>, int) playAheadIntent;
  /// caw_engine_play_ahead_device_intent (API 52): the same for one device (its component index).
  final int Function(Pointer<Void>, Pointer<Utf8>, int, int) playAheadDeviceIntent;
  /// caw_engine_play_ahead_stats (API 49): 0 for a null engine or out.
  final int Function(Pointer<Void>, Pointer<CawAheadStatsStruct>) playAheadStats;
  /// caw_engine_set_play_ahead_memory (API 54, MiB) and caw_engine_play_ahead_memory (0 for a null engine or out).
  final void Function(Pointer<Void>, int) setPlayAheadMemory;
  final int Function(Pointer<Void>, Pointer<CawAheadMemoryStruct>) playAheadMemory;
  final int Function(Pointer<Void>, Pointer<Utf8>, int, double, int, int) setSend;
  final int Function(Pointer<Void>, Pointer<Utf8>, int, int) setComponentBypass;
  final Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>) componentStates;
  final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Uint8>, int, int) setComponentState;
  final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Float>, int) componentDisplay;
  /// caw_engine_set_component_auto_gain (API 39): a slot's loudness-matching trim on or off.
  final int Function(Pointer<Void>, Pointer<Utf8>, int, int) setComponentAutoGain;
  /// caw_engine_component_auto_gain (API 39): the trim now in dB; 1, 0 busy, -1 no such effect.
  final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Float>) componentAutoGain;
  /// caw_engine_component_meter (API 39): a slot's output peaks and clip flag, read and reset; 1, 0 busy, -1 none.
  final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<CawSlotMeterStruct>) componentMeter;
  /// caw_engine_component_cost (API 44): a slot's CPU share, latency and armed flag; 1, 0 busy, -1 none.
  final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<CawSlotCostStruct>) componentCost;
  final void Function(Pointer<Void>, Pointer<Utf8>, double, double, int, int) setLayerMix;
  final int Function(Pointer<Void>, double) setMaster; // API 40: 1 queued, 0 the queue was full
  final int Function(Pointer<Void>, Pointer<Utf8>, double, int, int) setVca; // API 47: 1 set, 0 no such VCA group
  final int Function(Pointer<Void>, Pointer<Utf8>, int, double, double) noteOn; // also -1: nothing to send
  final int Function(Pointer<Void>, int, double) notePitch;
  final int Function(Pointer<Void>, int) noteOff;
  final int Function(Pointer<Void>) notesOff;
  final int Function(Pointer<Void>) play; // API 40: 1 reached the audio thread, 0 its queue was full
  final int Function(Pointer<Void>, double) playAt;
  final int Function(Pointer<Void>, double, int) playAtTime;  // API 56
  final int Function(Pointer<Void>) playAtTimeLate;  // API 56
  final int Function(Pointer<Void>, double, int) playCountIn;
  final int Function(Pointer<Void>, int) setMetronome;
  final Pointer<Utf8> Function(Pointer<Utf8>) migrateInstrument;
  /// caw_migrate_component (API 38): an effect entry in its merged form (FX consolidation).
  final Pointer<Utf8> Function(Pointer<Utf8>) migrateComponent;
  final Pointer<Utf8> Function() drumsInfo;
  final Pointer<Utf8> Function(int, int, double, int, Pointer<Utf8>) drumsRandomize;
  final Pointer<Utf8> Function(Pointer<Utf8>) drumsExplode;
  /// caw_drums_kit_build and caw_drums_kit_tool (API 46): Rook's Synth, Produced and Acoustic kit builders.
  final Pointer<Utf8> Function(int, int, int, int, int) drumsKitBuild;
  final Pointer<Utf8> Function(Pointer<Utf8>) drumsKitTool;
  final void Function(Pointer<Void>, int) setQuality;
  final void Function(Pointer<Void>, int, int) audioSetBufferMode;
  final int Function(Pointer<Void>) audioBufferFrames;
  final int Function(Pointer<Void>, int) audioSetBackground;
  final int Function(Pointer<Void>, int) audioTuneBuffer;
  final void Function(Pointer<Void>, int) audioSetThermal;
  final int Function(Pointer<Void>) releaseTouches;
  final int Function(Pointer<Void>) stop;
  final int Function(Pointer<Void>) pause;  // API 55
  final int Function(Pointer<Void>, double) resume;
  final int Function(Pointer<Void>) paused;
  final int Function(Pointer<Void>) clearOverload;
  final void Function(Pointer<Void>, Pointer<CawMetersStruct>) meters;
  final int Function(Pointer<Void>, int, Pointer<CawLayerMeterStruct>) layerMeter;
  final int Function(Pointer<Void>, int, Pointer<CawLayerMeterStruct>, Pointer<Float>, Pointer<Float>) layerMeterStereo;
  final int Function(Pointer<Void>, Pointer<CawLayerMeterStereoStruct>, int) layerMeters;
  final int Function(Pointer<Void>, int, Pointer<Float>, int) scope;
  final void Function(Pointer<Void>, Pointer<Float>, Pointer<Float>, int) process;
  final int Function(Pointer<Void>, Pointer<Utf8>, int) audioStart;
  final void Function(Pointer<Void>) audioStop;
  final int Function(Pointer<Utf8>, Pointer<CawRenderOptionsStruct>, Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>,
      Pointer<Utf8>, int) render;
  final Pointer<Utf8> Function(Pointer<Uint8>, int) patternFromMidi;
  final int Function(Pointer<Utf8>, double, int, int, Pointer<Utf8>, Pointer<Utf8>, int) patternExport;
  final int Function(Pointer<CawHardwareProfileStruct>) hardwareProfileDetect;
  final int Function(Pointer<CawHardwareProfileStruct>, Pointer<CawExecutionRequestStruct>,
      Pointer<CawExecutionPlanStruct>) executionPlan;
  final Pointer<Void> Function(int) workerPoolCreate;
  final void Function(Pointer<Void>) workerPoolDestroy;
  final int Function(Pointer<Void>, Pointer<CawExecutionRequestStruct>, Pointer<CawExecutionPlanStruct>) workerPoolApply;
  final Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>, int) workerPoolSubmitProject;
  final Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Utf8>>, int, Pointer<Utf8>,
      Pointer<CawRenderOptionsStruct>, Pointer<Utf8>, int) workerPoolSubmitRender;
  final int Function(Pointer<Void>, int) jobWait;
  final int Function(Pointer<Void>, Pointer<CawJobStatusStruct>) jobGetStatus;
  final Pointer<Utf8> Function(Pointer<Void>) jobResult;
  final Pointer<Utf8> Function(Pointer<Void>) jobError;
  final void Function(Pointer<Void>) jobCancel;
  final void Function(Pointer<Void>) jobRelease;
  final void Function(Pointer<Void>) workerPoolWaitIdle;
  final Pointer<Utf8> Function() audioDevices;
  final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int, int) audioConfigure;
  final Pointer<Utf8> Function(Pointer<Void>) audioStatus;
  final Pointer<Utf8> Function(Pointer<Void>) audioLatency;
  final Pointer<Utf8> Function(Pointer<Void>) audioThreads;
  final void Function(Pointer<Void>, double, int) setMetronomeSound;
  final void Function(Pointer<Void>, int) setOutputSafety;
  final void Function(Pointer<Void>, double) testTone;
  final int Function(Pointer<Void>) testToneSounding;
  final int Function() midiClockNs;
  final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Uint32>, int, int) midiUmp;
  final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Uint8>, int, int) midiBytes;
  final void Function(Pointer<Void>, Pointer<Utf8>) midiRelease;
  final void Function(Pointer<Void>, int, double, double, double) setMidiOptions;
  final int Function(Pointer<Void>) midiDropped;
  final int Function(Pointer<Void>, int) positionAt;
  final Pointer<Utf8> Function(Pointer<Utf8>, int, Pointer<Utf8>, Pointer<Utf8>) componentTest;
  final Pointer<Utf8> Function(Pointer<Utf8>, int, Pointer<Int32>, Pointer<Int32>) samplePackRender;
  final Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>) renderSong;
  final Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Utf8>>, int, Pointer<Utf8>, Pointer<Utf8>, int)
      workerPoolSubmitSong;
}

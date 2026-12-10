---
title: Native module SDK
summary: C ABI host contract and C++ component SDK, validation, real-time rules, state and packaging.
updated: 2026-12-10
covers: [engine/include/caw_component.h, engine/include/caw/display.hpp, engine/include/caw/modulator.hpp, examples/cpp/modulator/, engine/include/caw/library/, engine/src/sample_pack.*, engine/plugin/clap/, engine/cmake/CAWClap.cmake, engine/plugin/vst3/, engine/cmake/CAWVst3.cmake, engine/include/caw/module.hpp, engine/include/caw/component.hpp, engine/include/caw/profile.hpp, engine/src/component_bench.*, engine/src/component_profile.*, engine/include/caw/instrument.hpp, engine/src/scan/declarations.*, engine/tests/fixtures/declared/, engine/CMakeLists.txt, engine/cmake/, examples/cpp/minimal/, examples/cpp/poly-synth/, scripts/caw-component-build.js, .github/workflows/cpp-components.yml, engine/src/module.*, engine/src/module_registry.*, engine/src/graph.*, engine/src/component_test.*, engine/src/analysis.*]
---

# Native module SDK v1

**Status [Fact, checked 2026-11-09; `engine/CMakeLists.txt` re-checked 2026-12-09 (`caw_bench`'s set_project mode and `chain_values_test.cpp` change no SDK target) and 2026-12-10 (plug-in exports: `caw_tests` takes the loader's delay fixture, and `module_registry.*`'s lend hook for hosted plug-ins changes nothing a component sees; nor do the restart fixture `caw-loader-restart.clap` and `process_gate_test.cpp` in `caw_tests`) and 2026-11-25: Rook's embedded recordings change no SDK target; 2026-11-27: MIDI out's new `caw_core` files and tests change none either, nor do play-ahead's groups and way back (2026-12-02: `src/engine_ahead_group.cpp`, `src/engine_ahead_return.cpp`, `tests/play_ahead_routed_test.cpp`, `tests/play_ahead_return_test.cpp`) or its per-device stages and history (2026-12-02: `tests/play_ahead_stages_test.cpp`, `tests/play_ahead_history_test.cpp`) and edits past the frontier (2026-12-03: `tests/play_ahead_edit_test.cpp`) and audio tracks ahead (2026-12-03: `tests/play_ahead_audio_test.cpp`), nor do the MIDI senders' (API 48: `src/midi_sender.cpp`, `platform/midi_out_*.cpp`, `winmm` on Windows) or the scheduled start's test (API 56, 2026-12-09: `tests/play_at_time_test.cpp`), nor do plug-in hosting stage C2's (2026-12-09: `tests/plugin_loader_isolated_test.cpp` in `caw_plugin_loader_tests`, and the plug-in CI job building `caw_plugin_host` with `CAW_ISOLATED_HOST`), nor does the export gap's lending (API 58, 2026-12-09: `module_registry.*`'s `lend` and `borrow`, `tests/export_components_test.cpp`), which changes no SDK target or component contract]:**
- **Interface and SDK:** the plain-C component interface v3 and the installable C++ SDK (`CAW::SDK`) exist.
- **Desktop build:** a manifest-driven CMake build, and CI for Linux, Windows and Android. The engine's link-time optimisation (`CAW_LTO`, [engine](engine.md)) is set for the engine's own targets only; a component built against `CAW::SDK` keeps its own build settings. So are the engine's fast-math subsets (`CAW_FP_FLAGS`, speed phase 2): `CAW::SDK` still gives a component the strict flags (`-ffp-contract=off -fno-fast-math -fno-trapping-math`, MSVC `/fp:precise`, clang-cl `/fp:precise /clang:-ffp-contract=off`), so the Library gives the same bits in a component everywhere. Inside the engine a component runs with subnormals flushed to zero (`Engine::process` sets it); an exported CLAP or VST3 plug-in gets the host's mode, so keep the Library's denormal guards. The shipped Windows engine is built with clang-cl since 2026-11-13 (MSVC ABI); a component's C interface does not depend on the compiler, so one built with MSVC still loads. (The engine-side consequence, Timber 1.1.2, 2026-11-20: a new path inline beside an old loop in the engine can change that loop's bits, so a built-in keeps such paths out of line; a component under the strict flags has no such effect.)
- **The engine's own files (re-checked 2026-12-10):** the serial timing ctest `caw_isolation_timing` (2026-12-10), Timber's removal, the split of `engine.cpp` into four files (2026-11-26) the test shard count `CAW_TEST_SHARDS` and the bench ctests made from `engine/bench/bench_modes.h` and the VCA groups' `src/vca.cpp` with its two tests (2026-11-27) moved, renamed and added engine-internal files only (`engine/CMakeLists.txt`); nothing of `CAW::SDK`, its headers or its build changed.
- **In-app compiler:** `engine/compiler/` is built for Android by CI, and in CI it compiles real components to arm64 libraries; its first run on a phone is still to come.
- **Loading:** explicit trust (Blocked / Trusted / Isolated, a separate host process that contains crashes but is no sandbox, in the app on Windows and Android: [engine](engine.md#isolation-ring-and-isolated-loading)), and rebuilds that switch in while playing. Since 1.0.7 every library is scanned before it is opened, and a component that uses a capability it does not declare is refused ([Declaring capabilities](#declaring-capabilities)).
- **Playback:** stereo effects with parameters, automation, bypass, state, tails and latency compensation, on tracks and the master; instruments (an event input, a stereo output) playing a track's notes, with the same (2026-11-10, #156).
- **MIDI effects** (2026-11-19, 1.1.0): a component with one event input and one event output (role `EventProcessor`, `processPorts`) runs in a track's `midiComponents` before its instrument; it writes its output events sorted by frame, each below the block's frame count, or its input passes on for that block. Keep the input's note ids for notes you only reshape and pick ids of your own (outside 1..2^31, which the Engine and the built-ins use) for notes you add ([engine](engine.md#midi-effects-110)).
- **Testing:** an offline testing suite measures an effect (levels, THD+N, impulse response, latency and tail against the declared values, null tests, parameter sweeps, CPU per block) from the C API or `caw test-component`; instruments are not covered yet.
- **CLAP and VST3 export:** a component library also builds as a `.clap` plug-in (2026-11-10) and a `.vst3` bundle (2026-11-11) for Linux and Windows hosts ("Export as a CLAP plug-in" and "Export as a VST3 plug-in" below).
- **Still to come:** the UI, process isolation, signing, components with other ports, macOS plug-in bundles and an in-app Export button.

## Writing an effect

A component is ordinary C++20 against `caw/component.hpp`. A new effect starts from the blank template (`CppComponentDoc.blankEffect`): a stereo pass-through with its `caw-component.json`. The parts:

```cpp
#include <algorithm>
#include <vector>

#include <caw/component.hpp>

namespace {
constexpr caw::PortDescriptor kPorts[] = {caw::stereoInput("in"), caw::stereoOutput("out")};

caw::ParameterDescriptor time() {                 // a knob: id, range, default, smoothing
    caw::ParameterDescriptor p;
    p.id = "time"; p.name = "Time"; p.unit = "ms";
    p.minimum = 1; p.maximum = 1000; p.defaultValue = 250;
    p.smoothingFrames = 480;                      // moves glide over 10 ms instead of clicking
    return p;
}
const caw::ParameterDescriptor kParams[] = {time()};

caw::ModuleDescriptor describe() {
    caw::ModuleDescriptor d;
    d.id = "local.my-echo"; d.name = "My echo"; d.role = caw::ModuleRole::Effect;
    d.ports = kPorts; d.portCount = 2; d.parameters = kParams; d.parameterCount = 1;
    d.tailFrames = caw::kInfiniteTail;            // it rings on after the input stops
    return d;
}
const caw::ModuleDescriptor kDescriptor = describe();

class Echo final : public caw::ModuleProcessor {
public:
    const caw::ModuleDescriptor& descriptor() const noexcept override { return kDescriptor; }
    bool activate(double rate, uint32_t) noexcept override {  // allocate here, never in process()
        rate_ = rate;
        try { line_.assign(static_cast<size_t>(rate), 0.0f); } catch (...) { return false; }
        return true;
    }
    void reset() noexcept override { std::fill(line_.begin(), line_.end(), 0.0f); }
    using caw::ModuleProcessor::process;
    bool process(const caw::AudioProcessBlock& b) noexcept override {
        for (uint32_t i = 0; i < b.frames; ++i) {
            // A parameter is per frame while it moves (samples), otherwise one value for the block.
            const double ms = b.parameters[0].samples ? b.parameters[0].samples[i] : b.parameters[0].value;
            // b.transport (null while stopped) gives tempo and the song position, for tempo-synced effects.
            const size_t delay = static_cast<size_t>(ms * rate_ / 1000.0);
            const size_t read = (pos_ + line_.size() - delay) % line_.size();
            for (uint32_t c = 0; c < 2; ++c) b.output.channels[c][i] = b.input.channels[c][i] + 0.5f * line_[read];
            line_[pos_] = 0.5f * (b.input.channels[0][i] + b.input.channels[1][i]);
            pos_ = (pos_ + 1) % line_.size();
        }
        return true;
    }
private:
    std::vector<float> line_;
    size_t pos_ = 0;
    double rate_ = 48000;
};
}  // namespace

CAW_EXPORT_COMPONENT(Echo, kDescriptor)
```

The rules that matter:
- **Allocate in `activate`, never in `process`.** No locks, file access or logging there either.
- **Declare what the host must know:**
  - `latencyFrames`, so other tracks are delayed to match;
  - `tailFrames`, so the effect rings out after Stop;
  - `maxStateBytes`, together with `saveState`/`loadState` if it keeps state beyond its parameters.
- **Make `saveState` safe while `process` runs:** the host may save a playing project.
- **Make `reset()` clear what you hold.** The host calls it so the next play starts from silence.
- **Say when you are silent, and the host stops calling you.** Override `bool quiet() const noexcept` to return true, right after a `process`, when your output from then on is silence until an event arrives or your input is not silent (an instrument with no voice sounding, an effect whose tail has died out). The host then skips you, so a silent track costs nearly nothing; your time does not move meanwhile, so restart anything timed (a control grid, an LFO you care about) at the next note, and say quiet only once nothing timed that a later note starts from is still running (the acid synth waits for its filter envelope too). `CAW_EXPORT_COMPONENT` offers it through the C interface's `caw.quiet.v1` extension (`CawQuietExtension`), and the CLAP export reports it as `CLAP_PROCESS_SLEEP`. Without it the host keeps calling you: a declared `tailFrames` alone never puts you to sleep, because you would fall asleep on a block boundary with your timed state frozen there, and playback would then depend on the device's buffer size (second audio review, 2026-11-10).
- **Use the Library for the same sound everywhere:** `caw/library/` ([below](#the-library)) and `caw/detmath.hpp` sound the same on every device (the engine checks its own built-ins against reference renders within a perceptual tolerance, [engine](engine.md)).
- **Judge your levels by an export or the meters, not only by ear:** in the app the live output passes through the master's -0.2 dBFS limiter and, unless the user turns it off, a gentler safety limiter above -4 dBFS (API 35, [engine](engine.md#playback)); exports, the component test and the plug-in benchmark have only the master's.

## Testing your effect

The testing suite renders your effect offline, with no audio device, and reports what it measured as JSON ([engine reference](engine.md#component-testing) for every key). From the command line, after building:

```
caw test-component ./build/my-echo.so --id local.my-echo --trust trusted --signal impulse --report text
caw test-component ./build/my-echo.so --id local.my-echo --trust trusted --signal sine --freq 1000 --param time=250
caw test-component ./build/my-echo.so --id local.my-echo --trust trusted --sweep time --steps 5
caw test-component ./build/my-echo-v2.so --id local.my-echo --trust trusted --compare ./build/my-echo.so --signal pink
```

A library is in-process code, so it loads only with an explicit `--trust trusted`, as in the app. Hosts call `caw_component_test(request_json, trust_level, output_dir, input_dir)` with the same request: the host gives the trust and the folders, never the request. What it catches:
- **Wrong declarations:** the measured latency against `latencyFrames` (an impulse, sweep or noise shows it), and the measured tail (until -90 dB) against `tailFrames`. A mismatch is a warning: the host compensates and rings out by what you declare.
- **Bad samples:** NaN, Inf and denormals in the raw output, clipping above 0 dBFS, and blocks where `process` returned false.
- **Sound:** peak, RMS, DC, crest factor and gain per channel; THD and THD+N for a sine; impulse-response length; frequency response from an impulse, sweep or noise; a spectrum; stereo correlation and width.
- **Changes:** a null test against another component or another build (`--compare`, aligned by declared or measured latency) or against the dry input (`--bypass`): `exact` is true only when every sample matches. A refactor that should not change the sound must null exactly.
- **Cost:** median and worst time per block, in µs and as a share of the block's real time on the machine that runs the test (a desktop CPU is not a phone's).

Run it at the block sizes and sample rates the app uses (`--block`, `--rate`); a result without `cpu` is the same byte for byte on every run, so it can be checked into a test. `--strict` exits 1 on any warning, for CI.

## Benchmark your component

The plug-in benchmark (the **Benchmark** button beside Build; hosts call `caw_worker_pool_submit_component_bench`, API 30) times your built effect or instrument offline on a worker and runs automatic checks, each pass, warn or fail with a one-line reason: allocations in `process()`, the slowdown from denormals at silence without flush-to-zero (and any subnormal output), the cost per voice (instruments), how the cost scales with the block size and the sample rate, the cost of every parameter moving, and the cost while silent (sleeping through `quiet()` passes). The measurements and thresholds are in the [engine reference](engine.md#the-plug-in-benchmark). It runs only your own builds and components you chose to trust (Trusted), checked when it lists them and again as it starts, so blocking a plug-in or forgetting its choice stops it; nothing of it leaves the device. It runs your plug-in inside C.A.W's own process: a crash in it closes the app (a C++ exception can't escape `process()`, which is `noexcept`; the SDK's export turns one into a failed block). A `process()` that doesn't return within a second (or 100 blocks' time) fails the benchmark and is left running until it returns; no other benchmark runs until then. Running it apart, in the Isolated runner, comes later (#212).

### Time sections of your component

`CAW_PROFILE_SCOPE("name")` (`caw/profile.hpp`, included by `caw/module.hpp`) times the rest of the enclosing block as a named section, and the benchmark lists each section's share of your `process()` time, its mean per call and its calls:

```cpp
void process(const caw::StereoProcessBlock& b) noexcept override {
    {
        CAW_PROFILE_SCOPE("filter");
        runFilter(b);
    }
    CAW_PROFILE_SCOPE("saturation");
    runSaturation(b);
}
```

- Name each section with a string literal; at most 32 names are kept (47 characters shown). Sections may nest (up to 32 deep); each keeps only its own time (a nested section's comes off its parent's), so the shares add up to at most the whole.
- Outside a benchmark a section costs a relaxed load and a predictable branch on entry and a branch on exit: leave it in your shipped code. It never allocates, locks or blocks, and records only on the benchmark's own thread, so the same plug-in playing in your project meanwhile adds nothing.
- The SDK's `create` asks the host for the extension `caw.profile.v1` (`CAW_HOST_EXTENSION_PROFILE` in `caw_component.h`); a component written against the C interface alone can ask for it the same way (`CawProfileExtension`: `active`, `begin`, `end`, `now_ns`). A host without it (another host, a CLAP export) makes every section a no-op.

## Declaring capabilities

Before C.A.W opens your library (opening already runs its constructors), it scans the file ([pre-load scan](engine.md#pre-load-scan)). With nothing declared, a component may use only the host API, maths, memory and the C++ runtime (allocation, exceptions, `std::mutex`, `std::call_once`, strings and containers). Anything more is a **capability** you declare in `caw-component.json`, each with your reason in plain words; the user sees the list and the reasons when deciding to trust it:

```json
"capabilities": [
  {"id": "background_threads", "reason": "Loads long samples without stopping the sound"},
  {"id": "internet", "reason": "Downloads the factory presets", "sites": ["presets.example.com"]}
]
```

- **Ids:** `internet`, `read_files`, `write_files`, `start_programs`, `load_code`, `make_code`, `android_system`, `background_threads`, `encryption`, `input_spying` (keyboard, clipboard, screen, and the Windows registry), `packed`. What uses each: networking calls (internet); `fopen`, file streams, `std::filesystem`, `CreateFile` (reading files) and `remove`, `rename`, `mkdir`, `WriteFile` (writing); `std::thread`, `pthread_create`, `CreateThread` (threads); `exec*`, `fork`, `system`, `popen`, `CreateProcess`, `ptrace` (starting programs); `dlopen`, `dlsym`, `LoadLibrary`, `GetProcAddress` (loading code); `pkey_mprotect` (making code); JNI (`JNI_OnLoad`, `Java_*`) and Android's sensor, camera and audio APIs; encryption libraries; and for `packed`, direct `svc #0` system calls on Arm64, writable code and packers. The full list is in [engine](engine.md#pre-load-scan).
- **Rules:** at most 16 entries, each id once; a reason of 1 to 200 characters with no control characters; `sites` only on `internet`, 1 to 8 lowercase host names. Unknown keys are refused. The build (`caw_add_component`) checks them; the engine checks again and refuses a component whose declarations are invalid.
- **What you see:** a certain use (an import, a system call, writable code) of a capability you did not declare refuses the load, with a message naming each capability and the call that showed it, for example `it uses Internet (internet: connect) without declaring it`. Declared capabilities become notices. Hints (a URL in your strings, `open` from the C++ runtime's random device, high-entropy data such as embedded samples) never block; `syscall()` is certain (`packed`), and a statically linked libstdc++ imports it for function-local statics, so link the C++ runtime dynamically (as `caw_add_component` does) or declare `packed`. Only system libraries may be needed: no `RPATH`/`RUNPATH` and no library of your own beside the component (link it in statically); some show as warnings in the trust sheet. Check a build yourself with `caw scan build/artifacts/my-echo.so` (exit 2 when blocked).
- **Built in, not beside:** the build embeds the declarations in the library, so they travel with it: `caw_add_component` generates a source holding the canonical JSON as bytes in an allocated section, `caw_caps` on ELF (`__attribute__((used, retain, section("caw_caps")))`) and `.cawcap` on PE (`#pragma section` and `__declspec(allocate)` with the linker's `/INCLUDE:caw_component_capabilities` on MSVC and clang-cl; the attribute on MinGW). Every component gets the section, an empty list when it declares nothing. A library without the section is a build from before 1.0.7: the app lets one the user trusted then load with warnings until it is rebuilt (`CAW_LOAD_LEGACY_GRACE`); a new build without the section is held to an empty list. The component C interface and its descriptor are unchanged.
- **Canonical form** (what both the CMake build and the app's in-app build must write, byte for byte; `engine/tests/references/capabilities.canonical` is the golden for `engine/tests/fixtures/declared/caw-component.json`): `{"format":"caw.capabilities","version":1,"capabilities":[` then the entries in manifest order, joined by `,`, each `{"id":"ID","reason":"REASON"}` or, with sites, `{"id":"internet","reason":"REASON","sites":["HOST","HOST"]}`, then `]}`. No whitespace anywhere; inside strings only `"` and `\` are escaped (as `\"` and `\\`), everything else (including `/` and non-ASCII, as raw UTF-8) is written as is. The section holds those bytes, optionally followed by NUL padding (the generated array ends with one NUL); nothing else. The engine refuses any other form, two sections, or two declarations in one section.
- **Tampering:** when a `caw-component.json` for the same component id lies beside the library, the engine checks it declares exactly what is built in; a difference refuses the load.

## Writing an instrument

An instrument plays a track's notes (#156). Its ports are one event input and one stereo audio output, and nothing else; `role` is `Instrument`. A new one starts from the blank template (`CppComponentDoc.blankInstrument`, "New instrument" in Build and Files): a polyphonic sine with a 10 ms attack and release. `examples/cpp/poly-synth/` is a fuller example (sine or saw, attack, release, volume; CI builds and plays it), and the engine's built-in instruments are more: `org.caw.synth.basic` (`engine/src/builtin_components.cpp`) and the drums, bass, acid and morph synths (`engine/src/builtin_instruments.cpp`), which are made of [Library](#the-library) kernels you can use the same way.

The instrument owns its polyphony, as a CLAP instrument does: the host sends note events, the instrument decides which voice plays each. `caw/instrument.hpp` makes that short:
- **`caw::InstrumentProcessor`** implements `processPorts` for you. It calls `beginBlock(block)` once first (override it to read knobs that note handling needs, such as a voice mode), then `onNote(const caw::NoteMessage&)` for each event on its frame and `render(left, right, frames, offset, block)` for the frames between, so a note starts on its exact sample. Read a knob with `caw::parameterAt(block, k, offset + i, fallback)`. A block with more than 64 distinct event frames starts the rest together at the 64th split.
- **`caw::NoteMessage`**: `type` (`On`, `Off`, `Pitch`, `Pressure`, `Timbre`), `noteId` (the host's id: the off, pitch and pressure of a note carry its on's id), `pitch` (a MIDI note number with fraction), `velocity` 0..1, `value` 0..1 for pressure and timbre, and `frame`.
- **`caw::VoicePool<Voice, N>`** hands out voices by note id: a free one, else the oldest released, else the oldest held. `Voice` needs `bool active, held`, `uint32_t noteId` and `uint64_t age`. `N` is your polyphony: the host sets no practical limit of its own (it holds 1,024 notes on a track at once), and the built-in synths use 128. `forEachActive(f)` and `find` walk only the voices sounding (the pool lists them as `start()` hands them out and drops one found silent), so a large `N` costs memory, not time; start voices only through `start()`. A voice whose `active` you clear after `forEachActive` has returned (work finished later in the period, as Flagship's queued voices) stays listed until `dropSilent()` (or the next `start`, `find` or `activeCount`): call it at the end of the period; `listed()` gives the list's length as it stands.
- **`caw::readNote`** and `caw::notes::noteOn/noteOff/notePitch/notePressure/noteTimbre` decode and encode the events, for an instrument that implements `processPorts` itself.

```cpp
void onNote(const caw::NoteMessage& m) noexcept override {
    if (m.type == caw::NoteMessageType::On) voices_.start(m.noteId).step = hz(m.pitch) / rate_;
    else if (Voice* v = voices_.find(m.noteId); v && m.type == caw::NoteMessageType::Off) v->held = false;
}
```

What the host sends, as `caw::Event` records of kind `Note` (MIDI 2.0 Channel Voice UMP words plus the note id; the field meanings follow the MIDI 2.0 UMP specification M2-104-UM **[Assumption: as recalled; not re-checked against the specification on 2026-11-10]**):
- Note On, with attribute type 3 (Pitch 7.9) giving the exact pitch, so microtones arrive exactly; the key is the nearest semitone; the 16-bit velocity is at least 1.
- Note Off, with the same note id and key.
- Registered Per-Note Controller 3 (Pitch 7.25): the note's absolute pitch now, sent every 16 frames while it glides (a slide, a preview's new pitch) or bends (the note's bend curve and vibrato).
- Poly Pressure and Registered Per-Note Controller 74 (timbre) from the note's pressure and timbre curves.

The rules of an effect hold too: allocate in `activate`, make `reset()` silence every voice (the host calls it at Play and after the track was muted), and declare `tailFrames` for the longest release. The host ends every held note at Stop and lets the instrument ring out until it is quiet; the [engine reference](engine.md) has the details.

## Make a sample pack of your instrument

The sample-pack maker plays your instrument offline over the notes, velocities and parameter values you list and writes each as a WAV file, named, trimmed and optionally normalised and looped, with a manifest and an SFZ file a sampler can load ([engine reference](engine.md#sample-packs) for every key). After building:

```
caw sample-pack local.my-synth --library ./build/my-synth.so --trust trusted --out pack --name keys \
    --notes C2:C6:12 --vel 40,90,127 --hold 2 --loop --sfz --normalize peak --group
caw sample-pack --request pack.json --trust trusted --out pack --overwrite
```

Each file is a fresh instance: a note on at the first frame, held for `--hold` seconds, a note off, and the release until it falls below -80 dB. So `reset()`/`activate` must leave no state from before, `tailFrames` should cover your release (a release longer than `--max` is cut, `tail_truncated`), and the same build gives the same bytes every time. Use `--step NAME=V1,V2` to render a parameter at several values (one SFZ per combination), and `effects` in a request file to bake an effect chain into the samples. The library is in-process code, so it loads only with `--trust trusted` (hosts pass `CAW_NATIVE_TRUST_TRUSTED` to `caw_sample_pack_render`); the request itself cannot grant trust. Loops are found at matching zero crossings in the held part, so they sound seamless only when the held sound repeats.

## Writing a modulator

A modulator (#161) is a component whose outputs are modulation ports (one float per frame, 0..1), with at most one event input (the notes of the track it hears) and one audio input (that track's sound). It goes in the project's modulators, not on a chain, and its outputs can move any knob, volume, pan or send, whether the send goes to a bus or a track ([engine](engine.md#modulation-project-modulators-and-links-161)). `caw/modulator.hpp` gives the ports (`caw::mod::output("out")`, `mod::notesInput()`, `mod::audioInput()`), a base class `caw::mod::Modulator` whose `render(const mod::Block&)` fills `block.outputs[k][0..frames)`, `mod::decode` for note, pressure, controller and bend messages, `mod::HeldNotes` and `mod::Ramp` (work a value out once per block and draw it straight from the last). The host runs it in blocks of 16 frames on a grid from Play and gives it the transport (`block.beatAt`), so its output never depends on the device's buffer size. `examples/cpp/modulator` (a Euclidean gate: `gate` and `ramp` outputs) builds with `caw_add_component` like any component and has a contract test.

## The Library

`engine/include/caw/library/` is header-only C++ in `namespace caw::lib`: what the engine's built-ins are made of, for your components to reuse. It uses only the deterministic maths of `caw/detmath.hpp`, so a component built with `CAW::SDK` gets the same bits as the engine, and nothing in it allocates except a `prepare()` (the delay lines, the reverb, the comb and the wavetable; call it in `activate`, never in `process`). Objects with coefficients have a `set()` that costs an exp or a tan (call it when a knob moves, or every 16 frames) and a per-sample call. Each header explains its method in comments, as a worked example of an efficient real-time kernel.
- `stereo.hpp`: `constantPowerPan` (the mixer's pan law), `balanceGains`, `applyWidth`.
- `distortion.hpp`: `drive`, `hardClip`, `fold`, `crush` (the .caw `fx.*` call the same code).
- `delay.hpp`: `PingPongDelay`, `Chorus` (`stepSilent` moves only its sweep while its line holds only +0, the same bits as `step`), `noteSeconds`.
- `oscillator.hpp`: `noteHz` (MIDI note with fraction to Hz), `wrap01`, `polyBlep`; `sineWave`, `triangleWave`, band-limited `sawWave`, `squareWave` and `pulseWave` (phase 0..1 and cycles per sample), `morphWave` (sine, triangle, saw, square by `shape` 0..1) and `Noise` (seeded white noise, the same sequence everywhere).
- `filter.hpp`: `Svf` (12 dB state-variable: low, band, high and notch at once; the .caw `lpf`/`hpf`/`bpf`/`notch` maths), `OnePole`, `Ladder` (24 dB low-pass with a soft-clipped input, resonance 0..1), `MultiLadder` (the ladder with `LadderMode` low-, high- and band-pass outputs by pole mixing; constants worked out in `set()`, a block call `process<Mode>(x, frames)` and `processPair` for a stereo pair in one loop, which a CPU overlaps, or `processPairs<Mode, K>` for K pairs at once (several voices; `Svf::lowpassPairs<K>` likewise), the same bits as one at a time built strict, as `CAW::SDK` builds (`caw_exact_tests`; under the engine's fast flags the same within the tolerance tests, bit-identical on the builds checked); `softClip`, its rational saturation, within 3 % of tanh), `resonanceQ` (0..1 to a Q) and `shiftCutoff` (a cutoff moved by octaves, held in range).
- `comb.hpp`: `CombFilter`, a tuned feedback comb (resonates at a frequency and its multiples; negative feedback at the odd multiples of half of it), damping in the loop, output scaled to keep noise at the same power; `prepare(rate, lowestHz)` allocates.
- `formant.hpp`: `FormantFilter` (three band-passes at a vowel's first three formants, `vowel` 0..1 morphing A, E, I, O, U, `shift` and `q`) and `kVowelFormantsHz` ([Assumption] rounded textbook formants, near the Peterson and Barney averages, not re-checked).
- `eq.hpp`: `EqBand` (a low shelf, bell or high shelf from one trapezoidal SVF: exact gain where it should be, no bump) and `ThreeBandEq` (low shelf at 250 Hz, a bell, high shelf at 4 kHz; gains in dB).
- `envelope.hpp`: `AdEnvelope` (as the .caw `ad`), `Adsr` (as `env.adsr`; `run(out, n)` fills n `next()` levels at once), `Glide` (portamento), `decayCoefficient` and `attackStep`.
- `drums.hpp`: `KickVoice`, `SnareVoice`, `ClapVoice` and `HatVoice` with their settings structs: `set()`, `trigger(velocity)`, `next()`, `choke()`.
- `modal.hpp` (2026-11-11): `ModalBank`, up to 32 modes of a struck object (Membrane: Bessel-zero ratios; Plate; Bar; Tube; Bell; Cymbal) with `ModalSettings` (`frequency`, `decay`, `damping`, `brightness`, `inharmonicity`, `position`, `modes`): `set()` at a strike or a pitch change, `process(strike, drive)` per sample (a strike rings each mode at its loudness; a driven input is scaled by 1 − r so it can't run away), `ringing()`. org.caw.drums' resonator. (Rook's 1.1.2 Acoustic pieces run their own contact-coupled modes in `engine/src/drums_acoustic.*`, not this kernel.)
- `smoothing.hpp`: `OnePoleSmoother` (99 % of a step in its time, then lands exactly) and `LinearSmoother` (a ramp that ends in exactly its time); `setTime()` pays once, `setTarget()` is free. Smooth every knob that scales audio.
- `lfo.hpp`: `Lfo` with `LfoShape` sine, triangle, saw up and down, square (pulse width), sample-and-hold and smooth random; rate in Hz or tempo-synced (`setRateBeats(beats, bpm)`), phase offset, unipolar or bipolar, `retrigger()` and `syncToBeat(position, beats)`. `next()` per sample, `block(frames)` once per block. The random shapes are a function of seed and cycle number, so they repeat with the song.
- `unison.hpp`: `unisonLayout(UnisonSettings, UnisonVoice*)` lays out up to 16 unison copies: `detune` (the outermost copies' semitones) shaped by `power` (−1..1: \|x\|^(4^power)), `spread` (mirror pairs on opposite sides, alternating, so 0 is exactly centred), `blend` (centre against the others, power-normalised) and `UnisonStack` intervals (octave, two octaves, fifth, major, minor, harmonics). The flagship synth's unison.
- `wavetable.hpp`: `Wavetable` (frames you fill with `setFrameFunction`, `setFrameHarmonics` or `setFrameSinCos` (sine and cosine amounts per harmonic, as an FFT of a sampled cycle gives them; the Flagship builds user wavetables with it), sized at `prepare(maxFrames, frameSize)`; `levelData(frame, level)` hands a mip level's samples to a renderer that reads many copies at once) and `WavetableOscillator` (`setFrequency`, `setPosition` 0..1 morphing linearly between frames). Each frame keeps one mip level per octave, built additively from its harmonics (a function is measured with a direct DFT), and the oscillator plays the level whose harmonics all stay below Nyquist, so it does not alias; aliasing and interpolation images measure below −60 dB for a saw. Building costs about 6 ms per 2048-sample frame: do it off the audio thread, and swap tables between blocks. `sawHarmonics`, `squareHarmonics`, `triangleHarmonics` fill amplitude arrays.
- `fastmath.hpp` also has `fastLog` (within 1e-15, basic operations only, each pinned so it gives the same bits under any floating-point flags: `fast_detail::fastLogSeries`), `dbToGain` and `gainToDb`.
- `fastmath.hpp` (2026-11-12, speed phase 3) also has `tanhApprox` (a rational fit, within 5e-9 of tanh, about half `fastTanh`'s cost, no branch, so it vectorizes), `tanApprox` (tan from two `fastSinCycles`, within 1e-8 relative up to a filter's 0.49 of the rate) and the `Saturator`'s `processApprox` and `process2Approx` on `tanhApprox` (and, since 2026-11-13, #197, `processApproxFloat`: a block of floats in float arithmetic four at a time, within 1e-6 of `processApprox`); `filter.hpp`'s `Svf` and `MultiLadder` have `setApprox` (`set()` with `tanApprox`). For audio-rate curves and coefficients that move every block, where the sound and not the bits matters; every older function keeps its bits.
- `eq.hpp` also has `EqFilter` with `EqType`: a parametric band (bell, shelves, low and high cuts at 12/24/48 dB as Butterworth stages, notch, band-pass, tilt) on `SvfMix` stages whose state lives in `SvfState` per channel, and `magnitude2(tan(pi f / rate))`, its exact response for a display; `stage(i)` and `scale()` hand its stages to a caller running them on several channels at once (as `Svf`'s `a1()`..`ic2()` and `setState`). The built-in EQ's band.
- `dynamics.hpp`: `compressorGainDb` (soft-knee curve), `expanderGainDb` (with a range floor), `timeCoefficient`, `EnvelopeFollower` (attack and release; it lands on a steady input instead of creeping through subnormal numbers), `SlidingMinimum` (the minimum of the last N values in O(1), ring set aside in `prepare`) and `TruePeak` (4× windowed-sinc inter-sample peak estimate, 4 frames late).
- `oversample.hpp`: `HalfBandDesign` (polyphase IIR half-band coefficients by the elliptic design of Valenzuela and Constantinides, IEE Proc. G 1983; 8 sections and a 0.04 transition: stop band below −99 dB, ripple below 1e-6 dB), `AllpassChain` and `Oversampler2x` (`up`, `down`, and `upBlock`, `downBlock` for a block with the state in registers; no latency; its two branches run side by side as two-wide vectors with GCC and Clang, the same bits as two chains; since 2026-11-27 the per-sample `up`/`down` unroll by stage count, the same bits).
- `spectrum.hpp`: `SpectrumAnalyzer`, a display analyzer: two signals in one 2048-point FFT, log-frequency bins in dB with smoothing. For UIs only (it uses the platform's maths); `prepare` allocates.
- `reverb.hpp`: `Reverb` with `ReverbSettings` (`size`, `decay` as RT60 seconds, `damping`, `preDelay`, `width`, `mix`, and since #173 `modulation` with `modRate`, which sweeps each line's length by up to 0.8 ms, and `freeze`; both off by default, which leaves the sound as it was): an 8-line feedback delay network with Hadamard mixing and input all-passes, original code. `prepare(rate, maxBlock, maxPreDelay)` allocates; `process` is denormal-safe and NaN-proof, and the measured RT60 is within 5 % of `decay`; the block form `process(left, right, frames)` gives the same bits as frame by frame at about two thirds of the cost (two-wide vectors with GCC and Clang). `set()` works out only the parts whose settings moved (the lines' gains for size, decay or freeze; the damping; 2026-12-01, the same values). `tailFrames()` gives a component's tail. Changing `size` can click on a ringing tail.

```cpp
lib::Svf filter;
filter.set(lib::shiftCutoff(800.0, 3.0 * env.next(), rate), lib::resonanceQ(0.6), rate);
const double y = filter.lowpass(lib::sawWave(phase, dt));
```

## One module system

Built-in modules and add-on modules share the same stable identity (a merged built-in, from the FX consolidation, picks its mode with the structural `variant` parameter, which components never declare; [engine](engine.md)) (with display name, component version and role), typed ports, parameter metadata (choices and modulation/automation/MIDI capability flags, CP.2; components export their SDK header revision and the registry refuses any other), graph validation, state versioning and processing model: internally N-channel planar buffers with a stereo adapter, summing (mix-bus) inputs since F4.1 (2026-11-03) and audio-thread re-routing of summing inputs since F4.3 (`GraphExecutor::setRouting`), plus one-source routes into plain inputs since F4.4 (`prepareRouted`), which the Engine's mix graph uses (and whose `workingBytes()` estimate sets how many layers the Engine can grow to, F7.3), and since F5.1/F5.2 several audio ports, modulation, control and event ports for internal modules that implement `processPorts`; which saturate a processor's inf at ±FLT_MAX and treat NaN as 0 (`route_math.h`). Compiled components cross a plain C boundary, `engine/include/caw_component.h` (interface v3, see below); the C++ contract in `engine/include/caw/module.hpp` is compiled into each component and into the engine separately (`CAW::SDK` passes the engine's floating-point flags, no fused multiply-add contraction and no fast-math, plus `-fno-trapping-math` on GCC and Clang (no result changes; GCC then vectorizes loops with selects), so the public deterministic maths in `caw/detmath.hpp` and the Library in `caw/library/` give the same bits in a component as in the engine), so the two can use different compilers and C++ standard libraries. Internal `engine/src/module.h` forwards to that canonical header. Two `ParameterDescriptor` fields are engine-internal and not on the C interface, so a loaded component has neither: `group` (where an editor files a knob) and `legacyChoiceCount` (a choice list a later release appended to; modulation moves an old choice within the old list: [engine](engine.md)). A v1 `caw.component` manifest and CMake helper build an external shared library and emit a configuration-specific artifact path for the app build service.

**The engine's own third-party code is not the SDK's.** miniaudio and Signalsmith Stretch (vendored in `engine/third_party/`, built into `caw_core` only) are not on `CAW::SDK`'s include path; a component that wants a library brings and pins its own (the C++ project's dependency pins).

## Entry point

**C interface v3 (CP.2, 2026-11-09).** A component library exports one symbol, `caw_get_component_v3(index)`, returning a static `CawComponentV3` table for each component it holds (a bundle may hold several, owner 2026-11-09; NULL past the last): a size-tagged `CawComponentDescriptor` (id, name, version, role, latency, tail, maximum state size, ports, parameters with choices and capability flags, UI controls, custom UI id; arrays read with the strides it declares) and functions `create(host)`, `destroy`, `activate(sample rate, max frames)`, `deactivate`, `reset`, `process` (the full typed-port block), `save_state`/`load_state` (with a state version) and `get_extension`. Plain C only (`engine/tests/component_header_check.c` compiles it as C99). Growth rules: each top-level struct starts with `struct_size` and readers accept larger ones; arrays use the declared strides; new capabilities arrive through `get_extension` on the host and component sides (none are defined yet). Threads: create, activate, deactivate, state, extensions and destroy on a control thread; process and reset on the audio thread, only while active (the host keeps to this: the build-time reset that spares Play's first callback is for built-ins only, `ModuleRegistry::isBuiltin`, A3 2026-11-13). In C++, `CAW_EXPORT_COMPONENT(Type, descriptor)` exports one component and `CAW_EXPORT_COMPONENTS(A, B, ...)` a bundle (`engine/include/caw/component.hpp`); each builds the table from a `ModuleProcessor` and catches exceptions at the boundary. `ModuleRegistry` resolves only that symbol, walks its entries to the one with the expected id (refusing another interface version at any entry), checks sizes and the required functions, copies the descriptor into engine-owned storage (the C descriptor is the wire format; the engine works only with `caw::ModuleDescriptor`), validates it, and wraps each instance in an adapter that fills a C process block without allocating. The stereo-only interface v1 (`caw_module_sdk.h`) and the C++-typed `caw_component_*` exports are gone (owner, 2026-11-09: no v1 compatibility). Hosts read the loaded components' descriptors through `caw_engine_components` (JSON, `moduleDescriptorJson`), which the app parses into `NativeComponentInfo` (`app/lib/engine/component_info.dart`) with `Engine.nativeComponents()`; no screen uses it yet.

## Export as a CLAP plug-in

**[Fact, checked 2026-11-10]** Any component library builds as a CLAP plug-in other hosts load, without changing its code. In the component's `CMakeLists.txt`, after `caw_add_component`:

```cmake
caw_add_clap_plugin(TARGET my_echo_clap COMPONENT caw_component_local_my_echo
  OUTPUT_NAME my-echo VENDOR "Me" URL "https://example.org" VERSION "1.0.0")   # all but TARGET/COMPONENT optional
```

It compiles the component's sources once more with the SDK's wrapper (`engine/plugin/clap/caw_clap_entry.cpp`, installed in `lib/cmake/CAW/clap/`) into `my-echo.clap` next to the component library. The example does it with `-DCAW_BUILD_CLAP=ON` (`examples/cpp/minimal/`). Configuring fetches the CLAP headers (free-audio/clap 1.2.9, MIT, pinned by commit; the build stops if the fetched `LICENSE` is not MIT); offline, point `FETCHCONTENT_SOURCE_DIR_CAW_CLAP` at a checkout. Linux and Windows only: a macOS `.clap` is a bundle and is not built. The `.clap` still exports `caw_get_component_v3`, so C.A.W itself loads it like the plain library.

What the wrapper maps (the component sees an ordinary C.A.W host):
- **Factory:** one CLAP plug-in per component of the bundle, in bundle order; plug-in id = component id, name = display name, version = `VERSION` or the component's version number. Features: by role (instrument, audio-effect, utility, note-effect, analyzer), else by ports, plus `stereo`/`mono`.
- **Audio ports:** the component's audio ports with their channel counts; the first input and output are main. 32-bit float only.
- **Note ports:** one CLAP note port per event port (dialects CLAP, MIDI and MIDI 2). CLAP note on/off/choke become MIDI 2.0 UMP note messages (`CAW_EVENT_NOTE`) with note id = CLAP id + 1; notes without an id (MIDI 1.0, MIDI 2) get wrapper ids with the top bit set, and wildcard note-offs end every matching note, including several a host started on one channel and key with different ids (up to 256 such earlier notes a port; past that the oldest ends). MIDI 1.0 note on/off are converted to MIDI 2.0 (velocity scaled linearly, 127 to 65535); other MIDI 1.0 messages stay MIDI 1.0 UMP words (`CAW_EVENT_MIDI`); MIDI 2 events pass through. Note expressions: pressure as Poly Pressure, the rest as registered per-note controllers (tuning as Pitch 7.25, volume, pan, vibrato as modulation, expression, brightness). **[Assumption]** the per-note controller numbers are from the MIDI 2.0 list as remembered, not checked against the specification text. Output events go back as CLAP notes (ids restored), MIDI or MIDI 2 events. Up to 1024 events per port per block piece; more are dropped, but room for the offs of the notes sounding (up to 512) is kept back from everything else, so a full list drops a controller or an on, not the off of a note it delivered (second audio review, 2026-11-10).
- **Parameters:** CLAP id = FNV-1a hash of the parameter id (stable when parameters are reordered), plain min/max/default, automatable and modulatable from the flags, stepped for a step or choices, enum for choices. Value text shows choice labels, or the value with its unit (decimals from the step); text-to-value reads labels or numbers. Changes are sample-accurate: a parameter that changes in a block gets per-frame values, ramping over its `smoothingFrames` exactly as the engine ramps a manual change (the test checks bit for bit); CLAP modulation adds to the plain value before clamping and step snapping. Exponential curves are not visible to the host (CLAP has no curve), so generic sliders are linear.
- **State:** a versioned blob: the component id, its state version, each parameter value by id, then the component's own state. Loading checks the id; unknown parameter ids are ignored and missing ones take their default. A load while active waits (on the main thread, never on the audio thread) until the current block ends; blocks started meanwhile output silence.
- **Latency and tail** from the descriptor (an infinite tail reports `INT32_MAX`, CLAP's infinite). **Transport:** tempo, beat position (moved on per piece of a long block) and beats per bar (the time signature in quarter notes, rounded) reach the component while the host plays; stopped, it gets none, as the C.A.W contract says.
- **Not mapped:** control inputs read their default and modulation inputs 0; control and modulation outputs are discarded. Host blocks longer than 4096 frames are processed in pieces. No GUI (hosts show generic parameter controls), no per-voice modulation, no sysex.

In C.A.W itself, a component on an audio track hears the live input the host pulls from a separate capture device through a lock-free bridge (2026-11-12): when the microphone is busy or gone its input is silence, never a stalled `process` call ([engine](engine.md#audio-input-and-recording)). Threads and memory follow CLAP: process, reset and (while active) flush on the audio thread, the rest on the main thread; everything is allocated in `activate`, and a test counts zero allocations in process, flush and reset. On Linux the plug-in links with `-Bsymbolic`, so a host that loads several C.A.W plug-ins with global symbols cannot route one plug-in's wrapper to another's components. The test host (`engine/plugin/clap/tests/clap_host_test.cpp`, `caw_clap_tests`, built with `-DCAW_CLAP=ON`) loads the example and a test bundle (`tests/clap_fixture.cpp`: an effect with parameters, state, latency and tail; an instrument with note input and output; a transport reader) and compares every sample with the same components run through `ModuleRegistry`. Not yet tried in a third-party host or with the community `clap-validator`.

## Export as a VST3 plug-in

**[Fact, checked 2026-11-11]** The same component library builds as a VST3 plug-in, without changing its code:

```cmake
caw_add_vst3_plugin(TARGET my_echo_vst3 COMPONENT caw_component_local_my_echo
  OUTPUT_NAME my-echo VENDOR "Me" URL "https://example.org" EMAIL "me@example.org" VERSION "1.0.0")  # all but TARGET/COMPONENT optional
```

It compiles the component's sources with the SDK's wrapper (`engine/plugin/vst3/caw_vst3_entry.cpp`, installed in `lib/cmake/CAW/vst3/`) into a bundle next to the component library: `my-echo.vst3/Contents/x86_64-linux/my-echo.so` on Linux, `my-echo.vst3/Contents/x86_64-win/my-echo.vst3` on Windows (`aarch64-linux` and `arm64-win` on Arm). The example does it with `-DCAW_BUILD_VST3=ON`. Configuring fetches the VST3 interface headers (`steinbergmedia/vst3_pluginterfaces` 3.8.1, MIT, pinned by commit; [decision](decisions.md)); offline, point `FETCHCONTENT_SOURCE_DIR_CAW_VST3` at a checkout in a folder named `pluginterfaces`. Only those headers are used, not the SDK's helper classes. macOS bundles are not built. The library inside still exports `caw_get_component_v3`, so C.A.W loads it like the plain library.

What the wrapper maps, following the CLAP wrapper where VST3 allows:
- **Factory:** one class per component ("Audio Module Class"), name = display name (or the id), version = `VERSION` or the component's version, SDK version 3.8.1. Class id: two 64-bit FNV-1a hashes of `caw.vst3:` + the component id, so it stays the same across builds and changes only with the id. Sub-categories by role (`Instrument|Synth`, `Fx`, `Fx|Tools`, `Fx|Analyzer`, `Fx|Generator`), plus `Stereo` or `Mono`.
- **One object:** the component is also its processor and its edit controller (`getControllerClassId` returns `kNotImplemented`, so hosts query `IEditController` on it, as for the SDK's single-component effects). No editor view: hosts show generic controls.
- **Buses:** the component's audio ports with their channel counts (the first of each side is main; mono, stereo, quad, 5.1, 7.1 or N discrete speakers); `setBusArrangements` takes only those counts. One event bus per event port. 32-bit float only.
- **Notes:** VST3 note on and off and poly pressure become MIDI 2.0 UMP note messages with note id = VST3 id + 1; notes without an id (−1) get wrapper ids with the top bit set and end on an off for their key; a velocity-0 note on is an off. Up to 256 notes tracked per bus (past that the oldest ends) and 1,024 events per bus per piece, with room kept for the offs as in the CLAP wrapper. The component's output notes and poly pressure go back as VST3 events with the host's id restored. Sysex, note expression, chords and scales are not passed on.
- **Parameters:** id = FNV-1a hash of the parameter id, 31 bits (VST3 keeps ids from 2³¹ for hosts), a collision moving to the next free id. Normalized 0..1 on the parameter's curve (exponential when the curve is exponential and the minimum is above 0, else linear); a step or choices give `stepCount` and the SDK's mapping (`floor(n × (steps + 1))`), choices are a list. Each queue point is a change at its sample offset, ramping over `smoothingFrames` exactly as the engine ramps a manual change (the test checks bit for bit); VST3's linear segments between points are not followed. A block of 0 frames applies its changes at once. Text as in CLAP (choice labels, or the value with its unit).
- **State:** the CLAP wrapper's blob, byte for byte (component id, its state version, each parameter by id, the component's own bytes), so the same state loads through either. `setComponentState` reads it for the controller's values; a load while active waits until the current block ends, as in CLAP.
- **Latency, tail and transport:** latency and tail from the descriptor (an infinite tail is `kInfiniteTail`); tempo, the position in quarter notes (moved on per piece of a long block) and beats per bar reach the component while the host plays. A quiet component sets the outputs' silence flags.
- **Not mapped:** control inputs read their default and modulation inputs 0; control and modulation outputs are discarded. Host blocks longer than 4096 frames are processed in pieces. No units, programs, MIDI CC mapping or bypass parameter.

Everything is allocated in `setActive(true)`, and a test counts zero allocations in process. The test host (`engine/plugin/vst3/tests/vst3_host_test.cpp`, `caw_vst3_tests`, built with `-DCAW_VST3=ON`) loads the example and the CLAP test bundle as `.vst3` bundles and compares every sample with the same components run through `ModuleRegistry`. The engine's own VST3 hosting adapter (`caw_vst3_hosting_tests`; the plug-in loader's tests load the test bundle too: [engine](engine.md#clap-vst3-and-lv2-plug-in-hosting)) also loads these bundles. Not yet tried in a third-party host or with Steinberg's `validator`.

## Real-time contract

The process callback may run on the audio thread. It must:
- allocate no memory and perform no file, network, logging or UI I/O;
- acquire no mutexes and wait on no other thread;
- process only the supplied bounded frame count;
- treat buffers and parameter arrays as borrowed for the duration of the call;
- return promptly and never throw across the C boundary;
- avoid unbounded loops and uncontrolled recursion.

Creation, destruction, state serialization, graph compilation and asset loading happen off the audio thread. Since speed phase 5c the mix graph can run a level's built-in nodes at once on the mix pool's worker threads (`GraphExecutor::setParallelRunner`; one call at a time per instance, and the output is the same bits); a node holding a loaded component stays on the callback thread ([decisions](decisions.md)). A module that violates the contract can still stall or crash an in-process host: native modules are trusted code, **not a security sandbox**. Untrusted modules require process isolation, which is a separate future host feature.

**Revision 3.1 (#120, #127, 2026-11-11).** `CAW_COMPONENT_ABI_REVISION 1` appends the descriptor's `domains`, `capabilities` and `cpu_class` and the process block's `voices` (the voice bus); a host reads them only when `struct_size` covers them, and a 3.0 component loads as whole-only. In C++ set `ModuleDescriptor::domains` (default whole only: add `kDomainPerNote` when the effect is safe to run once per note, or, for an instrument, when it renders into `ProcessBlock::voices` with `caw::VoiceLanes`), `capabilities` and `cpuClass`. The host may also assign an overflow lane (`CAW_LANE_REST`, note id 0) for every voice without a lane of its own; `VoiceLanes::laneFor` routes such voices there (pass `rest = false` to keep a voice in the mix), and an instrument written without it plays them dry. The rules and the lane protocol: [engine](engine.md#descriptor-domains-and-the-voice-bus-120-127); the host that runs per-note effects on the lanes: [engine](engine.md#per-note-fx-host-127-steps-46).

## Resource and compatibility rules

- Stable IDs identify modules; display names are not identifiers.
- Parameter IDs and port IDs are stable within a module major version.
- Parameters arrive as one value per block: the block's first resolved value (owner, 2026-11-04). Internal modules get them from the graph executor as `AudioProcessBlock`/`ProcessBlock::parameters` (per-frame when a value varies, is modulated, automated or moved by a mapped MIDI CC, F6.2–F6.5); the C ABI does not change for that.
- State size is capped by the host and declared maximum; the host rejects oversized state.
- Hosts must pin module version and preserve project snapshots or report missing/incompatible dependencies.
- Optional features may be omitted from a build, but a missing dependency must be reported explicitly rather than silently substituted.
- The interface is stereo-native. Mono and discrete layouts are explicit port declarations, never inferred from buffer count; a graph widens only a mono output into a stereo input (duplicated), and stereo into mono needs `org.caw.downmix`.

## Display data

A component can publish live data for its UI (#173): an EQ's spectrum, a compressor's gain reduction, levels, a position. **[Fact]** (this code, 2026-11-10):
- **C++:** keep a `caw::DisplayBuffer<N>` (`caw/display.hpp`, N floats up to `caw::kMaxDisplayFloats` = 1024, held inline: no allocation) and a `caw::DisplayClock` (`prepare(sampleRate, 60)` in `activate`). In `process`, when `clock.tick(frames)` says so (about 60 times a second, the leftover carried across blocks), `publish(values, count)`; override `ModuleProcessor::readDisplay(out, max)` to return `display.read(out, max)`. The float layout is the component's own; document it.
- **How it stays real-time safe:** two slots, each with its own sequence counter (a seqlock). The audio thread writes the slot the reader isn't pointed at (its counter odd while writing), then points the reader at it; a reader keeps a copy only if that slot's counter was even and unchanged across the copy, retries at most four times and otherwise returns 0. It never waits or allocates; every float is a relaxed atomic, so there is no data race. A writer would have to publish twice during one copy to disturb it.
- **C interface:** extension `CAW_EXTENSION_DISPLAY` (`"caw.display.v1"`, `CawDisplayExtension {struct_size, max_floats, read(instance, destination, capacity)}`), asked once per instance after create, like `caw.quiet.v1`. The host calls `read` from a thread that is not the audio thread at any time between create and destroy, while `process` may run. `CAW_EXPORT_COMPONENT` offers it for every C++ component (0 floats unless the processor publishes).
- **Host:** `caw_engine_component_display` (below and in [engine](engine.md#display-data)) reads it for the app. A display is not sound: when it publishes may depend on the block size, but it must never change the audio.

## User interfaces

The SDK deliberately does not prescribe one UI. A module may provide a declarative control schema, a custom host-rendered view identifier, or code-driven controls. This is metadata and validation only; the CAW app's UI renderer and custom-view runtime are still future integration work. The project/app stores UI metadata separately from DSP state so the same module works in the app, project tools and future plugin wrappers.

## Implemented loading and remaining stages

- **Implemented:** the pre-load scan before any library is opened ([Declaring capabilities](#declaring-capabilities)); load the scanned file through the handle the scan read (Windows `LoadLibraryExW` with system search paths only, Linux `dlopen` of `/proc/self/fd/N`, Android `android_dlopen_ext` with the descriptor); validate the exported descriptor and expected stable ID; require descriptor, factory and component-owned destroy exports; keep the library loaded while any created processor wrapper exists; refuse unload while an instance is alive.
- **Implemented:** `ModuleRegistry` and the Engine control API expose this loader. The C API `caw_engine_load_component` requires an explicit `CAW_NATIVE_TRUST_BLOCKED`, `CAW_NATIVE_TRUST_ISOLATED` or `CAW_NATIVE_TRUST_TRUSTED` value. Invalid values are rejected. Blocked never opens the library; Isolated runs the component in a separate host process when the engine is built with `CAW_ISOLATED_HOST` (refused otherwise, as in release builds); Trusted executes in the Engine process. Build success never calls this API. An export, stem or freeze of a project using a loaded component borrows the live engine's loaded entry (`ModuleRegistry::lend`/`borrow`, C API 58, [engine](engine.md#exports)) under the same trust, when the app allows it (loaded and trusted for the current sources): the library is not loaded again, and stays loaded until the render ends. **So a component's instances may run on several threads at once:** the live audio callback's and each export's on its own worker thread, each instance on one thread at a time. A component must keep no mutable state outside its instance (no globals or statics written while processing) or guard what it shares.
- **Partial:** the registry returns a `ModuleProcessor` wrapper that delegates processing/state calls and retains the library lifetime (a hosted plug-in's processor registers beside it as a foreign entry, through the plug-in loader in builds with `CAW_PLUGIN_HOSTING`: [engine](engine.md#clap-vst3-and-lv2-plug-in-hosting)). The Engine plays explicitly loaded native stereo effects with their parameters on tracks (`LayerDoc.components`) and the master (`ProjectDoc.masterComponents`), with the safety limiter after native code. Effects with other ports (control, modulation, events, more than one audio port) remain outstanding. The Dart FFI load/unload wrapper runs on a background isolate; the per-component trust UI/store is still missing.
- **Still required:** Isolated for more than stereo effects and generators (notes, other ports and play-ahead waiting for the host are not done: [engine](engine.md#isolation-ring-and-isolated-loading)), crash/timeout diagnostics shown to the user, signed packages, dependency manifests and reproducible build metadata, and CI coverage for macOS in addition to the current Linux/Windows/Android matrix.

The current in-process SDK is for trusted native code only. A module package must never be described as sandboxed until process isolation is implemented and tested.

// A chain of native stereo components (a track's inserts or the master's), with their parameters.
#pragma once

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

#include "auto_gain.h"
#include "engine_parts.h"
#include "tempo_map.h"
#include "module_registry.h"
#include "note_events.h"
#include "params.h"
#include "project.h"

namespace caw {

// A built-in whose latency depends on its parameters (the ducker's look-ahead, only while it is on): the chain asks
// it, with the control thread's values, instead of reading the descriptor. Engine-internal; not part of the SDK.
class VariableLatency {
public:
    virtual ~VariableLatency() = default;
    virtual uint32_t latencyFor(const double* values, uint32_t count) const noexcept = 0;
};

// The armed signal (1.1.0): a built-in with a near-zero-delay version it plays while its track is armed for monitoring
// (Linear EQ's minimum phase, Preen's monitoring window...). The chain tells it on the control thread (setArmed;
// ComponentChain::setArmed), before the Engine compensates again; the effect reads the flag at its next control step
// (ArmedFlag: one relaxed load), and its VariableLatency::latencyFor then reports the armed version's latency, so
// the chain's latency follows. An export never arms. Engine-internal; not part of the SDK.
class ArmedVersion {
public:
    virtual ~ArmedVersion() = default;
    virtual void setArmed(bool armed) noexcept = 0;
    // Control thread, with the held values: whether the armed version plays differently from what these values play
    // anyway (the device header's badge): false for Preen already on `monitor`, a ducker with no look-ahead.
    virtual bool armedDiffers(const double* values, uint32_t count) const noexcept = 0;
};
// The flag most implementations keep: set from any thread, read with one relaxed load on the audio thread.
class ArmedFlag : public ArmedVersion {
public:
    void setArmed(bool armed) noexcept override { armed_.store(armed, std::memory_order_relaxed); }
    bool armed() const noexcept { return armed_.load(std::memory_order_relaxed); }

private:
    std::atomic<bool> armed_{false};
};

// Which automation lane drives each parameter of a chain. Immutable once made; a project update
// that changes the lanes makes a new one, and the audio thread swaps it in (the chain keeps playing).
struct ComponentAutomation {
    std::shared_ptr<const std::vector<ProjectAutomationLaneSpec>> lanes;  // owns what `byParam` points into
    std::vector<std::vector<const ProjectAutomationLaneSpec*>> byParam;   // [component][parameter], null: none
    std::vector<uint8_t> anyLane;  // [component]: 1 when a lane drives any of its parameters
};

// Project modulation for one chain's block (#161, modulation_links.h): for each modulated parameter, its offset in
// normalized travel per frame, added to the resolved base value (mod_route.h's modulatedValue) without changing it.
// The scratch is the host's: the chain writes the modulated values there for the block (audio thread, one chain at
// a time). A component with more parameters than `valueCapacity`, or more modulated ones with per-frame values than
// `sampleBuffers`, plays the rest unmodulated.
struct ChainModulation {
    struct Binding {
        uint32_t entry = 0;  // the component's index in the chain
        uint32_t param = 0;  // its parameter index
        const float* offset = nullptr;  // `frames` floats
    };
    const Binding* bindings = nullptr;
    uint32_t count = 0;
    ParameterValue* values = nullptr;
    uint32_t valueCapacity = 0;
    double* samples = nullptr;  // sampleBuffers x ComponentChain::kMaxFrames
    uint32_t sampleBuffers = 0;
};

struct ChainProfile;  // below
class LiveInputUser;  // audio_input.h

// Where the transport is for a block, so automation lanes can be read. Null while stopped.
struct ChainTime {
    int64_t start = 0;      // the block's first sample in the song
    double stepLength = 1;  // samples per sixteenth step
    uint64_t playEpoch = 0; // changes on every Play: touches end
    double tempo = 120;     // beats per minute, for the components' transport
    uint32_t beatsPerBar = 4;
    bool playing = true;    // false: stopped (lanes hold; components still learn the tempo)
    int64_t chunk = -1;     // the Engine's chunk counter: a key written for another chunk is stale (silence)
    const ChainModulation* modulation = nullptr;  // project modulation of this chain's parameters (null: none)
    ChainProfile* profile = nullptr;  // the Engine's component profile (Engine::setProfile; null: none)
    // The song's tempo map and signatures (1.0.3; null: stepLength, tempo and beatsPerBar hold everywhere). With more
    // than one tempo, automation steps, the transport's beat and its tempo come from the map at each frame.
    const SongTime* song = nullptr;
    // With a tempo map, the song step at each frame of the block from `start` (the Engine's chunk; null: worked out).
    const double* steps = nullptr;
    // The track clock's loop at `start` (TrackClock::wrapAt and where it lands), for an audio track's pre-roll of the
    // loop's start; and whether play-ahead renders the block (ahead of the playhead: no device input). loopKnown
    // false: not given (an audio track reads the Engine's LiveAudio, set for the live chunk).
    bool loopKnown = false;
    int64_t wrapAt = 0, landsAt = 0;
    bool ahead = false;
    int swingAmount = 0, swingGrid = 16;  // the swing the track's notes play with (its pattern's; Transport)
    bool inputSilent = false;  // the caller knows the block's input is all zero (a sleeping chain needn't scan it)
    double stepAt(int64_t frame) const noexcept {
        return song && !song->tempo.constant() ? song->tempo.stepAt(static_cast<double>(frame))
                                               : static_cast<double>(frame) / stepLength;
    }
    // What a component sees of the song for a block from `start`.
    Transport transportAt(bool playing) const noexcept {
        const double beat = stepAt(start) / 4.0;
        const double bpm = song && !song->tempo.constant() ? song->tempo.bpmAtFrame(static_cast<double>(start)) : tempo;
        const uint32_t bar = song ? static_cast<uint32_t>(song->sigs.numAt(beat)) : beatsPerBar;
        Transport t{bpm, beat, bar, playing};
        t.swingAmount = static_cast<uint32_t>(swingAmount);
        t.swingGrid = static_cast<uint32_t>(swingGrid);
        return t;
    }
};

// Benchmark-only (caw_bench's profile mode, the app's Benchmark): the time each component spends in a chain, per
// processor. Each Engine has its own (Engine::setProfile); it reaches the chains in their ChainTime (no thread-local
// storage: Android's emulated TLS can allocate on a thread's first use), so it travels with the work, two engines
// profiling at once never share one, and slot() is called only while that engine's process() runs, which keeps its
// mix serial while profiling. Off (null) everywhere else. Fixed slots, so the audio thread never allocates;
// processors past kSlots are not counted.
struct ChainProfile {
    static constexpr uint32_t kSlots = 512;
    struct Slot {
        const void* processor = nullptr;
        const std::string* id = nullptr;  // the chain entry's id (lives as long as the chain)
        uint64_t ns = 0, calls = 0, ran = 0;  // calls: blocks seen; ran: blocks it actually processed
        bool modulator = false;
    };
    Slot slots[kSlots];
    uint32_t used = 0;
    uint64_t nestedNs = 0;  // the running scope's nested chains' time so far (component_chain.cpp, ProfileScope)
    PartProfile parts;      // process() time by engine part (engine_parts.h), filled beside the slots
    Slot* slot(const void* processor, const std::string* id) noexcept;
};

// Built and configured on the control thread, then handed to the audio thread, which alone calls
// process() and reset(); destroyed on the control thread after the audio thread retires it. The
// control thread may change values (setValue, setValues, setBypass) and save state (saveStates)
// while the chain plays.
class ComponentChain {
public:
    static constexpr uint32_t kMaxFrames = 64;  // the Engine's block (checked in engine.cpp)

    // Every component must be loaded, have one stereo audio input and one stereo audio output and
    // no other ports, every named parameter must exist, and a saved state must load. An empty
    // pointer and `error` otherwise.
    static std::unique_ptr<ComponentChain> build(const ModuleRegistry& registry,
                                                 const std::vector<ComponentSpec>& specs, double sampleRate,
                                                 std::string& error);
    // A track's instrument: one component with one event input and one stereo audio output (and no
    // other ports), played by the notes in notes(). Everything else (values, bypass, state,
    // automation, tails, latency, rebuilds) works as for an effect chain of one.
    // `midi`: the track's MIDI effects (1.1.0, midi_fx.h), at most midifx::kMaxPerTrack, run on the notes before the
    // instrument hears them (runMidiEffects). They are entries 1.. of the chain (the instrument is 0), so values,
    // bypass, state, display and automation ("instrument" lanes with component 1..) address them by index.
    static std::unique_ptr<ComponentChain> buildInstrument(const ModuleRegistry& registry, const ComponentSpec& spec,
                                                           double sampleRate, std::string& error,
                                                           const std::vector<ComponentSpec>& midi = {});
    // Audio thread, an instrument with MIDI effects: runs them on this block's events in notes() (sorted), each one's
    // output the next one's input, and puts the last one's output in notes(). A bypassed one passes its input on; one
    // that fails a block, or writes events out of order or past the block, passes its input on for that block.
    // process() runs them itself when nothing has this block (so a fading or tail render maps its note-offs too).
    void runMidiEffects(uint32_t m, double sampleRate, const ChainTime* time) noexcept;
    // How many MIDI effects the instrument has (entries 1..).
    std::size_t midiEffects() const noexcept { return midiCount_; }
    // Whether a descriptor has an instrument's ports (one event input, one stereo audio output).
    static bool isInstrument(const ModuleDescriptor& d) noexcept;
    // One slot of a layer's per-note FX (#127, note_fx_host.h): effects as build() takes them (keyed ones excepted),
    // each of which may also have one event input (its note's events, setEvents) and must declare kDomainPerNote
    // (or kDomainPerVoice, run per note). Automation lanes are the "noteComponent" ones.
    static std::unique_ptr<ComponentChain> buildNoteEffects(const ModuleRegistry& registry,
                                                            const std::vector<ComponentSpec>& specs, double sampleRate,
                                                            std::string& error);
    // Whether a descriptor can run per note: an effect's ports (one stereo audio input and output, at most one event
    // input) and the per-note (or per-voice) domain. `why` says what is missing when it can't.
    static bool runsPerNote(const ModuleDescriptor& d, std::string* why = nullptr) noexcept;
    // Audio thread, an instrument: the voice bus its next process() hands the component (null: none).
    void setVoices(const VoiceBus* voices) noexcept { voices_ = voices; }
    // Audio thread, per-note FX: the events its next process() hands components that have an event input (frames
    // within that call).
    void setEvents(const Event* events, uint32_t count) noexcept {
        noteEvents_ = events;
        noteEventCount_ = events ? count : 0;
    }
    // Audio thread: every component is asleep (said quiet() and has heard nothing since) or bypassed.
    bool quiet() const noexcept;
    // A modulator (#161): 1..kMaxModulatorOutputs modulation outputs, at most one event input and at most one audio
    // input (mono or stereo), no other ports. Chains of tracks refuse it; the project's modulators hold it.
    static constexpr uint32_t kMaxModulatorOutputs = 8;
    static bool isModulator(const ModuleDescriptor& d) noexcept;
    // The project's modulators as one chain of entries, in evaluation order: values, automation lanes ("modulator"
    // lanes are not built: knob moves and project values only), state and modulation of their own parameters work
    // as for any chain, but they run through runModulator, never process().
    static std::unique_ptr<ComponentChain> buildModulators(const ModuleRegistry& registry,
                                                           const std::vector<ComponentSpec>& specs, double sampleRate,
                                                           std::string& error);
    // Audio thread, modulators only: begin a block of runModulator calls (a Play ends knob overrides).
    void beginModulators(const ChainTime* time) noexcept;
    // Audio thread, modulators only: runs entry `index` over m frames with these notes (frames in the block) and audio
    // (null: silence; mono components read `inL`), writing its outputs (each m floats; outCount of them). False when
    // it failed the block (the outputs are then 0).
    bool runModulator(std::size_t index, uint32_t m, double sampleRate, const ChainTime* time, const Event* events,
                      uint32_t eventCount, const float* inL, const float* inR, float* const* outs,
                      uint32_t outCount) noexcept;
    // Its ports: how many modulation outputs, and whether it takes notes or audio.
    uint32_t modulatorOutputs(std::size_t index) const noexcept;
    bool modulatorTakesNotes(std::size_t index) const noexcept;
    bool modulatorTakesAudio(std::size_t index) const noexcept;
    // Any thread: parameter `id` of component `index` (-1: none). No allocation.
    int parameterIndexOf(std::size_t index, std::string_view id) const noexcept;
    const ModuleDescriptor* descriptorOf(std::size_t index) const noexcept {
        return index < entries_.size() ? &entries_[index]->processor->descriptor() : nullptr;
    }
    // A keyed effect: a stereo audio input, a second stereo audio input with the id "sidechain" (its key), at
    // most one event input (the key's notes) and one stereo audio output; the main input is the first audio
    // input. The host fills its key through keyInput(); with no key it hears silence and no notes.
    static bool isKeyedEffect(const ModuleDescriptor& d) noexcept;
    // What sidechain sources wrote into a keyed component this chunk (audio thread): their audio, summed, and
    // the note-ons of the layers keying it. begin() clears it the first time it is written in a chunk.
    static constexpr uint32_t kMaxKeyEvents = 64;
    struct KeyInput {
        float l[kMaxFrames] = {}, r[kMaxFrames] = {};
        Event events[kMaxKeyEvents] = {};
        uint32_t count = 0;
        int64_t chunk = -1;
        // A host that keeps `heard` (sets `tracked` after begin(), and `heard` when it adds audio) tells a sleeping
        // chain that l and r still hold begin()'s +0, so it needn't scan them; any other writer leaves tracked false.
        bool tracked = false, heard = false;
        // Starts the key for chunk `now` (+0, no notes) unless it already is; true when it started it.
        bool begin(int64_t now) noexcept {
            if (chunk == now) return false;
            for (uint32_t i = 0; i < kMaxFrames; ++i) l[i] = r[i] = 0.0f;
            count = 0;
            chunk = now;
            tracked = heard = false;
            return true;
        }
    };
    // Component `index`'s key, or null when it has no sidechain input. Audio thread (written by the sources).
    KeyInput* keyInput(std::size_t index) noexcept {
        return index < entries_.size() ? entries_[index]->key.get() : nullptr;
    }
    bool keyed(std::size_t index) const noexcept { return index < entries_.size() && entries_[index]->key != nullptr; }
    bool instrument() const noexcept { return notes_ != nullptr; }
    // Whether it holds a third-party native component (one loaded from a library, not a built-in): the mixer runs
    // its node in a serial lane, on the callback thread (speed phase 5c, docs/decisions.md).
    bool foreign() const noexcept { return foreign_; }
    // Audio thread: it may play the device input now (an audio track with an input it monitors, or may when armed:
    // LiveInputUser::usesInput); play-ahead keeps its track live.
    bool liveInput() const noexcept;
    bool effects() const noexcept { return effectChain(); }
    // Audio thread: an audio track monitoring its input wants to run while the transport is stopped.
    bool monitorsStopped() const noexcept;
    // The instrument's notes and this block's events (null for an effect chain). Audio thread.
    NoteEvents* notes() noexcept { return notes_.get(); }
    ~ComponentChain();

    // Whether this chain was built from the same components, in the same order, at this rate, so a
    // project update keeps it (and its running state, such as a reverb's tail) and only sets values.
    bool sameComponents(const std::vector<ComponentSpec>& specs, double sampleRate) const noexcept;
    // Control thread: what setValues(specs) stores, worked out once (each value looked up and constrained once), and
    // where it changes what the chain holds: `first` is -1 nothing, -2 samples or host data (the chain as a whole),
    // else the first entry whose values, bypass or auto gain differ (play-ahead's stages: only it and the entries
    // after it re-run). A plan it could not make (out of memory) has `ok` false and `first` -2; setValues then stores
    // and marks every component.
    struct ValuesPlan {
        bool ok = false;
        int first = -2;
        std::vector<std::vector<uint64_t>> bits;  // per entry, per parameter: the value to hold, as double bits
        std::vector<uint64_t> hostSigs;           // per entry: hostSignature of its spec
    };
    ValuesPlan planValues(const std::vector<ComponentSpec>& specs) const noexcept;
    // Control thread. Sets every value and bypass the specs give, the rest of the values back to
    // their defaults, so a kept chain sounds as a freshly built one would (an export builds afresh).
    // These are restores: they ramp but don't override an automation lane. Only a component whose values or host
    // data differ from what it holds is stored and marked for the audio thread to re-resolve (a project resent
    // unchanged re-resolves nothing); every component is handed its samples and host data, which keep what they
    // already have. `plan` is planValues(specs) for this chain (compared again with what is held, so a knob moved
    // since it was made is still restored); without one, it is made here.
    void setValues(const std::vector<ComponentSpec>& specs, const ValuesPlan& plan) noexcept;
    void setValues(const std::vector<ComponentSpec>& specs) noexcept { setValues(specs, planValues(specs)); }
    // Control thread: whether setValues(specs) would change anything (a value, bypass, auto gain, samples or host
    // data): play-ahead re-renders a kept chain's track only when it does.
    bool valuesChange(const std::vector<ComponentSpec>& specs) const noexcept { return firstValueChange(specs) != -1; }
    // ... and where (planValues(specs).first).
    int firstValueChange(const std::vector<ComponentSpec>& specs) const noexcept { return planValues(specs).first; }
    // Control thread (tests, benchmarks): how many value updates component `index` has had (setValue, setValueAt, or a
    // setValues that changed its values or host data); 0 for an index the chain does not have. The audio thread
    // re-resolves an entry's parameters only when this moves, or a lane, a ramp or the play state does.
    uint32_t valuesGeneration(std::size_t index) const noexcept {
        return index < entries_.size() ? entries_[index]->generation.load(std::memory_order_acquire) : 0;
    }
    // Control thread: a knob move. It overrides the parameter's automation lane until the next Play.
    // False for an index or parameter id the chain does not have, or a non-finite value.
    bool setValue(std::size_t index, const std::string& parameterId, double value) noexcept;
    // As setValue, by the parameter's index (parameterIndexOf): any thread, atomics only (play-ahead's parked edits).
    bool setValueAt(std::size_t index, int parameter, double value) noexcept;
    bool setBypass(std::size_t index, bool bypass) noexcept;
    // Per-slot auto gain (1.0.8, auto_gain.h): a trim after component `index` matching its output's short-term
    // loudness to its input's, applied before its bypass crossfade (so a bypassed slot plays its input untrimmed).
    // Off by default; the project's "auto_gain" sets it at build and on every update. Only an effect chain (build())
    // has it: an instrument's, per-note FX's and modulators' chains ignore "auto_gain" and refuse setAutoGain.
    // Turned off while playing, the trim ramps to unity over 10 ms first (no click). Control thread: false for an
    // index the chain does not have. Any thread: the trim now in dB (0 while off), or false for no such index.
    bool setAutoGain(std::size_t index, bool on) noexcept;
    bool autoGainDb(std::size_t index, float& db) const noexcept;
    // Per-slot output meter (1.0.8): each side's peak (linear) of what component `index` passes on (after its trim and
    // bypass crossfade) since the last read, and whether any sample went over full scale (|x| > 1) since then. Any
    // thread but the audio thread; lock-free; reading resets them. False for no such index.
    bool readSlotMeter(std::size_t index, float& peakL, float& peakR, bool& clipped) const noexcept;
    // The armed signal (1.1.0, ArmedVersion): control thread. On, every component with an armed version plays it
    // (and reports its latency); the caller compensates again (Engine::updateCompensation). An effect chain of a
    // track whose input is armed for monitoring, never an export's.
    void setArmed(bool armed) noexcept;
    bool armed() const noexcept { return armed_.load(std::memory_order_relaxed); }
    // Control thread: whether component `index` plays its armed version now (the chain is armed, it has one that
    // differs for its values, and it is not bypassed): the device header's badge. False for no such index.
    bool slotArmed(std::size_t index) const noexcept;
    // Per-slot cost (1.1.0): component `index`'s share of real time (its process time over the audio time the chain
    // ran, 0.01 = 1 % of a core) since the last read, and the latency it reports now (0 while bypassed). A read asks
    // the audio thread to time each slot (a clock pair per slot, one block in four) for kCpuWatchSeconds from then; share is
    // -1 until a measured block has passed. Control thread, one reader at a time (the Engine's lock). False for no
    // such index.
    static constexpr double kCpuWatchSeconds = 2.0;
    bool readSlotCost(std::size_t index, double& share, uint32_t& latency) const noexcept;
    // Control thread: component `index`'s latency now (as latencyFrames() counts it).
    uint32_t slotLatency(std::size_t index) const noexcept;
    // Control thread: each component's state as save_state writes it, in chain order. Components
    // must allow save_state while they process (the component interface's thread rule).
    struct SavedState {
        bool ok = false;
        uint32_t version = 1;
        std::vector<uint8_t> data;
    };
    std::vector<SavedState> saveStates() const;
    // Control thread: the chain as specs, with every current value, bypass and (optional) state, so a
    // rebuilt component can take over where this one is.
    std::vector<ComponentSpec> currentSpecs() const;
    bool uses(const std::string& id) const noexcept;
    // Any thread but the audio thread, while the chain plays: component `index`'s latest display block
    // (ModuleProcessor::readDisplay), at most `max` floats; -1 for an index the chain does not have. A rack's child
    // is index + (child + 1) * 65536 (fx-racks; docs/engine.md, Racks).
    int32_t readDisplay(std::size_t index, float* out, uint32_t max) const noexcept;
    // Control thread: the automation table for `lanes` (component lanes of this chain's `layer`;
    // empty for the master). Null when no lane targets the chain.
    // An instrument takes the lanes with target type "instrument" instead.
    std::unique_ptr<ComponentAutomation> automationFor(
        const std::shared_ptr<const std::vector<ProjectAutomationLaneSpec>>& lanes, const std::string& layer) const;
    // A key for the lanes `automationFor` would pick, so an unchanged table is not resent.
    static std::string automationKey(const std::vector<ProjectAutomationLaneSpec>& lanes, const std::string& layer,
                                     const char* targetType = "component");
    std::size_t size() const noexcept { return entries_.size(); }
    // The longest tail any component declares, in frames (kInfiniteTail for an endless one); 0: none.
    uint32_t tailFrames() const noexcept;
    // The delay the components add, in frames: the sum of their declared latencies.
    uint64_t latencyFrames() const noexcept;
    // An estimate of the memory the chain holds, for the project-state budget.
    static uint64_t estimateBytes(std::size_t components, std::size_t parameters) noexcept;

    // Audio thread: runs every component over left/right in place (m <= kMaxFrames). An instrument
    // writes left/right (their input is ignored) from the events in notes(), which it then clears. Lanes are read
    // only while `time->playing` (they hold while stopped); null time: no transport at all. A component that fails a block passes its input through;
    // non-finite output becomes 0. A bypassed component crossfades to its input over 5 ms, then
    // is not run at all. A component that says it has fallen silent (ModuleProcessor::quiet()) sleeps (is
    // not run) until an event or input that is not silent; a declared tail alone never puts one to sleep, so
    // the output doesn't depend on the block size. An instrument's input is its notes: no events, none held.
    void process(float* left, float* right, uint32_t m, double sampleRate, const ChainTime* time) noexcept {
        processRange(left, right, m, sampleRate, time, 0, SIZE_MAX);
    }
    // Audio thread (or play-ahead's producer, which owns the chain while a track is ahead), an effect chain: process()
    // for entries [first, last) only. Each entry keeps its own Play, values and state, so running each entry over the
    // same chunks at different times (play-ahead's stages: docs/engine.md) has the bits of running the chain at once.
    // An instrument (or a chain with MIDI effects) runs whole: [first, last) must cover it.
    void processRange(float* left, float* right, uint32_t m, double sampleRate, const ChainTime* time, std::size_t first,
                      std::size_t last) noexcept;
    // The entries process() runs (an instrument's MIDI effects run before them, runMidiEffects).
    std::size_t audioEntries() const noexcept { return entries_.size() - midiCount_; }
    // Audio thread: the last process() ran nothing (every component asleep: sleepsThrough), so its output is its input
    // (an instrument's: +0).
    bool sleptLastBlock() const noexcept { return slept_; }
    // Audio thread: clears every component's running state (tails, delay lines), as after activate; a no-op when
    // nothing has run since the last reset (an instrument is reset once when built, A3).
    void reset() noexcept;
    // Audio thread: swaps in a new automation table (or none) and returns the old one to retire.
    ComponentAutomation* swapAutomation(ComponentAutomation* next) noexcept {
        ComponentAutomation* old = automation_;
        automation_ = next;
        if (next != old) ++automationSwaps_;  // a freed table's address can come back: a swap is told apart by count
        return old;
    }

private:
    struct Entry {
        std::string id;
        bool samplePlayer = false;  // an audio track's clip player or the sampler: the Benchmark's "samples" part
        LiveInputUser* inputUser = nullptr;  // the processor, when it can play the device input (an audio track)
        std::unique_ptr<ModuleProcessor> processor;
        std::vector<ParameterResolver> resolvers;
        std::unique_ptr<std::atomic<uint64_t>[]> held;    // control-thread values, as double bits
        std::unique_ptr<std::atomic<uint32_t>[]> touches; // bumped after `held` by a knob move
        std::vector<uint64_t> seenBits;                   // audio thread: the bits last applied
        std::vector<uint32_t> seenTouch;                  // audio thread: the touch count last applied
        std::vector<std::array<double, kMaxFrames>> samples;
        std::vector<ParameterValue> values;
        std::atomic<bool> bypass{false};
        // Bumped (release) after any value or touch is stored: while it, the lanes and the play state stand still
        // and no parameter ramps, the audio thread keeps last block's values instead of resolving each parameter
        // (Flagship has 209; 2026-11-10 performance pass).
        std::atomic<uint32_t> generation{0};
        uint32_t seenGeneration = ~0u;           // audio thread
        uint64_t seenLanes = 0;                  // audio thread: the automation swap the values were resolved with
        bool seenPlaying = false, dynamic = true;  // audio thread: dynamic: a ramp or a lane moved a value
        bool anyTouched = false;  // audio thread: a resolver may hold a touch (a Play clears them)
        double mix = 1.0;  // audio thread: 1 processing, 0 bypassed, between while crossfading
        // Audio thread: asleep, the component is skipped (its output is silence) until an event or input that
        // is not silent (for an instrument: an event).
        bool asleep = false;
        uint64_t hostSig = 0;           // control thread: the samples and host data last applied (hostSignature)
        std::string structure;          // a rack's children or a merged device's variant (componentStructure; empty for anything else)
        std::unordered_map<std::string_view, int> index;  // parameter id to index (ids live in the descriptor)
        std::unique_ptr<KeyInput> key;  // a keyed effect's sidechain (null: not keyed)
        bool keyEvents = false;         // ... and it takes the key's notes
        bool noteEvents = false;        // per-note FX: it has an event input (its note's events)
        // Auto gain (setAutoGain): the flag, the trim now (audio thread writes), and the matcher (audio thread).
        std::atomic<bool> autoGain{false};
        std::atomic<float> autoGainDb{0.0f};
        bool autoGainWas = false;  // audio thread: on at the last block (turning on restarts it, off releases it)
        AutoGainMatcher matcher;
        // The slot's output meter (readSlotMeter): peaks since the last read, raised by the audio thread.
        mutable std::atomic<float> peakL{0.0f}, peakR{0.0f};
        mutable std::atomic<bool> clipped{false};
        uint64_t playEpoch = ~0ull;  // audio thread: the Play its values last saw (a new one ends touches)
        ArmedVersion* armedIf = nullptr;  // its armed version (null: none), cached at build
        // Per-slot cost (readSlotCost): process time the audio thread added while watched (single writer), and what
        // the reader saw last (the reader's own, under the Engine's lock).
        std::atomic<uint64_t> cpuNs{0};
        std::atomic<uint64_t> cpuFrames{0};  // ... over these frames (an entry may run on its own: processRange)
        mutable uint64_t cpuNsSeen = 0, cpuFramesSeen = 0;
        mutable double cpuShare = -1.0;
    };
    ComponentChain() = default;
    // setValues without a plan (out of memory): every value of `e` stored from `spec`.
    static void storeValues(Entry& e, const ComponentSpec& spec) noexcept;
    static void meterSlot(Entry& e, const float* left, const float* right, uint32_t m) noexcept;
    int parameterIndex(const Entry& e, const std::string& id) const noexcept { return parameterIndex(e, std::string_view(id)); }
    int parameterIndex(const Entry& e, std::string_view id) const noexcept;
    // Audio thread: entry `index`'s parameters for this block (lanes, ramps, touches), into e.values.
    void resolveEntry(Entry& e, std::size_t index, uint32_t m, const ChainTime* time, bool playing, bool newPlay) noexcept;
    // The wake-up and standing-value tests the loop (processRange, resolveEntry) and sleepsThrough share, so the
    // whole-chain sleep can never skip a block the loop would have run.
    // Its values stand as last resolved: no ramp, no lane swap since (a new value or touch is the generation's, or
    // for sleepsThrough changes_').
    bool valuesStand(const Entry& e) const noexcept;
    // Events this block wake it: notes for the chain, its key's notes, per-note events.
    bool eventsWake(const Entry& e, const KeyInput* key) const noexcept;
    // Its key sounds this block (a ducker follows its key through a gap in its input).
    static bool keySounds(const KeyInput* key, uint32_t m) noexcept;
    // Input that is not silent wakes an effect chain's entries (an instrument's ignore it); either sign of zero
    // passes on as it is.
    bool inputWakes(const float* left, const float* right, uint32_t m) const noexcept;
    // Its key this block (written by its sources this chunk), else null.
    static const KeyInput* keyThisChunk(const Entry& e, const ChainTime* time) noexcept;
    // Audio thread: whether processRange's loop over [first, last) would change nothing this block: every entry
    // asleep (or bypassed and faded out), its values standing (no new value, touch, lane, ramp, Play or play-state
    // change), no auto gain matching, and nothing that wakes one (no note or per-note event, no key that sounds or
    // brings notes, an effect chain's input all zero). The loop would then only resolve unchanged values, skip each
    // entry and meter silence, so the whole chain sleeps through the block (idle tracks, 2026-12-09). The entries'
    // part is worked out once, after a run (sleep_), and holds while changes_ and the transport stand.
    bool sleepsThrough(const float* left, const float* right, uint32_t m, const ChainTime* time, bool playing,
                       std::size_t first, std::size_t last) const noexcept;
    bool sleepsThroughCheck(const float* left, const float* right, uint32_t m, const ChainTime* time, bool playing,
                            std::size_t first, std::size_t last) const noexcept;  // (sleepsThrough's checks)
    // Audio thread: e.values with project modulation applied (time->modulation), or e.values itself.
    const ParameterValue* modulated(const Entry& e, std::size_t index, uint32_t m, const ChainTime* time) noexcept;

    enum class Kind : uint8_t { Effects, Instrument, Modulators, NoteEffects };
    bool effectChain() const noexcept { return !notes_ && !modulators_ && !noteFx_; }
    static std::unique_ptr<ComponentChain> make(const ModuleRegistry& registry, const std::vector<ComponentSpec>& specs,
                                                double sampleRate, Kind kind, std::string& error);

    std::vector<std::unique_ptr<Entry>> entries_;
    std::unique_ptr<NoteEvents> notes_;  // an instrument's notes; null for an effect chain
    double sampleRate_ = 0;
    ComponentAutomation* automation_ = nullptr;  // owned; swapped and retired by the Engine
    uint64_t automationSwaps_ = 0;               // counts swapAutomation calls; same thread as automation_
    uint64_t playEpoch_ = ~0ull;
    // Reset and not run since (reset() is then a no-op): set by reset(), cleared by process() and runModulator().
    // Any new path that runs a processor must clear it before calling in (debug-asserted at the call sites).
    // Owned by whichever thread owns the chain: the control thread while it is built, then the audio thread.
    // Set at build only for chains of built-ins (make()); a chain holding a loaded component is reset on the
    // audio thread as before.
    bool clean_ = false;
    std::size_t midiCount_ = 0;         // an instrument's MIDI effects: the last midiCount_ entries
    bool midiRan_ = false;              // audio thread: runMidiEffects ran for the block process() is about to play
    std::vector<Event> midiScratch_;    // their ping-pong buffer (NoteEvents::kCapacity; only with MIDI effects)
    bool modulators_ = false;   // built by buildModulators
    bool modNewPlay_ = false;   // audio thread: beginModulators saw a new Play
    bool noteFx_ = false;       // built by buildNoteEffects
    bool foreign_ = false;      // holds a loaded (third-party) component
    bool liveInput_ = false;    // holds a component that can play the device input (an audio track: LiveInputUser)
    const VoiceBus* voices_ = nullptr;   // audio thread: an instrument's voice bus for the next process()
    const Event* noteEvents_ = nullptr;  // audio thread: per-note FX events for the next process()
    uint32_t noteEventCount_ = 0;
    std::atomic<bool> armed_{false};            // setArmed (control thread)
    // Per-slot cost: the reader bumps cpuAsked_; the audio thread then times each slot for kCpuWatchSeconds and counts
    // the frames it timed (cpuFrames_, single writer).
    mutable std::atomic<uint32_t> cpuAsked_{0};
    uint32_t cpuAskedSeen_ = 0;  // audio thread
    double cpuWatchLeft_ = 0;    // audio thread: frames still to time
    uint32_t cpuPhase_ = 0;      // audio thread: which blocks are timed (one in four)
    std::atomic<uint64_t> cpuFrames_{0};
    // Bumped (release) by the control thread after any value, touch, bypass or auto gain it stores, so a sleeping
    // chain sees in one load that nothing of its entries moved (sleepsThrough).
    std::atomic<uint32_t> changes_{0};
    struct Sleep {
        bool valid = false;    // the last run covered the whole chain and left every entry asleep, values standing
        bool keys = false;     // some entry has a key (checked each block)
        bool playing = false;  // ... with these: the play state, its Play, the lanes and changes_ it saw
        uint64_t playEpoch = 0, lanes = 0;
        uint32_t changes = 0;
    } sleep_;                  // audio thread
    bool slept_ = false;       // audio thread: the last process() slept through (sleptLastBlock)
    std::array<float, kMaxFrames> stageL_{}, stageR_{};
    std::array<double, kMaxFrames> lane_{};
};

}  // namespace caw

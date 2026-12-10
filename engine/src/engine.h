// The mixer and its control side: tracks (an instrument and its inserts) with their own loop lengths, crossfaded
// chain changes, folder buses, sends, mute/solo, limiter and meters.
#pragma once

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "audio_input.h"
#include "component_chain.h"
#include "midi_clock.h"
#include "midi_device.h"
#include "midi_out.h"
#include "modulation_links.h"
#include "note_fx_host.h"
#include "execution.h"
#include "meters.h"
#include "module_registry.h"
#include "pattern.h"
#include "play_ahead.h"
#include "project.h"
#include "spsc.h"
#include "tempo_map.h"

namespace caw {

inline PartProfile* TrackClock::parts() const noexcept { return profile ? &profile->parts : nullptr; }

class SamplePreview;  // sample_preview.h: the sample browser's preview voice (API 33)

class MixPool;      // mix_pool.h
class OffloadRule;  // mix_pool.h

constexpr int kBlock = 64;  // frames the mixer runs at most at once (a chunk); component chains run in these blocks
constexpr int kScopeSize = 1024;
// Layer slots a new Engine starts with. It grows past them (setProject) up to maxLayers(), which
// its memory budget sets; this many are always available.
constexpr int kInitialLayerCapacity = 64;

struct Meters {
    float cpu = 0, peakL = 0, peakR = 0;
    bool playing = false;
    int64_t position = 0, loopLength = 0;
    int overloaded = 0;  // layers muted because the device ran out of time
};

struct LayerMeter {
    float peak = 0, progress = 0;  // peak: the louder side's
    float peakL = 0, peakR = 0;
    bool overloaded = false, active = false;
};

// scope() ids beside project layer indices: the master output and the Builder's audition, whose slot moves when
// the Engine grows (F7.3), so hosts address it by this id instead of a slot number.
constexpr int kScopeMaster = -1;
constexpr int kScopeAudition = -2;

struct VcaTable;  // a project's VCA groups (vca.h)

class Engine {
public:
    // sampleRate must be 8,000-192,000 Hz. Throws std::runtime_error if the mix graph cannot be
    // prepared there, or std::bad_alloc; the C API turns either into a null engine.
    explicit Engine(double sampleRate);
    Engine(double sampleRate, EngineResourceBudget resourceBudget);
    ~Engine();
    Engine(const Engine&) = delete;
    Engine& operator=(const Engine&) = delete;

    double sampleRate() const { return sr_; }
    // Audio input (caw.h API 18): monitoring, recording and the latency ping.
    LiveAudio& liveAudio() noexcept { return *audioIn_; }
    const EngineResourceBudget& resourceBudget() const noexcept { return resourceBudget_; }
    // Layer slots the engine holds: kInitialLayerCapacity at first, growing (never shrinking) when
    // a project needs more. The Builder's audition is the slot after them, so auditionSlot() ==
    // layerCapacity() and moves when the Engine grows; scope() takes kScopeAudition for it, never this index.
    int layerCapacity() const noexcept { return ctlCapacity_.load(std::memory_order_relaxed); }
    int auditionSlot() const noexcept { return layerCapacity(); }
    // The most layer slots this Engine's graph-working budget allows (at least kInitialLayerCapacity):
    // a project with more layers is refused by setProject.
    int maxLayers() const noexcept { return maxLayers_; }

    // Control thread. Each returns quickly; patterns parse and chains are built here, never on the audio thread.
    std::string setProject(const ProjectSpec& p);  // live: commands are applied by the audio callback
    // Offline render only: call while no audio callback can run; project commands are applied synchronously.
    std::string setProjectOffline(const ProjectSpec& p);
    std::string setProjectJson(std::string_view json);
    // Native components are loaded only after an explicit per-component trust decision.
    // legacySha256: CAW_LOAD_LEGACY_GRACE's file hash (the pre-load scan's grace for the file trusted before 1.0.7).
    ModuleLoadResult loadNativeComponent(const std::string& path, const std::string& expectedId, NativeModuleTrust trust,
                                         const std::string& legacySha256 = {});
    bool unloadNativeComponent(const std::string& id);
    // Export gap (API 58): an offline render's Engine is made from the project JSON alone, so it borrows the live
    // engine's loaded components named in `ids` (the app's allow-list: what it counts as loaded and trusted for this
    // project; ModuleRegistry::lend, under the trust the user chose, never reopened; hosted plug-ins too since API 60)
    // before setProjectOffline. Any thread.
    LentComponents lendLoadedComponents(const std::vector<std::string>& ids);
    // The user withdrew loaded component or plug-in `id` (ModuleRegistry::withhold): never lent again, and renders
    // that borrowed it fail "not loaded" from their next build. False when no loaded component or plug-in has that id.
    bool withholdNativeComponent(const std::string& id);
    void borrowComponents(const LentComponents& lent);
    // A foreign component (ModuleRegistry::addForeign: a hosted plug-in's processor, made by its loader), registered
    // and removed under the same lock as a loaded library's; a project names it by id like any component. The C API
    // reaches it through the plug-in loader only (caw_engine_load_plugin, API 57). `lend`: how it is lent to an
    // offline render (ModuleRegistry::addForeign; null: never). `withdrawn` and `keep`: a removal rolled back keeps
    // the entry's withdrawn flag (ModuleRegistry::removeForeign and addForeign).
    ModuleLoadResult registerForeignComponent(const ModuleDescriptor& descriptor, std::shared_ptr<void> owner,
                                              ForeignCreate create, ForeignLend lend = nullptr,
                                              WithdrawnFlag withdrawn = nullptr);
    bool unregisterForeignComponent(const std::string& id, WithdrawnFlag* keep = nullptr);
    // Whether any component (built-in, loaded or foreign) is registered under `id` (the plug-in loader checks a
    // file's ids before making any of its plug-ins).
    bool componentRegistered(const std::string& id);
    // The plug-in loader's pump (plugin_loader.h), on its plug-in thread, once its idle work found a new latency: runs
    // `idle` under the control lock (so no chain reads a latency while it changes; it only copies the latency the
    // adapters read into the descriptors, no plug-in code) and, when it returns true, works out the delay
    // compensation again. `idle` must not call back into the Engine. The lock is only tried (for about 10 ms): a
    // control call holding it may be waiting for the plug-in thread. True when `idle` ran and returned true; false
    // too when the lock was busy (the caller tries again at its next pump).
    bool idleForeignComponents(bool (*idle)(void* context), void* context);
    // A rebuild of a loaded component (a new file): it replaces the old build, and every chain that
    // uses it is rebuilt with the new one, crossfaded, keeping each instance's values, bypass and
    // (when the new build accepts it) state. On failure the old build keeps playing.
    ModuleLoadResult reloadNativeComponent(const std::string& path, const std::string& expectedId, NativeModuleTrust trust);
    std::unique_ptr<ModuleProcessor> createNativeComponent(const std::string& id);
    // {"ok":true,"components":[descriptor, ...]} for the loaded native components (moduleDescriptorJson).
    std::string nativeComponentsJson();
    // Component index that names a layer's native instrument instead of one of its inserts.
    static constexpr uint32_t kInstrumentIndex = 0xFFFFFFFFu;
    // A component index with this bit names component (index & ~kNoteComponentFlag) of the layer's per-note FX
    // (#127): knob moves and bypass fan out to every slot, the display reads the newest note's slot.
    static constexpr uint32_t kNoteComponentFlag = 0x40000000u;
    // A component index with this bit names MIDI effect (index & ~kMidiComponentFlag) of the layer's "midiComponents"
    // (1.1.0, midi_fx.h): entry 1 + that of its instrument's chain.
    static constexpr uint32_t kMidiComponentFlag = 0x20000000u;
    // Per-note FX (#127): the layer's voice budget, active slots and overflow (any thread; false: none there).
    bool noteFxStats(const std::string& layerId, NoteFxStats& out);
    // Play after Stop: an instrument still ringing fades out over its next 5 ms, rendered at Play (inside one
    // callback). All the ringing instruments share this many frames of that work, so Play never costs more than
    // two 5 ms tails at 48 kHz: one or two fade over 5 ms, more over less each (16: 0.6 ms).
    static constexpr int kPlayTailBudgetFrames = 480;
    // A native component's parameter while it plays: component `index` of the layer's inserts (an
    // empty layer id: the master chain; kInstrumentIndex: the layer's instrument). Ramps over the parameter's smoothing. False if there is no
    // such component or parameter. A later project update sets the values it names again.
    bool setComponentParam(const std::string& layerId, uint32_t index, const std::string& param, double value);
    // Play-ahead (play_ahead.h, docs/engine.md): a track nobody touches is rendered up to 300 ms ahead on its own
    // thread, and the callback plays it from a ring; off on a new Engine (the app turns it on). Any edit sends it back to live first (it plays
    // out what was rendered, then takes the edit); an underrun fades it out over 5 ms and it plays live from then on.
    void setPlayAhead(bool on);
    bool playAhead() const noexcept { return aheadOn_.load(std::memory_order_relaxed); }
    struct AheadStats {
        int tracks = 0;          // tracks rendered ahead now
        uint64_t underruns = 0;  // since the Engine was made
        uint64_t drops = 0;      // rings dropped by a seek, loop, tempo or project change
        uint64_t workNs = 0;     // the ahead threads' render time, summed (tests: the callback's fills; not the lead) ...
        uint64_t workFrames = 0; // ... for this many frames, summed over the tracks
        // Why tracks left their rings (each drain, fast drain or drop counted once, by its first cause), the tracks
        // that started a lead on the callback, and the frames rendered ahead that were never heard (dropped or cut).
        uint64_t causes[14] = {};  // indexed by AheadCause (kAheadCauses)
        uint64_t leads = 0;
        uint64_t discardedFrames = 0;
        uint64_t handBacks = 0;    // tracks back live (each drain, drop or stop's end)
        uint64_t catchUps = 0;     // callbacks that rendered a group's shortfall (its thread behind)
        uint64_t catchUpFrames = 0;  // ... the frames they rendered (each group's once, whatever its members)
        uint64_t rewinds = 0;        // tracks that played on from their history through a jump (none rendered again)
        uint64_t rewoundFrames = 0;  // ... the frames of history they played again (each group's once)
        uint64_t catchUpMisses = 0;  // ... or could not, the thread in a chunk: the group came back the fast way
        uint64_t stageEdits = 0;     // device edits a track ahead with stages took at that device's frontier (no drain)
        uint64_t laterEdits = 0;     // pattern or length edits wholly past a ring's frontier, taken by its producer (no drain)
        // A track ahead alone with a stage held close (a device's page open) whose thread fell behind: the callback ran
        // the held stages' shortfall itself (aheadCatchUpStages; the instrument stays at the ring's depth) ...
        uint64_t stageCatchUps = 0;       // ... this many times
        uint64_t stageCatchUpFrames = 0;  // ... for these frames (each stage's once)
        uint64_t stageCatchUpMisses = 0;  // ... or could not, the thread inside a chunk of the track: an underrun
    };
    // Why an ahead track goes back live (AheadStats::causes; the stress JSON's "ahead_causes" keys: aheadCauseName).
    enum AheadCause : int {
        kAheadSeek = 0,    // Play, or a jump
        kAheadLoop,        // the loop or song length moved the playhead or a wrap inside a ring
        kAheadTempo,       // a tempo, signature or seed change
        kAheadProject,     // a project update for the track (its pattern, chain, routing, removal)
        kAheadStop,        // the stop's fade ended
        kAheadMute,        // muted, soloed out or shed
        kAheadUnderrun,    // the producer fell behind
        kAheadInboxFull,   // more parked commands than its inbox holds
        kAheadHold,        // the app's held intent
        kAheadEdit,        // an edit (a value, the app's one-shot edit intent)
        kAheadPreview,     // a note from a device or a preview aimed at it
        kAheadTouches,     // automation writing ended (ReleaseTouches)
        kAheadOther,       // anything else that made it ineligible
        kAheadRegroup,     // it comes back to go ahead again in a larger group (a track or group joining it)
        kAheadCauses
    };
    static_assert(kAheadCauses == 14, "AheadStats::causes and the stress result's hold every cause");
    static const char* aheadCauseName(int cause) noexcept;
    // Why a track is not ahead (Engine::aheadReasons; the Benchmark's per-track report): kWhyOk while it is.
    enum AheadWhy : int {
        kWhyOk = 0, kWhyOff, kWhyProfiling, kWhyClock, kWhyInactive, kWhyBus, kWhyShed, kWhyPreviewing, kWhyMidiOut,
        kWhyNoInstrument, kWhyLiveInput, kWhyForeign, kWhyFading, kWhyAudition, kWhyKeysOut, kWhyInputs, kWhyNoteFx,
        kWhyListened, kWhyModulated, kWhyStem, kWhyMuted, kWhyHeld, kWhyBanned, kWhyQuiet, kWhyNoRing, kWhyLiveDependency,
        kWhyLatency, kWhyVca, kWhyFeedback, kWhyRoutes,
        kWhyStarting,  // may go ahead and has not yet (one start a callback, the thread busy, the routing a chunk old)
        kWhyCount
    };
    static const char* aheadBlockName(int why) noexcept;
    // Control thread: each layer's last AheadWhy (a diagnostic: the audio thread writes it every callback), by id.
    std::vector<std::pair<std::string, std::string>> aheadReasons();
    AheadStats aheadStats() const noexcept;
    // Tests: play-ahead's producers in their cold sleep now (PlayAhead::coldForTest; 0 with play-ahead off).
    int aheadColdForTest() const noexcept;
    // The app's intent on a layer (API 50): Hold while a finger is down on one of its controls or its device page is
    // open (it comes back live, by the drain, and stays live; holds are counted), Release ends one hold (the 3 s quiet
    // time starts then), Edit is a one-shot touch before an edit. Always true: a layer with no slot yet (or not in the
    // project yet) keeps its holds for when it gets one. Any thread, never waiting for ctl_; play-ahead on or off.
    enum class AheadIntent { Release = 0, Hold = 1, Edit = 2 };
    bool playAheadIntent(const std::string& layerId, AheadIntent intent);
    // The same for one device of the layer (API 52; `component` as setComponentParam takes it: kInstrumentIndex, an
    // insert's index, or a MIDI effect's). A layer ahead alone keeps playing ahead: a Hold keeps that device's stage and
    // those after it near the playhead (its edits land within tens of ms, the stages before it keep the ring's depth),
    // an Edit does so for a few seconds; a layer that could only go ahead with others (a group) takes it as the whole
    // layer's. A per-note component (kNoteComponentFlag) is the whole layer's.
    bool playAheadDeviceIntent(const std::string& layerId, uint32_t component, AheadIntent intent);
    // Tests and tools: whether Engines made after this split an ahead track into per-device stages (on by default).
    static void setPlayAheadStagesForTest(bool on) noexcept;
    // Play-ahead's memory (docs/engine.md, "Memory budget"): its rings, their history behind the playhead (at most 20 s
    // a ring) and their chunk records, in bytes; 256 MB by default. Any thread but the callback, any time: a change
    // makes every ring's new arrays here, each ring takes its own in at a callback while no track plays from it (the
    // next callback for one not in use, when its track lets go otherwise), and the arrays it replaced are freed off
    // the callback (aheadCollect, setAheadMemoryBudget, meters). Pages are used only by the rings of tracks that play
    // ahead; the rings' 300 ms depth is kept whatever the budget.
    void setAheadMemoryBudget(uint64_t bytes);
    static void setAheadMemoryBudgetForTest(int64_t bytes) noexcept;  // tests: every new Engine's (-1: its own)
    uint64_t aheadHistoryFrames() const noexcept;  // each ring's history in frames (0: none, or play-ahead never on)
    struct AheadMemory {
        uint64_t budget = 0;       // the budget in force (bytes)
        int64_t historyFrames = 0; // each ring's history under it (0 before play-ahead is first on)
        uint64_t ringBytes = 0;    // the rings' arrays now (allocated; their pages are written only as tracks use them)
        uint64_t usedBytes = 0;    // ... of which written: what play-ahead holds in memory now
    };
    AheadMemory aheadMemory() const noexcept;
    void aheadCollect() noexcept;  // frees arrays the callback handed back (any thread but the callback)
    bool aheadRingsSettledForTest() const noexcept;  // every ring at the budget's history
    double aheadSpeedRatioForTest() const noexcept { return aheadSpeedRatio_.load(std::memory_order_relaxed); }
    // Tests: frames past the playhead at which an edit to the layer's device (as setComponentParam takes it) made now
    // would land, if the layer plays ahead with stages and nothing renders before the next callback (no thread); -1
    // otherwise.
    int64_t aheadLandsInForTest(const std::string& layerId, uint32_t component);
    // Tests: every Engine made after this renders ahead with no thread: its rings are filled on the callback, each
    // chunk, to `extraFrames` past what the chunk plays (-1: off, as made).
    static void setPlayAheadForTest(int extraFrames) noexcept;
    static int playAheadForTest() noexcept;
    static void setPlayAheadLeadForTest(bool on) noexcept;
    static void setPlayAheadDepthForTest(double seconds) noexcept;  // tools: the rings' depth of Engines made after it (0: the default)  // ... and each track starts with a lead, as with the thread
    static bool playAheadLeadForTest() noexcept;
    // Tests: the ahead renderer renders nothing while set (an underrun); `prefault` false: nor writes its rings'
    // pages ahead (a thread not scheduled at all).
    void stallPlayAheadForTest(bool on, bool prefault = true) noexcept;
    // Tests: the ahead thread does nothing at all while set, not even let a track go (a producer stuck mid-batch).
    void stickPlayAheadForTest(bool on) noexcept;
    // Project modulation (#161, modulation_links.h; API 19): a running modulator's knob or bypass, a link's amount
    // while it plays, and what the audio thread last published (a modulator's outputs, 0..1; a link's target's summed
    // offset in normalized travel). The readers never wait: 0 (outputs) or false while a project update runs.
    bool setModulatorParam(const std::string& modulatorId, const std::string& param, double value);
    bool setModulatorBypass(const std::string& modulatorId, bool bypass);
    bool setModulationAmount(uint32_t linkId, double amount);
    int32_t modulatorOutputs(const std::string& modulatorId, float* out, int32_t max);
    bool modulationOffset(uint32_t linkId, float& out);
    // Bypasses (or brings back) a playing native component, crossfaded. False if there is none.
    bool setComponentBypass(const std::string& layerId, uint32_t index, bool bypass);
    // {"ok":true,"components":[{"index","ok","version","state"(base64)}]} for a layer's chain (empty
    // id: the master's; its instrument has index kInstrumentIndex), as each component's save_state writes it now; store it in the project so a
    // reload or an export starts from it. {"ok":false,...} if the layer has no chain.
    std::string componentStatesJson(const std::string& layerId);
    // Gives a playing native component a new saved state (API version 14): the convolver's WAV impulse, a preset's
    // state. The component's chain is rebuilt here, on the control thread, with every component's current values
    // and state and this one's replaced, then crossfaded in as a project update would. False (nothing changes) when
    // there is no such component or it refuses the state.
    bool setComponentState(const std::string& layerId, uint32_t index, const uint8_t* data, size_t size, uint32_t version);
    // Live display data (#173): the latest block a playing component published (ModuleProcessor::readDisplay),
    // at most `max` floats into out; the count, 0 when it has none (or the control thread is busy: it never
    // waits), -1 when there is no such component. Any thread but the audio thread.
    int32_t componentDisplay(const std::string& layerId, uint32_t index, float* out, uint32_t max);
    // Per-slot auto gain (1.0.8, API 39; ComponentChain::setAutoGain): turns a playing effect's loudness-matching trim
    // on or off (a later project update sets it again from "auto_gain"). False for no such effect (the instrument and
    // per-note FX have none). autoGainDb: the trim now (0 while off); never waits (false while busy or none).
    bool setComponentAutoGain(const std::string& layerId, uint32_t index, bool on);
    // 1 with the trim, 0 busy (try again), -1 no such effect.
    int32_t componentAutoGain(const std::string& layerId, uint32_t index, float& db);
    // Per-slot output meter (1.0.8, API 39; ComponentChain::readSlotMeter): read and reset. 1, 0 busy, -1 none.
    // The instrument (kInstrumentIndex) has one too.
    int32_t componentMeter(const std::string& layerId, uint32_t index, float& peakL, float& peakR, bool& clipped);
    // Per-slot cost and the armed badge (1.1.0, API 44; ComponentChain::readSlotCost, slotArmed): the slot's smoothed
    // CPU share (-1 until measured; a read starts the timing), its latency now in frames, and whether it plays its
    // armed (near-zero-delay) version. 1, 0 busy, -1 none. The instrument (kInstrumentIndex) has one too.
    int32_t componentCost(const std::string& layerId, uint32_t index, double& share, uint32_t& latency, bool& armed);
    void setLayerMix(const std::string& layerId, double volume, double pan, bool mute, bool solo);
    // A VCA group's fader (linear, 0..+12 dB), mute and solo while it plays (API 47; vca.h). False if the project
    // has no such group. A later project update sets the values it names again.
    bool setVca(const std::string& groupId, double volume, bool mute, bool solo);
    // A send while it plays (send `index` of the layer's project "sends"): its level (linear, 0..+12 dB), pre- or
    // post-fader and mute, ramped over a block. False if the layer has no such send. A later project update sets
    // the values it names again.
    bool setSend(const std::string& layerId, uint32_t index, double level, bool pre, bool mute);
    // The routes (sends, to buses or tracks, feedback or not, and sidechain keys) each slot's mix graph holds until a
    // project needs more: setProject then rebuilds the graph for the most any one layer feeds, within the memory
    // budget (owner, 2026-11-19).
    static constexpr int kDefaultRoutes = 24;
    // Note previews (#103): a held note on a layer's instrument, heard through its effects and mix, while playing or
    // stopped. [id] is the caller's handle: a second noteOn with it ends the first. Only tracks (layers with an
    // instrument) can preview.
    // The preview calls return 1 when the command reached the audio thread's queue, 0 when it stayed full (API 40;
    // an off keeps its entry, so a later off still ends the note), -1 when there was nothing to send.
    int noteOn(const std::string& layerId, int32_t id, double pitch, double velocity);
    int notePitch(int32_t id, double pitch);  // glides a held preview to [pitch] without a new attack
    int noteOff(int32_t id);
    int notesOff();
    // MIDI from devices (caw.h, API 15): messages for [layerId]'s instrument, queued for the audio thread, which
    // plays each at its frame from its time on the MIDI clock (midiClockNs; 0 means now). UMP words (MIDI 1.0
    // Channel Voice ones upscaled to MIDI 2.0) or MIDI 1.0 bytes. Returns the messages queued; a full queue drops
    // the rest (counted in midiDropped). Any thread but the audio thread.
    int midiUmp(const std::string& layerId, const uint32_t* words, int count, int64_t timeNs);
    int midiBytes(const std::string& layerId, const uint8_t* bytes, int count, int64_t timeNs);
    // Ends every device note on [layerId] (empty: every layer), at the next callback.
    void midiRelease(const std::string& layerId);
    void setMidiOptions(bool mpe, double bendRange, double noteBendRange, double delayMs) noexcept;
    uint64_t midiDropped() const noexcept;
    static int64_t midiClockNs() noexcept;
    // The transport's position in samples (into the project loop, not wrapped) the audio thread renders at [timeNs]
    // on the MIDI clock, from the last callback's start; -1 while not playing or before a callback.
    int64_t positionAt(int64_t timeNs) const noexcept;
    // Tests only: the MIDI clock the audio thread reads (-1: the real one).
    void setCommandRetriesForTest(int retries) noexcept { sendRetries_ = retries; }  // control thread
    void setMidiClockForTest(int64_t ns) noexcept { midiClockTest_.store(ns, std::memory_order_relaxed); }
    // ---- MIDI out and the MIDI clock (caw.h API 47; midi_out.h, midi_clock.h) ----
    // The platform sender's side: up to `cap` timed messages the audio thread queued (one thread at a time), and
    // how many a full queue (or a callback past its share) dropped. Offline renders never queue any.
    int32_t midiOutDrain(MidiOutMessage* out, int32_t cap) noexcept;
    uint64_t midiOutDropped() const noexcept;
    // A platform sender attaches (true) or goes (false). Messages are queued only while one is attached, and an
    // attach starts from an empty queue, so a sender never gets a backlog of stale notes. Off by default.
    void setMidiOutActive(bool on) noexcept;
    bool midiOutActive() const noexcept { return midiOutActive_.load(std::memory_order_relaxed); }
    // A port's own offset (a cable, a synth's or Bluetooth's delay), added to every message's time: -1..+1 s.
    void setMidiOutPortOffset(int port, int64_t offsetNs) noexcept;
    // The output latency (a sample leaving the engine to the speaker), which every MIDI-out time adds so external
    // gear sounds with the engine's audio; the platform sets it from what caw_audio_latency measures.
    void setOutputLatencyNs(int64_t ns) noexcept;
    int64_t outputLatencyNs() const noexcept { return midiOutLatencyNs_.load(std::memory_order_relaxed); }
    // The frames the mix delays a track with no latency of its own (latency compensation plus the master chain's),
    // which MIDI-out times add too (control thread sets it at each project update).
    int64_t midiOutDelayFrames() const noexcept { return midiOutDelayFrames_.load(std::memory_order_relaxed); }
    // MIDI clock out: 24 ppqn on the ports in `portMask` (bit k: port k; 0: off) while playing, from the tempo map,
    // with Start, Continue, Stop and Song Position Pointer. A port added while playing starts at the next Play.
    void setMidiClockOut(uint32_t portMask) noexcept { clockOutMask_.store(portMask & 0xFFFFu, std::memory_order_relaxed); }
    // Following an incoming clock: Start, Continue, Stop and Song Position play and stop the transport, and the
    // ticks' tempo becomes the live tempo (the project's tempo map is not changed; it comes back when following
    // stops). Off by default. Any thread but the audio thread.
    void setMidiClockFollow(bool on);
    // Incoming clock bytes, all at `timeNs` on the MIDI clock (0 or less: now): 0xF8, 0xFA, 0xFB, 0xFC and 0xF2 with
    // its two data bytes; anything else is skipped. Returns the bytes the follower acted on. Not the audio thread.
    int midiClockIn(const uint8_t* bytes, int count, int64_t timeNs);
    double midiClockInBpm() const noexcept { return clockInBpm_.load(std::memory_order_relaxed); }
    bool midiClockFollowing() const noexcept { return follow_.load(std::memory_order_relaxed); }
    bool setMaster(double volume);  // false: the command queue stayed full (API 40), as for the controls below
    // play, playCountIn and stop return whether the command reached the audio thread's queue (false: it stayed
    // full, as when audio stalled; nothing changed).
    bool play(double fromStep = 0);  // fromStep: sixteenth steps into the project loop (out of range starts at 0)
    // Count-in: clicks [beats] beats at the tempo (previews still play), then plays from [fromStep] on the
    // sample after the last beat. 0 beats is play(). Its beats are the ticks (1/den notes) of the signature where
    // playback starts; with [bars], [beats] is bars (0..16) of that signature's ticks, so it starts on an accent.
    bool playCountIn(double fromStep, int beats, bool bars = false);
    // A scheduled start (caw.h API 56): plays from [fromStep] at the first sample whose time on the MIDI clock (the
    // callback-start clock positionAt reads) is at or after [timeNs]: the callback that takes it is silent up to that
    // frame. Already past: at once, and playAtTimeLate reads how late. While playing, it first stops as stop() does.
    // A stop, pause or another play before the time cancels it.
    bool playAtTime(double fromStep, int64_t timeNs);
    // How late (ns, >= 0) the last scheduled start sent was when the audio thread took it, or when a stall made it
    // late (0: on time); -1 before the audio thread has taken that one (an earlier one's answer is not read as its).
    int64_t playAtTimeLate() const noexcept;
    // How many Play commands (play, a count-in) have been sent (control thread): caw_audio_tune_buffer tells a new
    // playback from a long quiet one by it.
    uint64_t playsSent() const noexcept { return playCount_; }
    // The metronome: a short built-in click on every beat while playing (accented on the bar), mixed before the
    // safety limiter. Off by default; renders and exports never click.
    bool setMetronome(bool on);
    // The click's volume (0..1) and sound (caw.h CAW_CLICK_*), read by the audio thread at each click.
    void setMetronomeSound(double volume, int sound) noexcept;
    // A test tone: [seconds] (0..10) of a 440 Hz sine at -12 dBFS, playing or not, added after the master's gain
    // and transport fades and before the safety limiter; 0 ends it.
    void testTone(double seconds) noexcept;
    // Whether a tone is asked for or still plays: a request the audio thread has not taken yet, or the state it
    // published at its last callback (so a request ended before any callback, or too short to be a sample, is not).
    bool testToneSounding() const noexcept {
        return toneRequest_.load(std::memory_order_acquire) > 0 || toneActive_.load(std::memory_order_acquire);
    }
    // Drops any request and the tone in progress. Only while no process() runs (the device is closed).
    void resetTestTone() noexcept;
    // The sample browser's preview voice (sample_preview.h): mixed with the test tone, after the master's gain and
    // the transport's fades and before the safety limiter, playing or not.
    SamplePreview& samplePreview() noexcept { return *samplePreview_; }
    // A layer's slot for the preview's "layer" option (-1: none). Briefly under the control lock.
    int previewSlot(const std::string& layerId) { return deviceSlot(layerId); }
    // API 35 (#244): the live output's mono check and safety limiter (output_safety.h, OutputSafety::kLimiter and
    // kMono), which the device callback applies after process(); renders and exports never do. The limiter is on
    // by default. Any thread; the callback reads the flags once per render.
    void setOutputSafety(int flags) noexcept { outputSafety_.store(flags & 3, std::memory_order_relaxed); }
    int outputSafety() const noexcept { return outputSafety_.load(std::memory_order_relaxed); }
    // Sound quality (caw.h CAW_QUALITY_*): the built-ins read it while they play (quality.h). Normal by default.
    void setQuality(int quality) noexcept;
    int quality() const noexcept { return quality_.load(std::memory_order_relaxed); }
    // Ends every knob touch now, as a Play does, so the lanes rule again (an automation Touch write released).
    bool releaseTouches();
    // Stop (owner, 2026-12-04): at the next callback's start the transport stops where it is (the position stays
    // there; nothing plays on), the notes are released and the instruments and effects ring out at full level, their
    // state kept (reset only once quiet, or at the next Play). A track playing ahead cannot hand back its state at the
    // stop (its producer ran past it): only its ring fades out (5 ms) and its tail fades in after it; the master and
    // the live tracks stay at full level. Stopping a pause ends it silently: what was frozen never sounds.
    bool stop();
    // Pause (owner, 2026-12-04): at the next callback's start the output fades out over kPauseFadeSeconds and then
    // the whole engine freezes: nothing in the song runs (instruments, effects, modulators, play-ahead's rings and
    // the position all hold), the output is silence (the test tone and the sample preview still sound) and the
    // meters fall. resume() continues from the frozen sample with a fade in of the same length, the same bits as if
    // never paused once that fade has passed. A pause during a count-in cancels it. resume() when nothing is paused
    // (a pause the engine never took, or one a Stop ended) plays from `fromStep`, as play() does.
    bool pause();
    bool resume(double fromStep);
    // Whether the engine is frozen by a pause, at its last callback (playing() is then false).
    bool paused() const noexcept { return pausedFlag_.load(std::memory_order_relaxed); }
    static constexpr double kPauseFadeSeconds = 0.002;  // [Assumption] the pause's and resume's fade (no click), in whole blocks
    bool clearOverload();
    // Any thread, never blocks (a device opening, the app going to the background): every shed layer comes back and
    // the load history is forgotten at the next callback, so a throttled stretch doesn't thin the song for good.
    void requestSheddingReset() noexcept { sheddingReset_.store(true, std::memory_order_release); }
    // Any thread, never blocks (a device opening or rerouted, before its first callback): the callbacks of the
    // device's first kDeviceWarmSeconds of frames don't enter the load history (the CPU meter, the over-budget
    // share, Auto's averages). They are the stream starting, not the song: a shared or Bluetooth stream fills its
    // buffer back to back at first, on a core whose clock hasn't risen (#234). The performance hint still sees them.
    void requestDeviceWarmUp() noexcept { deviceWarmUp_.store(true, std::memory_order_release); }
    static constexpr double kDeviceWarmSeconds = 0.5;
    // Any thread: layers shed since the engine was made, and how many came back on their own (reportLoad).
    struct SheddingStats {
        uint64_t shed = 0, restored = 0;
        int mutedNow = 0;
    };
    SheddingStats sheddingStats() const noexcept {
        return {shedTotal_.load(std::memory_order_relaxed), restoredTotal_.load(std::memory_order_relaxed),
                overloadedFlag_.load(std::memory_order_relaxed)};
    }
    Meters meters();
    bool layerMeter(int index, LayerMeter& out);
    // Every project layer's meter under one lock, as layerMeter reads each: sink(ctx, i, meter) for the first
    // min(count, capacity) layers. Returns the layer count. Allocates nothing.
    int layerMeters(int capacity, void (*sink)(void* ctx, int index, const LayerMeter& meter), void* ctx);
    // The master's loudness (BS.1770-5 / EBU Tech 3341: momentary, short-term, integrated since the last Play or
    // reset) and true peak, after the safety limiter (meters.h). Not the audio thread.
    LoudnessMeter::Reading loudness();
    void resetLoudness();
    // Stereo correlation (-1..1, 0 while silent) of the master, or of a project layer (track or folder bus, what
    // it sends on). False for an index that is not a project layer.
    float masterCorrelation() const noexcept { return masterCorrelation_.read(); }
    bool layerCorrelation(int index, float& out);
    int scope(int index, float* out, int n);  // a project layer index, kScopeMaster or kScopeAudition
    // Offline renders only (stems, render_stems.cpp), while no process() runs: from the next process() on, the output
    // of project layer `layerId` (a track or a folder bus: what it sends to its parent bus or the master, after its
    // effects, volume, pan and latency compensation, as it meets the others) is also copied into left and right at
    // the frames it plays in each process() call. The buffers must hold as many frames as every later call; frames
    // the layer doesn't play are left as they are (the caller clears them). False if the layer has no slot.
    // `preFader` (freeze and bounce, 1.0.5): the layer's signal after its instrument and effects, before its volume,
    // pan, sends and latency compensation (still late by the layer's own latency: layerLatency).
    bool setOutputTap(const std::string& layerId, float* left, float* right, bool preFader = false);
    void clearOutputTaps();
    // Control thread: frames a layer's own instrument, per-note FX and effects delay its signal (what latency
    // compensation adds up for it); 0 for a layer with no slot.
    int64_t layerLatency(const std::string& layerId);
    int64_t loopLength();                     // samples in the project loop
    // The tempo map and time signatures (1.0.3, C API 31; tempo_map.h). Each replaces the project's until the next
    // project update, which sets them again from its "tempo_map" and "time_signatures". Checked (an error, nothing
    // changes); built here and swapped in on the audio thread through the command queue. "" on success.
    std::string setTempoMap(std::vector<TempoPointSpec> points);
    std::string setTimeSignatures(std::vector<TimeSigSpec> sigs);
    // Where the transport is (any thread but the audio thread): its sample, beat, seconds, the tempo there, and the
    // bar, beat in the bar (quarter notes) and signature from the signatures.
    struct SongPosition {
        int64_t frame = 0;
        double beat = 0, seconds = 0, bpm = 120;
        int64_t bar = 0;
        double beatInBar = 0;
        int num = 4, den = 4;
        bool playing = false;
    };
    SongPosition position();
    // The control side's copy of the map and signatures the engine plays by (tests, the C API).
    SongTime songTime();
    // Mix-graph routing updates the graph refused; always 0 unless the routing derivation is wrong.
    uint32_t routingRejections() const noexcept { return routingRejections_.load(std::memory_order_relaxed); }
    // Tests only, between process() calls: graph nodes the last chunk ran.
    uint32_t mixGraphNodesRun() const noexcept;
    // Tests only, between process() calls: slots the per-chunk loops (planning, solo, routing) visit.
    int slotsScannedPerChunk() const noexcept;
    // Tests only: the track gain glide's per-sample factor (set when the Engine is made, speed phase 5a).
    double trackGainCoefForTest() const noexcept { return trackGainCoef_; }
    // Tests only, between process() calls: run the mix graph in its plain order instead of level by level (speed
    // phase 5b), from the next routing update on; the output must be the same bits.
    void setMixLevelsForTest(bool on) noexcept;
    // Tests only, between process() calls: the mix graph's levels at the last routing update (0: not routed).
    uint32_t mixGraphLevelsForTest() const noexcept;
    // Tests only: skip the master DC blocker and limiter so layer output can be checked exactly.
    void setMasterBypass(bool on) { bypass_.store(on, std::memory_order_relaxed); }

    // The mix graph's worker pool (speed phase 5c, mix_pool.h): independent nodes of a graph level (tracks, folder
    // buses) run on several threads, the output the same bits as on one. Control thread, only while no process()
    // runs (before a device starts, after it stops, or with no device): start `workers` threads (at most
    // MixPool::kMaxWorkers; 0 makes a pool that runs everything on the callback thread), or stop them. False if the
    // threads could not be made (then it runs serially).
    bool startMixPool(uint32_t workers);
    bool startMixPool(uint32_t workers, bool live);  // live: workers tuned to the device's callback (thread_tuning.h)
    void stopMixPool() noexcept;
    uint32_t mixWorkers() const noexcept;
    // When the pool is used: Auto (the default) once the callbacks' measured load (reportLoad) has stayed above
    // kMixParallelLoad for kMixParallelSeconds, or its peaks have (2026-11-27: a bursty song's peaks, not its mean,
    // are what miss the deadline): callbacks over kMixPeakLoad, counted with a kMixPeakSeconds decay, above
    // kMixPeakCount (three such callbacks within about a second: two stalled callbacks, a preempted thread's, are not
    // enough) and lasting over kMixPeakTime in all, with the same decay (so at small buffers three short callbacks
    // are not enough either); back to one thread once the load
    // less the time the callback spent waiting for workers stays below kMixSerialLoad (or, turned on by the peaks
    // alone and the mean never over kMixParallelLoad since, at any mean) for kMixSerialSeconds with the count of
    // callbacks over kMixPeakOffLoad (less their wait for workers) under kMixPeakOffCount (the pool cuts the peaks it is on for, so the off
    // test's peak is lower): a burst after Play does not keep a medium song on the pool; Always; or Never. Any thread; read at
    // each callback. Auto also sizes the pool from that wait (speed phase 5d): while the callback waits more than
    // kMixWaitShare of the budget and longer than the workers ran tasks (the pool costs more than it gives) for
    // kMixWaitSeconds, one worker fewer takes tasks; at none, one thread, not tried again for kMixRetrySeconds;
    // while the wait stays under kMixWaitShare / 4 for kMixGrowSeconds, one more.
    enum class MixParallel : int { Auto = 0, Always = 1, Never = 2 };
    void setMixParallel(MixParallel mode) noexcept { mixMode_.store(static_cast<int>(mode), std::memory_order_relaxed); }
    static constexpr double kMixParallelLoad = 0.4, kMixParallelSeconds = 0.5;
    static constexpr double kMixSerialLoad = 0.08, kMixSerialSeconds = 5.0;
    static constexpr double kMixPeakLoad = 0.5, kMixPeakSeconds = 2.0, kMixPeakCount = 2.5, kMixPeakTime = 0.015;
    static constexpr double kMixPeakOffLoad = 0.25, kMixPeakOffCount = 0.5;
    // The peaks are not counted for kMixPeakWarmSeconds after Play (its first callbacks start voices on cold
    // caches); a pool the peaks alone turned on that goes off holds off kMixPeakHoldSeconds before the peaks may
    // turn it on again, and one they turn on again within kMixRetrySeconds of that stays on until the mean rule
    // turns it off (no flapping between a song's bursts).
    static constexpr double kMixPeakWarmSeconds = 0.25, kMixPeakHoldSeconds = 1.0;
    static constexpr double kMixWaitShare = 0.1, kMixWaitSeconds = 0.5, kMixGrowSeconds = 2.0, kMixRetrySeconds = 10.0;
    // Auto turning the pool on, or a shedding reset or a new device while it is on: for this long its callbacks
    // don't count toward shedding and it adds no worker (the pool starting, not the song). Longer than one of
    // Auto's worker steps (kMixWaitSeconds), so a pool that costs more than it gives can shrink first.
    static constexpr double kMixSettleSeconds = kMixWaitSeconds + 0.2;
    // Auto's tail guard (the merge's audio review, 2026-11-13; Claude's choice, for the owner to confirm): the
    // share of callback time whose raw load reached kMixTailLoad (its played frames' deadline missed), averaged over kMixTailSeconds separately for
    // callbacks that used the pool and for those that ran serial (before Auto turned on, its retry waits, levels
    // with one busy node). Once the pool has kMixTailSeconds of samples, a pooled share above the serial one by more
    // than kMixTailMargin for kMixTailHoldSeconds turns Auto off for kMixRetrySeconds, as the wait rule does: a
    // worker the system preempts mid-node makes rare late callbacks that the mean wait doesn't show. The deadline,
    // not shedding's 0.85: a busy pool's p99 can sit near 0.85 with nothing missed, and going serial for that
    // (a heavy song near the budget on one thread) made it worse in the bench.
    static constexpr double kMixTailLoad = 1.0, kMixTailSeconds = 2.0, kMixTailMargin = 0.02, kMixTailHoldSeconds = 1.0;
    // Any thread (tests, the bench): how many times the tail guard turned Auto off.
    uint32_t mixTailFallbacks() const noexcept { return tailFallbacks_.load(std::memory_order_relaxed); }
    // Auto's workers now (tests, diagnostics): those taking tasks, at most mixWorkers().
    uint32_t mixActiveWorkers() const noexcept;
    // Any thread: callbacks so far that handed the pool at least one level (the Benchmark's share of pooled ones).
    uint64_t mixPooledCallbacks() const noexcept { return pooledCallbacks_.load(std::memory_order_relaxed); }
    // Audio thread diagnostics (speed phase 5d) as JSON, for caw_audio_threads; reads the callback core's clock
    // from sysfs or the power API, so never on the audio thread.
    std::string audioThreadsJson() const;
    // The platform layer, once its device runs: whether the callback thread joined MMCSS "Pro Audio" (Windows).
    void setCallbackMmcss(bool mmcss) noexcept;
    // Audio thread (the device callback, after process()): whether anything sounds that the callback's clock
    // matters for (playing, a count-in, previews), and whether a performance hint session is open (the live pool's).
    bool audible() const noexcept { return playing_ || previewing_ || countInLeft_ > 0; }
    bool hintOn() const noexcept;
    // The platform layer's load stabilizer (load_stabilizer.h), for caw_audio_threads: what it did in the last
    // callback, the smoothed share of each period it spent keeping the core busy, and the smoothed share the
    // callback's own work took (what decides on or idle: LoadStabilizer::wanted). Atomics only.
    void noteStabilizer(uint8_t state, float share, float work) noexcept {
        stabilizerState_.store(state, std::memory_order_relaxed);
        stabilizerShare_.store(share, std::memory_order_relaxed);
        stabilizerWork_.store(work, std::memory_order_relaxed);
    }
    // The platform, around a live device (before it starts, after it stops): the pool with
    // MixPool::defaultWorkers(), Auto, and the count of live devices offline renders check.
    // The Benchmark's timed runs (stress_run.cpp), before they play: the pool with MixPool::defaultWorkers() on
    // Auto, as a live device has it; a test's pool (setMixThreadsForTest) stays as it is; while a live device runs
    // the mix stays on one thread (Never), leaving the cores to the live audio. True when the pool is the run's own.
    bool useBenchmarkMixPool();
    void startLiveMixPool();
    void stopLiveMixPool() noexcept;
    static int liveDevices() noexcept;
    // An offline render's Engine, before it renders: the pool with MixPool::defaultWorkers(), Always, unless a live
    // device runs (then it stays on one thread, leaving the cores to the live audio).
    void useOfflineMixPool();
    // Tests only, before Engines are made: every Engine made from now on starts a pool of `workers` and uses it
    // Always (0: Never; -1, the default: no override). Offline renders then keep that.
    static void setMixThreadsForTest(int workers) noexcept;
    static int mixThreadsForTest() noexcept;  // the override (-1: none; caw_tests --mix-threads N sets it)
    // Tests only, between process() calls: whether the last callback ran the graph with the pool.
    bool mixParallelForTest() const noexcept { return mixParallel_; }
    MixPool* mixPoolForTest() noexcept { return pool_.get(); }
    // The little-core offload (mix_pool.h OffloadRule; on Auto, with a pool): whether the last callback offloaded
    // (tests, between process() calls), and the callbacks so far that handed it a level (any thread: the Benchmark's
    // offload_pct).
    bool mixOffloadForTest() const noexcept { return offloadNow_; }
    uint64_t mixOffloadCallbacks() const noexcept { return offloadCallbacks_.load(std::memory_order_relaxed); }
    // Any thread: process() calls so far (a device callback of more than 512 frames makes several: BlockFifo's
    // chunks), the denominator of the Benchmark's mix_pooled_pct and offload_pct.
    uint64_t processCalls() const noexcept { return processCalls_.load(std::memory_order_relaxed); }
    const OffloadRule& mixOffloadRule() const noexcept { return *offload_; }
    // Tests only, before Engines are made (caw_tests --mix-offload 1): every Engine with a pool on Always offloads
    // every other callback whatever its core and load, so the parallel shards check the offload's bits as well.
    static void setMixOffloadForTest(bool alternate) noexcept;
    // Tests only, between process() calls: whether the layer's node ran in the serial lane at the last parallel
    // callback, and the levels the last chunk handed to the pool.
    bool mixLayerSerialForTest(const std::string& layerId) const;
    uint32_t mixParallelLevelsForTest() const noexcept;

    // Audio thread: no allocation, locks or I/O.
    void process(float* left, float* right, int frames) noexcept;
    // One callback's share of its time budget used, for [frames] frames at the engine's rate, of which the engine
    // rendered [rendered] (0: the same; through the device's BlockFifo it renders more or fewer than it plays, and
    // the load is counted per frame rendered). The average, the time over budget before a layer is shed and the
    // rest after it go by time, so any callback size behaves alike.
    void reportLoad(double load, int frames, int rendered = 0) noexcept;
    // The Benchmark (stress_run.h): this engine's component profile (null: off; component_chain.h). Set between
    // process() calls; the profile must outlive them. process() reads it once per call and hands it to every chain
    // in its ChainTime. A profile is filled by one thread at a time, so a profiling engine's mix runs serially: the
    // mix pool is used only when `wantsMixPool() && !chunkProfile_`.
    void setProfile(ChainProfile* profile) noexcept { profile_.store(profile, std::memory_order_release); }
    bool profiling() const noexcept { return profile_.load(std::memory_order_relaxed) != nullptr; }
    // Overload shedding (layers muted when the device runs out of time, and their return) on (the default) or off:
    // the Benchmark's engine measures the whole project, so nothing may be shed. The one check is where a layer
    // would be shed; a change also resets shedding (requestSheddingReset: every shed layer back, the load history
    // forgotten), so turning it off restores what was shed and turning it on starts clean.
    void setShedding(bool on) noexcept {
        if (shedding_.exchange(on, std::memory_order_relaxed) != on) requestSheddingReset();
    }

private:
    // First, so it outlives every component chain (built-ins keep a pointer to it).
    std::atomic<int> quality_{1};
    // The device input (monitoring, recording, the latency ping); audio tracks keep a pointer to it.
    std::unique_ptr<LiveAudio> audioIn_;
    std::atomic<bool> monitorWanted_{false};  // some audio track monitors its input (control thread sets it)
    void wakeMonitors() noexcept;
    struct Slot;
    struct Cmd;
    struct Retired;
    struct RetireList;  // what one graph node hands back in a chunk (engine.cpp)
    struct AutomationData;
    struct MixGraph;  // the graph that routes slots, folder buses and master (engine.cpp)
    struct SlotTable;  // the slots, their mix graph and order list at one capacity (engine.cpp)
    struct DelayLine;  // a track's latency-compensation delay (engine.cpp)
    struct SendTable;  // where a slot's sends and keys go, with their delays (engine.cpp)
    struct AheadMember;  // play-ahead: one member of a group of routed tracks (engine_impl.h)

    void drainRetired();
    size_t retireRoom() const noexcept;  // audio thread: entries the retired queue and its overflow can still take
    bool canRetire(size_t count) const noexcept;  // outside the graph
    // Inside the graph (speed phase 5c): whether `count` more fit in the node's own list and its share of the room.
    static bool canRetireNode(const RetireList& list, int count) noexcept;
    void assignRetireBudgets() noexcept;  // audio thread, before the graph: each node list's share of the room
    bool send(const Cmd& c);
    std::string setProjectImpl(const ProjectSpec& p, bool offline);
    void applyCommands() noexcept;
    bool jumpStart(const Cmd& c) noexcept;
    bool landJump() noexcept;
    void aheadJumpLetGo(const Cmd& c) noexcept;
    void retire(Slot* freed, std::shared_ptr<const Pattern>* pattern = nullptr, AutomationData* automation = nullptr,
                std::vector<int>* order = nullptr, SlotTable* table = nullptr,
                ComponentChain* components = nullptr) noexcept;
    void retireEntry(const Retired& r) noexcept;  // audio thread: to the control thread, to be freed
    // Inside the graph (speed phase 5a): a node's retirements go to its own list, pushed after the graph has run.
    // False (and an assert) only if it doesn't fit, which canRetireNode rules out: then nothing is retired.
    bool nodeRetire(RetireList& list, const Retired& r) noexcept;
    bool nodeRetireChain(RetireList& list, ComponentChain* chain) noexcept;  // null: nothing (true)
    void flushRetires() noexcept;
    void bindTable() noexcept;  // audio thread: cache the current table's slots, graph and sizes
    void markLive(int slot) noexcept;  // audio thread: the slot joins the in-use list the per-chunk loops visit
    int processChunk(float* l, float* r, int maxFrames) noexcept;  // returns the frames it ran
    int planChunk(int maxFrames) noexcept;
    void planTrack(Slot& s, int& m, const TrackClock& c) noexcept;
    int64_t passAt(const Slot& s, const TrackClock& c) const noexcept;  // planTrack's turn, with no side effects
    // Graph nodes (audio thread): a track (its instrument, inserts and mix), a folder bus, and the master stage.
    void runTrackNode(int slot, float* outL, float* outR, int m) noexcept;
    // `silent`: outL/outR are known to be +0 throughout (no scan for it). True when they still are after it.
    bool runDelay(Slot& s, float* outL, float* outR, int m, bool silent = false) noexcept;
    void runBusNode(int slot, const float* inL, const float* inR, float* outL, float* outR, int m) noexcept;
    // A slot's native inserts over L/R in place, with the crossfade of a chain change (tracks and buses). `silent`:
    // L/R come in as +0 throughout. True when they are known to leave as +0 (silent in, and the inserts slept).
    bool runInserts(Slot& s, float* L, float* R, int m, const TrackClock& c, bool silent = false) noexcept;
    // ... its devices [first, last) only, with no chain crossfade running (play-ahead's stages).
    void runInsertsRange(Slot& s, float* L, float* R, int m, const TrackClock& c, size_t first, size_t last) noexcept;
    // A slot's sends and keys: pre taps after its effects, post taps after volume and pan (before its delay).
    uint32_t keyNotes(const Slot& s, int m, Event* out, uint32_t max) const noexcept;
    uint32_t keyNotesAt(const Slot& s, int m, Event* out, uint32_t max, const TrackClock& c) const noexcept;
    // `tapsSilent`: every tap is known to be +0 throughout (no scan for it).
    void runRoutes(Slot& s, const float* preL, const float* preR, const float* postL, const float* postR, int m,
                   bool silenced, bool bus, bool tapsSilent = false) noexcept;
    // A destination's sends and keys when it runs, summed from its sources' route outputs; true if a send arrived.
    bool pullRoutes(Slot& d, int m) noexcept;
    void runMasterNode(const float* inL, const float* inR, float* outL, float* outR, int m) noexcept;
    void updateRouting() noexcept;
    // Play-ahead (play_ahead.h), audio thread: tracks go ahead at a callback's start (aheadBegin); each chunk an ahead
    // slot plays from its ring or comes back live at the ring's end (planAhead, aheadPull, aheadHandBack).
    enum class AheadRoute { Apply, Park, Wait, Taken, Offer };
    AheadRoute aheadRoute(const Cmd& c) noexcept;
    bool aheadDropAll(int cause) noexcept;
    bool aheadDropGivesUp(AheadTrack& t, int cause) noexcept;
    bool aheadStopped() noexcept;
    void endSlotPlayback(Slot& s) noexcept;
    void staleSlot(Slot& s) noexcept;
    void endStopKept() noexcept;
    int64_t tailCapOf(const ComponentChain& c) const noexcept;  // the stop fade ended: ahead tracks come back, no fade (engine_ahead.cpp)  // false: a producer has not let go yet (the command waits a callback)
    void aheadRequestDrain(AheadTrack& t, bool fast, int cause) noexcept;
    static int aheadCauseOf(const Cmd& c) noexcept;
    int aheadTransportCause(const Cmd& c) const noexcept;
    void aheadPostLoop(int64_t oldLen, int64_t oldFrom, int64_t oldTo, bool oldRange) noexcept;
    int aheadWhy(const Slot& s) noexcept;
    void aheadPlayedInto(Slot& s) noexcept;     // why aheadKeep said no (an AheadCause)
    void aheadDiscard(AheadTrack& t, int64_t to) noexcept;
    bool aheadKeep(const Slot& s) noexcept;  // still eligible (and not muted, touched or previewing)
    int aheadBlock(const Slot& s) noexcept;  // why not (an AheadWhy; kWhyOk: eligible)
    int aheadBaseBlock(const Slot& s) noexcept;  // ... its own state only (a group's member: tracks and buses)
    // Groups of routed tracks (docs/engine.md, Play-ahead): formed at a callback's start, rendered in routing order by
    // one producer, checked every chunk, played from each member's ring, handed back together.
    // Singles at a callback's start (with a lead), groups at its end (the thread renders their first frames): true
    // once one went ahead; false: none could.
    bool aheadForm(bool groups, bool lead, int64_t quiet) noexcept;
    void aheadEnd() noexcept;
    void aheadPublishWhy() noexcept;
    bool aheadFormGroup(int comp, int size, bool lead) noexcept;
    bool aheadFormSingle(Slot& s, bool lead) noexcept;
    // -1, or why the group must come back live (an AheadCause); `fast`: at once (5 ms fade, chased), as live hears it.
    int aheadGroupCheck(AheadTrack& t, bool& fast) noexcept;
    bool aheadGroupSplit(AheadTrack& t, int from, int route, bool silent) noexcept;
    bool aheadGroupDetach(AheadTrack& t, const Slot& planning) noexcept;
    bool aheadMixMoved(const AheadMember& p) noexcept;
    int aheadGroupRouting(const AheadTrack& t) noexcept;  // 0 the same, 1 its order moved, 2 its routing changed
    bool planAheadGroup(Slot& s, AheadTrack& t, int& m) noexcept;
    bool aheadHandBackGroup(AheadTrack& t) noexcept;
    void aheadPullMember(Slot& s, int m, int64_t& n0Last, double& layerLen) noexcept;
    void aheadPreGraph(int m) noexcept;   // the chunk's frames each group member takes
    void aheadPostGraph(int m) noexcept;  // ... and the groups' rings move on by them
    int aheadRenderGroup(AheadTrack& t, int most) noexcept;
    void aheadShadow(AheadMember& p, AheadTrack& t, int m, const TrackClock& c) noexcept;
    void aheadShadowRoutes(AheadMember& p, AheadTrack& t, int m, const TrackClock& c) noexcept;
    AheadMember& aheadPlan(const AheadTrack& t) noexcept;
    // A group member's chain modulation on its producer, from the modulators run ahead (ModulationHost::aheadForChain).
    const ChainModulation* aheadModulation(Slot& s, ModChainKind kind, const TrackClock& c, int m) noexcept;
    void aheadBegin(int frames) noexcept;
    bool planAhead(Slot& s, int& m) noexcept;   // false: the slot is live again this chunk
    bool aheadHandBack(Slot& s, AheadTrack& t) noexcept;
    // The way back after its ring ends (engine_ahead_return.cpp): frames its producer rendered past the playhead, which
    // its instruments and effects hold, and how many of them the slot or group waits out in silence before it is live.
    int64_t aheadRanAhead(const AheadTrack& t) const noexcept;
    int64_t aheadPlayOut(const AheadTrack& t) const noexcept;
    void aheadForgetAhead(Slot& s) noexcept;  // ... more than that: its instrument and effects start from silence
    void aheadPull(Slot& s, int m, int64_t& n0Last, double& layerLen) noexcept;
    static int aheadRender(void* ctx, AheadTrack& t, int most) noexcept;  // the producer's next chunk
    // A staged track's producer (docs/engine.md, Per-device stages): its later stages' next chunks, then the
    // instrument's with the stages level with it; stage k > 0's next chunk from the ring (aheadStage).
    int aheadRenderStaged(AheadTrack& t, int most) noexcept;
    int aheadStage(Slot& s, AheadTrack& t, int k) noexcept;
    void aheadStagedTables(Slot& s, AheadTrack& t) noexcept;  // automation tables handed over, before a staged chunk
    void aheadCatchUpStages(AheadTrack& t, int64_t to) noexcept;  // the callback: a held stage's shortfall
    void aheadStagesLevel(AheadTrack& t) noexcept;  // the callback, the producer: every stage to the instrument's frontier
    bool aheadStageable(const Slot& s) noexcept;     // a device hold or edit may keep it ahead (it goes ahead alone)
    bool aheadAutomationBack(AheadTrack& t, bool owner) noexcept;  // automation tables the producer handed back
    // Edits past the frontier (docs/engine.md): whether a pattern or length edit may be offered to t's producer; the
    // producer's take (after planTrack: the edit goes in if nothing it changes was rendered); the callback's end of it
    // (`ring`: t's index; `owner`: the producer let go). False: no room to retire yet.
    bool aheadOfferable(const Cmd& c, const AheadTrack& t) const noexcept;
    int aheadOfferBefore(Slot& s, AheadTrack& t, const TrackClock& c) noexcept;
    bool aheadTakeOffer(Slot& s, AheadTrack& t, int& m, const TrackClock& c, bool offered) noexcept;
    bool aheadOfferBack(AheadTrack& t, int ring, bool owner) noexcept;
    static size_t retirementNeed(const Cmd& c) noexcept;
    void applyCommand(Cmd& c) noexcept;
    double slotTarget(const Slot& s) const noexcept;
    bool slotOpen(const Slot& s) const noexcept;  // not shut by a mute, a solo elsewhere, an audition, shedding, removal
    void updateSolo() noexcept;
    void runVca(int m) noexcept;  // audio thread, once a chunk: each member slot's VCA ramp (Slot::vca)
    // A track's instrument, first in its track node: its pattern notes and note motion as events, then
    // the instrument (and one it replaced, crossfading out) into the slot's instL/instR. True when they are known
    // to hold only +0 (its instrument slept through, or there is none, and no tail or crossfade adds to them).
    bool runInstrument(Slot& s, int m, const TrackClock& c) noexcept;
    void instrumentNotes(Slot& s, NoteEvents& notes, int m, const TrackClock& c) noexcept;
    void chaseNotes(Slot& s, NoteEvents& notes, const Pattern* pat, size_t e, int64_t n0, const TrackClock& c) noexcept;
    // A pattern note's pitch as the instruments get it (#226): bends reach 96 semitones, so it stays within
    // kMinNotePitch and the pitch of half the sample rate, where no oscillator aliases or runs away.
    double safePitch(double pitch) const noexcept { return std::clamp(pitch, kMinNotePitch, nyquistPitch_); }
    void instrumentMotion(NoteEvents& notes, int m) noexcept;
    void noteMotion(NoteEvents& notes, NoteEvents::Held& h, int end) noexcept;
    bool ringsAtPlay(const Slot& s) const noexcept;
    void playTail(Slot& s, int most) noexcept;
    static bool playsNotes(const Slot& s) noexcept;
    void previewCommand(const Cmd& c) noexcept;
    void takeDeviceMidi(int frames) noexcept;   // callback start: the queue into midiPending_, frames worked out
    void feedDeviceMidi(Slot& s, NoteEvents& notes, int m) noexcept;  // this chunk's device messages for s
    void endDeviceMidi(int frames) noexcept;    // callback end: keep only the messages for later callbacks
    bool queueDeviceMidi(int slot, Midi2Event e, int64_t timeNs) noexcept;
    int deviceSlot(const std::string& layerId);
    void updatePreviewing(int frames) noexcept;
    // rampFrames: the tails fade back in over that many frames (0: they go on at full level, an instant Stop).
    void endPlayback(int rampFrames, int rampLen) noexcept;
    // Pause (audio thread): the fade out has ended, so everything freezes; a Stop or Play while frozen ends it
    // silently (instruments and effects start from silence, no tails).
    void beginPause() noexcept;
    double playLevel() const noexcept;  // the master's transport fade level now (a fade in's, a pause fade's), 0..1
    void endPauseSilently() noexcept;
    void holdDeviceMidi() noexcept;  // paused: device notes on are dropped, the rest wait for the resume
    bool noteSpan(const Slot& s, const PatternNote& n, uint32_t sub, int64_t& start, int64_t& stop, const TrackClock& c) const noexcept;
    static void keepHeldNote(NoteEvents::Held& h, const Pattern& next) noexcept;
    void rebindNote(const Slot& s, NoteEvents& notes, NoteEvents::Held& h, const Pattern* pat, int64_t n0, const TrackClock& c) noexcept;
    // The tempo map (audio thread): a new one swapped in, the song step at a sample, and a step of the slot's pass
    // as a sample into the pass (sampletime::roundFrames(step, stepLen_) with one tempo) and samples per step there.
    void takeSong(SongTime* next, bool follow = false) noexcept;  // follow: keep the beat and the notes
    void keepInRange() noexcept;     // after takeSong and updateTiming: a kept beat inside the loop range stays inside
    void publishSongPos() noexcept;  // callback end: the position on the playing map, for position()
    double songStep(int64_t frame) const noexcept;
    int64_t passFrame(const Slot& s, double step, const TrackClock& c) const noexcept;
    double passStepLen(const Slot& s, double step, const TrackClock& c) const noexcept;
    int64_t loopStart(const Slot& s, int64_t k, const TrackClock& c) const noexcept;
    void updateTiming() noexcept;
    // Where playback from g_ goes back: the loop range's end while it is on and ahead, else the song end.
    int64_t wrapAt() const noexcept;
    // The transport as the chunk's track nodes read it (TrackClock): the members below, copied at each chunk.
    void syncClock() noexcept;
    TrackClock clock_;
    void pickOverloadVictim() noexcept;
    void restoreOne() noexcept;      // audio thread: the newest shed layer back, if it fits
    void resetShedding() noexcept;   // audio thread: every shed layer back, the load history forgotten
    void setShed(Slot& s, bool shed) noexcept;

    const double sr_;
    const double trackGainCoef_;
    // The highest pitch a pattern note reaches an instrument at (#226): half the sample rate as a MIDI note (135.08
    // at 48 kHz). The lowest: kMinNotePitch, MIDI -60 (about 0.25 Hz).
    static constexpr double kMinNotePitch = -60.0;
    const double nyquistPitch_;  // the track and bus gain glide's per-sample factor (set with the Engine)
    const EngineResourceBudget resourceBudget_;
    int maxLayers_ = kInitialLayerCapacity;  // set once in the constructor
    int pendingMax_ = 0;                     // pending_ entries; set once in the constructor

    // ---- audio-thread state ----
    // The current slot table (owned; a Grow command swaps in a larger one and retires this one).
    // Slots are individually allocated and never move; a layer slot keeps its index for the life
    // of the Engine, and the audition (always the last slot) is re-indexed by the swap.
    std::unique_ptr<SlotTable> table_;
    Slot** slots_ = nullptr;      // table_'s slots
    MixGraph* mixGraph_ = nullptr;  // table_'s graph, routed on the audio thread
    int* processOrder_ = nullptr;   // table_'s order list: slots in project order, buses after their children
    int* live_ = nullptr;           // table_'s in-use list: liveCount_ slots, ascending (markLive)
    int liveCount_ = 0;
    int capacity_ = 0;      // layer slots; the audition slot follows them
    int auditionSlot_ = 0;  // == capacity_
    int slotCount_ = 0;     // capacity_ + 1 (layers and the audition)
    Slot& slotAt(int i) noexcept { return *slots_[i]; }
    const Slot& slotAt(int i) const noexcept { return *slots_[i]; }
    bool playing_ = false;
    bool previewing_ = false;     // some slot holds a preview voice (still sounding or releasing)
    bool previewChunk_ = false;   // this chunk runs only the previewing slots, with the transport stopped
    int tapAt_ = 0;               // audio thread: the current chunk's first frame in its process() call (output taps)
    int previewRampIn_ = 0;       // samples left of the master's fade back in for previews after a stop
    int previewRampLen_ = 1;      // ... its whole length
    int playRampIn_ = 0;  // samples left of the master's fade in after a jump or a resume (no click)
    int playRampLen_ = 1;  // ... its whole length
    // Pause (owner, 2026-12-04): the fade out's samples left, then the freeze (nothing in the song runs).
    int pauseFade_ = 0;
    int pauseLen_ = 1;
    bool paused_ = false;
    bool silentEnd_ = false;  // a pause ended by Stop or Play: endSlotPlayback starts each slot from silence
    double pausedLimEnv_ = 0;  // the safety limiter's envelope at the freeze (the test tone moves it while frozen)
    // A Stop kept the master chain running under the tails (no tail of its own to ring): reset once nothing previews.
    bool masterStale_ = false;
    // A jump (Play while playing, #317): the old position fades out over 5 ms first while its Play is held (the commands
    // behind it wait; a burst of Plays keeps the last), and it lands at the end of the chunk where the fade ends
    // (landJump) or, if play-ahead's producers have not let go yet, at a later callback's start.
    bool jumpWait_ = false;  // a jump's Play is held: the master fades out, then stays silent until it lands
    int jumpFade_ = 0;       // samples left of the jump's fade out
    int jumpLen_ = 1;        // the fade out's whole length (5 ms; shorter from a fade in's level)
    std::unique_ptr<Cmd> jumpPlay_;  // the held Play; made in the constructor
    int64_t g_ = 0;     // position in the project loop
    int64_t epoch_ = 0; // project loops completed since play
    uint64_t touchEpoch_ = 0;  // the play count of the last Play handled (audio thread); ends touches
    uint32_t touchPlayStamp_ = 0;  // the last knob move's stamp before that Play (audio thread)
    // Metronome and count-in (audio thread): a click is [clickLeft_] samples of a decaying sine.
    bool metronome_ = false;
    int64_t countInLeft_ = 0, countInAt_ = 0, countInBeat_ = 0;  // samples left, samples into it, its beat length
    double countInFrom_ = 0;
    int countInBar_ = 4;  // count-in ticks per bar (the signature where the playback starts)
    uint64_t countInPlayCount_ = 0;
    uint32_t countInTouchStamp_ = 0;
    bool countInClicks_ = true;  // false: the wait is a scheduled start's (API 56), silent
    int clickLeft_ = 0, clickLen_ = 0;
    double clickPhase_ = 0, clickInc_ = 0, clickAmp_ = 0;
    std::atomic<float> clickVolume_{1.0f};
    std::atomic<int> clickSound_{0};
    // The test tone: a request in samples from the control thread (-1: none, 0: end it), then the audio thread's
    // own state, which it alone publishes in toneActive_ (whether frames are left after its last callback).
    std::atomic<int64_t> toneRequest_{-1};
    std::atomic<bool> toneActive_{false};
    int64_t toneLeft_ = 0, toneLen_ = 0;
    double tonePhase_ = 0;
    void takeToneRequest() noexcept;                       // once per callback, before any sample
    double nextTone() noexcept;                            // the tone's next sample (only while toneLeft_ > 0)
    // Frames the master stage did not run; previewTaken: a track node played the sample preview this chunk.
    void mixToneOnly(float* left, float* right, int frames, bool previewTaken = false) noexcept;
    std::unique_ptr<SamplePreview> samplePreview_;
    void takePreview() noexcept;  // once per callback, after takeToneRequest
    std::atomic<bool> previewTaken_{false};  // a track node played the sample preview this chunk (any mix thread)
    void startPlay(double fromStep, uint64_t playCount, uint32_t touchStamp) noexcept;
    void stopTransport() noexcept;              // a Stop's work while playing (Cmd::Stop, a scheduled start)
    void schedulePlay(const Cmd& c) noexcept;   // a scheduled start (API 56), at a callback's first sample
    void scheduleWait(int64_t ahead) noexcept;  // its frames left from [ahead] ns, or its start now
    void scheduleCallback() noexcept;           // each callback's start while it waits
    void startScheduled() noexcept;             // it lands at midiFrame_ (play-ahead's rings dropped first)
    void publishLate(int64_t ns) noexcept;
    void cancelJump() noexcept;                 // a held jump a scheduled start follows never lands
    void applyOffline();                        // engine_project.cpp: send()'s offline applyCommands
    bool aheadClearForStart() noexcept;         // engine_ahead.cpp: no track ahead (dropped as a Play from a stop)
    void startClick(bool accent) noexcept;
    double nextClick() noexcept;  // the click's next sample (0 when none sounds)
    double bpm_ = 120.0;
    int beatsPerBar_ = 4;
    int loopSteps_ = 64;
    bool loopRange_ = false;               // the project's loop range is on
    int loopFromSteps_ = 0, loopToSteps_ = 0;
    int64_t loopFrom_ = 0, loopTo_ = 0;    // the loop range in samples (updateTiming)
    uint32_t seed_ = 0;
    double master_ = 0.7;
    double masterTarget_ = 0.7, masterStep_ = 0.0;
    int masterRamp_ = 0;
    bool anySolo_ = false;  // some layer is soloed (refreshed each callback)
    VcaTable* vca_ = nullptr;  // audio thread: the project's VCA groups (owned; null: none; replaced by SetVca)
    bool vcaActive_ = false;   // audio thread: some slot's VCA gain was not exactly 1 last chunk, or a table changed
    bool auditionOnly_ = false;
    double stepLen_ = 0;  // samples per 16th note (the tempo map's first tempo; everywhere when timeConstant_)
    SongTime* song_ = nullptr;   // the tempo map and signatures (owned; swapped by Transport and SetSong)
    bool timeConstant_ = true;   // one tempo: every position is step * stepLen_, as before the map
    bool simpleClicks_ = true;   // ... and one signature of beatsPerBar_/4: the metronome ticks every beat
    bool keptInRange_ = false;   // takeSong kept the beat of a playhead inside the loop range
    double chunkSteps_[kBlock] = {};  // with a tempo map: the song step at each frame of the chunk (songStep)
    int64_t chunkStepsAt_ = 0;
    int chunkStepsLen_ = 0;
    // The position on the playing map (publishSongPos; a sequence lock, even when stable).
    struct PublishedPos {
        std::atomic<int64_t> frame{0}, bar{0};
        std::atomic<double> beat{0}, bpm{120}, inBar{0};
        std::atomic<int> sig{4 * 64 + 4};
    };
    PublishedPos pos_;
    std::atomic<uint32_t> posSeq_{0};
    int64_t loopLen_ = 0; // samples per project loop
    double dcL_[2] = {0, 0}, dcR_[2] = {0, 0}, limEnv_ = 0;
    // Shedding and recovery (reportLoad; audio thread).
    static constexpr double kRestoreLoad = 0.6, kRestoreCeiling = 0.75, kRestoreSeconds = 2.0;
    static constexpr double kRestoreMaxSeconds = 32.0, kReshedSeconds = 10.0, kTrialSeconds = 8.0;
    static constexpr double kSlackSeconds = 1e-9;  // summed callback lengths land a hair under the product
    double loadAvg_ = 0;
    double warmSeconds_ = 0;                    // a new device's frames left before its load counts (kDeviceWarmSeconds)
    double coolSeconds_ = 0;                    // time left before another layer is shed
    double overShare_ = 0;                      // share of the last ~0.25 s spent in callbacks over 0.85
    double underSeconds_ = 0;                   // how long the meter has stayed under kRestoreLoad
    double loadClock_ = 0;                      // seconds of callbacks reported
    double loadDt_ = 0, loadKeep_ = 0, shareKeep_ = 0;  // the last callback's length and the averages' weights for it
    // The weights for the last few callback lengths (a device that takes its own sizes, AAudio's, varies them every
    // callback between a few values): pow and exp only for a length not among them.
    struct LoadWeights { double dt = -1, load = 0, share = 0, tail = 0, peak = 0; };
    static constexpr int kLoadWeights = 4;
    LoadWeights loadWeights_[kLoadWeights];
    int loadWeightsNext_ = 0;
    double shedLoad_ = 0, measureFrom_ = 0;     // the meter when the last layer was shed
    int measureSlot_ = -1;                      // the slot shed last, its cost not measured yet
    uint64_t shedSeq_ = 0;
    bool overloadPending_ = false, restorePending_ = false;
    int processCount_ = 0;
    int64_t chunkId_ = 0;
    // The route clock: every frame the mixer has run (audio thread, advanced after each chunk's graph). Feedback
    // sends write and read their rings at its frames (FeedbackRing, engine.cpp), so they are a fixed kBlock late.
    int64_t routeFrame_ = 0;
    bool routingDirty_ = true;  // re-derive graph routing before the next chunk
    // Speed phase 5c (audio thread): this callback runs the graph with the pool; Auto's choice and its timers.
    bool mixParallel_ = false;
    bool mixAuto_ = false;
    double mixOverSeconds_ = 0, mixUnderSeconds_ = 0, mixSettleSeconds_ = 0;
    // Auto's peak counts (kMixPeak*): callbacks over kMixPeakLoad and over kMixPeakOffLoad, each decaying with
    // kMixPeakSeconds, and the decay for the last callback's length.
    double peakCount_ = 0, peakOffCount_ = 0, peakKeep_ = 0;
    double peakTime_ = 0;                // seconds of callbacks over kMixPeakLoad, decaying as the count
    double playWarm_ = 0;                // after Play, seconds left before the peaks count (kMixPeakWarmSeconds)
    bool peakPlaying_ = false;           // playing at the last reportLoad (Play is the change to true)
    double peakOffAgo_ = 1e9;            // seconds since a pool the peaks alone turned on went off
    bool mixByPeaks_ = false;  // Auto turned on by the peaks alone (the mean under kMixParallelLoad)
    // Speed phase 5d (audio thread): Auto's workers and the wait it weighs (shares of the budget, averaged).
    uint32_t mixActive_ = 0;
    double waitAvg_ = 0, workAvg_ = 0, mixLosingSeconds_ = 0, mixGrowSeconds_ = 0, mixRetrySeconds_ = 0;
    // The tail guard (kMixTail*): bias-corrected averages (value, weight) of pooled and serial late callbacks.
    double tailPool_ = 0, tailPoolWeight_ = 0, tailSerial_ = 0, tailSerialWeight_ = 0, tailKeep_ = 0;
    double tailPoolSeconds_ = 0, tailOverSeconds_ = 0;
    std::atomic<uint32_t> tailFallbacks_{0};  // times the tail guard turned Auto off (mixTailFallbacks)
    std::atomic<float> waitShare_{0};
    std::atomic<uint8_t> stabilizerState_{0};  // noteStabilizer: StabilizerState
    std::atomic<float> stabilizerShare_{0};
    std::atomic<float> stabilizerWork_{0};
    int retireStart_ = 0;  // where assignRetireBudgets hands out what is left after the even shares
    bool poolUsed_ = false, poolUsedLast_ = false;  // this callback, the last one handed the pool a level
    std::atomic<uint64_t> pooledCallbacks_{0};       // callbacks that handed the pool a level (mixPooledCallbacks)
    std::atomic<bool> mixOn_{false};                 // the last callback ran with the pool on (audio_threads' mix_on)
    int64_t processNs_ = 0;  // process() time since the last reportLoad (with a pool), for Auto's shares
    bool wantsMixPool() const noexcept;
    bool slotForeign(const Slot& s) noexcept;  // a node in the serial lane: it holds third-party native code
    // Audio thread, before a chunk's graph: a playing track with nothing running in it (its instrument and inserts
    // asleep, no crossfade, play tail, fade-in or per-note FX), so the little-core offload keeps it off the workers.
    bool slotQuiet(const Slot& s) noexcept;
    // Retirements waiting for room in the queue (pendingMax_ entries: two per slot at maxLayers() and
    // some slack; owned, so a throwing constructor cannot leak it).
    std::unique_ptr<Retired[]> pending_;
    int pendingCount_ = 0;
    int64_t masterTailLeft_ = 0;  // audio thread: stopped, the master chain rings out for at most this long
    int64_t masterQuiet_ = 0;     // ... ending sooner once its output has been quiet for a moment
    int masterTailFade_ = 0;      // > 0: at its cap and still audible, fading out (frames left); -1: faded
    ComponentChain* masterFading_ = nullptr;  // audio thread: the master chain a newer one replaced, crossfading out
    int masterFadeLeft_ = 0;
    float masterFadeL_[kBlock], masterFadeR_[kBlock];  // audio thread: a replaced master chain's output while it fades
    float masterStageL_[kBlock], masterStageR_[kBlock];  // audio thread: the master chain runs here
    // Audio thread: what the master node hands back in a chunk (flushRetires pushes it after the graph, with each
    // slot's list, which is in Slot; assignRetireBudgets shares the room out before the graph).
    std::unique_ptr<RetireList> masterRetires_;

    // ---- shared ----
    std::unique_ptr<Spsc<Cmd, 1024>> cmds_;
    int sendRetries_ = 2000;  // send() retries a full queue about this many ms, then drops the command
    std::unique_ptr<Spsc<Retired, 1024>> retired_;
    std::atomic<float> cpu_{0}, peakL_{0}, peakR_{0};
    std::atomic<ChainProfile*> profile_{nullptr};  // setProfile
    ChainProfile* chunkProfile_ = nullptr;         // audio thread: profile_ as this process() call read it
    // The Benchmark's engine parts (engine_parts.h) of this call's profile, or null: one predictable branch a part.
    PartProfile* parts() const noexcept { return chunkProfile_ ? &chunkProfile_->parts : nullptr; }
    std::atomic<bool> shedding_{true};             // setShedding
    std::atomic<bool> playingFlag_{false};
    std::atomic<bool> pausedFlag_{false};
    std::atomic<bool> bypass_{false};
    std::atomic<int> outputSafety_{1};  // setOutputSafety: OutputSafety::kLimiter by default
    std::atomic<int64_t> posFlag_{0}, loopLenFlag_{0};
    std::atomic<int> overloadedFlag_{0};  // layers shed now
    std::atomic<uint64_t> shedTotal_{0}, restoredTotal_{0};
    std::atomic<bool> sheddingReset_{false};  // requestSheddingReset()
    std::atomic<bool> deviceWarmUp_{false};   // requestDeviceWarmUp()
    std::atomic<bool> mixRestart_{false};      // startLiveMixPool: Auto decides afresh on the new device
    std::atomic<bool> offline_{false};        // set by setProjectOffline: reportLoad never sheds
    std::atomic<uint32_t> routingRejections_{0};  // mix-graph routes the executor refused (never expected)
    std::unique_ptr<std::atomic<float>[]> masterScope_;
    std::atomic<int> masterScopePos_{0};
    std::unique_ptr<LoudnessMeter> loudness_;  // the master's (about 100 KB: its gating histogram)
    CorrelationMeter masterCorrelation_;
    // Project modulation (#161): its plan comes from the control thread, the audio thread runs it each chunk.
    std::unique_ptr<ModulationHost> modulation_ = std::make_unique<ModulationHost>();
    std::unique_ptr<NoteFxManager> noteFx_ = std::make_unique<NoteFxManager>();  // per-note FX (#127)
    uint64_t modPlays_ = 0;  // audio thread: Plays handled, so the modulators restart at each (not at a touch release)

    // ---- control-thread state ----
    std::mutex ctl_;
    ModuleRegistry nativeModules_;  // control-thread registry; loaded processors keep their library alive
    ComponentChain* masterChain_ = nullptr;  // audio-thread-owned; replaced/retired through commands
    // Control thread: the master chain last sent (alive until a later command replaces it), so an
    // update with the same components keeps it and only sets values.
    ComponentChain* ctlMasterChain_ = nullptr;
    std::string ctlMasterAutomationKey_;
    VcaTable* ctlVca_ = nullptr;  // control thread: the VCA table last sent (alive until a later one replaces it)
    std::shared_ptr<const std::vector<ProjectAutomationLaneSpec>> ctlAutomation_;  // the last project's lanes  // the lanes the master chain's automation table was made from
    bool offlineControl_ = false;  // control thread only; true only when no audio callback can run
    // A project module: a pattern (note clip) and the last version that parsed.
    struct ModuleState {
        std::string source;
        std::shared_ptr<const Pattern> pattern;  // the last version that parsed
        std::string error;
        int line = 0, col = 0;
        SwingSetting swing;  // the pattern's own swing setting
        // `pattern` as it plays with each swing used (Swing::key() + "@" + its length), built once (swing.h)
        std::map<std::string, std::shared_ptr<const Pattern>> swung;
    };
    struct LayerState {
        int slot = -1;
        bool track = false;                      // installed as a track (Install sent): it plays its instrument
        int steps = -1;
        std::shared_ptr<const Pattern> pattern;  // what the audio thread was last sent
        std::string arrangementSig;              // source + clip signature; keeps compiled timelines stable
        double volume = -1, pan = 0;
        bool mute = false, solo = false, bus = false;
        int parentSlot = -1;
        std::string automationSig;
        ComponentChain* inserts = nullptr;  // the native effects last sent to the slot (alive while it plays)
        std::string insertsAutomationKey;   // the lanes their automation table was made from
        ComponentChain* instrument = nullptr;  // the native instrument last sent to the slot (alive while it plays)
        std::string instrumentAutomationKey;
        int64_t compensation = 0;           // the latency-compensation delay last sent, in frames
        bool midiOut = false;               // a MIDI-out layer (SetMidiOut sent with midiSpec)
        MidiOutSpec midiSpec;
        // Sends (the project's, in order) then sidechain keys this layer feeds; set by setProject, sent by
        // updateCompensation with their delays.
        struct Route {
            int dest = -1;     // the destination slot (-1: none; the send's bus or track is missing)
            int key = -1;      // -1: into the bus's or track's input; else the component index on dest's inserts it keys
            double level = 1;
            bool pre = false, mute = false;
            bool feedback = false, limiter = true;  // a feedback send: kBlock frames late, may close a loop
        };
        std::vector<Route> routes, routesSent;
        int userSends = 0;          // routes[0..userSends) are the project's sends
        std::string routesSig;      // destinations and delays last sent
    };
    std::map<std::string, ModuleState> modules_;
    std::map<std::string, LayerState> layers_;
    std::map<int32_t, int> previewSlots_;  // control thread: each held preview's slot, for its pitch and off
    // Device MIDI (API 15): producers push under midiPush_ (never the audio thread); the audio thread pops into
    // midiPending_ (made with the Engine) and places each message at its frame.
    struct PendingMidi {
        Midi2Event e;
        int64_t frame = 0;  // in the current callback
        bool done = false;
    };
    Midi2InputQueue midiIn_;
    std::mutex midiPush_;
    std::unique_ptr<PendingMidi[]> midiPending_;
    uint32_t midiPendingCount_ = 0;
    int midiChunkFrom_ = 0;  // audio thread: the chunk's first frame in the callback
    std::atomic<bool> midiMpe_{false};
    std::atomic<double> midiBendRange_{2}, midiNoteBendRange_{48};
    std::atomic<int64_t> midiDelayNs_{0};
    std::atomic<int64_t> midiClockTest_{-1};
    // MIDI out and clock (API 47). The queue and settings are shared; the rest is the audio thread's.
    std::unique_ptr<MidiOutQueue> midiOutQ_ = std::make_unique<MidiOutQueue>();
    std::mutex midiOutDrainLock_;  // the drain's consumers, one at a time (never the audio thread)
    std::atomic<int64_t> midiOutLatencyNs_{0}, midiOutDelayFrames_{0};
    std::atomic<int64_t> midiOutOffsetNs_[kMidiOutPorts] = {};
    std::atomic<uint32_t> clockOutMask_{0};
    int64_t midiOutAnchorNs_ = 0;  // audio thread: this callback's frame 0 as heard (start + latency + delay)
    int midiFrame_ = 0;            // audio thread: the callback frame control-time messages go out at
    uint32_t clockPorts_ = 0;      // audio thread: the ports the clock runs on (0: not running)
    int64_t clockTick_ = 0;        // audio thread: the next tick, 24 a beat (tick k at step k / 6)
    void midiOutEmit(int port, double frame, const uint8_t* data, int size, bool essential = false) noexcept;
    std::atomic<bool> midiOutActive_{false};  // a sender drains the queue (setMidiOutActive)
    CallbackClock midiOutClock_;              // audio thread: the callbacks' frame 0 times, smoothed
    void flushLane(MidiOutLane& lane, int baseFrame) noexcept;
    void lanesOff(int frame, bool program) noexcept;  // every MIDI-out layer's sounding notes end at `frame`
    void clockSend(uint32_t ports, double frame, uint8_t a, int pos = -1) noexcept;  // pos >= 0: F2 with it
    void clockStart(int frame) noexcept;
    void clockChunk(int frame, int m) noexcept;
    void clockLoop(int frame) noexcept;
    static NoteEvents* notesOf(Slot& s) noexcept;
    std::map<int, std::unique_ptr<MidiOutLane>> ctlMidiLanes_;  // control thread: each slot's lane, once made
    std::mutex clockInLock_;
    ClockFollower follower_;     // under clockInLock_
    int followTicks_ = 0;        // under clockInLock_: ticks since the live tempo was last set
    std::atomic<bool> follow_{false};
    std::atomic<double> clockInBpm_{0};
    double ctlFollowBpm_ = 0;    // under ctl_: the live tempo following set (0: none)
    std::vector<TempoPointSpec> ctlProjectTempo_;  // under ctl_: the project's map while following overrides it
    // ctl_ not held. bpm 0: the project's map back; masterStep < 0: no position to nudge toward.
    void followTempo(double bpm, double masterStep, int64_t tickNs);
    static constexpr double kFollowLeadSteps = 0.5;       // a new tempo starts this far past the playhead
    static constexpr double kFollowCatchSeconds = 2.0;    // a position error closes over about this long
    static constexpr double kFollowMaxNudge = 0.03;       // ... by at most 3 % of the tempo
    static constexpr double kFollowHysteresisBpm = 0.01;  // a smaller move isn't sent
    static constexpr double kFollowSmoothing = 0.5;       // each update goes this share of the way
    std::atomic<int64_t> cbTimeNs_{0}, cbPos_{-1};  // the last callback's start on the MIDI clock, and g_ then (-1: stopped)
    int64_t cbNowNs_ = 0;  // audio thread: this callback's start on the MIDI clock (cbTimeNs_ publishes it)
    int64_t cbSmoothNs_ = 0;  // audio thread: the same smoothed (midiOutClock_), which a scheduled start counts from
    int64_t schedStartNs_ = 0;  // audio thread: the waiting scheduled start's time (API 56)
    uint64_t schedSeq_ = 0;     // ... and its Play's count, which the late reading carries
    // playAtTimeLate: the last scheduled start sent (control thread), and the audio thread's answer and whose it is.
    std::atomic<uint64_t> schedSent_{0}, lateSeq_{0};
    std::atomic<int64_t> lateNs_{0};
    std::atomic<bool> offlineApply_{false};  // send() applies the queue offline (no callback's clock)
    std::vector<std::string> order_;  // layer ids in project order, for meters
    uint64_t playCount_ = 0;     // Play commands sent (control thread)
    uint32_t touchCounter_ = 0;  // knob moves (control thread); wraps, compared by difference
    // Every slot ever made (the audio thread's tables point into it); it only grows.
    // Play-ahead: made once on the control thread (setPlayAhead, or with the Engine in tests) and kept; the audio
    // thread reads aheadPtr_. aheadInbox_: kAheadInbox commands per ahead track, parked until its ring's end.
    static constexpr int kAheadInbox = 16;
    std::unique_ptr<PlayAhead> ahead_;
    // The app's held intents (playAheadIntent), by layer id, and each layer's slot as the last project update left it;
    // under aheadIntent_ (never ctl_, so the UI thread never waits for a project update).
    std::mutex aheadIntent_;
    std::unordered_map<std::string, int> aheadHolds_;
    std::unordered_map<std::string, Slot*> aheadSlotOf_;
    std::atomic<PlayAhead*> aheadPtr_{nullptr};
    std::atomic<bool> aheadOn_{false};
    int aheadSyncExtra_ = -1;  // tests: no thread (setPlayAheadForTest)
    std::unique_ptr<Cmd[]> aheadInbox_;
    std::unique_ptr<Cmd[]> aheadOffer_;  // one per PlayAhead track: an edit offered to its producer (AheadTrack::offerCmd)
    std::unique_ptr<AheadMember[]> aheadMembers_;  // one per PlayAhead track: its plan when a group's member
    uint64_t routingSeq_ = 0;     // audio thread: routing updates (a group checks its routing when it moves)
    int64_t aheadKeyTag_ = 0;     // audio thread: groups formed, for their producers' key tags
    int aheadGroups_ = 0;         // audio thread: groups ahead now
    // Audio thread: the largest share of real time a new group may cost the ahead thread (its members' live cost);
    // halved after a group's underrun (its size is taken as the cause), back to the default at Play.
    double aheadGroupCap_ = 0.5;
    double aheadGroupCapDefault_ = 0.5;
    uint64_t aheadFormHashes_[2] = {};  // audio thread: per pass (singles, groups), what aheadForm last found nothing to do with
    int64_t aheadFormDeepAt_ = 0;       // audio thread: aheadNow_ when a group waiting on a deep ring is fitted again (0: none)
    static double groupCapForTest() noexcept;
    int64_t aheadQuietFrames_ = 0;  // audio thread: aheadBegin's quiet time this callback, for aheadEnd
public:
    static void setAheadGroupCapForTest(double cap) noexcept;  // tests: every new Engine's group cap (<0: default)
    static void holdAheadChunkForTest(uint32_t callbacks) noexcept;  // tests: the thread's next group chunk waits out callbacks (once)
    // tests: the thread's next chunk of a staged track with a stage held close waits out callbacks inside the chunk
    // (holding `producing`, as a thread preempted there), once
    static void holdAheadStageChunkForTest(uint32_t callbacks) noexcept;
    // Tests: the cores play-ahead reads (thread 0: the callback's, 1 + k: ahead thread k's; -1 unknown) come from this
    // instead (null: the real ones).
    using CoreReaderForTest = int (*)(int thread);
    static void setCoreReaderForTest(CoreReaderForTest reader) noexcept;
    static void setPlayAheadProducersForTest(int n) noexcept;  // tests and tools: every new Engine's ahead threads (0: by the machine)
    // Tests: every live node's measured cost (Slot::aheadCost) reads as this many times its time (1: off): a phone's
    // slow-core callback beside a fast ahead thread, as the group fit sees it.
    static void setLiveCostScaleForTest(double scale) noexcept;
    // A track's thread cost for a group's fit, from its thread cost when last ahead (`share`, -1: none), its age in
    // seconds and its live cost as the thread would see it (engine_ahead.cpp; public for tests).
    static double aheadFitShare(double share, double age, double live) noexcept;
    // ... and a ring's: over about its last second (recentNs over recentFrames), the lesser of that and its average
    // since it went ahead (ns over frames) when `starved` (back for an underrun or a missed catch-up); -1 before a
    // quarter second.
    static double aheadShareOf(double recentNs, double recentFrames, double ns, double frames, double sr, bool starved) noexcept;
    // Tests: what a group's fit counts for the layer now (aheadSlotShare; -1: no such layer or play-ahead off).
    double aheadFitShareForTest(const std::string& layerId);
    static void slowAheadChunkForTest(uint32_t ms) noexcept;   // tests: groups' chunk time reads this many ms (0: off)
    static uint64_t aheadThreadLoopsForTest() noexcept;  // tests: turns of every ahead thread (PlayAhead::loopsForTest)
    // Tests: the batches ahead thread k has rendered (0 when it doesn't exist), and how many threads there are.
    uint64_t aheadProducerBatchesForTest(int k) const noexcept;
    int aheadProducersForTest() const noexcept;
private:
    std::atomic<int> aheadTracks_{0};
    std::atomic<uint64_t> aheadUnderruns_{0}, aheadDrops_{0};
    std::atomic<uint64_t> aheadCauses_[kAheadCauses] = {};
    std::atomic<uint64_t> aheadLeads_{0}, aheadDiscarded_{0}, aheadHandBacks_{0};
    std::atomic<uint64_t> aheadCatchUpFrames_{0};
    std::atomic<uint64_t> aheadStageCatchUps_{0}, aheadStageCatchUpFrames_{0}, aheadStageCatchUpMisses_{0};  // AheadStats
    std::atomic<uint64_t> aheadCatchUps_{0};  // a starting group's chunks the callback rendered (the thread behind)
    std::atomic<uint64_t> aheadLaterEdits_{0};  // AheadStats::laterEdits
    std::atomic<uint64_t> aheadStageEdits_{0};  // AheadStats::stageEdits (edits seen a callback, each counted once)
    std::atomic<uint64_t> aheadCatchUpMisses_{0};  // ... and those it could not: the thread in a chunk (the fast way back)
    void aheadCount(int cause) noexcept { aheadCauses_[cause].fetch_add(1, std::memory_order_relaxed); }
    int64_t aheadLeadBudget_ = 0;     // audio thread: the lead's extra frames left this callback
    int64_t aheadNow_ = 0;            // audio thread: frames called back since the Engine was made (staggered hand-backs)
    int64_t aheadCallback_ = 0;       // audio thread: this callback's frames
    int64_t aheadCallbackLeft_ = 0;   // audio thread: frames of this callback from the chunk about to run on
    // Audio thread: the ahead thread's render time against the same members' live time (a group's thread cost over
    // its live cost when it formed; 1 until measured): a phone's callback runs on a slow core, its ahead thread on a
    // fast one, so a group's live cost overstates what it costs the thread (aheadForm's fit).
    std::atomic<double> aheadSpeedRatio_{1.0};  // written by the audio thread only; tests read it
    // Audio thread: the callback and the ahead thread on different cores for the last half second (each core read
    // every callback: the callback's own, the thread's latest batch's), so a chunk the thread starts after a callback
    // can't be preempted by the next one; a group's start then needn't carry the next callback (planAheadGroup).
    bool aheadCoresApart_ = false;
    std::atomic<uint64_t> aheadBudget_{256ull << 20};  // setAheadMemoryBudget (under ctl_); any thread reads it
    bool aheadBudgetSet_ = false;  // under ctl_: setAheadMemoryBudget was called (it wins over a test's budget)
    std::atomic<uint64_t> aheadCallbacksForTest_{0};  // callbacks ended (holdAheadChunkForTest's clock)
    int64_t aheadApartFrames_ = 0;
    uint64_t aheadApartSeen_[8] = {};  // audio thread: each ahead thread's batches at the last look (PlayAhead::kMaxProducers)
    void aheadSpeedDoubt() noexcept {  // a group's underrun or catch-up miss: halfway back to 1
        const double now = aheadSpeedRatio_.load(std::memory_order_relaxed);
        if (now < 1.0) aheadSpeedRatio_.store(now + (1.0 - now) * 0.5, std::memory_order_relaxed);
    }
    int64_t aheadStageCatchUpBudget_ = 0;  // audio thread: held stages' catch-up frames left this callback (planAhead)
    int aheadPoolSlot_ = -1;          // audio thread: a heavy track back live last callback (-1: none)
    bool mixAheadOn_ = false;         // audio thread: the pool was turned on for a returning track, its load not seen yet
    void aheadStagger(AheadTrack& t) noexcept;
    void aheadKeepThreadShare(const AheadTrack& t, Slot& s, double part) noexcept;
    void aheadForgetHistory(AheadTrack& t) noexcept;
    int64_t aheadHistoryAt(const AheadTrack& t, int64_t g, int64_t& metaIndex) const noexcept;
    bool aheadDeep(const AheadTrack& t) const noexcept;
    double aheadRingShare(const AheadTrack& t, bool starved) const noexcept;
    double aheadSlotShare(const Slot& u) const noexcept;
    int64_t aheadPlayFrame(const Cmd& c) const noexcept;
    void aheadRewindMark(const Cmd& c) noexcept;
    bool aheadRewind(const Cmd& c) noexcept;
    std::atomic<uint64_t> aheadRewinds_{0}, aheadRewoundFrames_{0};
    void mixAutoOnAhead() noexcept;
    void mixAutoOn(bool byPeaks) noexcept;   // the mix pool's Auto mode on now (a heavy track is coming back live)
    int64_t aheadLeadFrames_ = 0;     // audio thread: the lead a track needs before the thread takes it (aheadBegin)
    bool aheadCallbackNoted_ = false; // audio thread: the callback's scheduling went to the ahead thread
    bool aheadLeadForTest_ = false;   // tests: the rings start with a lead rendered on the callback, as with the thread
    std::atomic<bool> aheadLatency_{false};  // a parked value edit landed: the control thread re-runs compensation
    void makePlayAhead(bool thread);  // control thread
    bool aheadTouchCtl(int slot, bool project = false) noexcept;  // control thread (engine_control.cpp)
    // Control thread: an edit to stage `stage` (0 the instrument, k > 0 insert k - 1) of a staged ahead track: true if
    // it takes the stage way (applied directly, it lands at the device's frontier; no drain).
    bool aheadStageTouchCtl(int slot, int stage) noexcept;
    static bool stageTouch(Slot& s, int stage) noexcept;
    static int stageOf(uint32_t component) noexcept;
    int64_t aheadStageFrames_ = 0;    // audio thread: how near the playhead a held stage stays (aheadBegin)
    bool aheadStagesOn_ = true;       // stages for single ahead tracks (setPlayAheadStagesForTest)
    std::unordered_map<std::string, std::unordered_map<int, int>> aheadDeviceHolds_;  // layer: stage -> holds (aheadIntent_)
    int aheadEdit(const std::string& layerId, ComponentChain* chain, uint32_t at, int kind, int param, double value,
                  bool flag, const std::string& paramId);  // control thread: a value edit for an ahead track (engine_control.cpp)
    std::vector<std::unique_ptr<Slot>> slotStore_;
    SlotTable* ctlTable_ = nullptr;  // the newest table sent (alive until a newer one replaces it)
    std::atomic<int> ctlCapacity_{0};  // ctlTable_'s layer capacity, for layerCapacity()
    Slot& ctlSlot(int i) noexcept;
    void readLayerMeter(int index, LayerMeter& out);  // ctl_ held, index a project layer
    // A larger slot table (or one whose graph holds more routes per slot), sent to the audio thread; "" or an error.
    std::string grow(int capacity, int routes = 0);
    double ctlSr_ = 0;
    int64_t ctlLoopLen_ = 0;
    int ctlLoopSteps_ = 64;
    SongTime ctlSong_;          // what the last Transport or SetSong sent (control thread, under ctl_)
    uint64_t songSerial_ = 0;
    std::string sendSong(SongTime next, bool follow = false);

    void writeMix(int slot, double vol, double pan, bool mute, bool solo);
    int freeSlot();
    // Control thread; null: none. `index` kInstrumentIndex names the layer's instrument (and becomes 0).
    ComponentChain* ctlComponentChain(const std::string& layerId, uint32_t& index) noexcept;
    // Latency compensation for every route (each track's and bus's main output and each send, so all arrive in
    // time where they meet), sending changed delays and route tables.
    bool updateCompensation(std::map<std::string, std::vector<std::string>>& warnings);

    // The mix pool (speed phase 5c). Last, so its threads are joined before anything they could touch goes.
    std::atomic<int> mixMode_{0};
    bool liveDevice_ = false;  // control thread: startLiveMixPool counted this Engine in liveDevices()
    bool offlinePool_ = false; // useOfflineMixPool's: serial while any live device runs (checked each callback)
    std::unique_ptr<MixPool> pool_;
    // The little-core offload (audio thread): its decision, this callback's use of it, and the mix mode its rule
    // last saw (a change starts it again).
    std::unique_ptr<OffloadRule> offload_;
    bool offloadNow_ = false;
    uint8_t offloadMode_ = 0xFF;
    std::atomic<uint64_t> offloadCallbacks_{0};
    // Its test hook (setMixOffloadForTest, read once here at construction; never set by the app): nonzero, every
    // other callback of a pool on Always offloads, whatever its core and load (odd: the next one does not).
    uint32_t offloadFlip_ = 0;
    std::atomic<uint64_t> processCalls_{0};  // one writer: the audio thread
};

}  // namespace caw

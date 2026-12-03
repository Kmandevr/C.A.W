// Project modulation (#161): the modulators list and links in the project JSON, their loop check, and the host that runs them and moves any knob, volume, pan or send.
#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "component_chain.h"
#include "json.h"
#include "module_registry.h"
#include "project.h"

namespace caw {

// Sizes (docs/engine.md, Modulation; owner, 2026-11-19): project-sized, prepared off the audio thread. Past the
// kCpu* counts a project still plays, with a warning that it costs much CPU (modulationCostWarnings); only past
// kModSafetyLimit (modulators, links, links per target, note-source links per layer) is an untrusted file refused.
constexpr int kModSafetyLimit = 4096;
constexpr int kMaxModulators = kModSafetyLimit;
constexpr int kMaxModLinks = kModSafetyLimit;
constexpr int kMaxLinksPerTarget = kModSafetyLimit;
constexpr int kCpuModulators = 64, kCpuModLinks = 256, kCpuLinksPerTarget = 32, kCpuNoteLinks = 64;
// Modulators run in blocks of kModGridFrames on a grid counted from Play, and their output is applied
// kModLookBehindFrames later (2 ms at 48 kHz): by then every input they read (a track's notes or audio, which
// tracks play anywhere in the mix graph's order) is known, so the result is the same for every buffer size, live
// and offline, and never depends on which track runs first.
constexpr uint32_t kModGridFrames = 16;
constexpr uint32_t kModLookBehindFrames = 96;
// Play-ahead's copy of the transport-driven modulators (ModulationHost::runTwin): the blocks it may run past real
// time in a chunk while it catches up to its span (32 blocks: 512 frames), and the share of the chunk's real time its
// whole run may take before the catch-up stops for that chunk (it always makes a block of progress past real time).
constexpr int kTwinCatchUpBlocks = 32;
constexpr double kTwinCatchUpShare = 0.12;

// Parses "modulators" and "modulation" (docs/engine.md). `entry` parses a component entry as the project's own
// lists do. Refuses unknown sources, duplicate ids, budgets, and loops between modulators.
using ComponentEntryParser = std::function<bool(const Json&, const std::string&, ComponentSpec&, std::string&)>;
bool parseModulation(const Json& root, const ComponentEntryParser& entry, ProjectSpec& out, std::string& error);
// What a parsed project's modulation costs, as warnings: past the kCpu* counts (never a refusal).
std::vector<std::string> modulationCostWarnings(const ProjectSpec& p);
// The routing edges modulation adds for validateRouting: a modulator that hears a layer's audio (a follower) makes
// that layer feed every layer its links reach (directly or through other modulators). Notes make none (a track's
// notes don't depend on its sound). False and a message for a link back to the layer it listens to.
bool modulationEdges(const ProjectSpec& p, const std::map<std::string, size_t>& index,
                     std::vector<std::vector<size_t>>& edges, std::string& error);

// Which chain a parameter link moves.
enum class ModChainKind : uint8_t { Inserts, Instrument, Master, Modulators, NoteFx };

// Per-note sources (#127 step 5): a link whose "source" is "note.pitch", "note.velocity", "note.pressure",
// "note.timbre", "note.gate" or "note.age" moves a per-note component (target type "noteComponent") in each slot
// from that slot's own note (note_fx_host.h). Each reads 0..1: pitch / 127 (with its bend), velocity, poly pressure,
// timbre (CC74), gate (1 while held), age (0 at the note-on, 1 after kNoteAgeSeconds). A modulator's link into a
// "noteComponent" moves every slot alike, worked out once per chunk.
enum class NoteSource : uint8_t { Pitch, Velocity, Pressure, Timbre, Gate, Age };
constexpr double kNoteAgeSeconds = 2.0;
constexpr int kMaxNoteLinks = kModSafetyLimit;  // note-source links per layer
bool noteSourceNamed(const std::string& source, NoteSource& out) noexcept;
struct NoteSourceState {
    double pitch = 60.0, velocity = 0.0, pressure = 0.0, timbre = 0.0;
    bool gate = false;
    int64_t age = 0;  // frames since the note-on
};
double noteSourceValue(NoteSource source, const NoteSourceState& s, double sampleRate) noexcept;
// One note-source link, resolved against the layer's per-note chain.
struct NoteLink {
    uint32_t id = 0;
    NoteSource source = NoteSource::Pitch;
    uint32_t entry = 0, param = 0;  // the component in the chain and its parameter index
    double amount = 0.0;
    bool bipolar = false;
    double curve = 0.0;
};
// The note-source links of `layer`'s per-note components, checked against one of its slot chains, grouped by
// target and in id order within each. A link to a missing parameter is a warning.
std::vector<NoteLink> noteLinksFor(const ProjectSpec& p, const std::string& layer, const ComponentChain& slot,
                                   std::vector<std::string>& warnings);

struct ModulationPlan;
struct ModulationRuntime;

// Play-ahead (docs/engine.md): a slot's chain modulation as a group's producer works it out ahead of the playhead, from
// the host's copy of the transport-driven modulators that runs ahead (ModulationHost::aheadCapture). Fixed size, no
// pointers into a plan: the callback captures it when the group forms and checks it every chunk (aheadStill).
struct AheadModCapture {
    static constexpr int kDests = 8, kLinks = 32;  // kLinks: kCpuLinksPerTarget, past which a project warns of its cost
    struct Link {
        uint32_t out = 0;
        bool bipolar = false;
        double curve = 0.0, amount = 0.0;
        uint32_t index = 0;  // its place in the plan's links (its amount there)
    };
    struct Dest {
        ModChainKind kind = ModChainKind::Inserts;
        uint32_t entry = 0, param = 0;
        uint32_t links = 0;
        Link link[kLinks];
        float offset[ComponentChain::kMaxFrames] = {};
    };
    int slot = -1;
    int dests = 0;
    Dest dest[kDests];
    const void* plan = nullptr;  // the plan it was captured from (another: compared again)
    uint64_t gen = 0;            // the copy's run it reads (a Play, a new set of modulators: another)
    ChainModulation::Binding bindings[2][kDests];
    ChainModulation cm[2];       // the instrument's, the inserts'
};

// Runs the project's modulators and works out every target's offset for each chunk. The control thread builds a
// plan (update) and hands it over lock-free; the audio thread swaps it in at the next chunk and hands the old one
// back to be freed here. Nothing on the audio thread allocates, locks or blocks.
class ModulationHost {
public:
    ModulationHost();
    ~ModulationHost();
    ModulationHost(const ModulationHost&) = delete;
    ModulationHost& operator=(const ModulationHost&) = delete;

    // What the Engine tells update about a layer (control thread): its slot (-1 not playing), whether it is a bus,
    // and the chains last sent to it (for checking parameter ids; null: none).
    struct LayerInfo {
        int slot = -1;
        bool bus = false;
        int sends = 0;
        const ComponentChain* inserts = nullptr;
        const ComponentChain* instrument = nullptr;
        const ComponentChain* noteFx = nullptr;  // one slot of its per-note FX (#127; all are alike)
    };
    using LayerLookup = std::function<LayerInfo(const std::string& layerId)>;  // "" is the master

    // Control thread: builds the project's modulators and links and sends them. Modulators with the same ids,
    // components and inputs as the running ones keep running (their phase and state) and only take new values.
    // Problems that leave a link or modulator out are warnings; "" or an error that refuses the whole update.
    std::string update(const ModuleRegistry& registry, const ProjectSpec& p, double sampleRate,
                       const LayerLookup& layers, std::vector<std::string>& warnings);
    // Control thread: frees plans the audio thread handed back.
    void drain() noexcept;
    // Control thread: a knob of a running modulator (ramps; a later project update sets it again).
    bool setModulatorParam(const std::string& id, const std::string& param, double value);
    bool setModulatorBypass(const std::string& id, bool bypass);
    // Control thread: a link's amount while it plays (a ring drag), -1..1.
    bool setLinkAmount(uint32_t linkId, double amount);
    // Any thread: modulator `id`'s outputs at the last chunk (0..1), at most max; -1 for an unknown id.
    int32_t outputs(const std::string& id, float* out, int32_t max) const;
    // Any thread: the target's summed offset (normalized travel) at the last chunk for link target `linkId`'s
    // target; false for an unknown link.
    bool linkOffset(uint32_t linkId, float& out) const;

    // ---- audio thread ----
    // Before the mix graph runs a chunk of m frames (m <= ComponentChain::kMaxFrames): takes a new plan, restarts
    // the modulators at Play, runs every modulator block that is due and works out the chunk's offsets.
    // `wrap`: where playback goes back next (from songSample), `wrapTo` where it goes to and `wrapEach` where it goes
    // back from after that (Engine::wrapAt; 0: never), so each modulator block reads the song position of its own time
    // whatever chunk runs it (the owner's decision, 2026-12-01: the same blocks however the callbacks cut the chunks).
    void beginChunk(uint32_t m, int64_t songSample, double stepLength, double tempo, uint32_t beatsPerBar,
                    bool playing, uint64_t playEpoch, int64_t chunk, ChainProfile* profile = nullptr,
                    const SongTime* song = nullptr, int64_t wrap = 0, int64_t wrapTo = 0, int64_t wrapEach = 0) noexcept;
    // The modulation of chain `chain` of `slot` (-1 the master) for this chunk, or null. `which` (0 or 1) picks
    // the scratch, so a chain and the one it replaces (crossfading) can both be modulated in one chunk; 2 is the
    // per-note FX's (ModChainKind::NoteFx), whose bindings the NoteFxHost copies (it runs inside the instrument).
    // Each slot (and the master) has its own output (speed phase 5a): another slot's call never overwrites it.
    const ChainModulation* forChain(int slot, ModChainKind kind, const ComponentChain* chain, int which) noexcept;
    // A layer's volume, pan or send `send` offset per frame this chunk (normalized travel), or null.
    const float* volume(int slot) const noexcept;
    const float* pan(int slot) const noexcept;
    const float* send(int slot, int index) const noexcept;
    // Whether anything listens to `slot` (cheap: call before tapping).
    bool listens(int slot) const noexcept;
    // Whether the plan modulates a parameter of `slot`'s instrument, inserts or per-note FX (play-ahead: such a
    // track stays live, its modulation runs once a chunk with every target).
    bool modulatesChains(int slot) const noexcept;
    // What a layer played this chunk: its audio after its effects (pre) and after volume and pan (post).
    void tapAudio(int slot, const float* preL, const float* preR, const float* postL, const float* postR,
                  uint32_t m) noexcept;
    // The notes a layer's instrument got this chunk (frames in the chunk; any order).
    void tapNotes(int slot, const Event* events, uint32_t count) noexcept;

    static int64_t songAt(int64_t pos, int64_t wrap, int64_t wrapTo, int64_t wrapEach) noexcept;

    // ---- play-ahead: the transport-driven modulators run again, ahead of the playhead ----
    // A copy of the modulators that hear no track (LFOs, steps, random: what the transport alone drives, and what only
    // they modulate) runs on the callback beside them, `span` frames ahead of the playhead (0: none runs), from each
    // Play, with the same blocks and so the same outputs; a group's producer reads them (aheadForChain). Any change
    // to them (a value, a bypass, a link into a modulator, the loop or tempo: aheadDirty) puts the copy out of step
    // until the next Play: the groups reading it come back live.
    static constexpr int kTwinOuts = 64;     // the copy's outputs at most
    static constexpr int kTwinCells = 4096;  // the blocks it keeps: 65,536 frames, 1.4 s at 48 kHz
    void setAheadSpan(int64_t frames) noexcept { aheadSpan_ = frames; }  // audio thread
    // Audio thread, each callback: whether a slot reads the copy or may soon (a modulated slot ahead, or one that may go
    // ahead but for its modulation). A copy not wanted for a second stops (out of step until the next Play).
    void setAheadWanted(bool wanted) noexcept { aheadWanted_ = wanted; }
    // Control thread: play-ahead is on (Engine::setPlayAhead): the next new set of modulators builds the copy.
    void setAheadEnabled(bool on) noexcept { aheadEnabled_.store(on, std::memory_order_relaxed); }
    void aheadDirty() noexcept { twinDirty_.store(true, std::memory_order_release); }  // any thread
    int64_t clock() const noexcept { return clockNext_; }  // audio thread: the modulation clock at the playhead
    // Audio thread: whether `slot`'s instrument and inserts modulation can be worked out ahead now (every link into
    // them from a modulator the copy runs, the copy in step and far enough ahead).
    bool aheadReady(int slot) const noexcept;
    // Audio thread: the copy runs, in step, but is not yet its span ahead (after Play or a jump, for about 40 ms).
    bool aheadCatchingUp() const noexcept {
        return cur_ && twinValid_ && aheadSpan_ > 0 && !twinDirty_.load(std::memory_order_relaxed) &&
               twinFront_.load(std::memory_order_relaxed) < clockNext_ + aheadSpan_;
    }
    // Tests: each block of the copy also spins this long (a heavy modulator), and the copy's blocks run so far.
    static std::atomic<int64_t> twinBlockSpinNsForTest;
    static std::atomic<uint64_t> twinBlocksForTest;
    bool aheadCapture(int slot, const ComponentChain* instrument, const ComponentChain* inserts, AheadModCapture& out) const noexcept;
    bool aheadStill(AheadModCapture& cap, const ComponentChain* instrument, const ComponentChain* inserts) const noexcept;
    // Producer: whether the copy has reached a chunk of m frames from modulation clock t0; then the chain's modulation.
    bool aheadCovers(const AheadModCapture& cap, int64_t t0, uint32_t m) const noexcept;
    // `producer`: 0 the callback (a group's catch-up), 1 + k ahead thread k (PlayAhead::currentProducer). Each has its
    // own scratch: the callback and every thread may each render a different group's chunk at once (each group's own
    // `producing` excludes only itself).
    static constexpr int kAheadScratches = 9;  // the callback and up to 8 ahead threads (PlayAhead::kMaxProducers)
    const ChainModulation* aheadForChain(AheadModCapture& cap, ModChainKind kind, int64_t t0, uint32_t m, int producer) noexcept;

private:
    ModulationPlan* cur_ = nullptr;          // audio thread
    std::atomic<ModulationPlan*> next_{nullptr};
    struct Retire;
    std::unique_ptr<Retire> retire_;
    ModulationPlan* ctl_ = nullptr;          // control thread: the newest plan sent (alive until a newer replaces it)
    // The values and samples a modulated chain writes while it runs, one block per MixPool lane (speed phase 5c).
    // Made with the first plan and kept, so a plan never outlives them.
    std::vector<ParameterValue> laneValues_;
    std::vector<double> laneSamples_;
    // Play-ahead's copy: its outputs at each block's time (out x kTwinCells), the run it belongs to (twinGen_), how far
    // it reached (twinFront_: every block before this modulation clock is written), and its own scratch.
    std::unique_ptr<std::atomic<float>[]> twinRing_;
    std::atomic<uint64_t> twinGen_{0};
    std::atomic<int64_t> twinFront_{INT64_MIN};
    std::atomic<bool> twinDirty_{false};
    bool twinValid_ = false;   // audio thread: in step with the live modulators since the last Play
    int64_t twinNextCell_ = 0;
    int64_t aheadSpan_ = 0;
    bool aheadWanted_ = false;
    int64_t twinIdleFrames_ = 0;  // audio thread: frames the copy ran with nothing wanting it
    std::atomic<bool> aheadEnabled_{false};
    void twinStop() noexcept;  // audio thread: out of step until the next Play
    std::vector<ParameterValue> aheadValues_;  // the producers' chain modulation scratch: the callback's, then each thread's
    std::vector<double> aheadSamples_;
    void runTwin(ModulationPlan& p, uint32_t m, int64_t clock0, int64_t songSample, double stepLength, double tempo,
                 uint32_t beatsPerBar, uint64_t playEpoch, int64_t chunk, const SongTime* song, int64_t wrap,
                 int64_t wrapTo, int64_t wrapEach, ChainProfile* profile) noexcept;
    // Audio thread: the grid's clock (frames since the last Play) and the Play it counts from.
    int64_t clockNext_ = 0;
    uint64_t epoch_ = 0;
    bool epochSeen_ = false;
};

// The volume fader's travel (the app's VolumeTaper: 0 dB three quarters up, +12 dB at the top) for a gain, and back.
double faderPosition(double gain) noexcept;
double faderGain(double position) noexcept;

}  // namespace caw

// The Benchmark's timed runs (beta plan C): plain, ramps, sustained and profiled, on a worker thread, no device.
#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "engine_parts.h"
#include "stress_scenarios.h"

namespace caw {
class Engine;
struct ChainProfile;
}

namespace caw::stress {

constexpr int kAheadCauseCount = 14;  // Engine::kAheadCauses (checked in stress_run.cpp)

// What a run does (CAW_STRESS_* in caw.h keep these numbers).
enum class Kind : int32_t { Plain = 0, RampTracks = 1, RampVoices = 2, RampEffects = 3, Sustained = 4, Profile = 5 };

struct RunRequest {
    std::string scenario;     // a benchmarkScenarios() id (ramps ignore it)
    Kind kind = Kind::Plain;
    double seconds = 2.0;     // audio per run; a ramp's per step (0.05..600)
    int frames = 256;         // the callback size timed (16..8192)
    int quality = 1;          // the engine's quality (0 Eco, 1 Normal, 2 High)
    int rate = 48000;
    std::string workDir;      // an existing folder for typicalSong's WAVs ("" : scenarios that need one fail)
    bool playAhead = false;   // play-ahead on (Engine::setPlayAhead): untouched tracks render on its own thread
    // The Play-ahead check's script (API 53; Plain with playAhead only): a restart, an edit and a seek in the timed
    // span (AheadScript), each reported (RunResult::aheadEvents).
    bool aheadScript = false;
};

// Read by any thread while the run goes (caw_stress_progress).
struct Progress {
    std::atomic<int32_t> permille{0};   // 0..1000 of the whole run
    std::atomic<int32_t> step{0};       // ramps: steps run so far
    std::atomic<int32_t> count{0};      // ramps: the count the current step plays (tracks, voices, effects)
    std::atomic<int32_t> held{0};       // ramps: the largest count that held so far
    std::atomic<int64_t> callbacks{0};  // callbacks timed so far
    std::atomic<int64_t> overBudget{0}; // of them, over budget
    std::atomic<float> load{0};         // the last 100 ms's load (share of the budget)
    int32_t spanFrom = 0, spanTo = 1000;  // the run's own: the permille the current timed stretch goes between
};

// The load every 100 ms of audio (DSP runs play faster than real time where they can, so their points come
// faster), in a fixed ring: one writer (the run), readers on any thread. No allocation after construction.
class LoadHistory {
public:
    static constexpr uint32_t kCapacity = 8192;  // 819 s of points
    void push(float load) noexcept;
    // Copies points [from, written()) (at most `max`, the oldest still kept first) into out; returns how many and
    // sets *next to the index after the last one copied.
    int32_t read(uint32_t from, float* out, int32_t max, uint32_t* next) const noexcept;
    uint32_t written() const noexcept { return written_.load(std::memory_order_acquire); }
    void clear() noexcept { written_.store(0, std::memory_order_release); }

private:
    std::atomic<float> points_[kCapacity] = {};
    std::atomic<uint32_t> written_{0};
};

struct CostRow {
    std::string id;       // a component id, or "host" (everything Engine::process does outside components)
    uint64_t ns = 0;      // per callback
    double pct = 0;       // of Engine::process's whole time
    double ranPct = 0;    // of the blocks it was seen in, the share it actually processed
    int instances = 0;
    bool modulator = false;
};

// One engine part of a profile run (engine_parts.h): its share of process() time and its time per callback.
struct PartRow {
    Part part = Part::Other;
    double pct = 0;      // of the parts' sum (process() time, and, live, the callback's)
    double meanUs = 0;   // per callback
    double p99Us = 0;    // the 99th percentile callback's time in this part
};

// One scripted event of the Play-ahead check (AheadScript) and what followed it, until the next event or the span's
// end: tracks taken off their rings (re-rendered: each drain, fast drain or drop, by its first cause), restart leads,
// hand-backs, underruns and frames discarded, the tracks ahead just before it and at its window's end, and the worst
// callback in the second after it.
struct AheadEvent {
    std::string name;          // "restart" (Stop, then Play), "edit" (an effect's value, a mute toggle), "seek"
    std::string track, muted;  // edit: the layer whose effect moved, the layer muted and unmuted ("" none)
    double atS = 0;            // into the timed span
    uint64_t causes[kAheadCauseCount] = {};
    uint64_t reRendered = 0, leads = 0, handBacks = 0, underruns = 0, discarded = 0;
    uint64_t staged = 0;      // device edits a track ahead with stages took at the device, with no drain (edit)
    bool trackAhead = false;  // edit: the edited track was ahead when it was edited (else it was live: nothing to redo)
    std::string trackWhy, trackWhyEnd;  // edit: its Engine::aheadReasons word when edited and at the window's end
    int32_t tracksBefore = 0, tracksAfter = 0;
    double worstUs = 0, worstAfterMs = 0;  // the worst callback in [the event, 1 s after], and when after it
    // At the window's end: why each track not ahead stays live (Engine::aheadReasons words), counted.
    std::vector<std::pair<std::string, int>> liveAfter;
};

struct RunResult {
    bool ok = false;
    std::string error;
    std::string stopReason = "done";  // "done", "cancelled", "over_budget" (a ramp's end), "error"
    double budgetUs = 0, meanUs = 0, p99Us = 0, worstUs = 0, worstAtS = 0;
    double meanFirstUs = 0, meanLastUs = 0;  // the first and last tenth's means
    double slopePctPerMin = 0;  // the load's least-squares trend over the timed span, in % of the budget a minute
    double firstCallbackUs = 0; // the first callback after Play (untimed: a voice start, a pool waking), apart
    double warmupS = 0;         // audio played after Play before the timed span (worst_at_s counts from Play)
    // The timed span's core and its clock at the start and end (DSP: the run's thread; live: the callback's), for
    // heat (-1: unknown). Read off the timed loop: sysfs or the power API.
    int32_t coreStart = -1, coreEnd = -1;
    int64_t khzStart = -1, khzEnd = -1, maxKHz = -1;
    uint32_t mixWorkers = 0, mixActive = 0;  // the mix pool's workers, and those Auto had taking tasks at the end
    double mixPooledPct = 0;  // the timed callbacks that handed the pool a level (Auto on and a level to share), %
    double offloadPct = 0;    // ... of them, those the little-core offload handed (mix_pool.h OffloadRule), %
    int64_t callbacks = 0, overBudget = 0;   // DSP: over budget is what would have been a dropout
    int64_t spikes = 0;      // timed callbacks over twice the p99 (SuiteStats::spikes): one-off stalls apart from the load
    int32_t limit = -1;      // ramps: the last count that held (0: not even the first)
    int32_t firstFailed = -1;  // ramps: the smallest count seen over budget (-1: none, the cap held)
    int32_t steps = 0;
    std::string cappedBy;    // ramps: why the engine refused the next count (its component cap or memory), "" none
    std::string audioThreads;  // live: caw_audio_threads' JSON at the timed span's end (the hint, the callback's policy)
    double seconds = 0;      // audio timed
    // Play-ahead (RunRequest::playAhead): tracks ahead at the end, underruns in the timed span, and the ahead thread's
    // render time per second of audio played (µs, every ahead track together), in the timed span.
    int32_t aheadTracks = 0;
    uint64_t aheadUnderruns = 0;
    double aheadLoadUs = 0;
    // ... and in the timed span: why tracks went back live (Engine::AheadCause), leads started, frames rendered ahead
    // and never heard, and tracks handed back.
    uint64_t aheadCauses[kAheadCauseCount] = {};
    uint64_t aheadLeads = 0, aheadDiscarded = 0, aheadHandBacks = 0;
    // ... and at the end, each track not ahead and why (Engine::aheadReasons: layer id, AheadWhy name).
    std::vector<std::pair<std::string, std::string>> aheadLive;
    std::vector<AheadEvent> aheadEvents;  // RunRequest::aheadScript: the scripted events in order
    std::vector<CostRow> costs;  // profile: sorted by time, the host row among them
    std::vector<PartRow> parts;  // profile (and live: device_io): every part in Part's order, adding up to 100%
};

// A step holds when its 99th-percentile callback is within the budget (at most 1 in 100 callbacks over).
constexpr double kHoldP99 = 1.0;

// Times `calls` callbacks of `frames` into us[0, calls) (microseconds), pushing the load every 100 ms of audio into
// history (may be null) and counting progress; stops early when *cancel is non-zero (checked every callback).
// Each callback's load goes to Engine::reportLoad as a device callback's would, so the mix pool's Auto decides
// as it does in the app. Returns the callbacks timed. Allocates nothing (caw_rt_tests): l, r and us are the caller's.
// With `parts` (the engine's profile's) each callback's time per part goes to partNs[c * kPartCount + part], and
// parts is cleared after each callback.
int64_t timeCallbacks(Engine& e, int frames, int64_t calls, double* us, float* l, float* r, Progress* progress,
                      LoadHistory* history, const std::atomic<int32_t>* cancel, PartProfile* parts = nullptr,
                      uint64_t* partNs = nullptr) noexcept;
// The parts of `calls` callbacks (partNs as timeCallbacks fills it): each part's share of their sum, mean and p99.
std::vector<PartRow> partRows(const uint64_t* partNs, int64_t calls);

// The ramp's search, apart from timing so it can be tested: counts go up (counts) until the first that does not
// hold, then halve the gap between the last that held and it, never above it. `step(n)` plays count n and says
// whether it held, or returns -1 to stop (cancelled, failed), or kRampCapped when the engine won't take that count
// (its budget: at most 256 native components, its project-state memory; #234): the ramp ends there, capped, at the
// last count that held, not an error and not over budget. Returns the last count that held (0: none).
constexpr int kRampCapped = 2;
// Whether a project the ramp's step could not load was refused by the engine's own budget (its native component
// cap or a memory budget), which caps the ramp; any other refusal is an error (#234, the audio review).
bool rampCapRefusal(const std::string& why);
// The mix pool's shares over a timed span (from: mixMark at its start): mix_pooled_pct and offload_pct, against the
// engine's process() calls (a live 1024-frame callback renders two 512-frame chunks: BlockFifo).
struct MixMark {
    uint64_t pooled = 0, offloaded = 0, calls = 0;
};
MixMark mixMark(const Engine& e) noexcept;
void mixDelta(const Engine& e, const MixMark& from, RunResult& out) noexcept;
// Play-ahead's stats over a timed span (from: aheadMark at its start).
struct AheadMark {
    uint64_t underruns = 0, workNs = 0, workFrames = 0;
    uint64_t causes[kAheadCauseCount] = {};
    uint64_t leads = 0, discarded = 0, handBacks = 0, stageEdits = 0;
};
AheadMark aheadMark(const Engine& e) noexcept;
void aheadDelta(Engine& e, const AheadMark& from, RunResult& out, double playedSeconds);
// The Play-ahead check's script (RunRequest::aheadScript), off the audio thread between callbacks: at a third of the
// timed span Stop, then Play from the start 0.25 s later ("restart"); at half an edit of an effect's value on a
// track ahead, with the Edit intent the app sends, and another track (the same if only one is ahead) muted and unmuted
// 0.5 s later ("edit"); at two thirds a jump to the loop's middle ("seek"). Each event's numbers come from
// play-ahead's counters at its start and the next's (or the span's end), and the callbacks' times.
class AheadScript {
public:
    AheadScript(const ProjectSpec& project, double seconds, int rate);
    // When the next action is due (seconds into the timed span), or infinity when none is left.
    double nextAt() const noexcept;
    // Applies every action due by `atS`; `call` is the index (into the timed span) of the callback about to run.
    void apply(Engine& e, double atS, int64_t call);
    // At the span's end: the last window's counters stop here.
    void close(Engine& e);
    // Then: n callbacks timed into us, each starting at startFrame[c] frames into the span (null: c * frames); the
    // events with their counters and worst callbacks.
    std::vector<AheadEvent> finish(const double* us, int64_t n, const int64_t* startFrame, int frames);

private:
    struct Action { double at; int what; };
    const ProjectSpec& project_;
    int rate_;
    double loopSteps_;
    std::vector<Action> actions_;
    size_t next_ = 0;
    std::vector<AheadEvent> events_;
    std::vector<int64_t> eventCall_;
    std::vector<AheadMark> marks_;  // at each event's start
    AheadMark end_;
    int32_t tracksEnd_ = 0;
    const LayerSpec* muted_ = nullptr;
    void begin(Engine& e, const char* name, double atS, int64_t call);
    void endEdit(Engine& e);  // the edited track's word at its window's end
    void edit(Engine& e);
};
struct RampOutcome {
    int32_t limit = 0;
    int32_t firstFailed = -1;
    int32_t steps = 0;
    bool stopped = false;  // step returned -1
    int32_t cappedAt = -1;  // the count the engine refused (kRampCapped), -1: none
};
RampOutcome rampSearch(const std::vector<int32_t>& counts, const std::function<int(int32_t)>& step);
// A cap's reason as the Benchmark shows it (1.1.2): the engine's own refusal, without the refused load around it.
std::string rampCapReason(const std::string& refused, int32_t count);
// The counts each ramp tries (tracks up to 128, voices to 64, effects to 64).
std::vector<int32_t> rampCounts(Kind kind);
// The project a ramp plays at count n.
ProjectSpec rampProject(Kind kind, int32_t n);

// Untimed after Play: kWarmupSeconds, plus Auto's decision and settle where the mix pool is used (Plain, Sustained
// and ramps: the app's figure; Profile stays serial).
constexpr double kWarmupSeconds = 0.5;
double warmupSeconds(bool pool) noexcept;
// The least-squares slope of y over x (0 for fewer than two points or no spread in x).
double slope(const double* x, const double* y, size_t n) noexcept;

// Runs one request to the end (or cancel) on the calling thread: its own Engine, shedding off, the profile its own;
// Plain, Sustained and ramps with the mix pool (MixPool::defaultWorkers(), Auto), Profile on one thread.
RunResult run(const RunRequest& request, Progress& progress, LoadHistory* history, const std::atomic<int32_t>* cancel);

// Profile totals of one run: per component id (instances added), the host's share, sorted by time.
std::vector<CostRow> profileCosts(const ChainProfile& profile, uint64_t totalNs, int64_t callbacks);

}  // namespace caw::stress

// Play-ahead on the Engine's side (play_ahead.h): which tracks go ahead, the chunk plan while one plays from its ring,
// parked commands, drains, underruns and drops.
#include "engine_impl.h"
#include "thread_tuning.h"


namespace caw {

static_assert(AheadTrack::kBlock == kBlock, "an ahead track's chunks are the Engine's");

namespace {
std::atomic<int> gTestPlayAhead{-1};  // tests: every new Engine's sync play-ahead (setPlayAheadForTest)
std::atomic<bool> gTestAheadLead{false};  // ... with a lead first (setPlayAheadLeadForTest)
std::atomic<double> gTestAheadDepth{0.0};  // tools: every new Engine's ring depth in seconds (0: kAheadDepthSeconds)
std::atomic<bool> gAheadStages{true};  // tests and tools: per-device stages (setPlayAheadStagesForTest)
std::atomic<int64_t> gTestAheadBudget{-1};  // tests: every new Engine's play-ahead memory budget (bytes; -1: its own)
std::atomic<uint32_t> gTestStageChunkHold{0};  // tests: holdAheadStageChunkForTest
std::atomic<Engine::CoreReaderForTest> gCoreReader{nullptr};  // tests: the cores read instead (setCoreReaderForTest)
std::atomic<int> gTestProducers{-1};  // tests and tools: every new Engine's ahead threads (-1: by the machine)
// A track goes ahead this long after the last edit or note aimed at it, Play or a jump: a callback or two (owner,
// 2026-12-01: every restart goes ahead at once with a small ring that grows; holds still keep a track live).
constexpr double kAheadQuietSeconds = 0.01;
// ... but this long after notes played into it (a device's, a preview's) or a hold ends: a player's next phrase, or
// the next knob turn, would otherwise meet it ahead and take the fast way back (a dip) every time.
constexpr double kAheadQuietLongSeconds = 3.0;
// The lead the callback builds before the thread takes a track over: two callbacks, an underrun's margin and a chunk,
// within 20..50 ms; the thread grows the ring to its depth from there.
constexpr double kAheadLeadLeast = 0.02, kAheadLeadMost = 0.05;
constexpr double kAheadFadeSeconds = 0.005; // an underrun's fade out, and the fade back in live
// The ahead thread's speed against the callback's (Engine::aheadSpeedRatio_): never taken below this (a group may cost
// the thread at most twice what its live cost allows), learned only from tracks or groups costing at least this share
// of real time live, and raised halfway back to 1 by a group's underrun or catch-up miss.
constexpr double kAheadSpeedLeast = 0.5, kAheadSpeedLoadLeast = 0.01;
// A track's thread cost when last ahead (Slot::aheadThreadShare) is read alone this long, then with its live cost, and
// not at all after this (Engine::aheadFitShare).
constexpr double kAheadShareFreshSeconds = 4.0, kAheadShareOldSeconds = 20.0;
constexpr uint32_t kAheadProducersMost = 3;  // [Proposal] the ahead threads at most (a phone's big cores less the callback's)
constexpr double kAheadApartSeconds = 0.5;  // the callback and the thread on different cores this long: apart
constexpr double kAheadHistorySeconds = 20.0;  // the most each ring keeps behind the playhead (the owner's 15-20 s)
// A held or just-edited stage (per-device stages) stays at least this near the playhead (more with long callbacks):
// its edits land this soon, and the thread has this much slack for it.
constexpr double kAheadStageSeconds = 0.04;
constexpr int64_t kAheadLead = 4096;        // the most lead (kAheadLeadMost caps it lower), and the thread's batch basis (at most a quarter of the depth)
// Each ring: 300 ms, so an edit parked for an ahead track lands within 0.3 s (docs/decisions.md, 2026-11-28; the
// Medusa runs in docs/engine-performance.md A10 had no underrun at it).
constexpr double kAheadDepthSeconds = 0.3;
constexpr double kAheadStartBanSeconds = 1.0;  // live after an underrun before the ring first grew (no strike)
constexpr double kAheadStartAgainSeconds = 10.0;  // a second start-up underrun this soon is a strike
constexpr double kAheadBanSeconds = 30.0;   // live after an underrun (doubled after a second)
constexpr float kAheadBusyMost = 0.7f;      // no new track goes ahead while the thread is this busy
constexpr int kAheadDropWaitsMost = 32;     // a drop's tries (about one a callback) before it stops waiting for a fade
}  // namespace

void Engine::setPlayAheadForTest(int extraFrames) noexcept { gTestPlayAhead.store(extraFrames, std::memory_order_relaxed); }
int Engine::playAheadForTest() noexcept { return gTestPlayAhead.load(std::memory_order_relaxed); }
void Engine::setPlayAheadDepthForTest(double seconds) noexcept { gTestAheadDepth.store(seconds, std::memory_order_relaxed); }
void Engine::setPlayAheadLeadForTest(bool on) noexcept { gTestAheadLead.store(on, std::memory_order_relaxed); }
bool Engine::playAheadLeadForTest() noexcept { return gTestAheadLead.load(std::memory_order_relaxed); }
void Engine::setPlayAheadStagesForTest(bool on) noexcept { gAheadStages.store(on, std::memory_order_relaxed); }
void Engine::holdAheadStageChunkForTest(uint32_t callbacks) noexcept { gTestStageChunkHold.store(callbacks, std::memory_order_relaxed); }
void Engine::setAheadMemoryBudgetForTest(int64_t bytes) noexcept { gTestAheadBudget.store(bytes, std::memory_order_relaxed); }
namespace {
// What a budget leaves each ring after its depth (`depth` frames), at most kAheadHistorySeconds (docs/engine.md,
// "History").
int64_t aheadHistoryFor(uint64_t budget, int64_t depth, double sr) noexcept {
    const double perRing = static_cast<double>(budget) / PlayAhead::kTracks;
    const double depthBytes = static_cast<double>(depth) * 2 * sizeof(float) + (depth / 16 + 4) * sizeof(AheadTrack::Meta);
    const double perFrame = 2 * sizeof(float) + sizeof(AheadTrack::Meta) / 32.0;
    return std::clamp<int64_t>(static_cast<int64_t>((perRing - depthBytes) / perFrame), 0,
                               static_cast<int64_t>(kAheadHistorySeconds * sr));
}
}  // namespace

void Engine::setAheadMemoryBudget(uint64_t bytes) {
    std::lock_guard<std::mutex> lock(ctl_);
    aheadBudget_.store(bytes, std::memory_order_relaxed);
    aheadBudgetSet_ = true;
    if (!ahead_) return;  // makePlayAhead reads it
    ahead_->collectRings();
    // An Engine whose rings tests fill on the callback keeps none unless asked (makePlayAhead): asked now.
    const int64_t history = aheadHistoryFor(bytes, ahead_->depth(), sr_);
    if (history != ahead_->history()) ahead_->resizeHistory(history);
}
uint64_t Engine::aheadHistoryFrames() const noexcept {
    const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
    return a ? static_cast<uint64_t>(a->history()) : 0;
}
Engine::AheadMemory Engine::aheadMemory() const noexcept {
    AheadMemory m;
    m.budget = aheadBudget_.load(std::memory_order_relaxed);
    if (const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire)) {
        m.historyFrames = a->history();
        m.ringBytes = a->ringBytes();
        m.usedBytes = a->usedBytes();
    }
    return m;
}
void Engine::aheadCollect() noexcept {
    if (PlayAhead* a = aheadPtr_.load(std::memory_order_acquire)) a->collectRings();
}
bool Engine::aheadRingsSettledForTest() const noexcept {
    const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
    return a && a->ringsSettledForTest();
}
void Engine::setCoreReaderForTest(CoreReaderForTest reader) noexcept { gCoreReader.store(reader, std::memory_order_relaxed); }
void Engine::setPlayAheadProducersForTest(int n) noexcept { gTestProducers.store(n, std::memory_order_relaxed); }

// Control thread (or the constructor): the rings and, unless a test fills them on the callback, the thread.
void Engine::makePlayAhead(bool thread) {
    if (ahead_) return;
    const double seconds = gTestAheadDepth.load(std::memory_order_relaxed) > 0 ? gTestAheadDepth.load(std::memory_order_relaxed)
                                                                               : kAheadDepthSeconds;
    const int64_t depth = std::max<int64_t>(8 * kBlock, static_cast<int64_t>(std::llround(seconds * sr_)));
    aheadStagesOn_ = gAheadStages.load(std::memory_order_relaxed);
    aheadInbox_.reset(new Cmd[static_cast<size_t>(PlayAhead::kTracks) * kAheadInbox]);
    aheadOffer_.reset(new Cmd[static_cast<size_t>(PlayAhead::kTracks)]);
    aheadMembers_.reset(new AheadMember[static_cast<size_t>(PlayAhead::kTracks)]);
    // History behind the playhead (docs/engine.md, "History"): what the budget leaves each ring after its depth, at
    // most kAheadHistorySeconds. No page is touched here (under ctl_): the thread writes each ring's first ones as it
    // starts (PlayAhead::ready), the rest as rings fill, so memory is used only as tracks play ahead.
    // (Engines made for tests with no thread keep none unless a test asks: `--play-ahead N` compares every render with
    // the live one, and a jump back that plays history on is not a live jump.)
    // (setAheadMemoryBudget's budget wins over a test's.)
    const int64_t testBudget = gTestAheadBudget.load(std::memory_order_relaxed);
    const uint64_t own = aheadBudget_.load(std::memory_order_relaxed);
    const uint64_t budget = aheadBudgetSet_ ? own : testBudget >= 0 ? static_cast<uint64_t>(testBudget) : thread ? own : 0;
    const int64_t history = aheadHistoryFor(budget, depth, sr_);
    // Its threads (docs/engine.md, "Several producers"): as many as the mix pool's workers (the fast cores less the
    // callback's, a core left free on 4 or fewer), at most kAheadProducersMost, at least one. Each takes whichever ring
    // needs it most; a track or group is rendered by one thread at a time, so its bits never depend on which.
    const int testProducers = gTestProducers.load(std::memory_order_relaxed);
    const int producers = testProducers > 0 ? testProducers
                                            : std::max(1, static_cast<int>(tuning::poolWorkers(tuning::topology(), kAheadProducersMost)));
    // The lead (and with it the thread's batch, at most lead / 2) is at most a quarter of the depth.
    ahead_ = std::make_unique<PlayAhead>(depth, std::min<int64_t>(kAheadLead, depth / 4), thread, &Engine::aheadRender, this,
                                         history, producers);
    aheadPtr_.store(ahead_.get(), std::memory_order_release);
}

void Engine::setPlayAhead(bool on) {
    std::lock_guard<std::mutex> lock(ctl_);
    modulation_->setAheadEnabled(on);  // its next new set of modulators builds play-ahead's copy
    if (on) makePlayAhead(aheadSyncExtra_ < 0);
    aheadOn_.store(on, std::memory_order_release);
}

void Engine::stallPlayAheadForTest(bool on, bool prefault) noexcept {
    if (PlayAhead* a = aheadPtr_.load(std::memory_order_acquire)) {
        a->prefaultOffForTest.store(!prefault, std::memory_order_relaxed);
        a->stallForTest.store(on, std::memory_order_relaxed);
    }
}

void Engine::stickPlayAheadForTest(bool on) noexcept {
    if (PlayAhead* a = aheadPtr_.load(std::memory_order_acquire)) a->stuckForTest.store(on, std::memory_order_relaxed);
}

Engine::AheadStats Engine::aheadStats() const noexcept {
    AheadStats st;
    st.tracks = aheadTracks_.load(std::memory_order_relaxed);
    st.underruns = aheadUnderruns_.load(std::memory_order_relaxed);
    st.drops = aheadDrops_.load(std::memory_order_relaxed);
    for (int k = 0; k < kAheadCauses; ++k) st.causes[k] = aheadCauses_[k].load(std::memory_order_relaxed);
    st.leads = aheadLeads_.load(std::memory_order_relaxed);
    st.discardedFrames = aheadDiscarded_.load(std::memory_order_relaxed);
    st.handBacks = aheadHandBacks_.load(std::memory_order_relaxed);
    st.catchUps = aheadCatchUps_.load(std::memory_order_relaxed);
    st.stageCatchUps = aheadStageCatchUps_.load(std::memory_order_relaxed);
    st.stageCatchUpFrames = aheadStageCatchUpFrames_.load(std::memory_order_relaxed);
    st.stageCatchUpMisses = aheadStageCatchUpMisses_.load(std::memory_order_relaxed);
    st.catchUpFrames = aheadCatchUpFrames_.load(std::memory_order_relaxed);
    st.rewinds = aheadRewinds_.load(std::memory_order_relaxed);
    st.rewoundFrames = aheadRewoundFrames_.load(std::memory_order_relaxed);
    st.catchUpMisses = aheadCatchUpMisses_.load(std::memory_order_relaxed);
    st.stageEdits = aheadStageEdits_.load(std::memory_order_relaxed);
    st.laterEdits = aheadLaterEdits_.load(std::memory_order_relaxed);
    if (const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire)) {
        st.workNs = a->workNs.load(std::memory_order_relaxed);
        st.workFrames = a->workFrames.load(std::memory_order_relaxed);
    }
    return st;
}

const char* Engine::aheadCauseName(int cause) noexcept {
    static const char* const names[kAheadCauses] = {"seek", "loop", "tempo", "project", "stop", "mute", "underrun",
                                                    "inbox_full", "hold", "edit", "preview", "touches", "other", "regroup"};
    return cause >= 0 && cause < kAheadCauses ? names[cause] : "other";
}

// The producer's next chunk for track t (the ahead thread, or the callback building the lead or in tests): the
// track node's pre-fader half (planTrack, runInstrument, runInserts) on the track's own clock, into the ring.
int Engine::aheadRender(void* ctx, AheadTrack& t, int most) noexcept {
    Engine& e = *static_cast<Engine*>(ctx);
    if (t.group) return e.aheadRenderGroup(t, most);  // a group: every member, in routing order
    if (t.staged) return e.aheadRenderStaged(t, most);  // per-device stages
    if (!t.room()) return 0;
    Slot& s = *static_cast<Slot*>(t.slotRef);
    TrackClock& c = t.clock;
    if (!t.loopTaken()) return 0;  // a loop change moved a wrap it rendered: nothing more (the callback drops it)
    const int offer = e.aheadOfferBefore(s, t, c);  // an edit offered: decided now if this chunk starts a new turn
    if (offer == 3) return 0;  // an edit it refused: nothing more until the callback has parked it
    int m = static_cast<int>(std::min<int64_t>({static_cast<int64_t>(most), kBlock, c.wrapAt() - c.g}));
    if (m <= 0) return 0;
    e.planTrack(s, m, c);
    if (!e.aheadTakeOffer(s, t, m, c, offer == 1)) return 0;  // an edit past the frontier, or refused
    if (!c.timeConstant) c.song->tempo.stepsAt(c.g, m, t.steps);
    e.runInstrument(s, m, c);
    std::copy_n(s.instL, m, t.bufL);
    std::copy_n(s.instR, m, t.bufR);
    e.runInserts(s, t.bufL, t.bufR, m, c);
    t.push(t.bufL, t.bufR, m, s.n0, s.layerLen, c.g);
    const int64_t wrap = c.wrapAt(), epoch = c.epoch;
    c.advance(m);
    if (c.epoch != epoch) t.noteWrap(t.head.load(std::memory_order_relaxed), wrap, c.g);
    return m;
}

// ---------- per-device stages (docs/engine.md, "Per-device stages") ----------
//
// A single ahead track's ring holds each frame, in place, as far as its stages have taken it: stage 0 is the
// instrument (front[0] = head), stage k > 0 runs insert k - 1 (front[stages] = written, what the callback plays). Every
// stage runs the instrument's chunks, on the clock each was rendered on, so each device sees the chunks it would have
// seen in one pass; devices keep no state between them, so the bits are a one-pass render's. An edit to device k - 1
// is read by that device at its next chunk, front[k]: the stages before it are not run again, nothing is discarded.
// Stages from limitStage on stay within limitFrames of the playhead while the app works on them (a device hold, recent
// edits), so their edits land within tens of ms while the instrument keeps its depth.

// The producer: stage k's next chunk (the instrument's chunk at front[k], read from the ring, run and written back).
int Engine::aheadStage(Slot& s, AheadTrack& t, int k) noexcept {
    const int64_t idx = t.frontMeta[k];
    const AheadTrack::Meta& e = t.meta[idx % t.metaCap];
    const int64_t mw = t.metaWritten.load(std::memory_order_relaxed);
    const int64_t end = idx + 1 < mw ? t.meta[(idx + 1) % t.metaCap].at : t.head.load(std::memory_order_relaxed);
    const int m = static_cast<int>(end - e.at);
    assert(e.at == t.frontAt(k) && m > 0 && m <= kBlock);
    for (int i = 0; i < m; ++i) {
        const int64_t at = (e.at + i) % t.cap;
        t.bufL[i] = t.l[at];
        t.bufR[i] = t.r[at];
    }
    // The chunk's clock: its meta's, and the track's song, tempo and profile. Not the loop bounds, which a producer
    // holding the track takes between chunks (AheadTrack::loopTaken) while the callback may run this (a catch-up),
    // and which no device reads.
    const TrackClock& k0 = t.clock;
    TrackClock c;
    c.epoch = k0.epoch;
    c.song = k0.song;
    c.stepLen = k0.stepLen;
    c.timeConstant = k0.timeConstant;
    c.bpm = k0.bpm;
    c.beatsPerBar = k0.beatsPerBar;
    c.steps = k0.steps;
    c.profile = k0.profile;
    c.seed = k0.seed;
    c.stopFade = k0.stopFade;
    c.ahead = k0.ahead;
    c.modClock = k0.modClock;
    c.aheadMod = k0.aheadMod;
    c.group = k0.group;
    c.g = e.g;
    c.touchEpoch = e.touchEpoch;
    c.chunk = e.chunk;
    c.playing = e.playing;
    c.previewChunk = false;
    if (!c.timeConstant) c.song->tempo.stepsAt(c.g, m, t.steps);
    runInsertsRange(s, t.bufL, t.bufR, m, c, static_cast<size_t>(k - 1), static_cast<size_t>(k));
    for (int i = 0; i < m; ++i) {
        const int64_t at = (e.at + i) % t.cap;
        t.l[at] = t.bufL[i];
        t.r[at] = t.bufR[i];
    }
    t.front[k].store(end, std::memory_order_relaxed);
    t.frontMeta[k] = idx + 1;
    if (k == t.stages) t.written.store(end, std::memory_order_release);
    return m;
}

// The producer's next step for a staged track: each later stage's next chunk it may run (they hold what the callback
// plays next), then the instrument's next chunk with every stage level with it run on it at once. Returns the frames
// it rendered (the instrument's, or a stage's), 0 when nothing may run.
// Automation tables handed over (aheadRoute), before a staged track's next chunk: each device reads the new lanes from
// its own frontier on. Whoever renders the track (`producing`).
void Engine::aheadStagedTables(Slot& s, AheadTrack& t) noexcept {
    for (int i = 0; i < 2; ++i)
        if (t.autoState[i].load(std::memory_order_acquire) == 1) {
            ComponentChain* chain = i == 0 ? s.instrument : s.inserts;
            void* next = t.autoPtr[i];
            t.autoPtr[i] = chain ? chain->swapAutomation(static_cast<ComponentAutomation*>(next)) : next;
            t.autoState[i].store(2, std::memory_order_release);
        }
}

int Engine::aheadRenderStaged(AheadTrack& t, int most) noexcept {
    Slot& s = *static_cast<Slot*>(t.slotRef);
    // Tests: the thread preempted inside a chunk (it holds `producing`) while a stage is held close, this many callbacks.
    // Only a thread's chunk (never the callback's, in sync mode, which it would stall).
    if (gTestStageChunkHold.load(std::memory_order_relaxed) > 0 && ahead_->threaded() &&
        t.producing.load(std::memory_order_relaxed) == 1 &&
        t.limitStage.load(std::memory_order_relaxed) <= t.stages)
        if (const uint32_t n = gTestStageChunkHold.exchange(0, std::memory_order_relaxed); n > 0) {
            const uint64_t from = aheadCallbacksForTest_.load(std::memory_order_relaxed);
            // (PlayAhead::nap: on Windows a 500 us sleep_for lasts the timer's ~15.6 ms, and the test's callbacks, paced by
            // sleeps too, start on the same ticks: the thread let go a callback late, at the start of the one after.)
            for (int guard = 0; guard < 2000 && aheadCallbacksForTest_.load(std::memory_order_relaxed) < from + n; ++guard)
                PlayAhead::nap(500000LL);
        }
    aheadStagedTables(s, t);
    int did = 0;
    const int64_t rd = t.read.load(std::memory_order_acquire);
    for (int k = 1; k <= t.stages; ++k)
        if (t.stageMay(k, rd)) did = std::max(did, aheadStage(s, t, k));
    // The instrument: room in the ring, its loop change taken, not past a drain's end, within its limit if held.
    const int64_t h = t.head.load(std::memory_order_relaxed);
    bool inst = t.room() && t.loopTaken();
    if (inst && t.drain.load(std::memory_order_acquire)) {
        const int64_t at = t.drainAt.load(std::memory_order_relaxed);
        inst = at >= 0 && h < at;
    } else if (inst && t.limitStage.load(std::memory_order_relaxed) == 0) {
        inst = h < rd + t.limitFrames.load(std::memory_order_relaxed);
    }
    TrackClock& c = t.clock;
    const int offer = inst ? aheadOfferBefore(s, t, c) : 0;  // an edit offered: decided now if a new turn starts
    if (offer == 3) inst = false;  // an edit it refused: nothing more until the callback has parked it
    int m = inst ? static_cast<int>(std::min<int64_t>({static_cast<int64_t>(most), kBlock, c.wrapAt() - c.g})) : 0;
    if (m <= 0) return did;
    planTrack(s, m, c);
    if (!aheadTakeOffer(s, t, m, c, offer == 1)) return did;  // an edit past the frontier, or refused
    if (!c.timeConstant) c.song->tempo.stepsAt(c.g, m, t.steps);
    runInstrument(s, m, c);
    std::copy_n(s.instL, m, t.bufL);
    std::copy_n(s.instR, m, t.bufR);
    // The stages level with the instrument (and free to run) take the chunk now, with no trip through the ring.
    int level = 1;
    while (level <= t.stages && t.frontAt(level) == h && t.stageFree(level, h, rd)) ++level;
    if (level > 1) runInsertsRange(s, t.bufL, t.bufR, m, c, 0, static_cast<size_t>(level - 1));
    const int64_t mw = t.metaWritten.load(std::memory_order_relaxed);
    t.pushHead(t.bufL, t.bufR, m, s.n0, s.layerLen, c);
    t.front[0].store(h + m, std::memory_order_relaxed);
    t.frontMeta[0] = mw + 1;
    for (int k = 1; k < level; ++k) {
        t.front[k].store(h + m, std::memory_order_relaxed);
        t.frontMeta[k] = mw + 1;
    }
    if (level > t.stages) t.written.store(h + m, std::memory_order_release);
    const int64_t wrap = c.wrapAt(), epoch = c.epoch;
    c.advance(m);
    if (c.epoch != epoch) t.noteWrap(h + m, wrap, c.g);
    return m;
}

// Every stage up to the instrument's frontier (the callback, about to own the chain: a lead's drain; or the producer).
void Engine::aheadStagesLevel(AheadTrack& t) noexcept {
    if (!t.staged) return;
    Slot& s = *static_cast<Slot*>(t.slotRef);
    for (int k = 1; k <= t.stages; ++k)
        while (t.frontAt(k) < t.frontAt(k - 1)) aheadStage(s, t, k);
}

// The callback, holding the track (`producing` 2, the producer starting no chunk meanwhile): the held stages' shortfall,
// each later stage run on the instrument's frames the ring already holds, as the producer would run them (its chunks,
// its clock: the same bits), until every stage reaches `to` (a ring frame) or the stage before it. The instrument is
// never run here. At most `to` minus the playhead frames per stage: a held stage's limit (tens of ms).
void Engine::aheadCatchUpStages(AheadTrack& t, int64_t to) noexcept {
    Slot& s = *static_cast<Slot*>(t.slotRef);
    aheadStagedTables(s, t);
    for (int k = 1; k <= t.stages; ++k)
        while (t.frontAt(k) < std::min(t.frontAt(k - 1), to))
            if (aheadStage(s, t, k) <= 0) break;
}

// Whether a device hold or edit may leave the slot ahead (it plays, or would play, ahead alone with stages): a track
// with nothing routed to or from it but its output to the master, inserts that fit the stages.
bool Engine::aheadStageable(const Slot& s) noexcept {
    if (!aheadStagesOn_) return false;
    if (s.ahead >= 0) return ahead_->track(s.ahead).staged;
    // Live: alone or in a group, it will go ahead with stages (a group as one), unless a chain crossfade runs or it has
    // more inserts than the stages hold (alone).
    if (s.insertsFading || s.insertsFadeLeft > 0) return false;
    const ComponentChain* ins = s.inserts;
    if (!ins || (ins->audioEntries() == ins->size() && ins->size() <= static_cast<size_t>(AheadTrack::kStages))) return true;
    // More inserts than a single track's stages hold: still one stage in a group (anything routed to or from it).
    if (aheadBlock(s) != kWhyOk) return true;
    const MixGraph& g = *mixGraph_;
    if (const int p = g.target[s.index]; p >= 0 && p != g.master) return true;
    if (s.sends)
        for (int k = 0; k < s.sends->count; ++k)
            if (s.sends->routes[k].ok) return true;
    return false;
}

// Automation tables the producer swapped out (2: its old one waits here): retired now. `owner`: the callback owns the
// chain (the producer let go), so a table still waiting to go in goes in here. False: no room to retire yet.
bool Engine::aheadAutomationBack(AheadTrack& t, bool owner) noexcept {
    bool ok = true;
    for (int i = 0; i < 2; ++i) {
        int st = t.autoState[i].load(std::memory_order_acquire);
        if (st == 1 && owner) {
            Slot& s = *static_cast<Slot*>(t.slotRef);
            ComponentChain* chain = i == 0 ? s.instrument : s.inserts;
            void* next = t.autoPtr[i];
            t.autoPtr[i] = chain ? chain->swapAutomation(static_cast<ComponentAutomation*>(next)) : next;
            t.autoState[i].store(2, std::memory_order_relaxed);
            st = 2;
        }
        if (st != 2) continue;
        if (t.autoPtr[i]) {
            if (!canRetire(1)) {
                ok = false;
                continue;
            }
            Retired r;
            r.componentAutomation = static_cast<ComponentAutomation*>(t.autoPtr[i]);
            retireEntry(r);
        }
        t.autoPtr[i] = nullptr;
        t.autoState[i].store(0, std::memory_order_release);
    }
    return ok;
}

// ---------- edits past the frontier (docs/engine.md, "Edits past the frontier") ----------
//
// A pattern or length edit for a track ahead alone goes to its producer instead of the inbox when nothing waits there
// and the ring plays on as rendered (no drain, underrun, drop, loop change or jump back on its way). The producer takes
// it in at the start of a chunk if nothing it changes was rendered: every frame from the playhead at the edit (offerAt)
// to here is one run of the song and of the layer's pass (no wrap, no new pass), no changed note started before this
// chunk, and no note held now is one the edit changed; a length change only while the layer is in its first turn and
// before both its ends. The live render applies the edit at offerAt; from there to here both played the notes the
// edit kept, the same way, and from here on both play the new pattern: the bits are the same. Otherwise the edit waits
// in the inbox and drains the track, as before (re-rendering from the edit's time needs state snapshots: later).

bool Engine::aheadOfferable(const Cmd& c, const AheadTrack& t) const noexcept {
    if (!c.changeKnown || t.group || t.parked > 0 || t.offerState.load(std::memory_order_relaxed) != 0) return false;
    // Not while the callback builds the lead: it plays what its own render loop gave it this chunk, which a refusal
    // would leave short (an edit there drains, as before).
    if (t.state.load(std::memory_order_acquire) != AheadTrack::Worker) return false;
    if (t.drain.load(std::memory_order_relaxed) || t.underrun || t.dropped || aheadDeep(t)) return false;
    // A staged track with no instrument: its producer may never reach the take (the edit would wait for the hand-back).
    if (t.staged && (!t.slotRef || !static_cast<const Slot*>(t.slotRef)->instrument)) return false;
    return t.loopSeq.load(std::memory_order_relaxed) == t.loopAck.load(std::memory_order_acquire);
}

// The producer, before planTrack for the chunk at its head: the offer's state, read once for the chunk (0 none, 1
// offered, 3 refused). One that would start a new turn of the layer's loop (or a new pass of the song: a wrap) is
// refused here, before planTrack releases the held notes and chases for it: whoever renders that chunk after the edit
// has landed plans it with the edit's length, as the live render does (a longer layer: no new turn at all).
int Engine::aheadOfferBefore(Slot& s, AheadTrack& t, const TrackClock& c) noexcept {
    const int st = t.offerState.load(std::memory_order_acquire);
    if (st != 1 || (passAt(s, c) == s.k && c.epoch == s.epoch)) return st;
    t.offerState.store(3, std::memory_order_release);
    return 3;
}

// The producer, after planTrack for the chunk at its head (m may shrink: a shorter turn); `offered`: the state read
// before planTrack was 1, so planTrack started no new turn (aheadOfferBefore) and did nothing but work out where the
// chunk lies. Producer-owned state only: one producer holds the track at a time (AheadTrack::serving), so the slot's
// pattern, length and held notes are its. False: it refused the edit, and renders nothing more until the callback
// has parked it and asked it to let go: the ring then ends at that head, or a little further under a staggered drain
// (AheadTrack::drainAt), and the edit lands there, the bits consistent either way (whoever renders this chunk next
// plans it again, the same: no new turn started).
bool Engine::aheadTakeOffer(Slot& s, AheadTrack& t, int& m, const TrackClock& c, bool offered) noexcept {
    if (c.g != t.runG || s.n0 != t.runN0) t.runFrom = t.head.load(std::memory_order_relaxed);  // a wrap or a new pass
    if (offered) {
        Cmd& o = *static_cast<Cmd*>(t.offerCmd);
        bool take = t.runFrom <= t.offerAt;  // one run from the playhead at the edit to here
        const bool steps = (o.type == Cmd::SetSteps || o.withSteps) && o.steps != s.steps;
        if (take && steps) {
            // The layer's first turn, before its old end (planTrack) and its new one: no frame rendered moves.
            take = s.steps > 0 && o.steps > 0 && s.k == 0;
            if (take) {
                const int was = s.steps;
                s.steps = o.steps;
                take = c.g < loopStart(s, 1, c);
                s.steps = was;
            }
        }
        NoteEvents* notes = o.type == Cmd::SetPattern ? notesOf(s) : nullptr;
        if (take && o.type == Cmd::SetPattern) {
            // Nothing changed before step changeStep: it is at this chunk or after (in this turn's frames).
            const double d = o.changeStep;
            if (!(d > 1e9)) take = d >= -1e9 && s.n0 <= passFrame(s, d, c);
            const uint32_t keep = static_cast<uint32_t>(std::max(0, o.keepNotes));
            if (take && notes)
                for (const NoteEvents::Held& h : notes->held())
                    if (h.active && h.source == NoteEvents::Source::Pattern && (h.note >= keep || h.rebind)) take = false;
        }
        if (take) {
            if (steps) {
                s.steps = o.steps;
                planTrack(s, m, c);  // the same turn (k = 0): only its end, so m, may move
            }
            if (o.type == Cmd::SetPattern) {
                std::swap(s.pattern, o.pattern);  // o now holds the old one, for the callback to retire
                s.pat = s.pattern ? s.pattern->get() : nullptr;
                if (notes && s.pat)
                    for (NoteEvents::Held& h : notes->held())
                        if (h.active && h.source == NoteEvents::Source::Pattern) keepHeldNote(h, *s.pat);
            }
            t.offerState.store(2, std::memory_order_release);
        } else {
            t.offerState.store(3, std::memory_order_release);
            return false;
        }
    }
    t.runG = c.g + m;
    t.runN0 = s.n0 + m;
    return true;
}

// The callback: an offered edit the producer took (its old pattern retired here) or refused (it waits first in the
// inbox and the track drains, as any edit for an ahead track did); `owner` (the producer let go): one it never saw
// waits likewise, and the hand-back runs it.
bool Engine::aheadOfferBack(AheadTrack& t, int ring, bool owner) noexcept {
    const int st = t.offerState.load(std::memory_order_acquire);
    if (st == 0 || (st == 1 && !owner)) return true;
    Cmd& o = aheadOffer_[static_cast<size_t>(ring)];
    auto empty = [&]() noexcept {  // the mailbox is free again (its pointers retired or moved on)
        o = Cmd{};
        t.offerCmd = nullptr;
        t.offerState.store(0, std::memory_order_relaxed);
    };
    if (st == 2) {
        if (!canRetire(retirementNeed(o))) return false;
        if (o.type == Cmd::SetPattern) retire(nullptr, o.pattern, nullptr, o.orderList);
        empty();
        aheadLaterEdits_.fetch_add(1, std::memory_order_relaxed);
        return true;
    }
    Cmd* inbox = aheadInbox_.get() + static_cast<size_t>(ring) * kAheadInbox;
    std::move_backward(inbox, inbox + t.parked, inbox + t.parked + 1);  // room kept for it (applyCommands)
    inbox[0] = o;
    ++t.parked;
    empty();
    if (st == 3 && !t.drain.load(std::memory_order_relaxed)) aheadRequestDrain(t, false, aheadCauseOf(inbox[0]));
    return true;
}

void Engine::runInsertsRange(Slot& s, float* L, float* R, int m, const TrackClock& c, size_t first, size_t last) noexcept {
    const PartScope devices(c.parts(), Part::Devices);
    if (!s.inserts) return;
    ChainTime time{c.g, c.stepLen, c.touchEpoch, c.bpm, static_cast<uint32_t>(c.beatsPerBar), c.playing && !c.previewChunk,
                   c.chunk};
    time.song = c.song;
    time.steps = c.timeConstant ? nullptr : c.steps;
    time.modulation = nullptr;  // a staged track has no project modulation (aheadBlock)
    time.profile = c.profile;
    s.inserts->processRange(L, R, static_cast<uint32_t>(m), sr_, &time, first, last);
}

// Whether the slot may stay ahead (or go ahead): the first slice's eligibility (docs/engine.md), and nothing that is
// intent (muted, soloed out, shed, removed, a preview or device note sounding on it).
bool Engine::aheadKeep(const Slot& s) noexcept { return aheadBlock(s) == kWhyOk; }

// Why the slot may not go ahead alone, as a single track (kWhyOk: it may): aheadKeep's tests, each named
// (aheadBlockName) for the Benchmark's per-track report (Engine::aheadReasons). A bus, a track with sends or keys
// arriving and one keying another go ahead only in a group (aheadForm).
int Engine::aheadBlock(const Slot& s) noexcept {
    if (const int why = aheadBaseBlock(s); why != kWhyOk) return why;
    if (!s.track || s.bus) return kWhyBus;
    if (s.sends && s.sends->keys) return kWhyKeysOut;  // it keys another track's effect
    if (mixGraph_->inCount[s.index] > 0) return kWhyInputs;  // sends or keys arrive into it
    if (modulation_->modulatesChains(s.index)) return kWhyModulated;  // its modulation is read ahead only in a group
    return kWhyOk;
}

// Why the slot may not go ahead whatever its routing (a single track, or a group's member, bus or track).
int Engine::aheadBaseBlock(const Slot& s) noexcept {
    // Following a MIDI clock: its tempo updates (SetSong) would drop the rings over and over.
    if (!aheadOn_.load(std::memory_order_relaxed)) return kWhyOff;
    if (chunkProfile_) return kWhyProfiling;
    if (midiClockFollowing()) return kWhyClock;
    if (!s.active || s.removing || (!s.track && !s.bus)) return kWhyInactive;
    if (s.overloaded) return kWhyShed;
    if (s.previewing) return kWhyPreviewing;
    if (!s.bus) {
        if (s.midiOut) return kWhyMidiOut;
        if (!s.instrument) return kWhyNoInstrument;
        if (s.instrument->liveInput()) return kWhyLiveInput;
    }
    if (s.inserts && s.inserts->liveInput()) return kWhyLiveInput;
    if (slotForeign(s)) return kWhyForeign;
    if (s.instrumentFading || s.insertsFading || s.instrumentFadeLeft > 0 || s.insertsFadeLeft > 0) return kWhyFading;
    if (s.index == auditionSlot_ || samplePreview_->route() == s.index) return kWhyAudition;
    if (noteFx_->forSlot(s.index)) return kWhyNoteFx;
    if (modulation_->listens(s.index)) return kWhyListened;
    if (s.tapL) return kWhyStem;  // an offline stem render
    if (!(slotTarget(s) > 0.0)) return kWhyMuted;
    // Modulated: only by the modulators play-ahead's copy runs (the transport-driven ones), the copy far enough ahead.
    if (modulation_->modulatesChains(s.index) && !modulation_->aheadReady(s.index)) return kWhyModulated;
    return kWhyOk;
}

const char* Engine::aheadBlockName(int why) noexcept {
    static const char* const names[kWhyCount] = {
        "ahead",      "off",       "profiling", "midi_clock", "inactive", "bus",      "shed",      "previewing",
        "midi_out",   "no_instrument", "live_input", "plugin", "fading", "audition", "keys_out", "inputs",
        "note_fx",    "listened",  "modulated", "stem",       "muted",    "held",     "banned",    "quiet",
        "no_ring",    "live_dependency", "latency", "vca", "feedback", "routes", "starting"};
    return why >= 0 && why < kWhyCount ? names[why] : "other";
}

// Control thread: each layer's last reason (aheadBlock's, or why aheadBegin passed it over), by layer id.
std::vector<std::pair<std::string, std::string>> Engine::aheadReasons() {
    std::lock_guard<std::mutex> lock(ctl_);
    std::vector<std::pair<std::string, std::string>> out;
    for (const auto& [id, ls] : layers_) {
        if (ls.slot < 0 || !ctlTable_ || ls.slot >= ctlTable_->capacity) continue;
        out.emplace_back(id, aheadBlockName(ctlSlot(ls.slot).aheadWhyNot.load(std::memory_order_relaxed)));
    }
    std::sort(out.begin(), out.end());
    return out;
}

// Why aheadKeep turned the slot down (the counted cause of its drain).
int Engine::aheadWhy(const Slot& s) noexcept {
    if (s.previewing || samplePreview_->route() == s.index) return kAheadPreview;
    if (s.removing || mixGraph_->inCount[s.index] > 0 || (s.sends && s.sends->keys)) return kAheadProject;
    if (s.instrument && s.instrument->liveInput()) return kAheadProject;  // armed or monitoring (a project update)
    if (s.overloaded || slotTarget(s) <= 0.0) return kAheadMute;
    return kAheadOther;
}

// Notes played into the slot (a device's, a preview's): it stays live a while after (kAheadQuietLongSeconds).
void Engine::aheadPlayedInto(Slot& s) noexcept {
    s.aheadQuiet = 0;
    s.aheadQuietNeed = static_cast<int64_t>(kAheadQuietLongSeconds * sr_);
}

// Callback: the ring's frames from its read position to `to` will never be heard (counted).
void Engine::aheadDiscard(AheadTrack& t, int64_t to) noexcept {
    const int64_t n = to - t.read.load(std::memory_order_relaxed);
    if (n > 0) aheadDiscarded_.fetch_add(static_cast<uint64_t>(n), std::memory_order_relaxed);
}

void Engine::aheadRequestDrain(AheadTrack& t, bool fast, int cause) noexcept {
    // A ring deeper than its depth (it played on from its history): played out, the edit would be heard seconds late.
    if (!fast && aheadDeep(t)) fast = true;
    if (cause == kAheadUnderrun) t.starvedBack = true;  // whatever came first (aheadKeepThreadShare)
    if (!t.causeCounted) {  // the first reason it goes back live
        t.causeCounted = true;
        aheadCount(cause);
    }
    // A staged track's stages first reach the instrument's frontier (the live bits) only for a drain that keeps them:
    // an edit, a hold, a mute, a project change. One for a producer behind (an underrun, a full inbox), a note, a loop
    // or anything else lets go at once, and a later such cause cancels an earlier exact drain.
    const bool keepsBits = !fast && (cause == kAheadEdit || cause == kAheadHold || cause == kAheadMute || cause == kAheadProject ||
                                     cause == kAheadRegroup);
    if (fast) {
        t.askLetGo();  // now (a fast drain cancels a staggered or exact one)
    } else {
        if (!keepsBits) t.exact.store(false, std::memory_order_relaxed);
        if (!t.drain.load(std::memory_order_relaxed)) {
            aheadStagger(t);
            if (keepsBits) t.exact.store(true, std::memory_order_relaxed);
        }
        t.drain.store(true, std::memory_order_release);
    }
    // Back now: what the ring holds fades out over 5 ms. A ring holding nothing past the playhead (the producer is where
    // the playhead is: a test's ring filled chunk by chunk) has nothing to fade and comes back as it is, with no fade
    // or chase (aheadHandBack: aligned).
    if (fast && !t.underrun && !ahead_->threaded() && t.fill() == 0 && t.pos == t.written.load(std::memory_order_acquire) &&
        t.pos == t.head.load(std::memory_order_acquire))
        return;
    if (fast && !t.underrun) {
        t.underrun = true;
        t.fadeLen = t.fadeLeft = static_cast<int>(std::min<int64_t>(
            t.fill(), std::max<int64_t>(1, std::llround(kAheadFadeSeconds * sr_))));
    }
}

// A drain that may come a little later (an edit, a hold, a mute: anything but a note or a drop): where the ring would
// end, moved on a callback at a time (the producer renders that much more first) while another track's ring ends
// within a callback of it, so at most one track comes back live on a callback (owner, 2026-12-01). A heavy track
// coming back turns the mix pool's Auto mode on first.
void Engine::aheadStagger(AheadTrack& t) noexcept {
    const int64_t cb = std::max<int64_t>(kBlock, aheadCallback_);
    const int64_t end = t.head.load(std::memory_order_acquire) + kBlock;  // the producer may finish a chunk first
    const int64_t natural = aheadNow_ + (end - t.read.load(std::memory_order_relaxed));
    int64_t land = natural;
    for (int tries = 0; tries < PlayAhead::kTracks; ++tries) {
        bool clash = false;
        for (int i = 0; i < PlayAhead::kTracks; ++i) {
            const AheadTrack& u = ahead_->track(i);
            if (&u == &t || u.landAt < 0 || u.state.load(std::memory_order_relaxed) == AheadTrack::Free) continue;
            if (u.landAt > land - cb && u.landAt < land + cb) clash = true;
        }
        if (!clash) break;
        land += cb;
    }
    const int64_t at = end + (land - natural);
    // The producer renders up to `at` as the ring makes room (a full ring included): the land moves on by at most a
    // callback per other track.
    if (land > natural) {
        t.drainAt.store(at, std::memory_order_relaxed);
        t.landAt = land;
    } else {
        t.drainAt.store(-1, std::memory_order_relaxed);
        t.landAt = natural;
    }
    // Its cost (the ahead thread's fastest batch, at least 0.1 s rendered) will land on the callback: once it is back
    // and stays live a callback, the pool's Auto mode turns on (aheadBegin), before its load would.
    const uint64_t least = t.costLeast.load(std::memory_order_relaxed);
    if (t.costFrames.load(std::memory_order_relaxed) >= static_cast<uint64_t>(sr_ / 10) && least != UINT64_MAX) {
        const double load = static_cast<double>(least) * 1e-9 / 1024.0 * sr_;
        t.heavyBack = loadAvg_ + load > kMixParallelLoad;
    }
}

// A Transport or SetSong: -1 if every ring may stay (the same tempo map, signatures, beats per bar and seed, and the
// playhead stays where it is), else why every ring is dropped.
int Engine::aheadTransportCause(const Cmd& c) const noexcept {
    if (c.song && !sameSong(*song_, *c.song)) return kAheadTempo;
    if (c.type == Cmd::SetSong) return -1;
    if (c.beatsPerBar != beatsPerBar_ || c.seed != seed_) return kAheadTempo;
    const int64_t loopLen = std::max<int64_t>(1, static_cast<int64_t>((c.song ? c.song : song_)->tempo.roundFrame(c.loopSteps)));
    return g_ >= loopLen ? kAheadLoop : -1;  // Transport: playback past the new end starts over
}

// Audio thread, after a Transport kept the rings: a track whose rendered span (from the playhead, plus a chunk the
// producer may be finishing) reaches the old wrap or the new one, where they differ, drops now (5 ms fade, live at
// the playhead), so the engine never wraps at the new end while a ring plays the old one. The others' producers take
// the new bounds before their next chunk (AheadTrack::takeLoop checks again); one whose last change is still unread
// drops now too.
void Engine::aheadPostLoop(int64_t oldLen, int64_t oldFrom, int64_t oldTo, bool oldRange) noexcept {
    TrackClock before, after;
    before.g = after.g = g_;
    before.loopLen = oldLen;
    before.loopFrom = oldFrom;
    before.loopTo = oldTo;
    before.loopRange = oldRange;
    after.loopLen = loopLen_;
    after.loopFrom = loopFrom_;
    after.loopTo = loopTo_;
    after.loopRange = loopRange_;
    const bool sameWrap = before.wrapAt() == after.wrapAt() &&
                          (oldRange ? oldFrom : 0) == (loopRange_ ? loopFrom_ : 0);
    const int64_t nearest = std::min(before.wrapAt(), after.wrapAt()) - g_;
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = ahead_->track(i);
        const int st = t.state.load(std::memory_order_acquire);
        if (st == AheadTrack::Free || st == AheadTrack::Member) continue;  // a member's leader takes it
        if ((!sameWrap && nearest <= t.headFill() + 2 * kBlock) ||
            t.loopSeq.load(std::memory_order_relaxed) != t.loopAck.load(std::memory_order_acquire)) {
            aheadRequestDrain(t, true, kAheadLoop);
            continue;
        }
        t.loopNext = {loopLen_, loopFrom_, loopTo_, loopRange_, t.read.load(std::memory_order_relaxed), g_};
        aheadForgetHistory(t);  // played under the old loop: a jump back would not follow it
        t.loopSeq.fetch_add(1, std::memory_order_release);
    }
}

// The counted cause of a command parked for an ahead track.
int Engine::aheadCauseOf(const Cmd& c) noexcept {
    return c.type == Cmd::Preview ? kAheadPreview : c.type == Cmd::SetValue ? kAheadEdit : kAheadProject;
}

// Before a command runs: where it goes while some track is ahead.
Engine::AheadRoute Engine::aheadRoute(const Cmd& c) noexcept {
    switch (c.type) {
        // The transport, the tempo map, touches: every ring is dropped first.
        // A Stop applies at once: ahead tracks fade their rings out (5 ms) while the rest rings on, and come back with
        // their tails (aheadStopped).
        case Cmd::Play: {
            // A jump while playing: tracks whose history holds where it lands play on from there (aheadRewind) and
            // keep their rings; the rest are dropped as before.
            // (A count-in asked while playing is ignored: that Play is a jump too, #317.)
            // A scheduled start (API 56) applies at once: playing, it stops as a Stop does (the rings fade, their tails
            // come back: aheadStopped); the rings left are dropped at its start frame (aheadClearForStart).
            if (c.scheduled) return AheadRoute::Apply;
            const bool jump = playing_ && !paused_;  // frozen, a Play ends the pause and starts as from a stop
            if (jump) {
                aheadRewindMark(c);
            } else {
                for (int i = 0; i < PlayAhead::kTracks; ++i) ahead_->track(i).keepThroughSeek = false;  // none kept
            }
            if (!aheadDropAll(kAheadSeek)) return AheadRoute::Wait;
            if (jump && !aheadRewind(c)) return AheadRoute::Wait;
            return AheadRoute::Apply;
        }
        case Cmd::Pause: {
            // A resume with nothing paused plays from its step, as a Play from a stop does (rings dropped first).
            if (c.flag || paused_ || playing_) return AheadRoute::Apply;
            for (int i = 0; i < PlayAhead::kTracks; ++i) ahead_->track(i).keepThroughSeek = false;
            return aheadDropAll(kAheadSeek) ? AheadRoute::Apply : AheadRoute::Wait;
        }
        case Cmd::Transport:
        case Cmd::SetSong: {
            // A project update's transport keeps the rings unless the timing or the playhead moves (a loop or song
            // length change that moves a wrap inside a ring drops only that track: aheadPostLoop).
            const int cause = aheadTransportCause(c);
            if (cause < 0) return AheadRoute::Apply;
            return aheadDropAll(cause) ? AheadRoute::Apply : AheadRoute::Wait;
        }
        case Cmd::ReleaseTouches:
            return aheadDropAll(kAheadTouches) ? AheadRoute::Apply : AheadRoute::Wait;
        case Cmd::Preview:
            if (c.previewOp == 3) return AheadRoute::Apply;  // previewCommand passes over ahead tracks (none preview)
            break;
        case Cmd::SetComponentAutomation:
            if (c.slot < 0) return AheadRoute::Apply;  // the master's
            // A staged track's producer swaps the table in itself: each device reads its new lanes from its frontier
            // on (the devices whose lanes stay the same read the same values), and the track stays ahead.
            if (c.slot < slotCount_ && slotAt(c.slot).ahead >= 0) {
                AheadTrack& lead = ahead_->track(slotAt(c.slot).ahead);
                // A group's member: its own ring's slots (the leader's producer swaps each member's in).
                AheadTrack& t = lead.group ? *lead.member[slotAt(c.slot).aheadMember] : lead;
                const int i = c.flag ? 0 : 1;
                if (lead.staged && lead.parked == 0 && !lead.drain.load(std::memory_order_relaxed) && !aheadDeep(lead) &&
                    t.autoState[i].load(std::memory_order_acquire) == 0) {
                    t.autoPtr[i] = c.componentAutomation;
                    t.autoState[i].store(1, std::memory_order_release);
                    aheadForgetHistory(lead);
                    return AheadRoute::Taken;
                }
            }
            break;
        case Cmd::Install:
        case Cmd::SetSteps:
        case Cmd::SetPattern:
        case Cmd::SetInserts:
        case Cmd::SetInstrument:
        case Cmd::SetMidiOut:
        case Cmd::ConfigureBus:
        case Cmd::SetValue:
        case Cmd::Remove:
        case Cmd::SetSends:
        case Cmd::SetSendLevel:
        case Cmd::SetDelay:
        case Cmd::SetAutomation:
        case Cmd::SetRouting:
            break;
        default:
            return AheadRoute::Apply;  // the master, order, VCA groups, the table: nothing an ahead render reads
    }
    if (c.slot < 0 || c.slot >= slotCount_) return AheadRoute::Apply;
    Slot& s = slotAt(c.slot);
    if (s.ahead < 0) return AheadRoute::Apply;
    AheadTrack& t = ahead_->track(s.ahead);
    // A pattern or length edit that may lie wholly past what the ring holds goes to the producer, which takes it in if
    // so (the track stays ahead) or hands it back to wait here, as before (aheadTakeOffer, aheadOfferBack).
    if ((c.type == Cmd::SetPattern || c.type == Cmd::SetSteps) && aheadOfferable(c, t)) return AheadRoute::Offer;
    // A group's member. A mix move it hears only in its own output (a member feeding no other, a send leaving the
    // group, a bus's own volume lane) applies at once, as for a single track; one the producer renders for another
    // member waits and brings the group back the fast way (5 ms fade, chased), as live hears it at once; the rest
    // waits for the rings' end (an edit). Every project update sends each track's routing and each bus's
    // configuration: unchanged, they apply at once.
    if (t.group) {
        const AheadMember& p = aheadPlan(*t.member[s.aheadMember]);
        bool own = false;  // touches only the member's own live output
        switch (c.type) {
            case Cmd::SetRouting:
                own = !s.bus && c.parentSlot == s.parentSlot;
                break;
            case Cmd::ConfigureBus:
                own = !c.flag && s.bus && c.parentSlot == s.parentSlot;
                break;
            case Cmd::SetSendLevel: {  // (one into a member split off: that member is live, aheadGroupSplit)
                own = true;
                for (int j = 0; j < p.routes; ++j)
                    own = own && (p.route[j].k != c.order || aheadPlan(*t.member[p.route[j].dest]).live);
                break;
            }
            case Cmd::SetAutomation:
                own = !p.shadow;
                break;
            case Cmd::SetDelay:
                own = p.parent < 0;
                break;
            case Cmd::SetSends:
                // Its routes into the group are rendered from the table it replaces: only with none may it apply now; a
                // new send into a member then brings the group back fast (the receiver hears it at once).
                if (p.routes == 0) {
                    own = true;
                    if (c.sends)
                        for (int k = 0; k < c.sends->count; ++k)
                            if (const int d = c.sends->routes[k].dest; d >= 0 && d < slotCount_ && slotAt(d).ahead == s.ahead)
                                aheadRequestDrain(t, true, kAheadProject);
                }
                break;
            default:
                break;
        }
        if (own && t.parked == 0) return AheadRoute::Apply;
        switch (c.type) {
            case Cmd::Remove:
            case Cmd::SetSends:
            case Cmd::SetSendLevel:
            case Cmd::SetDelay:
            case Cmd::SetAutomation:
            case Cmd::SetRouting:
            case Cmd::ConfigureBus:
                aheadRequestDrain(t, true, kAheadProject);  // what live hears at once
                break;
            default:
                break;
        }
        return AheadRoute::Park;
    }
    // A mix move (sends, their levels, the latency delay, volume and pan lanes, its output) applies at once, unless
    // something for the slot already waits (the order stays). A removal is a mix move too (it fades the fader out),
    // and intent: the track comes back live at the ring's end.
    switch (c.type) {
        case Cmd::Remove:
        case Cmd::SetSends:
        case Cmd::SetSendLevel:
        case Cmd::SetDelay:
        case Cmd::SetAutomation:
        case Cmd::SetRouting:
            if (t.parked == 0) {
                // A send out keeps the sender ahead (only the receiving side re-renders: it is live while it has
                // an input, aheadKeep); a removal fades the fader out and the track comes back live.
                if (c.type == Cmd::Remove) aheadRequestDrain(t, false, kAheadProject);
                return AheadRoute::Apply;
            }
            return AheadRoute::Park;
        default:
            return AheadRoute::Park;
    }
}

// A scheduled start's frame (API 56, startScheduled): every track still ahead is dropped first, as a Play from a stop
// drops them (aheadRoute). False while a producer has not let go yet (it slips a sample).
bool Engine::aheadClearForStart() noexcept {
    if (aheadTracks_.load(std::memory_order_relaxed) == 0) return true;
    for (int i = 0; i < PlayAhead::kTracks; ++i) ahead_->track(i).keepThroughSeek = false;  // none kept
    return aheadDropAll(kAheadSeek);
}

// A Stop (endPlayback), or a callback after it: every ahead track's ring fades out over 5 ms (the preview chunks play
// it, planChunk) while the live tracks ring on at full level; then it comes back, its instrument's notes released and
// its effects ringing out from where the producer had got to, fading in (aheadHandBack). False while a ring still
// fades or a producer still holds one.
bool Engine::aheadStopped() noexcept {
    if (aheadTracks_.load(std::memory_order_relaxed) == 0) return true;
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = ahead_->track(i);
        const int st = t.state.load(std::memory_order_acquire);
        if (st != AheadTrack::Free && st != AheadTrack::Member) t.stopBack = true;
    }
    return aheadDropAll(kAheadStop);
}

// A seek, loop, tempo or project change: nothing more from any ring is heard, and every track comes back live now.
// False while some producer has not let go yet (the ahead thread lets go at its next chunk) or, playing, while a ring
// still fades out (5 ms); the command waits a callback or a few, never longer: stopped, nothing waits on a fade.
bool Engine::aheadDropAll(int cause) noexcept {
    bool all = true;
    PlayAhead& a = *ahead_;
    // Whether this callback's chunks play the rings (planAhead, aheadPull): playing, past any count-in, and not a jump
    // that has faded the old position out (#317: the master is silent until it lands, so no ring fade is waited for).
    // Paused, nothing plays either (the freeze holds every ring where it was).
    const bool heard = playing_ && !paused_ && countInLeft_ == 0 && !(jumpWait_ && jumpFade_ == 0);
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = a.track(i);
        int st = t.state.load(std::memory_order_acquire);
        if (st == AheadTrack::Free || st == AheadTrack::Member) continue;  // a member goes with its leader
        if (t.keepThroughSeek) continue;  // its history holds the jump (aheadRewind)
        // Stopped (aheadStopped, not a pause's silent end): its ring fades out first under the tails, in the preview
        // chunks (planChunk), as it would playing.
        if (cause == kAheadStop && !playing_ && !silentEnd_ && !t.dropped) {
            if (!t.underrun) aheadRequestDrain(t, true, cause);  // (none past the playhead: nothing to fade)
            if (t.underrun && t.fadeLeft > 0 && t.fill() > 0) {
                all = false;
                continue;
            }
        }
        if (!t.dropCounted) {
            t.dropCounted = true;
            if (cause == kAheadUnderrun) t.starvedBack = true;
            if (!t.causeCounted) {
                t.causeCounted = true;
                aheadCount(cause);
            }
            aheadDrops_.fetch_add(1, std::memory_order_relaxed);
            for (int k = 0; k < t.members; ++k) slotAt(t.member[k]->slot).aheadQuiet = 0;  // ahead again after a quiet stretch
        }
        if (!a.threaded()) {  // tests: no thread runs it now; dropped at once
            t.dropped = true;
            t.askLetGo();
            if (st == AheadTrack::Worker) t.state.store(AheadTrack::Released, std::memory_order_relaxed);
            st = AheadTrack::Released;
        } else if (!heard || aheadDropGivesUp(t, cause)) {
            // Stopped (or counting in): no chunk plays the ring, so nothing of it is heard and no fade would ever
            // advance (the 1.1.3-alpha.9 hang: a Stop's drop waited for a fade only playback runs, and every command
            // after it waited too). It is dropped as soon as the producer has let go: the callback's own lead at
            // once, the thread's at its next service() (one chunk). Playing, a fade that has not ended after
            // kAheadDropWaitsMost tries while nothing of the ring is heard is not waited for either.
            if (st == AheadTrack::Lead) {
                t.askLetGo();
                t.state.store(AheadTrack::Released, std::memory_order_relaxed);  // the callback was the producer
                st = AheadTrack::Released;
            } else if (st != AheadTrack::Released) {
                t.askLetGo();
                all = false;
                continue;
            }
            t.dropped = true;
        } else if (st == AheadTrack::Lead || st != AheadTrack::Released || (t.fill() > 0 && !(t.underrun && t.fadeLeft == 0))) {
            // Playing: what the ring holds fades out over 5 ms (planAhead), the rest is dropped once the producer has
            // let go, and the command waits for that (a few callbacks): never a cut to silence.
            aheadRequestDrain(t, true, cause);
            all = false;
            continue;
        }
        const int64_t w = t.written.load(std::memory_order_acquire);
        aheadDiscard(t, t.head.load(std::memory_order_acquire));
        t.read.store(w, std::memory_order_relaxed);  // the rest is dropped
        for (int k = 0; k < t.members; ++k) {
            AheadTrack& e = *t.member[k];
            e.metaRead.store(std::max<int64_t>(0, e.metaWritten.load(std::memory_order_relaxed) - 1), std::memory_order_relaxed);
        }
        if (!aheadHandBack(slotAt(t.slot), t)) all = false;
    }
    return all;
}

// Playing: whether a drop stops waiting for its ring's fade. The fast drain (5 ms fade out) is asked first, and a try
// (about one a callback) counts only while nothing of the ring is heard: the fade has ended, or the slot's chunks no
// longer play the ring (they would advance the fade). After kAheadDropWaitsMost such tries the drop waits only for
// the producer to let go, and never cuts a ring still heard.
bool Engine::aheadDropGivesUp(AheadTrack& t, int cause) noexcept {
    if (!t.underrun) aheadRequestDrain(t, true, cause);
    const bool fading = t.fadeLeft > 0 && t.pos != t.dropPos;
    t.dropPos = t.pos;
    return !fading && ++t.dropWaits > kAheadDropWaitsMost;
}

// The ring has played out and its producer let go: the slot is live from this frame. Its parked commands run now,
// in order; a track that went silent (an underrun) or whose instrument ran ahead of the playhead (a drop) picks up
// the notes at the playhead (as after a loop back) and fades in over 5 ms.
// ---------- history behind the playhead (docs/engine.md, "History") ----------

// Nothing of t's (and its members') history is kept any more: an edit, a loop change. Nor what the producer may
// still render the old way: up to a depth past its head (it reads an edit at its next chunk, within a few).
void Engine::aheadForgetHistory(AheadTrack& t) noexcept {
    const int64_t from = std::max(t.read.load(std::memory_order_relaxed), t.head.load(std::memory_order_acquire) + t.size);
    for (int k = 0; k < t.members; ++k) t.member[k]->forgetHistory(from);
}

// Where a jump to song frame g lands in t's history (AheadTrack::historyAt: logarithmic in the records kept); -1 when
// it is not kept.
int64_t Engine::aheadHistoryAt(const AheadTrack& t, int64_t g, int64_t& metaIndex) const noexcept {
    return t.historyAt(g, t.read.load(std::memory_order_relaxed), metaIndex);
}

// A ring holding more than its depth past the playhead (a jump back into its history): a drain that would let it play
// out would be heard that much later.
bool Engine::aheadDeep(const AheadTrack& t) const noexcept {
    return t.head.load(std::memory_order_acquire) - t.read.load(std::memory_order_relaxed) > t.size + kBlock;
}

// The frame a Play command's position lands on (startPlay's own reading of it).
int64_t Engine::aheadPlayFrame(const Cmd& c) const noexcept {
    const double at = std::isfinite(c.fromStep) && c.fromStep > 0 ? song_->tempo.roundFrame(c.fromStep) : 0.0;
    return at > 0 && at < static_cast<double>(loopLen_) ? static_cast<int64_t>(at) : 0;
}

// A jump about to land: which tracks and groups play on from their history (none is changed yet). One whose history
// holds the landing frame, rendered by the thread (no lead, no drain or underrun), with no loop change on its way, no
// modulation read ahead (its modulators restart at Play) and no edit since that it has not seen.
void Engine::aheadRewindMark(const Cmd& c) noexcept {
    PlayAhead& a = *ahead_;
    const int64_t g = aheadPlayFrame(c);
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = a.track(i);
        t.keepThroughSeek = false;
        if (t.state.load(std::memory_order_acquire) != AheadTrack::Worker || t.histCap <= 0) continue;
        if (t.drain.load(std::memory_order_relaxed) || t.underrun || t.dropped || t.clock.aheadMod) continue;
        if (t.offerState.load(std::memory_order_acquire) != 0) continue;  // an edit on its way
        if (t.loopSeq.load(std::memory_order_relaxed) != t.loopAck.load(std::memory_order_acquire)) continue;
        bool still = true;
        for (int k = 0; k < t.members && still; ++k) {
            const Slot& s = slotAt(t.member[k]->slot);
            still = s.aheadTouch.load(std::memory_order_relaxed) == s.aheadTouchSeen &&
                    s.aheadStageTouch.load(std::memory_order_acquire) == s.aheadStageTouchSeen &&
                    t.member[k]->autoState[0].load(std::memory_order_relaxed) == 0 &&
                    t.member[k]->autoState[1].load(std::memory_order_relaxed) == 0;
        }
        int64_t idx = -1;
        if (still && aheadHistoryAt(t, g, idx) >= 0) t.keepThroughSeek = true;
    }
}

// A jump's fade out begins (#317, jumpStart), or a later Play replaces its target (a cursor dragged): the thread lets go
// now of each track the jump will drop (not one whose
// history holds where it lands), with no fade of its own, since the master fades the old position out over it; its
// ring plays on meanwhile. So when the jump lands, with nothing heard, the drop takes it back at once (aheadDropAll).
void Engine::aheadJumpLetGo(const Cmd& c) noexcept {
    PlayAhead& a = *ahead_;
    aheadRewindMark(c);
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = a.track(i);
        const int st = t.state.load(std::memory_order_acquire);
        // (One already draining to a later frame, a staggered hand-back, lets go now too.)
        if (st != AheadTrack::Worker || t.keepThroughSeek) continue;
        t.askLetGo();
    }
}

// The jump lands now: each marked track's (and group's) playhead moves back into its history, its producer going on
// where it was (what it rendered ahead stays: the song from there on is the same). False when one can't any more
// (its history slid past the landing frame while the jump waited): it is dropped and the jump waits a callback.
bool Engine::aheadRewind(const Cmd& c) noexcept {
    PlayAhead& a = *ahead_;
    const int64_t g = aheadPlayFrame(c);
    bool all = true;
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = a.track(i);
        if (!t.keepThroughSeek) continue;
        int64_t idx = -1;
        const int64_t f = aheadHistoryAt(t, g, idx);
        if (f < 0) {
            t.keepThroughSeek = false;
            all = false;
            continue;
        }
        const int64_t was = t.read.load(std::memory_order_relaxed), back = was - f;
        // What played on before the jump fades out over 5 ms as the history fades in (the ring still holds it: the
        // producer writes nothing over the frames ahead of the playhead).
        {
            const int64_t len = std::min<int64_t>(std::llround(kAheadFadeSeconds * sr_), t.written.load(std::memory_order_acquire) - was);
            t.xfadeFrom = was;
            // (Not after a jump's fade out, #317: the master has faded that position to silence already.)
            t.xfadeLeft = t.xfadeLen = jumpWait_ || t.dropped || t.underrun ? 0 : static_cast<int>(std::max<int64_t>(0, len));
        }
        for (int k = 0; k < t.members; ++k) {
            AheadTrack& e = *t.member[k];
            e.metaRead.store(idx, std::memory_order_release);
            int64_t n0 = 0;
            double len = 1;
            e.peekMeta(f > 0 ? f - 1 : 0, n0, len);
            e.lastN0 = n0;
            e.lastLayerLen = len;
        }
        t.read.store(f, std::memory_order_release);
        t.pos -= back;
        if (t.landAt >= 0) t.landAt += back;
        t.keepThroughSeek = false;
        aheadRewinds_.fetch_add(static_cast<uint64_t>(t.members), std::memory_order_relaxed);
        aheadRewoundFrames_.fetch_add(static_cast<uint64_t>(back), std::memory_order_relaxed);
    }
    return all;
}

// Back live: what the track (its `part` of the group t) cost the ahead thread over about its last second, if t
// rendered long enough to tell (a quarter second, preemptions included), for the next group fit
// (Slot::aheadThreadShare, aheadFitShare).
// Back for an underrun or a catch-up the thread missed, first or later (a regroup's drain the thread then missed): its
// last second was the thread starved, not the track's cost, so the lesser of that and its average since it went ahead.
void Engine::aheadKeepThreadShare(const AheadTrack& t, Slot& s, double part) noexcept {
    const double share = aheadRingShare(t, t.starvedBack);
    if (share < 0) return;
    s.aheadThreadShare = share * part;
    s.aheadThreadShareAt = aheadNow_;
}

// What t's producer costs the thread, a share of real time: over about its last second (`starved`: the lesser of that
// and its average since it went ahead); -1 before a quarter second is rendered.
double Engine::aheadRingShare(const AheadTrack& t, bool starved) const noexcept {
    return aheadShareOf(t.recentNs.load(std::memory_order_relaxed), t.recentFrames.load(std::memory_order_relaxed),
                        static_cast<double>(t.costNs.load(std::memory_order_relaxed)),
                        static_cast<double>(t.costFrames.load(std::memory_order_relaxed)), sr_, starved);
}
double Engine::aheadShareOf(double recentNs, double recentFrames, double ns, double frames, double sr, bool starved) noexcept {
    if (frames < sr / 4 || recentFrames <= 0) return -1;
    const double recent = recentNs * 1e-9 / (recentFrames / sr);
    return starved ? std::min(recent, ns * 1e-9 / (frames / sr)) : recent;
}

// A slot's thread cost for a group's fit: while ahead, its ring's now (its share of its group's by live cost); live,
// what it cost when last ahead, aged by the time since (aheadFitShare).
double Engine::aheadSlotShare(const Slot& u) const noexcept {
    const double live = u.aheadCost * 1e-9 * sr_ * aheadSpeedRatio_.load(std::memory_order_relaxed);
    if (u.ahead >= 0) {
        const AheadTrack& t = ahead_->track(u.ahead);
        const double share = aheadRingShare(t, false);
        if (share >= 0) {
            // Split by the members' live costs from when they went ahead (frozen while ahead); evenly when one was
            // never measured (0), and never below a hand-back share u measured within the last few seconds (never its
            // frozen live cost): a member quiet then and heavy now would otherwise count for nothing in a smaller group.
            double sum = 0;
            bool unmeasured = false;
            for (int k = 0; k < t.members; ++k)
                if (const Slot* m = static_cast<const Slot*>(t.member[k]->slotRef)) {
                    sum += m->aheadCost;
                    unmeasured = unmeasured || m->aheadCost <= 0;
                }
            const double part = sum > 0 && !unmeasured ? u.aheadCost / sum : 1.0 / t.members;
            const double age = static_cast<double>(aheadNow_ - u.aheadThreadShareAt) / sr_;
            const double fresh = u.aheadThreadShare >= 0 && age <= kAheadShareFreshSeconds ? u.aheadThreadShare : 0.0;
            return std::max(share * part, fresh);
        }
    }
    return aheadFitShare(u.aheadThreadShare, static_cast<double>(aheadNow_ - u.aheadThreadShareAt) / sr_, live);
}

// What a track will cost the thread, for a group's fit: what it cost the thread when last ahead (`share`, `age`
// seconds ago; < 0 never) while that is fresh; then never less than its live cost as the thread would see it (`live`:
// a part busier since than when it went back live); and once old, its live cost alone (a slow spell's high cost no
// longer keeps it live).
double Engine::aheadFitShare(double share, double age, double live) noexcept {
    if (share < 0 || age > kAheadShareOldSeconds) return live;
    return age <= kAheadShareFreshSeconds ? share : std::max(share, live);
}

bool Engine::aheadHandBack(Slot& s, AheadTrack& t) noexcept {
    if (t.group) return aheadHandBackGroup(t);
    if (!aheadOfferBack(t, s.ahead, true)) return false;  // an offered edit: retired, or run first below
    const size_t base = static_cast<size_t>(s.ahead) * kAheadInbox;
    size_t need = 2;  // a staged track's automation tables (aheadAutomationBack)
    for (int k = 0; k < t.parked; ++k) need += retirementNeed(aheadInbox_[base + static_cast<size_t>(k)]);
    if (!canRetire(need)) return false;
    if (t.staged && !aheadAutomationBack(t, true)) return false;
    const int64_t written = t.written.load(std::memory_order_acquire);
    // Silent (muted and faded out): the live path plans it Silent now; nothing to line up or fade.
    // Stopped (aheadStopped): its ring faded out; its notes release and its tails ring from where its producer got to,
    // fading in (a producer that was still at the playhead, a test's, hands back the stop's own state: no fade).
    const bool stopBack = t.stopBack;
    const bool stopExact = stopBack && t.pos == written && written == t.head.load(std::memory_order_acquire);
    // A staged track let go by a note, an underrun or a drop may have its stages short of its instrument: it comes back
    // at the playhead, chased, as any track whose instrument ran ahead of it.
    const bool aligned = t.silentBack || stopBack || (t.pos == written && written == t.head.load(std::memory_order_acquire));
    const bool fade = !t.silentBack && !stopBack && (t.underrun || !aligned);
    if (!aligned && aheadRanAhead(t) > 0) aheadForgetAhead(s);  // what it holds would be heard twice
    aheadKeepThreadShare(t, s, 1.0);
    t.state.store(AheadTrack::Free, std::memory_order_release);
    s.aheadOwned.store(false, std::memory_order_seq_cst);
    s.aheadStaged.store(false, std::memory_order_seq_cst);
    s.ahead = -1;
    s.mode = Slot::Mode::Play;  // as it was heard: a chain swap now crossfades
    if (!aligned) s.epoch = -1;  // planTrack starts the pass over at the playhead: held notes go, the rest is chased
    if (fade) {
        s.aheadFadeLen = s.aheadFadeIn = std::max(1, static_cast<int>(std::llround(kAheadFadeSeconds * sr_)));
    }
    const int parked = t.parked;
    t.parked = 0;
    t.slot = -1;
    t.slotRef = nullptr;
    aheadTracks_.fetch_sub(1, std::memory_order_relaxed);
    aheadHandBacks_.fetch_add(1, std::memory_order_relaxed);
    if (t.heavyBack) aheadPoolSlot_ = s.index;  // the pool turns on next callback if it is still live (aheadBegin)
    t.heavyBack = false;
    for (int k = 0; k < parked; ++k) {
        Cmd& c = aheadInbox_[base + static_cast<size_t>(k)];
        applyCommand(c);
        c = Cmd{};
    }
    routingDirty_ = true;
    updateSolo();
    if (stopBack && !playing_) {
        endSlotPlayback(s);  // as endPlayback did for the live tracks
        if (!stopExact && !silentEnd_)  // its tail comes in as its ring went out
            s.aheadFadeLen = s.aheadFadeIn = std::max(1, static_cast<int>(std::llround(kAheadFadeSeconds * sr_)));
    }
    return true;
}

// Callback start, after the commands: tracks that may go ahead do (with the transport running and no count-in or stop).
void Engine::aheadBegin(int frames) noexcept {
    PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
    if (!a) return;
    a->takeRings();  // a new memory budget's arrays, into the rings no track plays from (pointer swaps)
    // Stopped while a producer still held a track (aheadStopped): it comes back now.
    if (!playing_ && aheadTracks_.load(std::memory_order_relaxed) > 0) aheadStopped();
    bool modWanted = false;  // a slot reads play-ahead's modulator copy, or could go ahead but for it
    {
        const int64_t fade = std::max<int64_t>(1, std::llround(kAheadFadeSeconds * sr_));
        aheadLeadFrames_ = std::min<int64_t>(a->lead(), std::clamp<int64_t>(2 * frames + fade + kBlock, std::llround(kAheadLeadLeast * sr_),
                                                                           std::llround(kAheadLeadMost * sr_)));
        // A held stage stays this near the playhead: 40 ms, and never less than two callbacks, an underrun's margin
        // and two chunks (a long callback), never more than the ring holds.
        aheadStageFrames_ = std::min<int64_t>(a->depth() - 2 * kBlock,
                                              std::max<int64_t>(std::llround(kAheadStageSeconds * sr_), 2 * frames + fade + 2 * kBlock));
    }
    // Edits seen: a slot's quiet time starts again (control-thread edits bump aheadTouch).
    for (int k = 0; k < liveCount_; ++k) {
        Slot& s = slotAt(live_[k]);
        // Per-device stages: an edit to a staged track's device, or the app's hold on it, keeps that device's stage
        // and those after it near the playhead (3 s after the last edit, or while held); nothing drains.
        if (const uint32_t st = s.aheadStageTouch.load(std::memory_order_acquire); st != s.aheadStageTouchSeen) {
            s.aheadStageTouchSeen = st;
            if (s.ahead >= 0) aheadForgetHistory(a->track(s.ahead));  // what it played is not what it would play now
            // A ring deeper than its depth (played on from its history) reaches the edited device that much later:
            // it goes back live now instead.
            if (s.ahead >= 0 && aheadDeep(a->track(s.ahead))) aheadRequestDrain(a->track(s.ahead), true, kAheadEdit);
            if (s.ahead >= 0 && a->track(s.ahead).staged) aheadStageEdits_.fetch_add(1, std::memory_order_relaxed);
            s.aheadStageLimit = std::min(s.aheadStageLimit, s.aheadStageFirst.exchange(1 << 30, std::memory_order_relaxed));
            s.aheadStageQuiet = 0;
        }
        const int heldStage = s.aheadHeldStage.load(std::memory_order_relaxed);
        if (heldStage >= 0) {
            s.aheadStageLimit = std::min(s.aheadStageLimit, heldStage);
            s.aheadStageQuiet = 0;
        } else if (s.aheadStageLimit < (1 << 30) && (s.aheadStageQuiet += frames) >= static_cast<int64_t>(kAheadQuietLongSeconds * sr_)) {
            s.aheadStageLimit = 1 << 30;
        }
        if (s.aheadStageLimit >= (1 << 30)) {  // the hold and its 3 s ended: it may go ahead, its stages' slack as before
            s.aheadStageMiss = false;
            s.aheadStageWiden = 0;
        }
        if (s.ahead >= 0)
            if (AheadTrack& t = a->track(s.ahead); t.staged) {
                // (twice as far after a held stage's underrun the callback could not cover: aheadStageWiden)
                t.limitFrames.store(std::min<int64_t>(a->depth() - 2 * kBlock, aheadStageFrames_ << s.aheadStageWiden),
                                    std::memory_order_relaxed);
                if (!t.group)  // a group's below, from all its members
                    t.limitStage.store(std::min(s.aheadStageLimit, AheadTrack::kStages + 1), std::memory_order_relaxed);
            }
        const uint32_t touch = s.aheadTouch.load(std::memory_order_relaxed);
        // The app's held intent (a finger down, a device page open) keeps it live: a touch every callback. A device
        // hold does only where the track cannot play ahead alone with stages.
        const bool held = s.aheadHeld.load(std::memory_order_relaxed) || (heldStage >= 0 && !aheadStageable(s));
        if (touch != s.aheadTouchSeen || held) {
            const uint32_t project = s.aheadProjectTouch.load(std::memory_order_relaxed);
            const int cause = held ? kAheadHold : project != s.aheadProjectSeen ? kAheadProject : kAheadEdit;
            s.aheadProjectSeen = project;
            s.aheadTouchSeen = touch;
            s.aheadQuiet = 0;
            if (held) s.aheadQuietNeed = static_cast<int64_t>(kAheadQuietLongSeconds * sr_);
            if (s.ahead >= 0) aheadRequestDrain(a->track(s.ahead), false, cause);  // an edit is intent
        } else {
            s.aheadQuiet += frames;
        }
        if (s.aheadBanLeft > 0 && s.aheadBanLeft != INT64_MAX) s.aheadBanLeft = std::max<int64_t>(0, s.aheadBanLeft - frames);
        // Why it is not ahead (a diagnostic, aheadReasons): its own eligibility, then aheadBegin's own tests.
        if (aheadOn_.load(std::memory_order_relaxed)) {
            int why = kWhyOk;
            if (s.ahead >= 0 && modulation_->modulatesChains(s.index)) modWanted = true;
            if (s.ahead < 0) {
                why = held ? kWhyHeld : aheadBaseBlock(s);
                if (why == kWhyModulated) modWanted = true;  // it could go ahead but for its modulation
                if (why == kWhyOk && (s.aheadBanLeft > 0 || s.aheadStageMiss)) why = kWhyBanned;
                if (why == kWhyOk && s.aheadQuiet < std::max(s.aheadQuietNeed, s.aheadRejoinNeed)) why = kWhyQuiet;
                // Eligible but still live (its start comes later: aheadForm): never "ahead" while it plays live.
                if (why == kWhyOk) why = kWhyStarting;
            }
            s.aheadWhyNot.store(static_cast<uint8_t>(why), std::memory_order_relaxed);
        }
    }
    // A group is one stage: held close (the whole group within aheadStageFrames_ of the playhead) while a device of any
    // member is held or was just edited.
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = a->track(i);
        if (!t.group || !t.staged || t.state.load(std::memory_order_relaxed) == AheadTrack::Free) continue;
        bool held = false;
        for (int k = 0; k < t.members; ++k)
            if (const AheadTrack* e = t.member[k]; e->slotRef) held = held || static_cast<const Slot*>(e->slotRef)->aheadStageLimit < (1 << 30);
        if (!held && t.limitStage.load(std::memory_order_relaxed) == 0) t.behind = 0;  // the hold ended: count afresh
        t.limitStage.store(held ? 0 : AheadTrack::kStages + 1, std::memory_order_relaxed);
    }
    // The ahead thread's speed against the callback's (aheadSpeedRatio_): each track or group ahead long enough to
    // have a fastest batch (at least 0.1 s rendered) tells its thread cost against its live cost when it went ahead
    // (single tracks too, which go ahead whatever they cost: a group too costly by its live cost learns it from them).
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = a->track(i);
        const int st = t.state.load(std::memory_order_relaxed);
        // (a track too cheap to measure, a silent one, says nothing: its ratio is noise)
        if (t.speedSeen || t.groupLoad < kAheadSpeedLoadLeast || st == AheadTrack::Free || st == AheadTrack::Member) continue;
        const uint64_t frames = t.costFrames.load(std::memory_order_relaxed);
        if (frames < static_cast<uint64_t>(sr_ / 2)) continue;  // half a second rendered: its average, not a quiet batch
        t.speedSeen = true;
        // Its average thread cost (wall time on the thread, preemptions included), not its fastest batch.
        const double share = static_cast<double>(t.costNs.load(std::memory_order_relaxed)) * 1e-9 / (static_cast<double>(frames) / sr_);
        const double ratio = std::clamp(share / t.groupLoad, kAheadSpeedLeast, 4.0);
        const double now = aheadSpeedRatio_.load(std::memory_order_relaxed);
        aheadSpeedRatio_.store(now + (ratio - now) * 0.2, std::memory_order_relaxed);
    }
    // Whether the callback and the ahead thread run on different cores (aheadCoresApart_): both cores read now (the
    // callback's: sched_getcpu or GetCurrentProcessorNumber; the thread's: its latest batch's, an atomic), apart only
    // after half a second of fresh readings that differ, and together again at once on one that doesn't or an unknown.
    {
        // (Several threads: only those that made a batch since the last look count, so one idle for minutes, or not
        // started on a batch yet, says nothing; apart while every one of them read a core other than the callback's.)
        const CoreReaderForTest reader = gCoreReader.load(std::memory_order_relaxed);
        const int cb = reader ? reader(0) : tuning::currentCpu();
        bool together = !a->threaded() && !reader, fresh = reader != nullptr;
        static_assert(PlayAhead::kMaxProducers <= 8, "aheadApartSeen_ holds one per producer");
        const int n = std::min(std::max(1, a->producers()), PlayAhead::kMaxProducers);
        for (int k = 0; k < n && !together; ++k) {
            const uint64_t batches = a->reportOf(k).batches.load(std::memory_order_relaxed);
            if (!reader && batches == aheadApartSeen_[k]) continue;  // nothing new from this one
            aheadApartSeen_[k] = batches;
            fresh = true;
            const int th = reader ? reader(1 + k) : a->reportOf(k).cpu.load(std::memory_order_relaxed);
            together = th < 0 || th == cb;
        }
        if (cb < 0 || together) {
            aheadApartFrames_ = 0;
            aheadCoresApart_ = false;
        } else if (fresh) {  // a reading a thread has made since the last
            aheadApartFrames_ += frames;
            aheadCoresApart_ = aheadApartFrames_ >= static_cast<int64_t>(kAheadApartSeconds * sr_);
        }
    }
    // The lead's extra frames this callback (planAhead): at most a quarter of the callback, so a lead is spread over
    // several callbacks instead of doubling a track's cost in one.
    aheadNow_ += frames;
    // A heavy track came back last callback and is still live: the mix pool's Auto mode on before its load says so.
    if (aheadPoolSlot_ >= 0) {
        if (aheadPoolSlot_ < slotCount_ && slotAt(aheadPoolSlot_).ahead < 0 && slotAt(aheadPoolSlot_).active) mixAutoOnAhead();
        aheadPoolSlot_ = -1;
    }
    aheadCallback_ = frames;
    modulation_->setAheadWanted(modWanted);
    // Play-ahead's copy of the transport-driven modulators keeps a ring's depth (and a few chunks) ahead while on.
    modulation_->setAheadSpan(aheadOn_.load(std::memory_order_relaxed) ? a->depth() + 4 * kBlock : 0);
    aheadLeadBudget_ = std::max(kBlock / 4, frames / 4);
    // Held stages' catch-ups (planAhead) this callback, over every track: one callback's frames (a chunk at least).
    aheadStageCatchUpBudget_ = std::max<int64_t>(frames, kBlock);
    // A slot still previewing (a held preview note, the sample preview) stays live (aheadKeep); the others may go.
    if (!aheadOn_.load(std::memory_order_relaxed) || !playing_ || paused_ || pauseFade_ > 0 || countInLeft_ > 0 || jumpWait_ ||
        chunkProfile_)
        return;
    if (a->threaded()) {
        // Once per engine: the callback's scheduling, for the thread's priority (cheap calls, as the mix pool's).
        if (!aheadCallbackNoted_) {
            aheadCallbackNoted_ = true;
            const tuning::CallbackThread cb = tuning::describeCallbackThread();
            a->noteCallback(cb.tid, cb.policy, cb.priority, cb.nice);
        }
        if (a->busy() > kAheadBusyMost) return;  // the thread has all it can carry
        for (int i = 0; i < PlayAhead::kTracks; ++i)
            if (a->track(i).state.load(std::memory_order_acquire) == AheadTrack::Lead) return;  // one lead at a time
    }
    // Lone tracks (aheadForm): one with its lead a callback (the thread's), or all at once (tests: no thread, no
    // lead); groups at the callback's end (aheadEnd).
    if (routingDirty_ || !a->ready()) return;  // the routing tables are a chunk old, or the rings' pages: next callback
    if (!a->canHandOver(true)) return;  // a producer in its cold sleep: the tracks stay live until it wakes
    aheadForm(false, a->threaded() || aheadLeadForTest_, a->threaded() ? static_cast<int64_t>(kAheadQuietSeconds * sr_) : 0);
    aheadPublishWhy();
}

// Why each slot that may not go ahead stays live (aheadReasons).
void Engine::aheadPublishWhy() noexcept {
    const MixGraph& g = *mixGraph_;
    for (int k = 0; k < liveCount_; ++k) {
        Slot& s = slotAt(live_[k]);
        if (s.ahead < 0 && g.routable[live_[k]]) {
            const uint8_t why = g.aheadWhy[live_[k]];
            s.aheadWhyNot.store(why == kWhyOk ? static_cast<uint8_t>(kWhyStarting) : why, std::memory_order_relaxed);  // live yet
        }
        else if (s.ahead >= 0) s.aheadWhyNot.store(kWhyOk, std::memory_order_relaxed);
    }
}

// The callback's end: a group goes ahead now, with no lead on the callback (its members ran live this callback); the
// thread, napping 1 ms while the transport plays (PlayAhead::hot), renders its first frames before the next callback.
void Engine::aheadEnd() noexcept {
    PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
    if (!a) return;
    aheadCallbacksForTest_.store(aheadCallbacksForTest_.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
    // Also: no group goes to a producer in its cold sleep (PlayAhead::canHandOver); it wakes within a sleep.
    // A count-in or a scheduled start waiting (countInLeft_) keeps them out of it: its start comes with no command.
    const bool on = aheadOn_.load(std::memory_order_relaxed);
    const bool awake = a->canHandOver(playing_ && !paused_ && on, countInLeft_ > 0 && on);
    if (!aheadOn_.load(std::memory_order_relaxed) || !playing_ || paused_ || pauseFade_ > 0 || countInLeft_ > 0 || jumpWait_ ||
        chunkProfile_ ||
        routingDirty_)
        return;
    if ((a->threaded() && a->busy() > kAheadBusyMost) || !a->ready() || !awake) return;
    aheadForm(true, false, a->threaded() ? static_cast<int64_t>(kAheadQuietSeconds * sr_) : 0);
    aheadPublishWhy();
}

// planChunk for an ahead slot: how many frames this chunk can take from its ring (the chunk is cut at the ring's
// end, so the slot comes back live on a chunk boundary), its lead, underruns. False: it is live again (plan it so).
bool Engine::planAhead(Slot& s, int& m) noexcept {
    PlayAhead& a = *ahead_;
    AheadTrack& t = a.track(s.ahead);
    if (t.group) return planAheadGroup(s, t, m);
    s.target = slotTarget(s);
    // A preview aimed at it (a note, or the browser's sample through its effects, which only a live track renders)
    // brings it back fast; anything else drains.
    if (!t.drain.load(std::memory_order_relaxed) && !aheadKeep(s)) {
        const int why = aheadWhy(s);
        aheadRequestDrain(t, why == kAheadPreview, why);
    }
    // An audio track that may play the device input now (armed or monitoring, by a project update): back at once, as
    // live hears it, even past the drain the update's touch started (its ring plays no input).
    if (!t.underrun && s.instrument && s.instrument->liveInput()) aheadRequestDrain(t, true, kAheadProject);
    // Muted (or soloed out, shed, removed) and faded to silence: the live path goes Silent here (its instrument idles,
    // and an unmute starts it afresh and chases), so the track comes back now with what is left unheard.
    if (s.target == 0.0 && s.gain == 0.0 && !(s.sends && s.sends->keys)) t.silentBack = true;
    // Tests (no thread): a drain lets go now; the ring is filled in the track's node (aheadPull), so this chunk
    // will find m + aheadSyncExtra_ frames there unless the producer is stalled.
    const bool sync = !a.threaded();
    // Tests: an offered edit is answered here, before this chunk is planned, so a refusal (the ring ends where the
    // producer stopped) drains now, as a parked edit does, rather than leave the node's fill short of the chunk.
    if (sync && t.offerState.load(std::memory_order_relaxed) == 1 && t.state.load(std::memory_order_relaxed) == AheadTrack::Worker &&
        !a.stallForTest.load(std::memory_order_relaxed)) {
        a.serviceSync(t, m + std::max(0, aheadSyncExtra_));
        aheadOfferBack(t, s.ahead, false);
    }
    if (sync && t.drain.load(std::memory_order_relaxed)) a.serviceSync(t, 0);
    int st = t.state.load(std::memory_order_acquire);
    // A loop change: the producer let go before it took it (the callback owns the clock now), or it found a wrap the
    // change moved: the ring is dropped from here (a 5 ms fade) and the track is live at the playhead.
    if ((st == AheadTrack::Released && !t.loopTaken()) || t.loopConflict.load(std::memory_order_acquire))
        if (!t.underrun) aheadRequestDrain(t, true, kAheadLoop);
    if (st == AheadTrack::Lead && t.drain.load(std::memory_order_relaxed)) {
        if (t.exact.load(std::memory_order_relaxed)) aheadStagesLevel(t);  // its stages reach the instrument's frontier
        t.state.store(AheadTrack::Released, std::memory_order_relaxed);  // the callback was the producer
        st = AheadTrack::Released;
    }
    if (t.staged) aheadAutomationBack(t, st == AheadTrack::Released);  // tables the producer swapped out
    aheadOfferBack(t, s.ahead, st == AheadTrack::Released);  // an edit its producer took or refused
    int64_t fill = t.fill();
    if (sync && st == AheadTrack::Worker && !a.stallForTest.load(std::memory_order_relaxed))
        fill = std::max<int64_t>(fill, std::min<int64_t>(t.size, m + aheadSyncExtra_));
    if (st == AheadTrack::Released) {
        // Dropped, or faded out (an underrun, a full inbox): the rest is never heard, so it is dropped now and the
        // track comes back at the playhead (aheadHandBack lines its notes up), not a ring's depth later.
        if (t.dropped || t.silentBack || (t.underrun && t.fadeLeft == 0)) {
            aheadDiscard(t, t.written.load(std::memory_order_relaxed));
            t.read.store(t.written.load(std::memory_order_relaxed), std::memory_order_relaxed);
            fill = 0;
        }
        // A drop waiting on the thread (aheadDropAll): faded out, it stays silent until its command takes it back,
        // so no live frame plays between the fade and the command.
        if (t.dropCounted && a.threaded() && fill == 0) {
            s.mode = Slot::Mode::Ahead;
            return true;
        }
        if (fill == 0) {
            if (const int64_t wait = aheadPlayOut(t); wait > 0) {
                m = static_cast<int>(std::min<int64_t>(m, wait));  // silent until the playhead reaches its producer
            } else if (aheadHandBack(s, t)) {
                return false;
            }
        } else {
            m = static_cast<int>(std::min<int64_t>(m, fill));  // the handover lands on a chunk boundary
        }
    } else if (st == AheadTrack::Lead) {
        // The callback renders the lead itself: this chunk's frames, and more while short of the lead, within the
        // callback's lead budget (aheadBegin).
        // The lead grows by at most a chunk at a time, and by no more than the callback's budget in all.
        const int64_t grow = std::min<int64_t>(aheadLeadBudget_, kBlock);
        const int64_t want = m + std::min<int64_t>(aheadLeadFrames_, fill + grow);
        aheadLeadBudget_ -= grow;
        while (fill < want) {
            const int n = aheadRender(this, t, static_cast<int>(std::min<int64_t>(kBlock, want - fill)));
            if (n <= 0) break;
            fill = t.fill();  // what the callback may play (a staged track's stages may trail what it rendered)
        }
        if (fill < m) m = static_cast<int>(std::max<int64_t>(1, fill));  // [Assumption] a full ring never starts short
        if (fill - m >= aheadLeadFrames_) t.state.store(AheadTrack::Worker, std::memory_order_release);
    } else if (!t.underrun) {
        // Short of this chunk plus a fade's worth (a test's ring holds only what it was filled past the chunk).
        int64_t fadeFrames = std::max<int64_t>(1, std::llround(kAheadFadeSeconds * sr_));
        if (!a.threaded()) fadeFrames = std::min<int64_t>(fadeFrames, std::max(0, aheadSyncExtra_));
        if (fill >= t.size / 4) t.grown = true;
        // A stage held near the playhead (the app works on a device) whose stages the thread has not run far enough (a
        // thread kept off the CPU for longer than the hold's ~40 ms: a phone's time-shared thread behind its UI): the
        // callback runs them itself on the instrument's frames the ring holds (the instrument stays at the ring's
        // depth), rather than underrun. Never at once with the thread (`producing`: taken here only when the thread
        // is between chunks, and nothing asks the thread to wait), never waiting for it, no further than the hold's
        // limit, and about one callback's frames per callback (per track, and over all tracks: aheadStageCatchUpBudget_):
        // the playhead's pace, so a thread kept off the CPU costs the callback the held stages' share of the track and
        // no more, however far behind it left them; what is left carries on at the next callback.
        const bool heldClose = t.staged && t.limitStage.load(std::memory_order_relaxed) <= t.stages;
        bool missed = false;  // the thread inside one of the track's chunks when the callback needed to run its stages
        if (a.threaded() && heldClose && !t.drain.load(std::memory_order_relaxed)) {
            const int64_t lim = t.limitFrames.load(std::memory_order_relaxed);
            // The thread's longest recent chunk, at most a chunk's own audio time: a chunk that took longer was the
            // thread preempted inside it (no track that keeps a ring renders slower than real time), and taken whole
            // it would put `low` near the limit, the callback running the held stages every callback.
            const double chunkFrames = std::min<double>(
                kBlock, static_cast<double>(t.chunkNsMost.load(std::memory_order_relaxed)) * 1e-9 * sr_);
            const int64_t margin = std::max<int64_t>(fadeFrames, static_cast<int64_t>(2.0 * chunkFrames) + 1);
            // What is left of this callback (at its first chunk all of it), and at its last chunk the next callback
            // too, unless the thread runs on another core (planAheadGroup's cover): the thread may be in a chunk at
            // the next look. Under the limit by a callback and a chunk (the producer runs the stages no further).
            const int64_t left = std::max<int64_t>(m, aheadCallbackLeft_);
            const int64_t cover = left <= m && !aheadCoresApart_ ? m + std::max<int64_t>(aheadCallback_, m) : left;
            const int64_t low = std::max<int64_t>(m + fadeFrames, std::min<int64_t>(cover + margin, lim - std::max<int64_t>(m, aheadCallback_) - kBlock));
            const int64_t high = std::min<int64_t>(lim, low + std::max<int64_t>(m, kBlock));
            if (fill < low && t.headFill() > fill) {
                // This callback's share: a callback's frames (a chunk at least), less what the one before ran over it
                // (a catch-up runs whole chunks), so a held stage left behind is kept at the playhead's pace.
                if (t.stageCatchSeen != aheadNow_) {
                    const int64_t over = t.stageCatchSeen == aheadNow_ - aheadCallback_ ? std::min<int64_t>(t.stageCatchLeft, 0) : 0;
                    t.stageCatchLeft = over + std::max<int64_t>(aheadCallback_, kBlock);
                    t.stageCatchSeen = aheadNow_;
                }
                const int64_t room = std::min(t.stageCatchLeft, aheadStageCatchUpBudget_);
                int idle = 0;
                if (room <= 0) {
                    // (spent this callback: the next one carries on)
                } else if (t.producing.compare_exchange_strong(idle, 2, std::memory_order_acq_rel)) {
                    const int64_t was = fill;
                    aheadCatchUpStages(t, t.read.load(std::memory_order_relaxed) + std::min(high, fill + room));
                    fill = t.fill();
                    t.producing.store(0, std::memory_order_release);
                    const int64_t did = fill - was;
                    t.stageCatchLeft -= did;
                    aheadStageCatchUpBudget_ -= did;
                    if (did > 0) {
                        aheadStageCatchUps_.fetch_add(1, std::memory_order_relaxed);
                        aheadStageCatchUpFrames_.fetch_add(static_cast<uint64_t>(did), std::memory_order_relaxed);
                        // Callbacks in a row that caught up: a second of them is a thread that no longer keeps up (not a
                        // moment off the CPU): the speed ratio is doubted, and its cost when it goes back is the
                        // starved reading (aheadKeepThreadShare), so the next fit sees it. (Only callbacks that ran
                        // stages count: one the thread was in a chunk at, or that needed none, breaks the row.)
                        if (t.stageCatchAt != aheadNow_) {
                            t.stageCatchRun = t.stageCatchAt == aheadNow_ - aheadCallback_ ? t.stageCatchRun + aheadCallback_ : aheadCallback_;
                            if (t.stageCatchRun >= static_cast<int64_t>(sr_)) {
                                t.starvedBack = true;
                                aheadSpeedDoubt();
                                t.stageCatchRun = 0;
                            }
                            t.stageCatchAt = aheadNow_;
                        }
                    }
                } else {
                    missed = true;
                }
            }
        }
        if (fill < m + fadeFrames) {
            // An underrun: the producer fell behind. What is left fades out, and the track plays live from then on.
            aheadUnderruns_.fetch_add(1, std::memory_order_relaxed);
            if (missed) aheadStageCatchUpMisses_.fetch_add(1, std::memory_order_relaxed);
            // Before its ring first grew to a quarter of its depth (a 20 ms start on a slow core) the first underrun is
            // no strike; a second such one within 10 s is (a core that misses every start would drop out every second).
            // A stage held near the playhead (the app works on a device) is no strike either: the first in a hold
            // keeps the track live for a second (the start's ban), then it goes ahead again, the hold or not, its held
            // stages given twice the slack (aheadStageWiden, until the hold and its 3 s end) so a thread kept off the
            // CPU as long again is covered. A second in the same hold is a thread that stays starved: the track stays
            // live until the hold and its 3 s end (aheadStageMiss), rather than go ahead and fade out every second or two.
            const bool startMiss = !t.grown;
            const bool again = startMiss && s.aheadStartMissAt >= 0 &&
                               aheadNow_ - s.aheadStartMissAt < static_cast<int64_t>(kAheadStartAgainSeconds * sr_);
            if (startMiss && !heldClose) s.aheadStartMissAt = aheadNow_;
            if (heldClose) {
                if (s.aheadStageWiden > 0) s.aheadStageMiss = true;
                else s.aheadBanLeft = std::max<int64_t>(s.aheadBanLeft, static_cast<int64_t>(kAheadStartBanSeconds * sr_));
                s.aheadStageWiden = 1;
                t.starvedBack = true;
            } else if (!startMiss || again) {
                // Live for a while (30 s, then 60 s), for good after the third (until the slot is installed again).
                ++s.aheadStrikes;
                s.aheadBanLeft = s.aheadStrikes >= 3 ? INT64_MAX : static_cast<int64_t>(kAheadBanSeconds * s.aheadStrikes * sr_);
            } else {
                s.aheadBanLeft = std::max<int64_t>(s.aheadBanLeft, static_cast<int64_t>(kAheadStartBanSeconds * sr_));
            }
            aheadRequestDrain(t, true, kAheadUnderrun);
        }
    }
    s.mode = Slot::Mode::Ahead;
    return true;
}

// The track node's pre-fader half for an ahead slot: its ring's frames (faded out by an underrun, silence after it or a
// drop) into insL/insR, and the last frame's place in its layer's loop for the progress meter.
void Engine::aheadPull(Slot& s, int m, int64_t& n0Last, double& layerLen) noexcept {
    AheadTrack& t = ahead_->track(s.ahead);
    if (t.group) {
        aheadPullMember(s, m, n0Last, layerLen);
        return;
    }
    if (!ahead_->threaded() && t.state.load(std::memory_order_relaxed) == AheadTrack::Worker)
        ahead_->serviceSync(t, m + aheadSyncExtra_);  // tests: the producer's work, here in the node (as live)
    const int64_t fill = t.fill();
    const int take = static_cast<int>(std::min<int64_t>(m, fill));
    n0Last = t.lastN0 + m;
    layerLen = t.lastLayerLen;
    if (take > 0) {
        t.pop(t.dropped ? nullptr : s.insL, s.insR, take, n0Last, layerLen);
        t.keepUpTo(t.read.load(std::memory_order_relaxed));  // its history slides on
        if (take < m) n0Last += m - take;
        t.lastN0 = n0Last;
        t.lastLayerLen = layerLen;
    } else {
        t.lastN0 = n0Last;
    }
    const int heard = t.dropped ? 0 : take;
    if (t.xfadeLeft > 0) {  // a jump into its history while heard: what played on before fades out under it
        for (int i = 0; i < heard && t.xfadeLeft > 0; ++i, --t.xfadeLeft, ++t.xfadeFrom) {
            const float w = static_cast<float>(t.xfadeLeft) / static_cast<float>(t.xfadeLen + 1);
            const int64_t at = t.xfadeFrom % t.cap;
            s.insL[i] = s.insL[i] * (1.0f - w) + t.l[at] * w;
            s.insR[i] = s.insR[i] * (1.0f - w) + t.r[at] * w;
        }
        if (heard == 0) t.xfadeLeft = 0;
    }
    int audible = heard;
    if (t.underrun) {
        int i = 0;
        for (; i < heard && t.fadeLeft > 0; ++i, --t.fadeLeft) {
            const float w = static_cast<float>(t.fadeLeft) / static_cast<float>(t.fadeLen + 1);
            s.insL[i] *= w;
            s.insR[i] *= w;
        }
        audible = i;
        if (take > i) aheadDiscarded_.fetch_add(static_cast<uint64_t>(take - i), std::memory_order_relaxed);
        std::fill(s.insL + i, s.insL + m, 0.0f);
        std::fill(s.insR + i, s.insR + m, 0.0f);
    } else if (heard < m) {
        std::fill(s.insL + heard, s.insL + m, 0.0f);
        std::fill(s.insR + heard, s.insR + m, 0.0f);
        if (take > heard) aheadDiscarded_.fetch_add(static_cast<uint64_t>(take - heard), std::memory_order_relaxed);
    }
    t.unheard = audible > 0 ? m - audible : t.unheard + m;
    t.pos += m;
}

// ---------- groups of routed tracks (engine_ahead_group.cpp forms and renders them) ----------

// planChunk for a group, once a chunk (its first member in the live list plans them all): planAhead's rules for the
// group as one track (drains, the lead, underruns, the hand-back at the rings' end), every member Ahead or every
// member live again. False: this member (and every other) is live again this chunk.
bool Engine::planAheadGroup(Slot& s, AheadTrack& t, int& m) noexcept {
    if (t.plannedChunk == chunkId_) {  // planned with the group's first member
        s.target = slotTarget(s);
        s.mode = Slot::Mode::Ahead;
        return true;
    }
    t.plannedChunk = chunkId_;
    t.plannedAhead = true;
    PlayAhead& a = *ahead_;
    if (!t.drain.load(std::memory_order_relaxed) || !t.underrun) {
        bool fast = false;
        const int why = aheadGroupCheck(t, fast);
        // A change heard at once live (a mute, a new input) is heard at once here: the fast way back.
        if (why >= 0 && (fast || !t.drain.load(std::memory_order_relaxed))) aheadRequestDrain(t, fast, why);
    }
    // Members a fader move split off (aheadGroupSplit), their rings faded out: live from this chunk (this one too, if
    // it is one: planned live below, as any slot).
    // While the group drains too (its rings playing out): one that waited for the drain's end would stay silent until it.
    bool left = false;
    if (!t.underrun) left = aheadGroupDetach(t, s);
    else t.detachWants.store(false, std::memory_order_release);  // all of it comes back: nothing to wait for
    const bool sync = !a.threaded();
    if (sync && t.drain.load(std::memory_order_relaxed)) a.serviceSync(t, 0);
    int st = t.state.load(std::memory_order_acquire);
    if ((st == AheadTrack::Released && !t.loopTaken()) || t.loopConflict.load(std::memory_order_acquire))
        if (!t.underrun) aheadRequestDrain(t, true, kAheadLoop);
    if (st == AheadTrack::Lead && t.drain.load(std::memory_order_relaxed)) {
        t.state.store(AheadTrack::Released, std::memory_order_relaxed);  // the callback was the producer
        st = AheadTrack::Released;
    }
    // Tests (no thread): the producer's work, here (a single track's is in its node; a group's members read one ring).
    if (sync && st == AheadTrack::Worker && !a.stallForTest.load(std::memory_order_relaxed))
        a.serviceSync(t, m + std::max(0, aheadSyncExtra_));
    if (t.staged)  // automation tables the producer swapped out
        for (int k = 0; k < t.members; ++k)
            if (!aheadPlan(*t.member[k]).live) aheadAutomationBack(*t.member[k], st == AheadTrack::Released);
    int64_t fill = t.fill();
    if (st == AheadTrack::Released) {
        if (t.dropped || (t.underrun && t.fadeLeft == 0)) {
            aheadDiscard(t, t.written.load(std::memory_order_relaxed));
            t.read.store(t.written.load(std::memory_order_relaxed), std::memory_order_relaxed);
            for (int k = 0; k < t.members; ++k) {
                AheadTrack& e = *t.member[k];
                e.metaRead.store(std::max<int64_t>(0, e.metaWritten.load(std::memory_order_relaxed) - 1), std::memory_order_relaxed);
            }
            fill = 0;
        }
        if (!(t.dropCounted && a.threaded() && fill == 0)) {
            if (fill == 0) {
                if (const int64_t wait = aheadPlayOut(t); wait > 0) {
                    m = static_cast<int>(std::min<int64_t>(m, wait));  // silent until the playhead reaches its producer
                } else if (aheadHandBackGroup(t)) {
                    t.plannedAhead = false;
                    return false;
                }
            } else {
                m = static_cast<int>(std::min<int64_t>(m, fill));  // the handover lands on a chunk boundary
            }
        }
    } else if (!t.underrun) {
        // No lead on the callback: the thread rendered the first frames after the callback the group formed in. Until
        // the ring first holds a quarter of its depth a chunk's frames are enough (no fade's margin yet).
        int64_t fadeFrames = std::max<int64_t>(1, std::llround(kAheadFadeSeconds * sr_));
        if (!a.threaded()) fadeFrames = std::min<int64_t>(fadeFrames, std::max(0, aheadSyncExtra_));
        if (fill >= t.size / 4 && !t.grown) {
            t.grown = true;
            t.behind = 0;  // its start's catch-ups do not count once it has grown
        }
        // Short of this chunk and 5 ms (`low`): the thread has not caught up (starting on a short buffer, or behind:
        // a slow or busy core, a coarse nap). The callback renders the shortfall itself, up to twice that (`high`),
        // never at once with the thread (`producing`), rather than play a gap, at any speed. It never waits for the
        // thread: under `low` it asks the thread to start no chunk (`callbackWants`); a chunk the thread is in then
        // lands before the next (the 5 ms margin), and only a ring that lacks this very chunk while the thread is in
        // one (a thread that rendered almost nothing since the group formed) comes back the fast way (as an
        // underrun, below; the miss counted). A group whose thread falls
        // behind after its ring grew is brought back (its rings play out, with the callback rendering what they
        // lack): it is taken as too big, as an underrun would be.
        // What the ring must hold before the thread's chunk in flight can land: this callback (the thread may not run
        // while it does: one core) and a margin of 5 ms or twice the thread's longest recent chunk (a slow core or
        // build), at most half the ring.
        int64_t low = m + fadeFrames;
        if (a.threaded()) {
            const double chunkFrames = static_cast<double>(t.chunkNsMost.load(std::memory_order_relaxed)) * 1e-9 * sr_;
            const int64_t margin = std::max<int64_t>(fadeFrames, static_cast<int64_t>(2.0 * chunkFrames) + 1);
            // What is left of this callback (at its first chunk all of it; a full callback at every chunk had the
            // callback render a second callback's worth at each, 2.2 callbacks of the group on a group's start), and
            // at its last chunk the next callback too: a chunk the thread starts after this callback may be preempted
            // by the next one (one core), so the ring must carry it whole by itself. Not where the thread is known to
            // run on another core (aheadCoresApart_: a phone's big cores beside its little-core callback).
            const int64_t left = std::max<int64_t>(m, aheadCallbackLeft_);
            const int64_t cover = left <= m && !aheadCoresApart_ ? m + std::max<int64_t>(aheadCallback_, m) : left;
            low = std::min<int64_t>(t.size / 2, cover + margin);
        }
        int64_t high = low + std::max<int64_t>(m, kBlock);
        // A member's device held close: the thread stops at the limit (aheadRenderGroup), so `low` and the catch-up's
        // `high` stay under it (else a slow thread's margin would put them above, and the callback render the group
        // every callback of the hold), and edits land within it.
        const bool heldClose = t.staged && t.limitStage.load(std::memory_order_relaxed) == 0;
        if (heldClose) {
            const int64_t lim = t.limitFrames.load(std::memory_order_relaxed);
            // (the ring falls by up to a callback within it, the thread idle meanwhile: under the limit by that and a chunk)
            low = std::max<int64_t>(m, std::min<int64_t>(low, lim - std::max<int64_t>(m, aheadCallback_) - kBlock));
            high = low + std::max<int64_t>(m, kBlock);
        }
        if (a.threaded()) {
            t.callbackWants.store(fill < low, std::memory_order_release);
        }
        if (a.threaded() && fill < low) {
            int idle = 0;
            const bool mine = t.producing.compare_exchange_strong(idle, 2, std::memory_order_acq_rel);
            // The thread in a chunk and the ring lacking this one: the fast way back below (as an underrun), counted.
            if (!mine && fill < m) {
                aheadCatchUpMisses_.fetch_add(1, std::memory_order_relaxed);
                aheadSpeedDoubt();
            }
            if (mine) {
                const int64_t want = std::min<int64_t>(t.size, high);
                // Never into pages the thread has not written yet (a thread starved that long: the group comes back
                // the underrun's way below rather than fault a page in here).
                while (fill < want && t.chunkTouched(t.head.load(std::memory_order_relaxed))) {
                    const int n = aheadRenderGroup(t, static_cast<int>(std::min<int64_t>(kBlock, want - fill)));
                    if (n <= 0) break;
                    aheadCatchUpFrames_.fetch_add(static_cast<uint64_t>(n), std::memory_order_relaxed);
                    fill = t.fill();
                }
                t.producing.store(0, std::memory_order_release);
                t.callbackWants.store(fill < low, std::memory_order_release);  // caught up: the thread may go on
                aheadCatchUps_.fetch_add(1, std::memory_order_relaxed);
                // Eight such chunks once its ring grew (before, the thread may still be starting).
                // (Not counted while held close: its short ring is the hold's, not the group's cost.)
                if (t.grown && !heldClose && ++t.behind >= 8 && !t.drain.load(std::memory_order_relaxed)) {
                    aheadGroupCap_ = std::max(0.02, std::min(aheadGroupCap_, t.groupLoad * aheadSpeedRatio_.load(std::memory_order_relaxed)) * 0.5);
                    for (int k = 0; k < t.members; ++k) {
                        Slot& u = slotAt(t.member[k]->slot);
                        u.aheadBanLeft = std::max<int64_t>(u.aheadBanLeft, static_cast<int64_t>(kAheadStartBanSeconds * sr_));
                    }
                    aheadRequestDrain(t, false, kAheadUnderrun);
                }
            }
        }
        if (!t.grown) fadeFrames = 0;
        // Threaded, the callback renders what the ring lacks whenever it can: only a chunk it could not cover (the
        // thread in a chunk) is an underrun; short of the fade's margin only, the thread's chunk lands before the next.
        if (a.threaded()) fadeFrames = 0;
        if (fill < m + fadeFrames) {
            aheadUnderruns_.fetch_add(1, std::memory_order_relaxed);
            aheadSpeedDoubt();  // it may have been let in too big
            // The group's size is taken as the cause (one thread renders all its members): the next group may cost
            // half as much (back at Play), and its members wait a second, with no strike against any of them; once
            // split, a track that underruns alone takes its strikes. With a member's device held close (a short ring)
            // the group stays live until that ends instead (aheadStageMiss), its cost not taken as the cause.
            const bool heldClose = t.staged && t.limitStage.load(std::memory_order_relaxed) == 0;
            if (!heldClose) aheadGroupCap_ = std::max(0.02, std::min(aheadGroupCap_, t.groupLoad * aheadSpeedRatio_.load(std::memory_order_relaxed)) * 0.5);
            for (int k = 0; k < t.members; ++k) {
                Slot& u = slotAt(t.member[k]->slot);
                if (heldClose) u.aheadStageMiss = u.aheadStageLimit < (1 << 30) || u.aheadStageMiss;
                else u.aheadBanLeft = std::max<int64_t>(u.aheadBanLeft, static_cast<int64_t>(kAheadStartBanSeconds * sr_));
            }
            aheadRequestDrain(t, true, kAheadUnderrun);
        }
    }
    for (int k = 0; k < t.members; ++k) {
        if (aheadPlan(*t.member[k]).live) continue;
        Slot& u = slotAt(t.member[k]->slot);
        u.target = slotTarget(u);
        u.mode = Slot::Mode::Ahead;
    }
    return !left;
}

// processChunk, once the chunk's length is known and before the graph runs: the frames each group member's node takes
// from its ring this chunk, and the underrun fade they start from (the nodes may run at once on the mix pool, so they
// only read the group's state; aheadPostGraph moves it on).
void Engine::aheadPreGraph(int m) noexcept {
    if (aheadGroups_ == 0) return;
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = ahead_->track(i);
        if (!t.group || t.plannedChunk != chunkId_ || !t.plannedAhead) continue;
        t.take = std::min<int64_t>(m, t.fill());
        t.fadeStart = t.fadeLeft;
        t.xfadeStart = t.xfadeLeft;
        for (int k = 0; k < t.members; ++k) {  // a member leaving alone (aheadGroupSplit): its own fade out
            AheadMember& p = aheadPlan(*t.member[k]);
            p.fadeStart = p.leaving && !p.silent && !p.cut ? p.fadeLeft : -1;
        }
    }
}

// After the graph: each group's rings move on by what its members took (the leader's read count, each member's meta),
// and its underrun fade by what was heard.
void Engine::aheadPostGraph(int m) noexcept {
    if (aheadGroups_ == 0) return;
    for (int i = 0; i < PlayAhead::kTracks; ++i) {
        AheadTrack& t = ahead_->track(i);
        if (!t.group || t.plannedChunk != chunkId_ - 1 || !t.plannedAhead) continue;
        const int64_t take = t.take;
        const int64_t heard = t.dropped ? 0 : take;
        if (t.xfadeLeft > 0) {
            const int faded = static_cast<int>(std::min<int64_t>(heard, t.xfadeLeft));
            t.xfadeLeft = heard == 0 ? 0 : t.xfadeLeft - faded;
            t.xfadeFrom += faded;
        }
        int64_t audible = heard;
        if (t.underrun) {
            const int faded = static_cast<int>(std::min<int64_t>(heard, t.fadeLeft));
            t.fadeLeft -= faded;
            audible = faded;
            if (take > faded) aheadDiscarded_.fetch_add(static_cast<uint64_t>(take - faded), std::memory_order_relaxed);
        } else if (take > heard) {
            aheadDiscarded_.fetch_add(static_cast<uint64_t>(take - heard), std::memory_order_relaxed);
        }
        for (int k = 0; k < t.members; ++k)
            if (AheadMember& p = aheadPlan(*t.member[k]); p.fadeStart >= 0)
                p.fadeLeft -= static_cast<int>(std::min<int64_t>(heard, p.fadeLeft));
        if (take > 0) {
            const int64_t rd = t.read.load(std::memory_order_relaxed);
            for (int k = 0; k < t.members; ++k) {
                AheadTrack& e = *t.member[k];
                if (aheadPlan(e).live) continue;  // (its ring is no longer written)
                int64_t n0 = 0;
                double len = 1;
                e.metaRead.store(e.peekMeta(rd + take - 1, n0, len), std::memory_order_release);
            }
            t.read.store(rd + take, std::memory_order_release);
            for (int k = 0; k < t.members; ++k)
                if (!aheadPlan(*t.member[k]).live) t.member[k]->keepUpTo(rd + take);
        }
        t.unheard = audible > 0 ? m - audible : t.unheard + m;
        t.pos += m;
        t.take = 0;
    }
}

// A group member's node (a track's or a bus's): its ring's frames for this chunk into insL/insR (faded out by an
// underrun, silence after it or a drop), and the last frame's place in its layer's loop. Reads only: the nodes of
// one group may run at once.
void Engine::aheadPullMember(Slot& s, int m, int64_t& n0Last, double& layerLen) noexcept {
    const AheadTrack& t = ahead_->track(s.ahead);
    AheadTrack& e = *t.member[s.aheadMember];
    const int64_t take = t.take;
    const int64_t rd = t.read.load(std::memory_order_relaxed);
    n0Last = e.lastN0 + m;
    layerLen = e.lastLayerLen;
    if (take > 0) {
        if (!t.dropped)
            for (int64_t i = 0; i < take; ++i) {
                const int64_t at = (rd + i) % e.cap;
                s.insL[i] = e.l[at];
                s.insR[i] = e.r[at];
            }
        e.peekMeta(rd + take - 1, n0Last, layerLen);
        if (take < m) n0Last += m - take;
    }
    e.lastN0 = n0Last;
    e.lastLayerLen = layerLen;
    const int heard = t.dropped ? 0 : static_cast<int>(take);
    for (int j = 0, left = t.xfadeStart; j < heard && left > 0; ++j, --left) {  // a jump into its history (aheadPull)
        const float w = static_cast<float>(left) / static_cast<float>(t.xfadeLen + 1);
        const int64_t at = (t.xfadeFrom + j) % e.cap;
        s.insL[j] = s.insL[j] * (1.0f - w) + e.l[at] * w;
        s.insR[j] = s.insR[j] * (1.0f - w) + e.r[at] * w;
    }
    int i = 0;
    if (t.underrun)
        for (int left = t.fadeStart; i < heard && left > 0; ++i, --left) {
            const float w = static_cast<float>(left) / static_cast<float>(t.fadeLen + 1);
            s.insL[i] *= w;
            s.insR[i] *= w;
        }
    else
        i = heard;
    if (const AheadMember& p = aheadPlan(e); p.fadeStart >= 0) {  // leaving alone: its own fade out, then silence
        int j = 0;
        for (int left = p.fadeStart; j < i && left > 0; ++j, --left) {
            const float w = static_cast<float>(left) / static_cast<float>(p.fadeLen + 1);
            s.insL[j] *= w;
            s.insR[j] *= w;
        }
        i = j;
    }
    std::fill(s.insL + i, s.insL + m, 0.0f);
    std::fill(s.insR + i, s.insR + m, 0.0f);
}

// The rings have played out and the producer let go: every member is live from this frame, as a single track comes
// back (aheadHandBack), its parked commands then run in order.
bool Engine::aheadHandBackGroup(AheadTrack& t) noexcept {
    const size_t base = static_cast<size_t>(t.index) * kAheadInbox;
    size_t need = 2 * static_cast<size_t>(t.members);  // the members' automation tables (aheadAutomationBack)
    for (int k = 0; k < t.parked; ++k) need += retirementNeed(aheadInbox_[base + static_cast<size_t>(k)]);
    if (!canRetire(need)) return false;
    if (t.staged)
        for (int k = 0; k < t.members; ++k)
            if (!aheadPlan(*t.member[k]).live && !aheadAutomationBack(*t.member[k], true)) return false;
    const int64_t written = t.written.load(std::memory_order_acquire);
    const bool stopBack = t.stopBack;
    const bool stopExact = stopBack && t.pos == written;  // (aheadHandBack)
    const bool aligned = stopBack || t.pos == written;
    const bool fade = !stopBack && (t.underrun || !aligned);
    const bool forget = !aligned && aheadRanAhead(t) > 0;  // what its members hold would be heard twice
    const int n = t.members;
    int slots[AheadTrack::kMembers];
    bool wasLive[AheadTrack::kMembers] = {};
    int back = 0;  // members coming back now (one split off is live already: aheadGroupDetach)
    double liveSum = 0;  // the members' live costs now: each takes its share of the group's thread cost by them
    for (int k = 0; k < n; ++k) liveSum += slotAt(t.member[k]->slot).aheadCost;
    for (int k = 0; k < n; ++k) {
        AheadTrack& e = *t.member[k];
        Slot& s = slotAt(e.slot);
        slots[k] = e.slot;
        wasLive[k] = aheadPlan(e).live;
        if (AheadMember& p = aheadPlan(e); p.live) {
            p.live = false;
            s.aheadRejoinNeed = 0;  // nothing ahead left to rejoin
            e.slot = -1;
            e.slotRef = nullptr;
            e.state.store(AheadTrack::Free, std::memory_order_release);
            continue;
        }
        ++back;
        // Split off but still fading (or faded) out: back from silence, so in over 5 ms whatever the hand-back.
        const bool faded = aheadPlan(e).leaving && aheadPlan(e).fadeStart >= 0;
        aheadKeepThreadShare(t, s, liveSum > 0 ? s.aheadCost / liveSum : 1.0 / n);
        s.aheadOwned.store(false, std::memory_order_seq_cst);
        s.aheadStaged.store(false, std::memory_order_seq_cst);
        s.ahead = -1;
        s.aheadMember = 0;
        s.mode = s.bus ? Slot::Mode::Bus : Slot::Mode::Play;
        if (forget) aheadForgetAhead(s);
        if (!s.bus) {
            if (!aligned) s.epoch = -1;  // planTrack starts the pass over at the playhead: held notes go, the rest chased
            if (fade) s.aheadFadeLen = s.aheadFadeIn = std::max(1, static_cast<int>(std::llround(kAheadFadeSeconds * sr_)));
        }
        if (faded) s.aheadFadeLen = s.aheadFadeIn = std::max(1, static_cast<int>(std::llround(kAheadFadeSeconds * sr_)));
        if (k > 0) {
            e.slot = -1;
            e.slotRef = nullptr;
            e.state.store(AheadTrack::Free, std::memory_order_release);
        }
    }
    const int parked = t.parked;
    t.parked = 0;
    t.slot = -1;
    t.slotRef = nullptr;
    t.members = 1;
    t.group = false;
    t.plannedAhead = false;
    t.state.store(AheadTrack::Free, std::memory_order_release);
    aheadTracks_.fetch_sub(back, std::memory_order_relaxed);
    aheadHandBacks_.fetch_add(static_cast<uint64_t>(back), std::memory_order_relaxed);
    --aheadGroups_;
    if (t.heavyBack) aheadPoolSlot_ = slots[0];
    t.heavyBack = false;
    for (int k = 0; k < parked; ++k) {
        Cmd& c = aheadInbox_[base + static_cast<size_t>(k)];
        applyCommand(c);
        c = Cmd{};
    }
    routingDirty_ = true;
    updateSolo();
    if (stopBack && !playing_) {
        for (int k = 0; k < n; ++k) {  // as endPlayback did for the live tracks; the tails come in as the rings went out
            if (wasLive[k]) continue;  // (one split off was one of them)
            Slot& s = slotAt(slots[k]);
            endSlotPlayback(s);
            if (!stopExact && !silentEnd_)
                s.aheadFadeLen = s.aheadFadeIn = std::max(1, static_cast<int>(std::llround(kAheadFadeSeconds * sr_)));
        }
    }
    return true;
}

int Engine::aheadColdForTest() const noexcept {
    const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
    return a ? a->coldForTest() : 0;
}

}  // namespace caw

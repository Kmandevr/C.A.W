// Mixer set-up: the mix pool's start and stop, the test hooks, and the Engine's constructors and destructor.
#include "engine_impl.h"

namespace caw {

namespace {

// Retirements the retired queue has no room for wait in the pending list: 2 * (maxLayers() + 1) entries
// plus this slack (256 at 64 layers), so every slot can hand back a chain and its fading one at once.
constexpr int kPendingSlack = 126;
// Grows above this many layers are not considered (node counts stay far inside uint32_t).
constexpr int kLayerCeiling = 1 << 20;

std::atomic<int> gTestMixThreads{-1};  // tests: every new Engine's pool (setMixThreadsForTest)
// The little-core offload's test hook (setMixOffloadForTest: caw_tests --mix-offload 1, never the app): every
// Engine made while it is set offloads every other callback on Always (Engine::offloadFlip_).
std::atomic<bool> gTestMixOffload{false};

}  // namespace

uint32_t Engine::mixGraphNodesRun() const noexcept { return mixGraph_->executor.runCount(); }

bool Engine::mixLayerSerialForTest(const std::string& layerId) const {
    const auto it = layers_.find(layerId);
    if (it == layers_.end() || it->second.slot < 0) return false;
    return mixGraph_->executor.nodeSerial(mixGraph_->trackNode(it->second.slot)) ||
           mixGraph_->executor.nodeSerial(mixGraph_->busNode(it->second.slot));
}

uint32_t Engine::mixParallelLevelsForTest() const noexcept { return mixGraph_->executor.parallelLevelsRun(); }

bool Engine::startMixPool(uint32_t workers) { return startMixPool(workers, false); }

bool Engine::startMixPool(uint32_t workers, bool live) {
    if (!pool_) pool_ = std::make_unique<MixPool>();
    const bool ok = pool_->start(workers, live ? MixPool::Kind::Live : MixPool::Kind::Offline);
    mixActive_ = pool_->workers();
    pool_->setActive(mixActive_);
    return ok;
}

uint32_t Engine::mixActiveWorkers() const noexcept { return pool_ ? pool_->active() : 0; }

bool Engine::hintOn() const noexcept { return pool_ && pool_->hintActive(); }

void Engine::setCallbackMmcss(bool mmcss) noexcept {
    if (pool_) pool_->setCallbackMmcss(mmcss);
}

std::string Engine::audioThreadsJson() const {
    const tuning::Topology& t = tuning::topology();
    const int cpu = pool_ ? pool_->callbackCpu() : -1;
    const tuning::CoreClock clock = tuning::coreClock(cpu);
    const uint32_t tuned = pool_ ? pool_->workerTuning() : 0;
    const uint32_t cbTuned = pool_ ? pool_->callbackTuning() : 0;
    auto flags = [](uint32_t bits) {
        std::string f = "[";
        const std::pair<uint32_t, const char*> names[] = {
            {tuning::kAppliedPriority, "priority"}, {tuning::kAppliedRealtime, "realtime"},
            {tuning::kAppliedAffinity, "fast_cores"}, {tuning::kAppliedMmcss, "mmcss"},
            {tuning::kAppliedNoThrottle, "no_power_throttling"}};
        for (const auto& [bit, name] : names)
            if (bits & bit) f += std::string(f.size() > 1 ? "," : "") + "\"" + name + "\"";
        return f + "]";
    };
    std::string j = "{\"callback_cpu\":" + std::to_string(cpu);
    j += ",\"core_kind\":\"" + std::string(tuning::coreKindName(tuning::coreKind(cpu))) + "\"";
    j += ",\"clock_khz\":" + std::to_string(clock.currentKHz) + ",\"max_khz\":" + std::to_string(clock.maxKHz);
    j += ",\"hint\":" + std::string(pool_ && pool_->hintActive() ? "true" : "false");
    j += ",\"hint_state\":\"" + std::string(tuning::hintStateName(pool_ ? pool_->hintState() : tuning::HintState::None)) + "\"";
    {
        const tuning::HintDiagnostics d = pool_ ? pool_->hintDiagnostics() : tuning::hintDiagnostics(nullptr);
        j += ",\"hint_diag\":{\"sdk\":" + std::to_string(d.sdk) + ",\"is_feature_supported_call\":" +
             (d.featureCall ? "true" : "false") + ",\"is_feature_supported\":" + std::to_string(d.feature) +
             ",\"preferred_rate_ns\":" + std::to_string(d.preferredRateNs) + "}";
    }
    j += ",\"mmcss\":" + std::string(pool_ && pool_->callbackMmcss() ? "true" : "false");
    // The callback's scheduling policy (POSIX SCHED_*: 0 time-sharing, 1 FIFO, 2 RR) and nice, as it last described
    // itself: a shared or Bluetooth AAudio stream's is time-sharing, a low-latency (MMAP) one's FIFO (#234).
    j += ",\"callback_policy\":" + std::to_string(pool_ ? pool_->callbackPolicy() : 0) +
         ",\"callback_nice\":" + std::to_string(pool_ ? pool_->callbackNice() : 0);
    j += ",\"callback_tuning\":" + flags(cbTuned) + ",\"worker_tuning\":" + flags(tuned);
    j += ",\"workers\":" + std::to_string(mixWorkers()) + ",\"active_workers\":" + std::to_string(mixActiveWorkers());
    // The pool in use now (Auto's choice, or Always) and the callbacks so far that ran a level on it.
    j += ",\"mix_on\":" + std::string(mixOn_.load(std::memory_order_relaxed) ? "true" : "false") +
         ",\"mix_pooled_callbacks\":" + std::to_string(mixPooledCallbacks());
    // The utilization clamp (thread_tuning.h; Android): a floor of kUtilMinRequest (of 1024) asked for the callback
    // and each worker; what the system said ("none" where it is not asked), its errno, and the floor read back.
    {
        const tuning::UtilClamp cb = pool_ ? pool_->callbackClamp() : tuning::UtilClamp{};
        const tuning::UtilClamp wk = pool_ ? pool_->workerClamp() : tuning::UtilClamp{};
        j += ",\"util_clamp\":{\"request\":" + std::to_string(tuning::kUtilMinRequest) + ",\"callback\":\"" +
             tuning::clampStateName(cb.state) + "\",\"callback_errno\":" + std::to_string(cb.error) +
             ",\"callback_util_min\":" + std::to_string(cb.utilMin) + ",\"workers\":\"" +
             tuning::clampStateName(wk.state) + "\",\"workers_clamped\":" +
             std::to_string(pool_ ? pool_->workersClamped() : 0) + ",\"workers_errno\":" + std::to_string(wk.error) +
             ",\"workers_util_min\":" + std::to_string(wk.utilMin) + "}";
    }
    j += ",\"wait_share\":" + std::to_string(waitShare_.load(std::memory_order_relaxed));
    // The little-core offload (mix_pool.h OffloadRule; 2026-12-09): its state ("off", "trial", "on", "wait"), the
    // callbacks so far that offloaded a level, trials started and kept, stops (a trial not kept, or an offload that
    // stopped paying), tasks the callback took back after a stall, callbacks that went late waiting on a worker, the
    // trial's gain (offloaded load over serial), the averaged share of callbacks on a little core and of offloaded
    // tasks on a fast one (stolen ones count as not fast), and the serial load it weighs.
    {
        const OffloadRule::Report& o = offload_->report();
        j += ",\"offload\":{\"state\":\"" +
             std::string(OffloadRule::stateName(static_cast<OffloadRule::State>(o.state.load(std::memory_order_relaxed)))) +
             "\",\"callbacks\":" + std::to_string(mixOffloadCallbacks()) +
             ",\"trials\":" + std::to_string(o.trials.load(std::memory_order_relaxed)) +
             ",\"kept\":" + std::to_string(o.kept.load(std::memory_order_relaxed)) +
             ",\"stops\":" + std::to_string(o.stops.load(std::memory_order_relaxed)) +
             ",\"steals\":" + std::to_string(o.steals.load(std::memory_order_relaxed)) +
             ",\"late\":" + std::to_string(o.late.load(std::memory_order_relaxed)) +
             ",\"gain\":" + std::to_string(o.gain.load(std::memory_order_relaxed)) +
             ",\"little_share\":" + std::to_string(o.littleShare.load(std::memory_order_relaxed)) +
             ",\"worker_fast_share\":" + std::to_string(o.fastShare.load(std::memory_order_relaxed)) +
             ",\"serial_load\":" + std::to_string(o.serialLoad.load(std::memory_order_relaxed)) + "}";
    }
    // The callback's synthetic load (load_stabilizer.h; Android, no hint session): "off", "idle" or "on", and the
    // smoothed share of each period it kept the core busy beyond the callback's own work, and the smoothed share
    // that work took (it idles while that is too small for the clock to matter).
    j += ",\"stabilizer\":\"" +
         std::string(stabilizerStateName(static_cast<StabilizerState>(stabilizerState_.load(std::memory_order_relaxed)))) +
         "\",\"stabilizer_share\":" + std::to_string(stabilizerShare_.load(std::memory_order_relaxed)) +
         ",\"stabilizer_work\":" + std::to_string(stabilizerWork_.load(std::memory_order_relaxed));
    // Play-ahead's render thread (thread_tuning.h AheadMode): the mode asked for, whether a thread runs and has tuned
    // itself, its policy, priority, nice and what the platform granted, the core of its latest batch with that core's
    // kind and clock now, and the share of its batches that ran on a fast core.
    {
        const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
        const tuning::AheadReport* r = a && a->threaded() ? &a->report : nullptr;
        const bool tuned = r && r->mode.load(std::memory_order_acquire) >= 0;
        j += ",\"ahead\":{\"mode\":\"" + std::string(tuning::aheadModeName(tuning::aheadMode())) + "\",\"running\":" +
             (tuned ? "true" : "false");
        if (tuned) {
            const int acpu = r->cpu.load(std::memory_order_relaxed);
            const tuning::CoreClock ac = tuning::coreClock(acpu);
            const uint64_t n = r->batches.load(std::memory_order_relaxed);
            const uint64_t fast = r->fastBatches.load(std::memory_order_relaxed);
            j += ",\"policy\":" + std::to_string(r->policy.load(std::memory_order_relaxed)) +
                 ",\"priority\":" + std::to_string(r->priority.load(std::memory_order_relaxed)) +
                 ",\"nice\":" + std::to_string(r->nice.load(std::memory_order_relaxed)) +
                 ",\"tuning\":" + flags(r->applied.load(std::memory_order_relaxed)) + ",\"cpu\":" + std::to_string(acpu) +
                 ",\"core_kind\":\"" + tuning::coreKindName(tuning::coreKind(acpu)) + "\",\"clock_khz\":" +
                 std::to_string(ac.currentKHz) + ",\"max_khz\":" + std::to_string(ac.maxKHz) +
                 ",\"batches\":" + std::to_string(n) + ",\"fast_share\":" +
                 std::to_string(n ? static_cast<double>(fast) / static_cast<double>(n) : 0.0);
        }
        j += "}";
    }
    j += ",\"cores\":" + std::to_string(t.cores) + ",\"fast_cores\":" + std::to_string(t.fast);
    j += ",\"hybrid\":" + std::string(t.hybrid ? "true" : "false") + ",\"core_source\":\"" + t.source + "\"}";
    return j;
}

void Engine::stopMixPool() noexcept { pool_.reset(); }

uint32_t Engine::mixWorkers() const noexcept { return pool_ ? pool_->workers() : 0; }

void Engine::startLiveMixPool() {
    if (!liveDevice_) {
        liveDevice_ = true;
        gLiveDevices.fetch_add(1, std::memory_order_relaxed);
    }
    if (gTestMixThreads.load(std::memory_order_relaxed) >= 0) return;  // a test's pool stays
    offlinePool_ = false;
    startMixPool(MixPool::defaultWorkers(), true);
    setMixParallel(MixParallel::Auto);
    // A new device (a reopen keeps the Engine): Auto starts serial again and decides from this device's load,
    // rather than carrying an earlier device's choice into callbacks it has no averages for.
    mixRestart_.store(true, std::memory_order_release);
}

void Engine::stopLiveMixPool() noexcept {
    stopMixPool();
    if (liveDevice_) {
        liveDevice_ = false;
        gLiveDevices.fetch_sub(1, std::memory_order_relaxed);
    }
}


void Engine::useOfflineMixPool() {
    if (gTestMixThreads.load(std::memory_order_relaxed) >= 0 || liveDevices() != 0) return;
    startMixPool(MixPool::defaultWorkers(), false);
    offlinePool_ = true;
    setMixParallel(MixParallel::Always);
}

bool Engine::useBenchmarkMixPool() {
    if (gTestMixThreads.load(std::memory_order_relaxed) >= 0) return false;  // a test's pool stays
    if (liveDevices() != 0) {
        setMixParallel(MixParallel::Never);
        return false;
    }
    startMixPool(MixPool::defaultWorkers(), false);
    setMixParallel(MixParallel::Auto);
    return true;
}

int Engine::mixThreadsForTest() noexcept { return gTestMixThreads.load(std::memory_order_relaxed); }

void Engine::setMixOffloadForTest(bool alternate) noexcept { gTestMixOffload.store(alternate, std::memory_order_relaxed); }

void Engine::setMixThreadsForTest(int workers) noexcept {
    gTestMixThreads.store(std::min(workers, static_cast<int>(MixPool::kMaxWorkers)), std::memory_order_relaxed);
}

void Engine::setMixLevelsForTest(bool on) noexcept {
    mixGraph_->executor.setLevelOrderForTest(on);
    routingDirty_ = true;
}
uint32_t Engine::mixGraphLevelsForTest() const noexcept { return mixGraph_->executor.levelCount(); }
int Engine::slotsScannedPerChunk() const noexcept { return liveCount_; }

Engine::Slot& Engine::ctlSlot(int i) noexcept { return *ctlTable_->slots[i]; }

Engine::Engine(double sampleRate)
    : Engine(sampleRate, makeEngineResourceBudget(detectHardwareProfile())) {}

Engine::Engine(double sampleRate, EngineResourceBudget resourceBudget)
    : sr_(sampleRate),
      trackGainCoef_(1.0 - detExp(-1.0 / (kGainSeconds * sampleRate))),
      nyquistPitch_(69.0 + 12.0 * detLog(std::max(1.0, sampleRate) / 880.0) / detLog(2.0)),
      resourceBudget_(resourceBudget),
      cmds_(new Spsc<Cmd, 1024>()),
      retired_(new Spsc<Retired, 1024>()),
      masterScope_(new std::atomic<float>[kScopeSize]),
      loudness_(std::make_unique<LoudnessMeter>()) {
    offload_ = std::make_unique<OffloadRule>();
    if (gTestMixOffload.load(std::memory_order_relaxed)) offloadFlip_ = 1;  // odd: alternate (process)
    samplePreview_ = std::make_unique<SamplePreview>(sampleRate);
    for (int i = 0; i < kScopeSize; ++i) masterScope_[i].store(0);
    midiPending_.reset(new PendingMidi[Midi2InputQueue::kCapacity]);
    masterRetires_ = std::make_unique<RetireList>();
    loudness_->prepare(sampleRate);
    loudness_->sleepWhenUnread(true);  // asleep until read, then measures while something reads it (meters.h)
    audioIn_ = std::make_unique<LiveAudio>(sampleRate);
    masterCorrelation_.prepare(sampleRate);
    registerBuiltinComponents(nativeModules_);  // the Library's stereo tools, ready in every chain
    if (const double cap = groupCapForTest(); cap >= 0) aheadGroupCap_ = aheadGroupCapDefault_ = cap;
    if (const int extra = playAheadForTest(); extra >= 0) {  // tests: play-ahead on, its rings filled on the callback
        aheadSyncExtra_ = extra;
        aheadLeadForTest_ = playAheadLeadForTest();
        makePlayAhead(false);
        modulation_->setAheadEnabled(true);
        aheadOn_.store(true, std::memory_order_relaxed);
    }
    ctlSr_ = sampleRate;
    constexpr int initial = kInitialLayerCapacity;
    auto first = std::make_unique<SlotTable>();
    first->capacity = initial;
    first->slots.reset(new Slot*[static_cast<size_t>(initial + 1)]);
    first->processOrder.reset(new int[static_cast<size_t>(initial + 1)]());
    first->live.reset(new int[static_cast<size_t>(initial + 1)]());
    slotStore_.reserve(static_cast<size_t>(initial + 1));
    for (int s = 0; s <= initial; ++s) {
        slotStore_.push_back(std::make_unique<Slot>());
        slotStore_.back()->correlation.prepare(sr_);
        Slot& slot = *slotStore_.back();
        slot.index = s;
        for (int i = 0; i < kScopeSize; ++i) slot.scope[i].store(0);
        first->slots[s] = &slot;
    }
    first->graph.reset(new MixGraph(*this, initial, sampleRate, resourceBudget_));

    // maxLayers(): the largest capacity a grow can reach inside the graph-working budget. A grow
    // keeps the old table and graph alive until the audio thread retires them, so the peak is the
    // old graph + the new graph + the slots: bounded by twice the new graph. The graph's cost is
    // measured, from the executor's own working-memory estimate, at three capacities; it grows
    // with the square of the capacity (every bus and the master reserve room for every slot as a
    // source), so the three fix a quadratic exactly.
    {
        const double g1 = static_cast<double>(MixGraph(*this, 1, sampleRate, resourceBudget_).bytes());
        const double g2 = static_cast<double>(MixGraph(*this, 2, sampleRate, resourceBudget_).bytes());
        const double g64 = static_cast<double>(first->graph->bytes());
        const double d = g2 - g1;
        const double q = ((g64 - g2) - 62.0 * d) / 3906.0;  // (64^2 - 2^2) - 62 * (2^2 - 1^2)
        const double b = d - 3.0 * q;
        const double a = g1 - b - q;
        const double perSlot = static_cast<double>(sizeof(Slot) + sizeof(std::unique_ptr<Slot>) + sizeof(Slot*) +
                                                   2 * sizeof(int) + 2 * sizeof(Retired));
        const double budget = static_cast<double>(resourceBudget_.graphWorkingBytes);
        auto fits = [&](int c) {
            const double cap = c;
            return 2.0 * std::max(0.0, a + b * cap + q * cap * cap) + perSlot * (cap + 1.0) <= budget;
        };
        int lo = initial;  // fits, or is the floor every Engine keeps (the mix graph's own budget floor)
        if (fits(initial)) {
            int hi = initial * 2;  // the first capacity found not to fit
            while (hi < kLayerCeiling && fits(hi)) { lo = hi; hi *= 2; }
            if (hi >= kLayerCeiling) {
                hi = kLayerCeiling;
                if (fits(hi)) lo = hi;
            }
            while (hi - lo > 1) {
                const int mid = lo + (hi - lo) / 2;
                (fits(mid) ? lo : hi) = mid;
            }
        }
        maxLayers_ = lo;
    }
    // The pending list holds two retirements per slot at the largest capacity, so the slots can hand back what
    // they replaced (the retired queue is an Spsc fixed at 1024) while the control thread is slow to drain.
    pendingMax_ = 2 * (maxLayers_ + 1) + kPendingSlack;
    if (pendingMax_ < 2 * (maxLayers_ + 1)) throw std::logic_error("pending list cannot hold two retirements per slot");
    pending_.reset(new Retired[static_cast<size_t>(pendingMax_)]);
    jumpPlay_.reset(new Cmd());
    table_ = std::move(first);
    bindTable();
    ctlTable_ = table_.get();
    ctlCapacity_.store(initial, std::memory_order_relaxed);
    ctlSong_ = SongTime{TempoMap::single(bpm_, sr_), TimeSigMap::single(beatsPerBar_), 0};
    song_ = new SongTime(ctlSong_);
    audioIn_->setSongTime(song_);
    updateTiming();
    ctlLoopLen_ = loopLen_;
    loopLenFlag_.store(loopLen_);
    if (const int n = gTestMixThreads.load(std::memory_order_relaxed); n > 0) {
        startMixPool(static_cast<uint32_t>(n));
        setMixParallel(MixParallel::Always);
    } else if (n == 0) {
        setMixParallel(MixParallel::Never);
    }
}

Engine::~Engine() {
    stopLiveMixPool();  // the workers first: they could run nodes that read what is freed below
    aheadPtr_.store(nullptr, std::memory_order_release);
    ahead_.reset();  // play-ahead's thread too: it renders tracks' chains
    if (aheadInbox_)  // commands parked for ahead tracks (play-ahead)
        for (int i = 0; i < PlayAhead::kTracks * kAheadInbox; ++i) {
            Cmd& c = aheadInbox_[static_cast<size_t>(i)];
            delete c.pattern;
            delete c.automation;
            delete c.orderList;
            delete c.table;
            delete c.masterChain;
            delete c.componentAutomation;
            delete c.delay;
            delete c.sends;
            delete c.song;
            delete c.vca;
        }
    if (aheadOffer_)  // edits offered to ahead tracks' producers (SetPattern: its pattern, or the one it replaced)
        for (int i = 0; i < PlayAhead::kTracks; ++i) {
            Cmd& c = aheadOffer_[static_cast<size_t>(i)];
            delete c.pattern;
            delete c.orderList;
        }
    // No audio thread runs any more: free everything directly.
    Cmd c;
    while (cmds_->pop(c)) {
        delete c.pattern;
        delete c.automation;
        delete c.orderList;
        delete c.table;
        delete c.masterChain;
        delete c.componentAutomation;
        delete c.delay;
        delete c.sends;
        delete c.song;
        delete c.vca;
    }
    Retired r;
    while (retired_->pop(r)) {
        delete r.pattern;
        delete r.automation;
        delete r.order;
        delete r.table;
        delete r.masterChain;
        delete r.componentAutomation;
        delete r.delay;
        delete r.sends;
        delete r.song;
        delete r.vca;
    }
    for (int i = 0; i < pendingCount_; ++i) {
        delete pending_[i].pattern;
        delete pending_[i].automation;
        delete pending_[i].order;
        delete pending_[i].table;
        delete pending_[i].masterChain;
        delete pending_[i].componentAutomation;
        delete pending_[i].delay;
        delete pending_[i].sends;
        delete pending_[i].song;
        delete pending_[i].vca;
    }
    delete song_;
    delete vca_;
    delete masterChain_;
    masterChain_ = nullptr;
    delete masterFading_;
    masterFading_ = nullptr;
    for (const auto& slot : slotStore_) {
        delete slot->inserts;
        delete slot->insertsFading;
        delete slot->instrument;
        delete slot->instrumentFading;
        delete slot->delayFading;
        delete slot->delay;
        delete slot->sends;
        delete slot->pattern;
        delete slot->automation;
    }
}

}  // namespace caw

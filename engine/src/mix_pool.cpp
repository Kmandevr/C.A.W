// The mixer's real-time worker pool (speed phases 5c, 5d): claim loop, spin through a callback then sleep, tuning.
#include "mix_pool.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <limits>
#include <system_error>

#include "fp_mode.h"

#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
#include <immintrin.h>
#define CAW_POOL_PAUSE() _mm_pause()
#elif (defined(__aarch64__) || defined(__arm__)) && (defined(__GNUC__) || defined(__clang__))
#define CAW_POOL_PAUSE() __asm__ __volatile__("yield" ::: "memory")
#elif defined(_M_ARM64) || defined(_M_ARM)
#include <intrin.h>
#define CAW_POOL_PAUSE() __yield()
#else
#define CAW_POOL_PAUSE() std::this_thread::yield()
#endif

namespace caw {

namespace {

thread_local uint32_t tLane = 0;
// The pool start the calling (callback) thread last described itself to (MixPool::noteCallbackThread).
thread_local uint64_t tNotedStart = 0;
std::atomic<uint64_t> gStarts{0};

constexpr uint64_t kIndexMask = 0xFFFFu;
constexpr uint32_t kPolicyEvery = 256;     // callbacks between two reads of its policy (about 1-5 s; A2)

int64_t nowNs() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

// Tests only (setDelayForTest): a busy wait of 0..max microseconds from a per-thread xorshift.
void testDelay(uint32_t maxMicros, uint64_t& rng) noexcept {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    const auto until = std::chrono::steady_clock::now() + std::chrono::microseconds(rng % (uint64_t{maxMicros} + 1));
    while (std::chrono::steady_clock::now() < until) CAW_POOL_PAUSE();
}

// Touches about 64 KB of the worker's stack before it serves, so its first nodes don't take page faults.
#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#elif defined(_MSC_VER)
__declspec(noinline)
#endif
void touchStack() noexcept {
    volatile unsigned char page[64 * 1024];
    for (size_t i = 0; i < sizeof page; i += 256) page[i] = 0;
}

}  // namespace

uint32_t MixPool::defaultWorkers() noexcept { return tuning::poolWorkers(tuning::topology(), kMaxWorkers); }

uint32_t MixPool::lane() noexcept { return tLane; }

MixPool::~MixPool() { stop(); }

bool MixPool::start(uint32_t workers, Kind kind) {
    stop();
    workers = std::min(workers, kMaxWorkers);
    kind_ = kind;
    (void)tuning::topology();  // read here (sysfs), not by a worker's first offloaded task (coreKind)
    offload_ = runOffload_ = false;
    offTasks_.store(0, std::memory_order_relaxed);
    offFast_.store(0, std::memory_order_relaxed);
    offMax_ = offSteals_ = 0;
    offWaitNs_ = 0;
    startId_ = gStarts.fetch_add(1, std::memory_order_relaxed) + 1;
    stop_.store(false, std::memory_order_relaxed);
    workerTasks_.store(0, std::memory_order_relaxed);
    workerNs_.store(0, std::memory_order_relaxed);
    waitNs_ = 0;
    active_.store(kMaxWorkers, std::memory_order_relaxed);
    tidsReady_.store(0, std::memory_order_relaxed);
    tuned_.store(0, std::memory_order_relaxed);
    callbackGen_.store(0, std::memory_order_relaxed);
    callbackCpu_.store(-1, std::memory_order_relaxed);
    callbacks_ = 0;
    spinUntil_.store(0, std::memory_order_relaxed);
    try {
        threads_.reserve(workers);
        for (uint32_t w = 0; w < workers; ++w) threads_.emplace_back([this, w] { loop(w + 1); });
    } catch (...) {  // std::system_error (no thread) or std::bad_alloc
        stop();
        return false;
    }
    count_ = workers;
    if (kind == Kind::Live) {
        // The workers' ids before the first callback, so it can hand them to the hint with its own (bounded: a
        // worker that is slow to start is left out of the hint, nothing else).
        const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
        while (tidsReady_.load(std::memory_order_acquire) < workers && std::chrono::steady_clock::now() < until)
            std::this_thread::yield();
        hint_ = tuning::hintOpen();
    }
    return true;
}

void MixPool::stop() noexcept {
    if (hint_) {
        tuning::hintClose(hint_);
        hint_ = nullptr;
    }
    if (threads_.empty()) return;
    stop_.store(true, std::memory_order_seq_cst);
    wake_.fetch_add(1, std::memory_order_seq_cst);
    wake_.notify_all();
    active_.store(kStopping, std::memory_order_seq_cst);  // a worker Auto had set aside wakes too
    active_.notify_all();
    for (std::thread& t : threads_)
        if (t.joinable()) t.join();
    threads_.clear();
    count_ = 0;
}

void MixPool::setCallbackMmcss(bool mmcss) noexcept {
    if (mmcss_.exchange(mmcss, std::memory_order_relaxed) != mmcss && cbTid_.load(std::memory_order_relaxed) != 0)
        callbackGen_.fetch_add(1, std::memory_order_release);  // the workers retune at their next idle point
}

bool MixPool::claimOne(uint32_t lane) noexcept {
    uint64_t c = claim_.load(std::memory_order_acquire);
    for (;;) {
        const uint32_t count = static_cast<uint32_t>((c >> 16) & kIndexMask);
        const uint32_t index = static_cast<uint32_t>(c & kIndexMask);
        if (index >= count) return false;
        // The epoch in the word makes a claim read during an earlier run fail here instead of taking an index.
        if (claim_.compare_exchange_weak(c, c + 1, std::memory_order_acq_rel, std::memory_order_acquire)) {
            if (lane != 0) {
                if (const uint32_t hold = holdMicros_.load(std::memory_order_relaxed)) {
                    const int64_t until = nowNs() + int64_t{hold} * 1000;
                    while (nowNs() < until) CAW_POOL_PAUSE();
                }
                if (preemptArmed_.load(std::memory_order_relaxed) &&
                    preemptArmed_.exchange(false, std::memory_order_relaxed)) {  // tests only: preempted mid-level
                    const int64_t until = nowNs() + int64_t{preemptMicros_.load(std::memory_order_relaxed)} * 1000;
                    while (nowNs() < until) CAW_POOL_PAUSE();
                }
                const bool offloaded = runOffload_;  // written before this run was published
                const int64_t t0 = nowNs();
                task_(context_, index);
                const int64_t ran = nowNs() - t0;
                if (!offloaded) workerNs_.fetch_add(ran, std::memory_order_relaxed);
                workerTasks_.fetch_add(1, std::memory_order_relaxed);
                done_.fetch_add(1, std::memory_order_release);
                if (offloaded) {
                    // The core it ran on, read once the task is done (a getcpu system call on Android: the level
                    // never waits for it): did the offload reach a fast core?
                    auto k = static_cast<tuning::CoreKind>(test_.workerKind.load(std::memory_order_relaxed));
                    if (k == tuning::CoreKind::Unknown) k = tuning::coreKind(tuning::currentCpu());
                    if (k != tuning::CoreKind::Little) offFast_.fetch_add(1, std::memory_order_relaxed);
                    offTasks_.fetch_add(1, std::memory_order_relaxed);
                }
                return true;
            }
            task_(context_, index);
            done_.fetch_add(1, std::memory_order_release);
            return true;
        }
    }
}

void MixPool::publishWake() noexcept {
    // seq_cst with the sleepers' count: either a sleeping worker is seen here (and woken) or it sees the new value
    // before it sleeps.
    wake_.fetch_add(1, std::memory_order_seq_cst);
    if (sleepers_.load(std::memory_order_seq_cst) != 0) wake_.notify_all();
}

void MixPool::noteCallbackThread() noexcept {
    const tuning::CallbackThread t = tuning::describeCallbackThread();
    cbTid_.store(t.tid, std::memory_order_relaxed);
    cbPolicy_.store(t.policy, std::memory_order_relaxed);
    cbPriority_.store(t.priority, std::memory_order_relaxed);
    cbNice_.store(t.nice, std::memory_order_relaxed);
    callbackApplied_.store(t.applied, std::memory_order_relaxed);
    callbackGen_.fetch_add(1, std::memory_order_release);
    // Sleeping workers wake to retune (and the first sets the callback's utilization clamp: thread_tuning.h), even
    // while Auto runs serial and hands them nothing.
    if (kind_ == Kind::Live && count_ > 0) publishWake();
    if (hint_) {
        int32_t tids[1 + kMaxWorkers];
        size_t n = 0;
        if (t.tid > 0) tids[n++] = t.tid;
        for (uint32_t w = 0; w < count_; ++w)
            if (const int32_t id = workerTids_[w].load(std::memory_order_relaxed); id > 0) tids[n++] = id;
        tuning::hintThreads(hint_, tids, n);  // atomics only: the hint's own thread makes the system calls
    }
}

void MixPool::beginCallback(bool wake) noexcept {
    if (kind_ == Kind::Live) {
        // Once per callback thread and start: its id, policy and priority (cheap calls), for the workers' tuning.
        if (tNotedStart != startId_) {
            tNotedStart = startId_;
            noteCallbackThread();
        } else if (callbacks_ % kPolicyEvery == kPolicyEvery - 1) {
            // A2 (the 1.1.2 audit): AudioFlinger grants a fast track's callback its real-time priority
            // asynchronously, so the first callback's reading can be stale; looked at again now and then (a few
            // cheap system calls), and the workers retune at their next idle point when it changed.
            const tuning::CallbackThread t = tuning::describeCallbackThread();
            if (t.policy != cbPolicy_.load(std::memory_order_relaxed) ||
                t.priority != cbPriority_.load(std::memory_order_relaxed) || t.nice != cbNice_.load(std::memory_order_relaxed))
                noteCallbackThread();
        }
        // Every kCoreSampleEvery callbacks (mix_pool.h: sched_getcpu is a system call on Android): the system moves
        // the callback between cores, and the offload decides from where it runs lately.
        if (callbacks_++ % kCoreSampleEvery == 0) callbackCpu_.store(tuning::currentCpu(), std::memory_order_relaxed);
    }
    cbStartNs_ = nowNs();
    cbWaitNs_ = 0;
    if (const uint32_t every = preemptEvery_.load(std::memory_order_relaxed); every != 0 && ++preemptCount_ % every == 0)
        preemptArmed_.store(true, std::memory_order_relaxed);  // tests only (setPreemptForTest)
    if (count_ == 0 || !wake) return;
    spinUntil_.store(std::numeric_limits<int64_t>::max(), std::memory_order_relaxed);
    publishWake();  // sleeping workers wake while the callback plans its first chunk
}

void MixPool::endCallback() noexcept {
    if (const float slow = test_.slow.load(std::memory_order_relaxed); slow > 1.0f) {
        // Tests and the bench: a callback on a core `slow` times slower (its own time, not its waits for workers).
        const int64_t now = nowNs();
        const int64_t own = std::max<int64_t>(0, now - cbStartNs_ - cbWaitNs_);
        const int64_t until = now + static_cast<int64_t>(static_cast<double>(own) * (slow - 1.0f));
        while (nowNs() < until) CAW_POOL_PAUSE();
    }
    cbStartNs_ = 0;  // outside a callback: no late cap (MixPool::setOffload)
    if (count_ == 0) return;
    spinUntil_.store(nowNs() + int64_t{kGraceMicros} * 1000, std::memory_order_relaxed);
}

void MixPool::takeTimes(int64_t& waitNs, int64_t& workerNs) noexcept {
    waitNs = waitNs_;
    waitNs_ = 0;
    workerNs = workerNs_.exchange(0, std::memory_order_relaxed);
}

MixPool::OffloadStats MixPool::takeOffloadStats() noexcept {
    OffloadStats st;
    st.tasks = offTasks_.exchange(0, std::memory_order_relaxed);
    st.fastTasks = offFast_.exchange(0, std::memory_order_relaxed);
    st.maxTasks = offMax_;
    st.steals = offSteals_;
    st.late = offLate_;
    st.waitNs = offWaitNs_;
    offMax_ = offSteals_ = offLate_ = 0;
    offWaitNs_ = 0;
    return st;
}

tuning::CoreKind MixPool::callbackKind() const noexcept {
    const auto forced = static_cast<tuning::CoreKind>(test_.callbackKind.load(std::memory_order_relaxed));
    if (forced != tuning::CoreKind::Unknown) return forced;
    return tuning::coreKind(callbackCpu_.load(std::memory_order_relaxed));
}

void MixPool::begin(Task task, void* context, uint32_t count) noexcept {
    task_ = task;
    context_ = context;
    pending_ = count;
    // Offloading: one task is enough, if a worker takes tasks (else everything runs here, as with no workers).
    const bool offload = offload_ && count_ != 0 && active() != 0;
    published_ = !(count_ == 0 || count < (offload ? 1u : 2u) || count > kIndexMask);
    runOffload_ = published_ && offload;
    if (!published_) return;  // finish() runs them here, in order
    if (runOffload_) offMax_ = std::max(offMax_, count);
    done_.store(0, std::memory_order_relaxed);
    const uint32_t epoch = ++epoch_;
    claim_.store(static_cast<uint64_t>(epoch) << 32 | static_cast<uint64_t>(count) << 16, std::memory_order_release);
    // From the first level of a callback on, the workers spin through the rest of it (endCallback ends that).
    if (spinUntil_.load(std::memory_order_relaxed) != std::numeric_limits<int64_t>::max())
        spinUntil_.store(std::numeric_limits<int64_t>::max(), std::memory_order_relaxed);
    publishWake();
}

void MixPool::finish() noexcept {
    const uint32_t count = pending_;
    pending_ = 0;
    if (!published_) {
        for (uint32_t i = 0; i < count; ++i) task_(context_, i);
        return;
    }
    published_ = false;
    if (runOffload_) {
        // The little-core offload: the workers run the tasks; this thread spins (no lock, no wait on a kernel
        // object) and claims one itself only when no task of the run has been claimed for stallNs_. Past its frames'
        // budget (lateNs_) it is late: it claims what is left, and the callback's later levels run as the pool's do.
        const int64_t t0 = nowNs();
        int64_t moved = t0;
        uint32_t seen = static_cast<uint32_t>(claim_.load(std::memory_order_acquire) & kIndexMask);
        for (uint32_t n = 1; done_.load(std::memory_order_acquire) != count; ++n) {
            CAW_POOL_PAUSE();
            if ((n & 15u) != 0) continue;
            const int64_t t = nowNs();
            if (offload_ && cbStartNs_ != 0 && t - cbStartNs_ >= lateNs_) {
                offload_ = false;  // this callback only: the engine sets it again before the next
                ++offLate_;
            }
            const uint32_t index = static_cast<uint32_t>(claim_.load(std::memory_order_acquire) & kIndexMask);
            if (!offload_ && index < count) {
                while (claimOne(0)) ++offSteals_;
                continue;
            }
            if (index != seen) {
                seen = index;
                moved = t;
            } else if (index < count && t - moved >= stallNs_) {
                if (claimOne(0)) ++offSteals_;
                moved = nowNs();
            }
        }
        // The loop checks the budget only while it spins: a callback thread the system set aside past its budget
        // while the workers finished is still late (a Windows CI run counted none, and the offload stayed on).
        if (offload_ && cbStartNs_ != 0 && nowNs() - cbStartNs_ >= lateNs_) {
            offload_ = false;
            ++offLate_;
        }
        const int64_t waited = nowNs() - t0;
        offWaitNs_ += waited;
        cbWaitNs_ += waited;
        return;
    }
    if (holdMicros_.load(std::memory_order_relaxed) != 0 || preemptArmed_.load(std::memory_order_relaxed)) {
        // tests: let a worker claim first (up to 50 ms: a Windows worker woken from its sleep can take longer than the
        // 2 ms this was, and then the callback ran every node itself, never waited, and the hold tested nothing:
        // Issue #271)
        const int64_t until = nowNs() + 50'000'000;
        while ((claim_.load(std::memory_order_acquire) & kIndexMask) == 0 && nowNs() < until) CAW_POOL_PAUSE();
    }
    while (claimOne(0)) {
    }
    if (done_.load(std::memory_order_acquire) != count) {
        const int64_t t0 = nowNs();
        while (done_.load(std::memory_order_acquire) != count) CAW_POOL_PAUSE();
        const int64_t waited = nowNs() - t0;
        waitNs_ += waited;
        cbWaitNs_ += waited;
    }
}

void MixPool::loop(uint32_t lane) noexcept {
    tLane = lane;
    const ScopedFlushDenormals flushDenormals;  // per thread, as on the callback (fp_mode.h): the nodes' arithmetic
    touchStack();
    workerTids_[lane - 1].store(tuning::currentThreadId(), std::memory_order_relaxed);
    tidsReady_.fetch_add(1, std::memory_order_release);
    tuning::WorkerState tuning;
    uint32_t tunedGen = 0;
    bool selfClamped = false;          // this worker's floor was raised (probeUtilMin)
    int32_t callbackClampTid = 0;      // lane 1: the callback thread it last set a floor on
    bool callbackClamped = false;
    uint64_t rng = 0x9E3779B97F4A7C15ull * (lane + 1);
    uint32_t seen = wake_.load(std::memory_order_acquire);
    while (!stop_.load(std::memory_order_acquire)) {
        const uint32_t active = active_.load(std::memory_order_acquire);
        if (lane > active) {  // not one of Auto's workers now: sleep until that changes (or the pool stops)
            active_.wait(active, std::memory_order_acquire);
            seen = wake_.load(std::memory_order_acquire);
            continue;
        }
        for (;;) {
            if (const uint32_t d = delayMicros_.load(std::memory_order_relaxed)) testDelay(d, rng);
            if (!claimOne(lane)) break;
        }
        // Tuning (Live), outside any task, so a slow system call never holds a level back: the callback has
        // described itself, or its thread changed.
        if (kind_ == Kind::Live) {
            const uint32_t gen = callbackGen_.load(std::memory_order_acquire);
            if (gen != tunedGen) {
                tunedGen = gen;
                tuning::CallbackThread cb;
                cb.known = true;
                cb.tid = cbTid_.load(std::memory_order_relaxed);
                cb.policy = cbPolicy_.load(std::memory_order_relaxed);
                cb.priority = cbPriority_.load(std::memory_order_relaxed);
                cb.nice = cbNice_.load(std::memory_order_relaxed);
                cb.mmcss = mmcss_.load(std::memory_order_relaxed);
                tuned_.fetch_or(tuning::tuneWorker(cb, tuning), std::memory_order_relaxed);
                // The utilization clamp (Android; thread_tuning.h), outside any task, never on the callback: its
                // own (a worker made real-time loses a floor it was given), and the first worker the callback's,
                // by its id, again whenever the callback describes itself anew (its real-time grant can come late).
                const bool selfRealtime = (tuning.applied & tuning::kAppliedRealtime) != 0;
                const tuning::UtilClamp own = tuning::probeUtilMin(0, selfRealtime, selfClamped);
                if (own.state != tuning::ClampState::None) {
                    const bool was = selfClamped;
                    selfClamped = own.state == tuning::ClampState::Applied || own.state == tuning::ClampState::Kept;
                    if (selfClamped != was) wkClamped_.fetch_add(selfClamped ? 1u : ~0u, std::memory_order_relaxed);
                    storeClamp(wkClamp_, own);
                }
                if (lane == 1 && cb.tid > 0) {
                    const bool cbRealtime = cb.policy == 1 || cb.policy == 2;  // SCHED_FIFO, SCHED_RR (POSIX)
                    const bool sameThread = cb.tid == callbackClampTid;
                    const tuning::UtilClamp c =
                        tuning::probeUtilMin(cb.tid, cbRealtime, sameThread && callbackClamped);
                    if (c.state != tuning::ClampState::None) {
                        callbackClampTid = cb.tid;
                        callbackClamped = c.state == tuning::ClampState::Applied || c.state == tuning::ClampState::Kept;
                        storeClamp(cbClamp_, c);
                    }
                }
            }
        }
        // Idle: spin while a callback runs (and a little after), never longer than kMaxSpinMicros, unless parked
        // then sleep until a run or a callback is published.
        if (!parked_.load(std::memory_order_relaxed)) {
            const int64_t cap = nowNs() + int64_t{kMaxSpinMicros} * 1000;
            for (uint32_t n = 0; wake_.load(std::memory_order_acquire) == seen; ++n) {
                CAW_POOL_PAUSE();
                if ((n & 63u) == 63u) {
                    // Gives the core to anything else waiting for it (the system's own threads), so it need not
                    // preempt a thread that is running a node; returns at once when nothing waits.
                    std::this_thread::yield();
                    const int64_t t = nowNs();
                    if (t >= cap || t >= spinUntil_.load(std::memory_order_relaxed) ||
                        parked_.load(std::memory_order_relaxed) || stop_.load(std::memory_order_relaxed))
                        break;
                }
            }
        }
        if (wake_.load(std::memory_order_acquire) == seen) {
            sleepers_.fetch_add(1, std::memory_order_seq_cst);
            if (wake_.load(std::memory_order_seq_cst) == seen) wake_.wait(seen, std::memory_order_seq_cst);
            sleepers_.fetch_sub(1, std::memory_order_seq_cst);
        }
        seen = wake_.load(std::memory_order_acquire);
    }
    tuning::untuneWorker(tuning);
}

// ---- the little-core offload's decision (mix_pool.h, OffloadRule) ----

const char* OffloadRule::stateName(State s) noexcept {
    switch (s) {
        case State::Trial: return "trial";
        case State::On: return "on";
        case State::Wait: return "wait";
        case State::Off: break;
    }
    return "off";
}

void OffloadRule::reset() noexcept {
    state_ = State::Off;
    dt_ = -1;
    littleShare_ = serialAvg_ = serialWeight_ = peakCount_ = overSeconds_ = 0;
    onAvg_ = onWeight_ = loseSeconds_ = 0;
    fastShare_ = 1;
    baseline_ = elapsed_ = trialSum_ = trialTime_ = offSeconds_ = waitLeft_ = 0;
    gain_ = 1;
    retry_ = kRetrySeconds;
    peakTasks_ = lastPeakTasks_ = 0;
    peakWindow_ = 0;
    report_.state.store(static_cast<uint8_t>(state_), std::memory_order_relaxed);
}

void OffloadRule::enter(State s, double serial) noexcept {
    state_ = s;
    elapsed_ = trialSum_ = trialTime_ = offSeconds_ = 0;
    onAvg_ = onWeight_ = loseSeconds_ = 0;
    if (s == State::Trial) {
        baseline_ = serial;
        report_.trials.fetch_add(1, std::memory_order_relaxed);
    }
}

void OffloadRule::fail() noexcept {  // a trial not kept, or an offload that stopped paying: wait, longer each time
    enter(State::Wait, 0);
    waitLeft_ = retry_;
    retry_ = std::min(kRetryMost, retry_ * 2);
    report_.stops.fetch_add(1, std::memory_order_relaxed);
}

void OffloadRule::toOff() noexcept {
    enter(State::Off, 0);
    overSeconds_ = peakCount_ = 0;
    serialAvg_ = serialWeight_ = 0;
}

uint32_t OffloadRule::workers(uint32_t all) const noexcept {
    const uint32_t want = std::max<uint32_t>(1, std::max(peakTasks_, lastPeakTasks_));
    return std::min(all, want);
}

void OffloadRule::update(const Sample& in) noexcept {
    const double dt = in.dt;
    if (!(dt > 0)) return;
    if (dt != dt_) {  // exp only when the callback's length changes
        dt_ = dt;
        shareKeep_ = std::exp(-dt / kShareSeconds);
        peakKeep_ = std::exp(-dt / kPeakSeconds);
    }
    const double load = std::isfinite(in.load) ? std::max(0.0, in.load) : 0.0;
    const double avg = std::isfinite(in.loadAvg) ? std::max(0.0, in.loadAvg) : 0.0;
    const bool little = in.kind == tuning::CoreKind::Little;
    littleShare_ = shareKeep_ * littleShare_ + (1.0 - shareKeep_) * (little ? 1.0 : 0.0);
    // The offloaded tasks on a fast core; a task the callback took back counts as not fast (it ran on the little
    // core after a stall), so an offload whose tasks the callback mostly takes back stops paying here too.
    if (const uint32_t all = in.stats.tasks + in.stats.steals; all > 0) {
        const double fast = static_cast<double>(in.stats.fastTasks) / static_cast<double>(all);
        fastShare_ = shareKeep_ * fastShare_ + (1.0 - shareKeep_) * fast;
    }
    // The most tasks one level had, over windows of a second (workers()).
    peakTasks_ = std::max(peakTasks_, in.stats.maxTasks);
    peakWindow_ += dt;
    if (peakWindow_ >= 1.0) {
        lastPeakTasks_ = peakTasks_;
        peakTasks_ = 0;
        peakWindow_ = 0;
    }
    report_.steals.fetch_add(in.stats.steals, std::memory_order_relaxed);
    report_.late.fetch_add(in.stats.late, std::memory_order_relaxed);
    const bool offloading = on();
    if (!offloading) {  // the serial load to weigh a trial against (bias-corrected, ~1 s)
        serialAvg_ = shareKeep_ * serialAvg_ + (1.0 - shareKeep_) * load;
        serialWeight_ = shareKeep_ * serialWeight_ + (1.0 - shareKeep_);
    }
    const double serial = serialWeight_ > 0 ? serialAvg_ / serialWeight_ : avg;
    peakCount_ = peakKeep_ * peakCount_ + (load > kPeakLoad ? 1.0 : 0.0);
    switch (state_) {
        case State::Off: {
            overSeconds_ = avg > kOnLoad ? overSeconds_ + dt : 0.0;
            const bool heavy = overSeconds_ >= kOnSeconds || peakCount_ > kPeakCount;
            if (heavy && littleShare_ > kLittleShare) enter(State::Trial, std::max(serial, avg));
            break;
        }
        case State::Trial: {
            if (in.stats.late > 0) {  // a callback late waiting on a worker: it doesn't pay
                fail();
                break;
            }
            if (littleShare_ < kLittleShare) {  // off the little core meanwhile: nothing measured, no wait
                toOff();
                break;
            }
            elapsed_ += dt;
            if (elapsed_ <= kSettleSeconds) break;
            trialSum_ += load * dt;
            trialTime_ += dt;
            if (trialTime_ < kTrialSeconds) break;
            const double mean = trialSum_ / trialTime_;
            if (mean < kPays * baseline_ && fastShare_ >= kFastShare) {
                gain_ = baseline_ > 0 ? mean / baseline_ : 1.0;
                enter(State::On, 0);
                retry_ = kRetrySeconds;
                report_.kept.fetch_add(1, std::memory_order_relaxed);
            } else {
                fail();
            }
            break;
        }
        case State::On: {
            if (littleShare_ < kLeaveShare) {  // the callback is on a fast core now: nothing to move it from
                toOff();
                break;
            }
            // Stops paying: a callback late waiting on a worker, the tasks mostly on slow cores (or taken back), or
            // the offloaded load above the serial one it was kept against for a while (the big cores throttled or
            // busy). Auto's own fallbacks (one thread, then shedding) are free again once it stops.
            onAvg_ = shareKeep_ * onAvg_ + (1.0 - shareKeep_) * load;
            onWeight_ = shareKeep_ * onWeight_ + (1.0 - shareKeep_);
            loseSeconds_ = onAvg_ / onWeight_ > baseline_ ? loseSeconds_ + dt : 0.0;
            if (in.stats.late > 0 || fastShare_ < kFastShare || loseSeconds_ >= kLoseSeconds) {
                fail();
                break;
            }
            offSeconds_ = gain_ > 0 && avg / gain_ < kOffLoad ? offSeconds_ + dt : 0.0;
            if (offSeconds_ >= kOffSeconds) {  // light enough for the little core again: a pause before a new trial
                enter(State::Wait, 0);
                waitLeft_ = kRetrySeconds;
            }
            break;
        }
        case State::Wait:
            waitLeft_ -= dt;
            if (waitLeft_ <= 0) toOff();
            break;
    }
    report_.state.store(static_cast<uint8_t>(state_), std::memory_order_relaxed);
    report_.gain.store(static_cast<float>(gain_), std::memory_order_relaxed);
    report_.littleShare.store(static_cast<float>(littleShare_), std::memory_order_relaxed);
    report_.fastShare.store(static_cast<float>(fastShare_), std::memory_order_relaxed);
    report_.serialLoad.store(static_cast<float>(on() ? avg / std::max(gain_, 1e-3) : serial), std::memory_order_relaxed);
}

}  // namespace caw

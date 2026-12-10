// The mixer's real-time worker pool (speed phases 5c, 5d): threads that run one level of the mix graph with the callback.
#pragma once

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <memory>
#include <thread>
#include <vector>

#include "graph.h"
#include "thread_tuning.h"

namespace caw {

// Worker threads, made and joined on the control thread (start, stop), that run the tasks of one level alongside
// the thread that calls it (the audio callback). Portable: std::thread and std::atomic, with the platform's tuning
// behind thread_tuning.h.
//
// begin() publishes a level through an epoch in one claim word; finish() claims tasks on the caller as the workers
// do, then spins until every task has finished (never waiting on a sleeping worker; no system call unless one
// sleeps). Around each callback (Engine::process): beginCallback(true) wakes sleeping workers before the callback
// plans its first chunk (the Engine asks when its last callback used the pool), and from then, or from the first
// level begin() publishes, they spin through the callback's levels and chunks (a pause instruction between loads);
// endCallback() lets them spin kGraceMicros more, then sleep in std::atomic<uint32_t>::wait. A spinning worker
// yields its core every 64 pauses (to the system's threads, which then need not preempt a node). A worker never
// spins more than kMaxSpinMicros without work. Each task must write only its own state: which thread runs which
// task, and when, is not fixed.
class MixPool final : public ParallelRunner {
public:
    static constexpr uint32_t kMaxWorkers = 4;
    // This machine's workers (thread_tuning.h, poolWorkers): its fast cores less the callback's, at most cores - 2
    // on 4 or fewer cores, at most kMaxWorkers; 0 where the count is unknown.
    static uint32_t defaultWorkers() noexcept;
    // The calling thread's lane: 0 off the pool (the callback, the control thread), 1..workers on a worker. Per-lane
    // scratch (ModulationHost's) uses it, as two lanes can run at once and one lane runs one task at a time.
    static uint32_t lane() noexcept;
    static constexpr uint32_t kLanes = kMaxWorkers + 1;
    static constexpr uint32_t kGraceMicros = 50;      // spin after a callback ends (the next process() of a long one)
    static constexpr uint32_t kMaxSpinMicros = 3000;  // the longest idle spin, whatever the callback does

    // Offline: as made (renders, the bench, tests). Live: the workers tune themselves to the device's callback
    // thread once it has run (thread_tuning.h), and a performance hint follows the callback where there is one.
    enum class Kind : uint8_t { Offline, Live };

    MixPool() = default;
    ~MixPool();
    MixPool(const MixPool&) = delete;
    MixPool& operator=(const MixPool&) = delete;

    // Control thread, while no run is in progress: stops any workers, then makes `workers` (at most kMaxWorkers).
    // False if a thread could not be made: then the pool has none, and every task runs on its caller.
    bool start(uint32_t workers, Kind kind = Kind::Offline);
    void stop() noexcept;
    uint32_t workers() const noexcept { return count_; }
    Kind kind() const noexcept { return kind_; }

    // Any thread: parked, idle workers sleep at once instead of spinning (the transport is stopped).
    void park(bool parked) noexcept { parked_.store(parked, std::memory_order_relaxed); }
    bool parked() const noexcept { return parked_.load(std::memory_order_relaxed); }
    // Any thread: the workers that take tasks (lanes 1..n; the rest sleep), at most workers(). Auto's choice.
    // Wakes a worker set aside only when the count changes (a system call then, rarely: Auto's steps).
    void setActive(uint32_t n) noexcept {
        n = std::min(n, kMaxWorkers);
        if (active_.exchange(n, std::memory_order_acq_rel) != n) active_.notify_all();
    }
    uint32_t active() const noexcept { return std::min(active_.load(std::memory_order_relaxed), count_); }

    // Audio thread, around one callback's work (Engine::process). `wake`: the callback will use the workers (else
    // only the Live bookkeeping: the callback thread's description, and its core every kCoreSampleEvery callbacks:
    // the offload's input).
    void beginCallback(bool wake) noexcept;
    void endCallback() noexcept;
    // Audio thread: the time finish() spent waiting for workers' tasks, and the time workers spent running tasks,
    // since the last call (nanoseconds). Auto weighs one against the other (Engine::reportLoad).
    void takeTimes(int64_t& waitNs, int64_t& workerNs) noexcept;
    // Audio thread: the callback's duration and period, for the performance hint (atomics only).
    void reportWork(int64_t actualNs, int64_t targetNs) noexcept { tuning::hintReport(hint_, actualNs, targetNs); }
    // The platform layer, once the device runs: whether the callback thread is in MMCSS "Pro Audio" (Windows).
    void setCallbackMmcss(bool mmcss) noexcept;

    // Audio thread: task(context, i) for every i in [0, count), on this thread and the workers. begin() publishes
    // (the caller may then do other work), finish() claims what is left and returns once every task has run. With
    // no workers, or fewer than two tasks, finish() runs every task here in index order.
    void begin(Task task, void* context, uint32_t count) noexcept override;
    void finish() noexcept override;

    // The little-core offload (2026-12-09; OffloadRule below). Audio thread, before a callback's graph runs: while
    // on, a level with even one parallel node goes to the workers (minTasks 1), and the caller claims none of a run's
    // tasks: it runs the level's serial nodes, then spins until the workers are done (the pool's protocol), unless no
    // task of the run has been claimed for `stallNs` (a worker preempted, or still waking): then it claims the next one
    // itself, and so on. With no active worker nothing is offloaded. A task a worker has claimed cannot be taken
    // back (the level needs its output): once the callback (beginCallback to endCallback; outside one, no cap) has
    // run for `lateNs` (its frames' budget) while it waits
    // on one, it is late: the rest of the callback runs as the pool does (this thread claims too), and the late
    // count tells the rule, which stops offloading (A14: the workers are time-sharing on Android, 1.1.2, and a
    // preempted one holds the callback up).
    void setOffload(bool on, int64_t stallNs, int64_t lateNs) noexcept {
        offload_ = on;
        const int64_t scale = test_.timingScale.load(std::memory_order_relaxed);
        stallNs_ = scale > 1 ? stallNs * scale : stallNs;
        lateNs_ = scale > 1 ? lateNs * scale : lateNs;
    }
    bool offloading() const noexcept { return offload_; }
    uint32_t minTasks() const noexcept override { return offload_ && count_ != 0 ? 1u : 2u; }
    // Audio thread, once per callback (Engine::reportLoad): since the last call, the offloaded tasks the workers ran,
    // how many of them on a fast core (Big or Other: each worker reads its core after such a task, once the task is
    // done, so the system call never holds the level), the most tasks one offloaded level had, the tasks the caller
    // claimed after a stall, the callbacks that went late waiting on a worker, and the caller's offload wait.
    // takeTimes leaves offloaded runs out (Auto weighs its own levels' wait, not the offload's).
    struct OffloadStats {
        uint32_t tasks = 0, fastTasks = 0, maxTasks = 0, steals = 0, late = 0;
        int64_t waitNs = 0;
    };
    OffloadStats takeOffloadStats() noexcept;
    // Audio thread: the kind of core the callback ran on at its latest sample (Live: every kCoreSampleEvery
    // callbacks; Unknown off a live pool, unless a test set it).
    tuning::CoreKind callbackKind() const noexcept;
    // The callback's core is read every kCoreSampleEvery callbacks: [Fact, bionic main's libc/bionic/sched_getcpu.cpp
    // and Linux's arch/arm64/kernel/vdso/vdso.lds.S, read 2026-12-09] on Android arm64 sched_getcpu is the getcpu
    // system call (the arm64 vDSO has no getcpu), so it is not read each callback; the rule's shares average over a
    // second anyway.
    static constexpr uint32_t kCoreSampleEvery = 8;

    // Diagnostics (any thread): the callback's last core (-1 unknown), the tuning the workers managed (OR of
    // tuning::kApplied*), whether the callback is in MMCSS, and whether a performance hint session is open.
    int callbackCpu() const noexcept { return callbackCpu_.load(std::memory_order_relaxed); }
    uint32_t workerTuning() const noexcept { return tuned_.load(std::memory_order_relaxed); }
    uint32_t callbackTuning() const noexcept { return callbackApplied_.load(std::memory_order_relaxed); }
    bool callbackMmcss() const noexcept { return mmcss_.load(std::memory_order_relaxed); }
    bool hintActive() const noexcept { return tuning::hintActive(hint_); }
    tuning::HintState hintState() const noexcept { return tuning::hintState(hint_); }
    tuning::HintDiagnostics hintDiagnostics() const noexcept { return tuning::hintDiagnostics(hint_); }
    // The callback's scheduling as it last described itself (SCHED_* on POSIX, 0 elsewhere or before a callback).
    int callbackPolicy() const noexcept { return cbPolicy_.load(std::memory_order_relaxed); }
    int callbackNice() const noexcept { return cbNice_.load(std::memory_order_relaxed); }
    // The utilization clamp (tuning::probeUtilMin; Live, Android): the callback's (set by the first worker, by the
    // callback's thread id, whenever the callback describes itself anew) and the workers' (the last answer, and how
    // many workers have a floor now).
    tuning::UtilClamp callbackClamp() const noexcept { return loadClamp(cbClamp_); }
    tuning::UtilClamp workerClamp() const noexcept { return loadClamp(wkClamp_); }
    uint32_t workersClamped() const noexcept { return wkClamped_.load(std::memory_order_relaxed); }

    // Tests only: each worker waits a pseudo-random 0..maxMicros microseconds before each task it claims (and
    // before claiming), so the order and overlap of tasks vary from run to run.
    void setDelayForTest(uint32_t maxMicros) noexcept { delayMicros_.store(maxMicros, std::memory_order_relaxed); }
    // Tests only: each worker waits `micros` after it claims a task and before it runs it, and the caller lets a
    // worker claim first, so the caller waits for the workers (Auto's measure of a pool that costs more than it gives).
    void setHoldForTest(uint32_t micros) noexcept { holdMicros_.store(micros, std::memory_order_relaxed); }
    // Tests only: a worker preempted mid-level now and then. Every `everyCallbacks` callbacks (beginCallback), the
    // next task a worker claims waits `micros` first (the caller lets one claim first), so that callback waits for
    // it while the others don't.
    void setPreemptForTest(uint32_t micros, uint32_t everyCallbacks) noexcept {
        preemptEvery_.store(everyCallbacks, std::memory_order_relaxed);
        preemptMicros_.store(micros, std::memory_order_relaxed);
    }
    // Tests only: tasks the workers (not the caller) have run since start().
    uint64_t workerTasksForTest() const noexcept { return workerTasks_.load(std::memory_order_relaxed); }
    // The little-core offload's test hooks (tests and caw_bench --little; never set by the app: all of them default to
    // off and cost the audio thread one relaxed load each): the callback's core kind (Unknown: the sampled core's),
    // the kind the workers report after an offloaded task (Unknown: their own core's), and a callback that is
    // `factor` times slower than it is: at endCallback it spins (factor - 1) times its own time in the callback (its
    // time since beginCallback less its waits for workers), as a core that much slower would have taken.
    void setCallbackKindForTest(tuning::CoreKind kind) noexcept { test_.callbackKind.store(static_cast<uint8_t>(kind), std::memory_order_relaxed); }
    void setWorkerKindForTest(tuning::CoreKind kind) noexcept { test_.workerKind.store(static_cast<uint8_t>(kind), std::memory_order_relaxed); }
    void setCallbackSlowForTest(double factor) noexcept { test_.slow.store(static_cast<float>(factor), std::memory_order_relaxed); }
    // Engine-level tests on a shared machine: stretch the stall and late caps `scale` times, so a worker the host
    // descheduled isn't read as a slow core (the rule's handling of steals and late callbacks has its own tests).
    void setOffloadTimingScaleForTest(int64_t scale) noexcept { test_.timingScale.store(scale, std::memory_order_relaxed); }

private:
    void loop(uint32_t lane) noexcept;
    bool claimOne(uint32_t lane) noexcept;  // claims and runs one task of the current run; false when none is left
    void publishWake() noexcept;
    void noteCallbackThread() noexcept;

    std::vector<std::thread> threads_;
    uint32_t count_ = 0;
    Kind kind_ = Kind::Offline;
    uint64_t startId_ = 0;  // unique per start(): a callback thread notes itself once per start
    // The current run: its epoch (high 32 bits), task count (next 16) and next unclaimed index (low 16), in one word
    // so a claim from an earlier run can never take an index of this one.
    std::atomic<uint64_t> claim_{0};
    std::atomic<uint32_t> done_{0};      // tasks of the current run that have finished
    std::atomic<uint32_t> wake_{0};      // bumped for each run and each callback; the workers wait on it
    std::atomic<uint32_t> sleepers_{0};
    std::atomic<int64_t> spinUntil_{0};  // steady-clock ns: workers spin until then (INT64_MAX in a callback)
    std::atomic<bool> stop_{false};
    std::atomic<bool> parked_{false};
    std::atomic<uint32_t> active_{kMaxWorkers};
    std::atomic<uint32_t> delayMicros_{0};
    std::atomic<uint32_t> holdMicros_{0};
    std::atomic<uint32_t> preemptMicros_{0}, preemptEvery_{0};
    std::atomic<bool> preemptArmed_{false};
    uint32_t preemptCount_ = 0;  // audio thread: callbacks counted for setPreemptForTest
    std::atomic<uint64_t> workerTasks_{0};
    std::atomic<int64_t> workerNs_{0};   // task time on the workers since takeTimes (offloaded runs apart)
    // The little-core offload: the caller's switch and stall (audio thread), the run being offloaded (written before
    // it is published, read by a worker after its claim), and the stats takeOffloadStats hands on.
    bool offload_ = false;
    int64_t stallNs_ = 0, lateNs_ = 0;
    bool runOffload_ = false;
    std::atomic<uint32_t> offTasks_{0}, offFast_{0};
    uint32_t offMax_ = 0, offSteals_ = 0, offLate_ = 0;  // audio thread
    int64_t offWaitNs_ = 0;                              // audio thread
    // The offload's test hooks (set*ForTest above), together.
    struct OffloadTestHooks {
        std::atomic<uint8_t> callbackKind{0}, workerKind{0};
        std::atomic<float> slow{0.0f};
        std::atomic<int64_t> timingScale{0};
    };
    OffloadTestHooks test_;
    // Audio thread: this callback's start (the offload's late cap) and its waits (setCallbackSlowForTest).
    int64_t cbStartNs_ = 0, cbWaitNs_ = 0;
    int64_t waitNs_ = 0;                 // audio thread: finish()'s wait since takeTimes
    uint32_t epoch_ = 0;                 // audio thread: the last run's epoch
    uint32_t pending_ = 0;               // audio thread: the task count begin() was given
    bool published_ = false;             // audio thread: begin() handed them to the workers
    static constexpr uint32_t kStopping = 0xFFFFu;  // active_ while stop() joins
    uint32_t callbacks_ = 0;             // audio thread: callbacks since start, for the core sample
    // Read by a worker only after it claimed an index of the run (the claim acquires what begin() wrote before
    // publishing), and written by begin() only after every task of the last run finished.
    Task task_ = nullptr;
    void* context_ = nullptr;
    // Tuning (Live): the callback thread as it described itself, published by a generation; the workers' ids.
    std::atomic<uint32_t> callbackGen_{0};
    std::atomic<int32_t> cbTid_{0};
    std::atomic<int> cbPolicy_{0}, cbPriority_{0}, cbNice_{0};
    std::atomic<bool> mmcss_{false};
    std::atomic<uint32_t> callbackApplied_{0};
    std::atomic<int32_t> workerTids_[kMaxWorkers] = {};
    std::atomic<uint32_t> tidsReady_{0};
    std::atomic<uint32_t> tuned_{0};
    std::atomic<int> callbackCpu_{-1};
    tuning::Hint* hint_ = nullptr;
    struct ClampSlot {
        std::atomic<uint8_t> state{0};
        std::atomic<int> error{0};
        std::atomic<int32_t> utilMin{-1};
    };
    static void storeClamp(ClampSlot& to, const tuning::UtilClamp& c) noexcept {
        to.error.store(c.error, std::memory_order_relaxed);
        to.utilMin.store(c.utilMin, std::memory_order_relaxed);
        to.state.store(static_cast<uint8_t>(c.state), std::memory_order_release);
    }
    static tuning::UtilClamp loadClamp(const ClampSlot& from) noexcept {
        tuning::UtilClamp c;
        c.state = static_cast<tuning::ClampState>(from.state.load(std::memory_order_acquire));
        c.error = from.error.load(std::memory_order_relaxed);
        c.utilMin = from.utilMin.load(std::memory_order_relaxed);
        return c;
    }
    ClampSlot cbClamp_, wkClamp_;
    std::atomic<uint32_t> wkClamped_{0};
};

// The little-core offload's decision (2026-12-09; docs/engine-performance.md A14), portable and audio-thread only
// (no allocation, no lock, no system call). [Fact, the owner's Benchmarks of 2026-12-03 and 2026-12-09] On the
// Galaxy S22+ AAudio's real-time callback lands on a little core (A510) or a big one from stream to stream, and the
// same work then costs 2.5-7 times as much. [Assumption, until a phone Benchmark shows "offload"'s
// worker_fast_share] the mix pool's workers (time-sharing, placed by the scheduler by their load) run on the big
// cores meanwhile; the trial and On check it. One heavy track never used the pool (its levels have one busy node
// each). While the callback runs on a little core and its load is high, the callback hands every level with a
// parallel node to the workers and spins until they are done (MixPool::setOffload); a trial measures whether that
// pays, and it stops again when it doesn't, when the callback is on a fast core, or when the song is light enough
// for the little core (the little core is the cheapest place to run it: heat). The callback's spinning is a power
// cost the trial does not weigh (A14).
// Off: not offloading. Engages after the callback's averaged load stays above kOnLoad for kOnSeconds, or at once
//   on its peaks (kPeakCount callbacks over kPeakLoad within about kPeakSeconds), while over kLittleShare of the
//   callbacks (averaged over kShareSeconds) ran on a little core: Trial, against the serial load before it.
// Trial: offloading; kSettleSeconds left out (the workers waking, the big core's clock rising), then the mean load
//   over kTrialSeconds. Kept (On) when it is under kPays times the serial load and at least kFastShare of the tasks
//   ran on a fast core (a task the callback took back after a stall counts as not fast); else Wait. Back to Off (no
//   wait) once under kLittleShare of the callbacks run on a little core: the trial measures nothing then.
// On: offloading. Off once the callback is on a little core for under kLeaveShare of the callbacks; Wait for
//   kRetrySeconds (not counted a stop) once the load it would have serially (the load now over the trial's gain)
//   stays under kOffLoad for kOffSeconds, so a song near the line can't cycle; a stop (Wait, longer each time) once
//   the tasks' fast share falls under kFastShare (the workers on slow cores too, or the callback taking most tasks
//   back), once the load (averaged over kShareSeconds) stays above the trial's serial baseline for kLoseSeconds (the
//   big cores throttled or busy: it no longer pays), or at once when a callback went late waiting on a worker.
// Trial and On stop at once on a late callback too (MixPool::setOffload's late cap).
// Wait: not offloading, for the retry wait (kRetrySeconds, doubling after each failed trial or stop to kRetryMost,
//   back to kRetrySeconds once a trial is kept); then Off.
// Every way into Off starts the serial load's average and the engage counters again.
class OffloadRule {
public:
    enum class State : uint8_t { Off = 0, Trial = 1, On = 2, Wait = 3 };
    static const char* stateName(State s) noexcept;
    static constexpr double kOnLoad = 0.5, kOnSeconds = 0.5;
    static constexpr double kPeakLoad = 0.8, kPeakCount = 2.5, kPeakSeconds = 1.0;
    static constexpr double kLittleShare = 0.5, kLeaveShare = 0.25, kShareSeconds = 1.0;
    static constexpr double kSettleSeconds = 0.3, kTrialSeconds = 1.0, kPays = 0.8, kFastShare = 0.5;
    static constexpr double kOffLoad = 0.3, kOffSeconds = 5.0, kLoseSeconds = 1.5;
    static constexpr double kRetrySeconds = 10.0, kRetryMost = 80.0;

    // One callback's measurements: its load (its time over its frames' budget, per frame rendered), the engine's
    // averaged load, its length, the core kind it ran on, and the pool's offload stats for it.
    struct Sample {
        double load = 0, loadAvg = 0, dt = 0;
        tuning::CoreKind kind = tuning::CoreKind::Unknown;
        MixPool::OffloadStats stats;
    };
    void update(const Sample& s) noexcept;
    void reset() noexcept;
    State state() const noexcept { return state_; }
    bool on() const noexcept { return state_ == State::Trial || state_ == State::On; }
    // The workers the offload wants taking tasks: the most tasks a level had over the last second or two, at least
    // one, at most `all` (workers that would never get a task sleep instead of spinning).
    uint32_t workers(uint32_t all) const noexcept;
    // Any thread (caw_audio_threads' "offload"): published at the end of each update.
    struct Report {
        std::atomic<uint8_t> state{0};
        std::atomic<uint32_t> trials{0}, kept{0}, stops{0};
        std::atomic<uint64_t> steals{0}, late{0};
        std::atomic<float> gain{0}, littleShare{0}, fastShare{1}, serialLoad{0};
    };
    const Report& report() const noexcept { return report_; }

private:
    void enter(State s, double serial) noexcept;
    void fail() noexcept;
    void toOff() noexcept;  // Off, with the serial average and the engage counters started again
    State state_ = State::Off;
    double dt_ = -1, shareKeep_ = 0, peakKeep_ = 0;  // the decays for the last callback length
    double littleShare_ = 0, fastShare_ = 1, serialAvg_ = 0, serialWeight_ = 0;
    double onAvg_ = 0, onWeight_ = 0, loseSeconds_ = 0;  // On: the offloaded load's average, time over the baseline
    double peakCount_ = 0, overSeconds_ = 0;
    double baseline_ = 0, gain_ = 1, elapsed_ = 0, trialSum_ = 0, trialTime_ = 0;
    double offSeconds_ = 0, waitLeft_ = 0, retry_ = kRetrySeconds;
    uint32_t peakTasks_ = 0, lastPeakTasks_ = 0;
    double peakWindow_ = 0;
    Report report_;
};

}  // namespace caw

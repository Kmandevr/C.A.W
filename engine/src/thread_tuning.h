// Audio-thread scheduling and core-aware pool sizing (speed phase 5d): the portable face of engine/platform/thread_tuning_*.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>

// Everything here is best effort: a call the system refuses, or one it does not have (an older Android, Windows or
// kernel), changes nothing and reports nothing applied; the engine runs as before. The platform parts load what
// they use at run time (dlopen, GetProcAddress), so one build runs on every supported system version.
namespace caw::tuning {

// How fast a core is next to the machine's fastest: Big (the fast tier of a hybrid machine: Arm big and prime cores,
// Intel P-cores), Little (Arm little cores, Intel E-cores), Other (every core is the same kind), Unknown.
enum class CoreKind : uint8_t { Unknown = 0, Big = 1, Little = 2, Other = 3 };
const char* coreKindName(CoreKind kind) noexcept;

struct Topology {
    uint32_t cores = 0;     // logical processors the process can use (0: unknown)
    uint32_t fast = 0;      // of them, Big (hybrid) or every one (not hybrid)
    bool hybrid = false;    // more than one kind of core was read
    uint64_t fastMask = 0;  // the fast cores' numbers (the first 64), for worker affinity
    // How the kinds were read: "cpu_capacity", "cpuinfo_max_freq", "EfficiencyClass" or "none".
    const char* source = "none";
};
// Read once (sysfs, GetSystemCpuSetInformation) on first use, then cached; any thread, not the audio callback.
const Topology& topology() noexcept;
CoreKind coreKind(int cpu) noexcept;  // from topology(); Unknown for a core it does not know

// Portable (thread_tuning.cpp), for the platform parts and tests: sorts cores into kinds from one number per core
// (cpu_capacity, a top clock or an EfficiencyClass: larger is faster). Cores within 15% of the slowest are Little
// and the rest Big when they differ by more than that; otherwise every core is Other. kinds[i] gets cpus[i]'s.
Topology classifyCores(const int* cpus, const int64_t* values, size_t count, const char* source,
                       CoreKind* kinds) noexcept;

// The mix pool's workers for this machine (callback included in the count of busy cores): the fast cores less one
// (the callback's), at most cores - 2 on a machine of 4 or fewer cores (one core left for the system and the app),
// at most `cap`, and 0 where the count is unknown or 1.
uint32_t poolWorkers(const Topology& t, uint32_t cap) noexcept;

// Callback-safe (no allocation, lock or blocking call): the core the calling thread runs on now, -1 if unknown.
int currentCpu() noexcept;

// A core's clock now and its top clock, in kHz (-1 where unreadable: no cpufreq, or the system denies it).
// Reads files (sysfs) or asks the power API: never on the audio thread.
struct CoreClock {
    int64_t currentKHz = -1;
    int64_t maxKHz = -1;
};
CoreClock coreClock(int cpu) noexcept;

// What a tuning call managed, as bits.
enum : uint32_t {
    kAppliedPriority = 1u << 0,   // a higher time-sharing priority (nice, THREAD_PRIORITY_*)
    kAppliedRealtime = 1u << 1,   // a real-time policy (SCHED_FIFO)
    kAppliedAffinity = 1u << 2,   // kept to the fast cores (sched_setaffinity, CPU sets)
    kAppliedMmcss = 1u << 3,      // MMCSS "Pro Audio" (AvSetMmThreadCharacteristicsW)
    kAppliedNoThrottle = 1u << 4, // opted out of power throttling (Windows ThreadPowerThrottling)
};

// The audio callback's thread as the callback itself sees it: read once per thread (cheap, non-blocking calls:
// its id, policy and priority) and again only when the system moves the stream to another thread. Workers are
// never given a priority above it (a spinning worker above the callback could starve it on a shared core).
struct CallbackThread {
    bool known = false;
    int32_t tid = 0;        // the kernel's thread id (Linux, Android), else 0
    int policy = 0;         // SCHED_* (POSIX), else 0
    int priority = 0;       // its real-time priority (POSIX), or its THREAD_PRIORITY_* (Windows)
    int nice = 0;           // its nice value (Linux, Android)
    bool mmcss = false;     // in MMCSS "Pro Audio" (Windows; the platform layer says so: miniaudio's handle)
    uint32_t applied = 0;   // what describeCallbackThread did to it (kAppliedNoThrottle on Windows)
};
// On the callback thread, once per thread. Also opts it out of power throttling on Windows.
CallbackThread describeCallbackThread() noexcept;

// A worker's own tuning, on the worker, outside any task: priority relative to the callback's (never above it),
// affinity to the fast cores on a hybrid machine, MMCSS and no power throttling on Windows. untuneWorker undoes
// what needs undoing (MMCSS) before the worker ends.
struct WorkerState {
    void* mmcss = nullptr;
    uint32_t applied = 0;
};
uint32_t tuneWorker(const CallbackThread& callback, WorkerState& state) noexcept;
void untuneWorker(WorkerState& state) noexcept;
int32_t currentThreadId() noexcept;  // the kernel's id of the calling thread (Linux, Android), else 0
// The calling thread's scheduling now (policy, priority, nice; tid and known), read without changing anything.
CallbackThread describeThread() noexcept;

// Play-ahead's render thread (play_ahead.h). It fills rings about 300 ms deep, so it needs throughput, not the
// callback's latency: by default it is a time-sharing thread whatever the callback is, so the scheduler places it
// by how busy it is. [Fact, docs.kernel.org "Energy Aware Scheduling" and "Capacity Aware Scheduling", read
// 2026-12-02] EAS places only CFS (time-sharing) tasks, by utilization; a CFS task whose utilization outgrows its
// core is a misfit that the load balancer moves to a core with more capacity; a real-time task is placed at wake-up
// only by its uclamp_min against a core's capacity, and no utilization of its own moves it up. Modes:
// Throughput (default): time-sharing, nice kAheadNice or the nearest the system allows, never above a time-sharing
//   callback's; Windows THREAD_PRIORITY_ABOVE_NORMAL, no MMCSS; the fast cores on a hybrid desktop as the workers.
// Callback: the 1.1.3-alpha.13 way, the mix pool's tuneWorker (a step below a real-time callback on desktop Linux,
//   urgent audio nice -19 on Android, MMCSS with the callback on Windows).
// Fast: Throughput, and kept to the fast cores on Android too (sched_setaffinity, a mask: never one core).
// Chosen by CAW_AHEAD_THREAD=throughput|callback|fast (read once), or setAheadMode (tests, a host).
enum class AheadMode : uint8_t { Throughput = 0, Callback = 1, Fast = 2 };
const char* aheadModeName(AheadMode mode) noexcept;
bool parseAheadMode(const char* text, AheadMode& mode) noexcept;  // false (mode unchanged) for anything else
AheadMode aheadMode() noexcept;            // setAheadMode's, else the environment's, else Throughput
void setAheadMode(AheadMode mode) noexcept;
constexpr int kAheadNice = -10;            // [Proposal] below the workers' -19, above the app's UI (-2 .. -8)

// Portable, for the platform parts and tests: what the ahead thread asks for, given the callback and the machine.
struct AheadPlan {
    bool followCallback = false;  // Callback mode: tuneWorker decides
    bool realtime = false;        // never in the other modes
    int nice = 0;                 // POSIX: the nice to ask for (lower is more)
    int winPriority = 0;          // Windows: the THREAD_PRIORITY_* to ask for
    bool fastCores = false;       // ask to be kept to the fast cores
};
AheadPlan planAhead(AheadMode mode, const CallbackThread& callback, bool android, const Topology& t) noexcept;

// The ahead thread as it last reported itself, for caw_audio_threads' "ahead" (written by that thread only).
struct AheadReport {
    std::atomic<int> mode{-1};          // AheadMode once tuned; -1 before (or no thread)
    std::atomic<int> policy{-1}, priority{0}, nice{0};
    std::atomic<uint32_t> applied{0};   // kApplied* bits
    std::atomic<int> cpu{-1};           // the core of its latest batch
    std::atomic<uint64_t> batches{0}, fastBatches{0};  // batches sampled, and of them on a fast core
    // The ahead thread, after a batch: its core now (cheap: sched_getcpu, GetCurrentProcessorNumber).
    void sample() noexcept;
};
// The platform part of tuneAhead (not Callback mode): applies the plan, undoing what an earlier mode set that it
// does not want (real time, MMCSS, a nice below its own, the fast cores).
uint32_t applyAheadPlan(const AheadPlan& plan, WorkerState& state) noexcept;
// On the ahead thread, outside any render: tunes it for `mode` against the callback and fills `report`.
uint32_t tuneAhead(AheadMode mode, const CallbackThread& callback, WorkerState& state, AheadReport& report) noexcept;

// A utilization clamp (Linux 5.3+: sched_setattr with SCHED_FLAG_UTIL_CLAMP_MIN; docs.kernel.org "Utilization
// Clamping", read 2026-11-27): a floor under the utilization schedutil picks the core's clock from and that EAS
// places the thread by, without busy work. Asked for on Android only (2026-11-27 probe: the phone's callback runs
// on a little core at ~43 % clock, its hint session refused), for time-sharing threads only: a real-time thread's
// default floor is 1024, and the kernel keeps a floor set while time-sharing across a change to real time, so a
// thread that becomes real-time has its floor reset (audio review, 2026-11-28). Never from the audio callback
// (sched_setattr can take the kernel's cpuset lock): a worker sets the callback's, by its thread id, outside any
// task, and each worker its own. Reported in caw_audio_threads' "util_clamp". Applied: raised and read back;
// Kept: already as high; Reset: back to the system default (a thread now real-time); Refused: the system said no
// (`error` is its errno); Unsupported: no such call or no uclamp in the kernel; None: not asked.
enum class ClampState : uint8_t { None = 0, Applied = 1, Kept = 2, Refused = 3, Unsupported = 4, Reset = 5 };
const char* clampStateName(ClampState state) noexcept;
struct UtilClamp {
    ClampState state = ClampState::None;
    int error = 0;        // errno of the refused call
    int32_t utilMin = -1; // the thread's util_min as read back afterwards (-1: unknown)
};
constexpr uint32_t kUtilMinRequest = 512;  // of 1024: [Assumption] enough to leave the littles' lowest clocks
// Thread `tid`'s util_min raised to at least `utilMin` (0: the calling thread; its policy, priority and nice kept).
// Linux and Android; elsewhere Unsupported. A few system calls: never on the audio callback.
UtilClamp raiseUtilMin(int32_t tid, uint32_t utilMin) noexcept;
// Thread `tid`'s floor back to the system default (-1, Linux 5.11+; else the real-time default, 1024).
UtilClamp resetUtilMin(int32_t tid) noexcept;
// What the engine's threads do (Android; None elsewhere, nothing changed): a time-sharing thread raised to
// kUtilMinRequest, a real-time one that `clamped` (this code raised it before) reset; else None.
UtilClamp probeUtilMin(int32_t tid, bool realtime, bool clamped) noexcept;

// A performance hint session (Android 13+: ADPF APerformanceHint) for the callback and the workers, with the
// callback period as its target. The system calls (create, set threads, report) run on the hint's own thread,
// never on the callback or a worker: the callback only stores numbers (hintReport: each callback's own duration,
// all of them reported in order, at most the newest 64 between two of the hint thread's turns). Where the system
// refuses the group, the callback alone is asked for. Null where there is none.
// A worker thread's short naps at about the time asked (play-ahead's thread, PlayAhead::run). On Windows a plain
// Sleep or sleep_for of 1 ms lasts the system timer's period, about 15.6 ms unless something raised its resolution;
// there a high-resolution waitable timer (CreateWaitableTimerExW with CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, Windows
// 10 version 1803 and later, as platform/midi_out_windows.cpp uses) wakes on time without changing the system's
// timer for every process. Elsewhere (and on older Windows) it is sleep_for. Opened and used on the thread itself.
struct Napper;
Napper* napOpen() noexcept;               // null: sleep_for
void nap(Napper* napper, int64_t ns) noexcept;
void napClose(Napper* napper) noexcept;

struct Hint;
Hint* hintOpen() noexcept;                    // control thread: starts the hint's thread (the session comes later)
void hintClose(Hint* hint) noexcept;          // control thread: closes the session and joins its thread
void hintThreads(Hint* hint, const int32_t* tids, size_t count) noexcept;  // any thread, no allocation
void hintReport(Hint* hint, int64_t actualNs, int64_t targetNs) noexcept;  // callback-safe: atomics only
bool hintActive(const Hint* hint) noexcept;   // a session is open on the threads last given

// Why a hint is or isn't open, for caw_audio_threads' "hint_state": None (no hint API: not Android, or older than
// Android 13), Waiting (no callback seen yet, or a retry is due), On, Failed (the system refused the session; tried
// again after hintRetryNs), Unsupported (the system refused it and says it has no hint sessions).
// A session is asked for whatever the callback's scheduling policy: a shared or Bluetooth AAudio stream's callback
// is not real-time and gets one too (#234; the NDK and the system service ask only that the threads be the app's).
enum class HintState : uint8_t { None = 0, Waiting = 1, On = 2, Failed = 3, Unsupported = 4 };
const char* hintStateName(HintState state) noexcept;
HintState hintState(const Hint* hint) noexcept;
// The 1.1.2 audit's diagnostics, for caw_audio_threads' "hint_diag": the Android API level (0 elsewhere), whether
// APerformanceHint_isFeatureSupported exists and what it said for hint sessions (-1 not asked: missing, or the hint's
// thread has not looked yet), and the raw preferred update rate (getPreferredUpdateRateNanos; -1 unknown, as the S22+
// reports when its Power HAL has no hint sessions).
struct HintDiagnostics {
    int sdk = 0;
    bool featureCall = false;
    int feature = -1;
    int64_t preferredRateNs = -1;
};
HintDiagnostics hintDiagnostics(const Hint* hint) noexcept;
// Portable, for the platform part and tests. Whether the system says it has no hint sessions: Android 16's
// APerformanceHint_isFeatureSupported(APERF_HINT_SESSIONS) when there is one (`feature`: 1 yes, 0 no, -1 unknown),
// else a preferred update rate of 0 or less (the platform reports -1 when its power HAL has none).
bool hintUnsupported(int feature, int64_t preferredRateNs) noexcept;
// After `failures` refused sessions in a row (1 or more): the wait before the next try, 1 s doubling to 30 s.
int64_t hintRetryNs(uint32_t failures) noexcept;

}  // namespace caw::tuning

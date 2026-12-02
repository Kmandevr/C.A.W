// Speed phase 5d, portable part: sorting cores into kinds and the mix pool's worker count (thread_tuning.h).
#include "thread_tuning.h"

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>

namespace caw::tuning {

const char* coreKindName(CoreKind kind) noexcept {
    switch (kind) {
        case CoreKind::Big: return "big";
        case CoreKind::Little: return "little";
        case CoreKind::Other: return "other";
        case CoreKind::Unknown: break;
    }
    return "unknown";
}

Topology classifyCores(const int* cpus, const int64_t* values, size_t count, const char* source,
                       CoreKind* kinds) noexcept {
    Topology t;
    t.cores = static_cast<uint32_t>(count);
    t.source = source;
    int64_t lo = 0, hi = 0;
    bool any = false;
    for (size_t i = 0; i < count; ++i) {
        if (values[i] <= 0) continue;
        lo = any ? std::min(lo, values[i]) : values[i];
        hi = any ? std::max(hi, values[i]) : values[i];
        any = true;
    }
    // Hybrid when the fastest is more than 15% faster than the slowest; each core within 15% of the slowest is Little.
    t.hybrid = any && hi * 100 > lo * 115;
    for (size_t i = 0; i < count; ++i) {
        CoreKind k = CoreKind::Other;
        if (!any || values[i] <= 0) k = t.hybrid ? CoreKind::Unknown : CoreKind::Other;
        else if (t.hybrid) k = values[i] * 100 > lo * 115 ? CoreKind::Big : CoreKind::Little;
        if (kinds) kinds[i] = k;
        const bool fast = t.hybrid ? k == CoreKind::Big : true;
        if (fast) {
            ++t.fast;
            if (cpus[i] >= 0 && cpus[i] < 64) t.fastMask |= uint64_t{1} << cpus[i];
        }
    }
    if (!any) t.source = "none";
    return t;
}

const char* clampStateName(ClampState state) noexcept {
    switch (state) {
        case ClampState::Applied: return "applied";
        case ClampState::Kept: return "kept";
        case ClampState::Refused: return "refused";
        case ClampState::Unsupported: return "unsupported";
        case ClampState::Reset: return "reset";
        case ClampState::None: break;
    }
    return "none";
}

const char* hintStateName(HintState state) noexcept {
    switch (state) {
        case HintState::Waiting: return "waiting";
        case HintState::On: return "on";
        case HintState::Failed: return "failed";
        case HintState::Unsupported: return "unsupported";
        case HintState::None: break;
    }
    return "none";
}

bool hintUnsupported(int feature, int64_t preferredRateNs) noexcept {
    if (feature >= 0) return feature == 0;
    return preferredRateNs <= 0;
}

int64_t hintRetryNs(uint32_t failures) noexcept {
    constexpr int64_t kFirst = 1'000'000'000, kMost = 30'000'000'000;
    if (failures <= 1) return kFirst;
    int64_t wait = kFirst;
    for (uint32_t i = 1; i < failures && wait < kMost; ++i) wait *= 2;
    return std::min(wait, kMost);
}

const char* aheadModeName(AheadMode mode) noexcept {
    switch (mode) {
        case AheadMode::Callback: return "callback";
        case AheadMode::Fast: return "fast";
        case AheadMode::Throughput: break;
    }
    return "throughput";
}

bool parseAheadMode(const char* text, AheadMode& mode) noexcept {
    if (!text) return false;
    for (AheadMode m : {AheadMode::Throughput, AheadMode::Callback, AheadMode::Fast})
        if (std::strcmp(text, aheadModeName(m)) == 0) {
            mode = m;
            return true;
        }
    return false;
}

namespace {
std::atomic<int> gAheadMode{-1};  // setAheadMode's; -1: the environment's
}

AheadMode aheadMode() noexcept {
    const int set = gAheadMode.load(std::memory_order_relaxed);
    if (set >= 0) return static_cast<AheadMode>(set);
    static const AheadMode fromEnv = [] {
        AheadMode m = AheadMode::Throughput;
        parseAheadMode(std::getenv("CAW_AHEAD_THREAD"), m);
        return m;
    }();
    return fromEnv;
}

void setAheadMode(AheadMode mode) noexcept { gAheadMode.store(static_cast<int>(mode), std::memory_order_relaxed); }

AheadPlan planAhead(AheadMode mode, const CallbackThread& cb, bool android, const Topology& t) noexcept {
    AheadPlan p;
    if (mode == AheadMode::Callback) {
        p.followCallback = true;
        return p;
    }
    // POSIX SCHED_FIFO (1) and SCHED_RR (2); Windows reports 0. Below a real-time callback any nice is; below a
    // time-sharing one, no better than its nice.
    const bool callbackRealtime = cb.policy == 1 || cb.policy == 2;
    p.nice = callbackRealtime || !cb.known ? kAheadNice : std::max(kAheadNice, cb.nice);
    // THREAD_PRIORITY_ABOVE_NORMAL (1), never above the callback's (an MMCSS callback is far above it).
    p.winPriority = cb.mmcss ? 1 : std::clamp(cb.priority, 0, 1);
    p.fastCores = t.hybrid && t.fastMask != 0 && t.fast < t.cores && (!android || mode == AheadMode::Fast);
    return p;
}

void AheadReport::sample() noexcept {
    const int c = currentCpu();
    cpu.store(c, std::memory_order_relaxed);
    batches.fetch_add(1, std::memory_order_relaxed);
    const CoreKind k = coreKind(c);
    if (k == CoreKind::Big || k == CoreKind::Other) fastBatches.fetch_add(1, std::memory_order_relaxed);
}

uint32_t tuneAhead(AheadMode mode, const CallbackThread& cb, WorkerState& state, AheadReport& report) noexcept {
#if defined(__ANDROID__)
    constexpr bool android = true;
#else
    constexpr bool android = false;
#endif
    const AheadPlan plan = planAhead(mode, cb, android, topology());
    const uint32_t applied = plan.followCallback ? tuneWorker(cb, state) : applyAheadPlan(plan, state);
    const CallbackThread me = describeThread();
    report.policy.store(me.policy, std::memory_order_relaxed);
    report.priority.store(me.priority, std::memory_order_relaxed);
    report.nice.store(me.nice, std::memory_order_relaxed);
    report.applied.store(applied, std::memory_order_relaxed);
    report.mode.store(static_cast<int>(mode), std::memory_order_release);
    return applied;
}

uint32_t poolWorkers(const Topology& t, uint32_t cap) noexcept {
    if (t.cores <= 1) return 0;
    uint32_t fast = t.fast == 0 ? t.cores : t.fast;
    uint32_t w = fast - 1;                     // the callback takes one fast core
    if (t.cores <= 4) w = std::min(w, t.cores - 2);  // leave one core to the system and the app's other threads
    return std::min(w, cap);
}

}  // namespace caw::tuning

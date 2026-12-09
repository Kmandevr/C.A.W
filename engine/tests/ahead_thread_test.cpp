// Play-ahead's render thread scheduling (thread_tuning.h AheadMode): the plan per callback and machine, the mode's
// names and parsing, a real thread tuned and sampled, and caw_audio_threads' "ahead" object.
#include <atomic>
#include <chrono>
#include <functional>
#include <string>
#include <thread>

#include "engine.h"
#include "play_ahead.h"
#include "test.h"
#include "thread_tuning.h"

#if defined(__linux__)
#include <sched.h>
#endif

using namespace caw;

namespace {

// Puts back the mode a test changed.
struct ModeScope {
    tuning::AheadMode was = tuning::aheadMode();
    ~ModeScope() { tuning::setAheadMode(was); }
};

tuning::CallbackThread callback(int policy, int priority, int nice) {
    tuning::CallbackThread cb;
    cb.known = true;
    cb.policy = policy;
    cb.priority = priority;
    cb.nice = nice;
    return cb;
}

tuning::Topology hybridPhone() {
    // The S22+ (2026-12-02 Benchmark): four A510s, three A710s, one X2, by cpu_capacity.
    const int cpus[8] = {0, 1, 2, 3, 4, 5, 6, 7};
    const int64_t capacity[8] = {250, 250, 250, 250, 870, 870, 870, 1024};
    tuning::CoreKind kinds[8];
    return tuning::classifyCores(cpus, capacity, 8, "cpu_capacity", kinds);
}

int noop(void*, AheadTrack&, int) noexcept { return 0; }

}  // namespace

TEST(ahead_thread_plan_is_time_sharing_below_a_real_time_callback) {
    using tuning::AheadMode;
    const tuning::Topology phone = hybridPhone();
    CHECK(phone.hybrid);
    // The phone's callback: SCHED_FIFO (1), nice -16. The ahead thread is time-sharing at kAheadNice, not real time.
    tuning::AheadPlan p = tuning::planAhead(AheadMode::Throughput, callback(1, 2, -16), true, phone);
    CHECK(!p.followCallback);
    CHECK(!p.realtime);
    CHECK_EQ(p.nice, tuning::kAheadNice);
    CHECK(!p.fastCores);  // Android: placement is the scheduler's unless Fast asks
    p = tuning::planAhead(AheadMode::Fast, callback(1, 2, -16), true, phone);
    CHECK(!p.realtime);
    CHECK(p.fastCores);
    // A hybrid desktop keeps the workers' fast-core mask in Throughput.
    p = tuning::planAhead(AheadMode::Throughput, callback(1, 80, 0), false, phone);
    CHECK(!p.realtime);
    CHECK_EQ(p.nice, tuning::kAheadNice);
    CHECK(p.fastCores);
    // SCHED_RR counts as real time too.
    CHECK_EQ(tuning::planAhead(AheadMode::Throughput, callback(2, 10, 0), false, phone).nice, tuning::kAheadNice);
    // Callback mode is the mix pool's workers' tuning (tuneWorker).
    CHECK(tuning::planAhead(AheadMode::Callback, callback(1, 2, -16), true, phone).followCallback);
}

TEST(ahead_thread_plan_never_goes_above_a_time_sharing_callback) {
    using tuning::AheadMode;
    tuning::Topology flat;
    flat.cores = 8;
    flat.fast = 8;
    flat.fastMask = 0xFF;
    // A shared or Bluetooth stream's callback is time-sharing: no better a nice than its own.
    CHECK_EQ(tuning::planAhead(AheadMode::Throughput, callback(0, 0, 0), true, flat).nice, 0);
    CHECK_EQ(tuning::planAhead(AheadMode::Throughput, callback(0, 0, -4), true, flat).nice, -4);
    CHECK_EQ(tuning::planAhead(AheadMode::Throughput, callback(0, 0, -19), true, flat).nice, tuning::kAheadNice);
    CHECK(!tuning::planAhead(AheadMode::Fast, callback(0, 0, 0), true, flat).fastCores);  // one kind of core: no mask
    // Windows: above normal (1), never above the callback's priority; an MMCSS callback is far above it.
    tuning::CallbackThread win = callback(0, 2, 0);
    CHECK_EQ(tuning::planAhead(AheadMode::Throughput, win, false, flat).winPriority, 1);
    win.priority = 0;
    CHECK_EQ(tuning::planAhead(AheadMode::Throughput, win, false, flat).winPriority, 0);
    win.mmcss = true;
    CHECK_EQ(tuning::planAhead(AheadMode::Throughput, win, false, flat).winPriority, 1);
}

TEST(ahead_thread_mode_names_parse_and_set) {
    using tuning::AheadMode;
    ModeScope scope;
    for (AheadMode m : {AheadMode::Throughput, AheadMode::Callback, AheadMode::Fast}) {
        AheadMode parsed = m == AheadMode::Fast ? AheadMode::Throughput : AheadMode::Fast;
        CHECK(tuning::parseAheadMode(tuning::aheadModeName(m), parsed));
        CHECK(parsed == m);
    }
    AheadMode m = AheadMode::Callback;
    CHECK(!tuning::parseAheadMode("realtime", m));
    CHECK(!tuning::parseAheadMode(nullptr, m));
    CHECK(m == AheadMode::Callback);  // unchanged
    CHECK(std::string(tuning::aheadModeName(AheadMode::Throughput)) == "throughput");
    tuning::setAheadMode(AheadMode::Fast);
    CHECK(tuning::aheadMode() == AheadMode::Fast);
}

// A real thread: tuned below a real-time callback, it reports itself time-sharing (on Linux, whatever the thread
// that made it was), and each sample counts a batch.
TEST(ahead_thread_tunes_and_reports_itself) {
    tuning::AheadReport report;
    std::thread t([&] {
        tuning::WorkerState state;
        tuning::tuneAhead(tuning::AheadMode::Throughput, callback(1, 50, 0), state, report);
        report.sample();
        report.sample();
        tuning::untuneWorker(state);
    });
    t.join();
    CHECK_EQ(report.mode.load(), static_cast<int>(tuning::AheadMode::Throughput));
    CHECK_EQ(report.batches.load(), uint64_t{2});
    CHECK(report.fastBatches.load() <= 2);
#if defined(__linux__)
    CHECK_EQ(report.policy.load(), SCHED_OTHER);
    CHECK(report.nice.load() >= tuning::kAheadNice);  // the plan's nice, or a higher one the system allowed
    CHECK(report.cpu.load() >= 0);
#endif
}

// The PlayAhead's own thread tunes itself once it has seen the callback (noteCallback).
TEST(ahead_thread_play_ahead_tunes_after_the_callback) {
    ModeScope scope;
    tuning::setAheadMode(tuning::AheadMode::Throughput);
    PlayAhead a(4096, 1024, true, &noop, nullptr);
    CHECK_EQ(a.report.mode.load(), -1);
    a.noteCallback(0, 1, 50, 0);
    const auto until = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (a.report.mode.load(std::memory_order_acquire) < 0 && std::chrono::steady_clock::now() < until)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    CHECK_EQ(a.report.mode.load(), static_cast<int>(tuning::AheadMode::Throughput));
#if defined(__linux__)
    CHECK_EQ(a.report.policy.load(), SCHED_OTHER);
#endif
}

// caw_audio_threads' "ahead": the mode always, the thread's scheduling once it runs.
TEST(ahead_thread_is_in_the_audio_threads_json) {
    ModeScope scope;
    tuning::setAheadMode(tuning::AheadMode::Throughput);
    Engine e(48000);
    std::string j = e.audioThreadsJson();
    CHECK(j.find("\"ahead\":{\"mode\":\"throughput\",\"running\":false}") != std::string::npos);
    tuning::setAheadMode(tuning::AheadMode::Fast);
    CHECK(e.audioThreadsJson().find("\"ahead\":{\"mode\":\"fast\"") != std::string::npos);
}

// Idle (2026-12-09): with no track ahead and the transport stopped for a second, the producers stop napping every
// 5 ms and sleep a quarter second at a time; the callback hands nothing to a sleeping one (canHandOver), a command
// from the control thread (rouse) wakes them at once, and the callback wanting them (hot) within a sleep.
namespace {
int renderNothing(void*, AheadTrack&, int most) noexcept { return most > 0 ? 1 : 0; }

bool waitFor(const std::function<bool()>& done, int ms) {
    const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(ms);
    while (!done()) {
        if (std::chrono::steady_clock::now() > until) return false;
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    return true;
}
}  // namespace

TEST(play_ahead_producers_sleep_while_idle_and_wake_for_work) {
    PlayAhead a(4800, 1024, true, renderNothing, nullptr, 0, 2);
    const int producers = a.producers();
    CHECK(producers >= 1);
    CHECK(waitFor([&] { return a.ready(); }, 2000));
    CHECK(a.canHandOver(false));  // awake for its first second
    CHECK(waitFor([&] { return a.coldForTest() == producers; }, 3000));
    CHECK(!a.canHandOver(false));  // asleep: nothing is handed over
    a.rouse();
    CHECK(waitFor([&] { return a.coldForTest() == 0; }, 100));
    CHECK(a.canHandOver(false));
    // Asleep again a second later; the callback's hot wakes them within a sleep (no system call on its side).
    CHECK(waitFor([&] { return a.coldForTest() == producers; }, 3000));
    CHECK(!a.canHandOver(true));
    CHECK(waitFor([&] { return a.canHandOver(true); }, 1000));
    std::this_thread::sleep_for(std::chrono::milliseconds(1300));
    CHECK(a.canHandOver(true));  // hot: never asleep
    a.canHandOver(false);
    // The cold sleep off (the bench's "before"): no producer sleeps.
    PlayAhead::coldOffForTest.store(true);
    std::this_thread::sleep_for(std::chrono::milliseconds(1500));
    CHECK_EQ(a.coldForTest(), 0);
    PlayAhead::coldOffForTest.store(false);
}

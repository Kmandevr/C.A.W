// The plug-in restart gate (src/hosting/process_gate.h): the audio side never inside while the main side holds it shut, a stuck call fails the close, and the restart budget.
#include <atomic>
#include <chrono>
#include <thread>

#include "hosting/process_gate.h"
#include "test.h"

using caw::hosting::ProcessGate;
using caw::hosting::RestartBudget;

// A spinning "audio thread" enters and leaves as fast as it can and touches plain (non-atomic) data inside, which the
// main thread rewrites while it holds the gate shut: the gate is the only thing ordering them (ThreadSanitizer, in its
// CI job, would name a race), and the audio side is never inside between a close() that returned true and open().
TEST(process_gate_keeps_the_audio_side_out_while_shut) {
    ProcessGate gate;
    std::atomic<bool> stop{false}, inside{false};
    std::atomic<uint64_t> entered{0}, refused{0};
    int data = 0;      // written by both sides, only under the gate's ordering
    int checksum = 0;  // the audio side's: data must always be even when it reads it
    std::thread audio([&] {
        while (!stop.load(std::memory_order_relaxed)) {
            const ProcessGate::Pass pass(gate);
            if (!pass) {
                refused.fetch_add(1, std::memory_order_relaxed);
                continue;
            }
            inside.store(true, std::memory_order_relaxed);
            checksum += data & 1;
            data += 2;
            inside.store(false, std::memory_order_relaxed);
            entered.fetch_add(1, std::memory_order_relaxed);
        }
    });
    // The audio side runs first (on a loaded runner the thread can start after 20,000 rounds have gone by, and the
    // checks below would read nothing: Main's CI, 2026-12-10), and the rounds go on until it has been refused at least
    // once, 10 s at most.
    const auto limit = std::chrono::steady_clock::now() + std::chrono::seconds(10);
    while (entered.load() == 0 && std::chrono::steady_clock::now() < limit) std::this_thread::yield();
    bool everInside = false;
    for (int round = 0; round < 20000 || (refused.load() == 0 && std::chrono::steady_clock::now() < limit); ++round) {
        CHECK(gate.close());
        if (inside.load(std::memory_order_relaxed)) everInside = true;
        data = data + 1;  // odd while shut: the audio side would count it
        if (inside.load(std::memory_order_relaxed)) everInside = true;
        data = data + 1;
        gate.open();
        if (round % 64 == 0) std::this_thread::yield();
    }
    stop.store(true);
    audio.join();
    CHECK(!everInside);
    CHECK_EQ(checksum, 0);
    CHECK(entered.load() > 0);
    CHECK(refused.load() > 0);
}

// A call still running when close() runs out of time: false, the gate left shut (a later enter is refused) and the
// call untouched; once it leaves, close() succeeds.
TEST(process_gate_close_times_out_on_a_stuck_call_and_stays_shut) {
    ProcessGate gate;
    std::atomic<bool> holding{false}, release{false}, refusedAfter{false};
    std::thread audio([&] {
        {
            const ProcessGate::Pass pass(gate);
            holding.store(true);
            while (!release.load()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        const ProcessGate::Pass again(gate);
        refusedAfter.store(!again);
    });
    while (!holding.load()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    const auto t0 = std::chrono::steady_clock::now();
    CHECK(!gate.close(std::chrono::milliseconds(30)));
    CHECK(std::chrono::steady_clock::now() - t0 >= std::chrono::milliseconds(30));
    release.store(true);
    audio.join();
    CHECK(refusedAfter.load());  // still shut after the timeout
    CHECK(gate.close(std::chrono::milliseconds(30)));
    gate.open();
    const ProcessGate::Pass pass(gate);
    CHECK(static_cast<bool>(pass));
}

TEST(restart_budget_allows_its_count_in_a_window) {
    RestartBudget budget;
    for (unsigned k = 0; k < RestartBudget::kMaxRestarts; ++k) CHECK(budget.take());
    CHECK(!budget.take());
    CHECK(!budget.take());
    budget.clear();
    CHECK(budget.take());
}

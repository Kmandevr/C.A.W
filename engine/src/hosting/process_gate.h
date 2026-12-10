// Lets a plug-in's main thread keep the audio thread out of an instance to restart it (the audio thread never waits), and bounds how often it restarts.
#pragma once

// The audio thread's side is one atomic exchange, a load and a store per call: enter() marks it busy, then checks the
// gate; a shut gate turns it away at once (the caller does what it does for a refused block). The main thread's
// close() shuts the gate, then waits until no call runs, at most `limit`: from a true return until open() the audio
// thread never touches the instance, so the main thread may deactivate, reactivate or replace it (and what process()
// reads with it). Both sides use sequentially consistent operations on the two flags, so either the audio thread sees
// the gate shut or the main thread sees it busy (never neither); open()'s store publishes what the main thread changed
// to the next enter(). A close() that times out (a call still running after `limit`: a plug-in stuck in process)
// returns false and leaves the gate shut, failing closed: the caller must then leave the instance alone (no
// deactivate or swap under a running call) and out of the chain.
//
// One thread enters at a time (the adapters' contract: process() and reset() one at a time), checked in debug builds
// (busy_ is a flag, not a count: two threads inside at once would fool close()). One main thread closes and opens.

#include <atomic>
#include <cassert>
#include <chrono>
#include <thread>

namespace caw::hosting {

class ProcessGate {
public:
    static constexpr std::chrono::milliseconds kDefaultCloseLimit{2000};

    // Audio thread: true when the instance may run (then leave() after); false while the gate is shut.
    bool enter() noexcept {
        [[maybe_unused]] const bool was = busy_.exchange(true, std::memory_order_seq_cst);
        assert(!was && "ProcessGate: two threads entered at once");
        if (open_.load(std::memory_order_seq_cst)) return true;
        busy_.store(false, std::memory_order_seq_cst);
        return false;
    }
    void leave() noexcept { busy_.store(false, std::memory_order_seq_cst); }

    // Main thread: the gate shut; true once no call runs, false (the gate left shut) if one still runs after `limit`.
    bool close(std::chrono::milliseconds limit = kDefaultCloseLimit) noexcept {
        open_.store(false, std::memory_order_seq_cst);
        const auto until = std::chrono::steady_clock::now() + limit;
        while (busy_.load(std::memory_order_seq_cst)) {
            if (std::chrono::steady_clock::now() >= until) return false;
            std::this_thread::sleep_for(std::chrono::microseconds(50));
        }
        return true;
    }
    void open() noexcept { open_.store(true, std::memory_order_seq_cst); }

    // Audio thread: the scope of one call into the instance.
    class Pass {
    public:
        explicit Pass(ProcessGate& gate) noexcept : gate_(gate), in_(gate.enter()) {}
        ~Pass() {
            if (in_) gate_.leave();
        }
        Pass(const Pass&) = delete;
        Pass& operator=(const Pass&) = delete;
        explicit operator bool() const noexcept { return in_; }

    private:
        ProcessGate& gate_;
        bool in_;
    };

private:
    std::atomic<bool> open_{true};
    std::atomic<bool> busy_{false};
};

// Main thread: how many restarts a plug-in gets in a window. One that asks for more (a request from its own activate,
// on_main_thread or every block) is left out of the chain, with the reason, instead of restarting every idle sweep.
class RestartBudget {
public:
    static constexpr unsigned kMaxRestarts = 8;
    static constexpr std::chrono::seconds kWindow{10};

    // A restart about to be done: false when it is one too many for the window.
    bool take() noexcept {
        const auto now = std::chrono::steady_clock::now();
        if (count_ == 0 || now - windowStart_ >= kWindow) {
            windowStart_ = now;
            count_ = 0;
        }
        if (count_ >= kMaxRestarts) return false;
        ++count_;
        return true;
    }
    void clear() noexcept { count_ = 0; }

private:
    std::chrono::steady_clock::time_point windowStart_{};
    unsigned count_ = 0;
};

}  // namespace caw::hosting

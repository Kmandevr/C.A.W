// Lets a plug-in's main thread keep the audio thread out of an instance (to restart it) without the audio thread ever waiting.
#pragma once

// The audio thread's side is two atomic stores and a load per block: enter() marks it busy, then checks the gate;
// a closed gate turns it away at once (the caller outputs what it does for a refused block). The main thread's
// close() shuts the gate, then waits until no block runs: from its return until open() the audio thread never
// touches the instance, so the main thread may deactivate, reactivate or replace it (and what process() reads with
// it). Both sides use sequentially consistent operations on the two flags, so either the audio thread sees the gate
// shut or the main thread sees it busy (never neither). open()'s store publishes what the main thread changed to the
// next enter(). One audio thread at a time (the adapters' contract) and one main thread.

#include <atomic>
#include <chrono>
#include <thread>

namespace caw::hosting {

class ProcessGate {
public:
    // Audio thread: true when the instance may run (then leave() after); false while the gate is shut.
    bool enter() noexcept {
        busy_.store(true, std::memory_order_seq_cst);
        if (open_.load(std::memory_order_seq_cst)) return true;
        busy_.store(false, std::memory_order_seq_cst);
        return false;
    }
    void leave() noexcept { busy_.store(false, std::memory_order_seq_cst); }

    // Main thread: the gate shut, back once no block runs (at most the one block in flight).
    void close() noexcept {
        open_.store(false, std::memory_order_seq_cst);
        while (busy_.load(std::memory_order_seq_cst)) std::this_thread::sleep_for(std::chrono::microseconds(50));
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

}  // namespace caw::hosting

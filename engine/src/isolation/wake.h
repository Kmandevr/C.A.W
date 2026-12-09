// Telling the host process a block is ready: polling by default, an optional wake behind a runtime switch.
#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <string>

#include "isolation/shm_region.h"
#include "isolation/spsc_ring.h"

// Two modes, chosen per side at run time:
// - Poll (the default): the audio side does nothing at all; the host checks its ring, spins briefly and then sleeps a
//   short while (Waiter::wait). It costs the host some CPU and up to one sleep of latency. The sleeps are
//   tuning::nap's (thread_tuning.h), with a napper the host thread opens (setNapper): on Windows a plain sleep_for
//   ends on the system timer's tick (about 15.6 ms), longer than the host has to answer a block.
// - Signal (off unless turned on): the audio side bumps the ring's wake word and, only when the host has said it is
//   sleeping, makes one non-blocking system call: a futex wake on Linux and Android (on the wake word in the shared
//   region, so no handle is passed), SetEvent on Windows (an auto-reset event the host inherits). Elsewhere it falls
//   back to polling.
// OPEN (owner): whether the audio callback may make that one non-blocking system call. The engine's rule forbids I/O
// in the callback, so Signal stays off by default until the owner decides; polling needs no exception to the rule.
// The sides need not agree: a host that waits for a signal the audio side never sends wakes at its timeout.
namespace caw::tuning {
struct Napper;
}

namespace caw::isolation {

enum class WakeMode : uint8_t { Poll = 0, Signal = 1 };

// The operating system's part (engine/platform/isolation_*.cpp). On Linux and Android there is no object (the futex
// is the shared word itself) and the handle is invalid; on Windows it is an auto-reset event.
class WakeEvent {
public:
    WakeEvent() noexcept = default;
    ~WakeEvent();
    WakeEvent(WakeEvent&& other) noexcept;
    WakeEvent& operator=(WakeEvent&& other) noexcept;
    WakeEvent(const WakeEvent&) = delete;
    WakeEvent& operator=(const WakeEvent&) = delete;

    static WakeEvent create(std::string* error);
    // Takes ownership of an inherited or duplicated handle (ignored where there is no object).
    static WakeEvent attach(NativeHandle handle, std::string* error);
    // Whether this platform has a real wake (futex or event); without one Signal behaves as Poll.
    static bool supported() noexcept;

    bool valid() const noexcept { return valid_; }
    NativeHandle handle() const noexcept { return handle_; }
    bool setInheritable(bool inheritable) noexcept;
    void reset() noexcept;

    // One non-blocking system call (futex wake or SetEvent).
    void signal(std::atomic<uint32_t>* word) noexcept;
    // Sleeps until signalled, until *word differs from `expected` (futex), or `timeoutUs` passes.
    void wait(std::atomic<uint32_t>* word, uint32_t expected, uint32_t timeoutUs) noexcept;

private:
    NativeHandle handle_ = invalidHandle();
    bool valid_ = false;
};

// The producer's (audio) side. notify() runs in the callback: in Poll mode it does nothing; in Signal mode it
// allocates nothing, never waits and makes at most one non-blocking system call.
class Waker {
public:
    void bind(RingControl* control, WakeEvent* event) noexcept {
        control_ = control;
        event_ = event;
    }
    void setMode(WakeMode mode) noexcept { mode_.store(mode, std::memory_order_relaxed); }  // default Poll
    WakeMode mode() const noexcept { return mode_.load(std::memory_order_relaxed); }
    void notify() noexcept;
    uint64_t signals() const noexcept { return signals_.load(std::memory_order_relaxed); }  // system calls made

private:
    RingControl* control_ = nullptr;
    WakeEvent* event_ = nullptr;
    std::atomic<WakeMode> mode_{WakeMode::Poll};
    std::atomic<uint64_t> signals_{0};  // written by the audio side only; read from any thread
};

// The consumer's (host) side, off the audio thread. Use: token = prepare(); check the ring; if it was empty,
// wait(token, ...). A block published after prepare() is never slept through: in Signal mode the wake word has moved
// or the producer sees the waiting flag and signals.
class Waiter {
public:
    void bind(RingControl* control, WakeEvent* event) noexcept {
        control_ = control;
        event_ = event;
    }
    void setMode(WakeMode mode) noexcept { mode_ = mode; }
    WakeMode mode() const noexcept { return mode_; }
    // Poll mode's pacing: spins this many times checking the ring, then sleeps this long.
    void setPolling(uint32_t spins, uint32_t sleepUs) noexcept {
        spins_ = spins;
        sleepUs_ = sleepUs;
    }
    // Poll mode's idle backoff, off unless set: once no block has come for `afterUs`, each wait sleeps twice as long
    // as the one before (from the polling sleep), up to `maxSleepUs`, with no spinning; blockArrived() starts over.
    // It saves an idle host's CPU at the cost of up to `maxSleepUs` of extra latency on the first block after a lull.
    void setIdleBackoff(uint32_t afterUs, uint32_t maxSleepUs) noexcept {
        backoffAfterUs_ = afterUs;
        backoffMaxUs_ = maxSleepUs;
    }
    // Poll mode's sleeps go through tuning::nap with this napper (null: tuning::nap's fallback, sleep_for). Opened by
    // the waiting thread itself (tuning::napOpen), which also closes it.
    void setNapper(tuning::Napper* napper) noexcept { napper_ = napper; }
    // Tests: every Poll sleep ends on the next tick of a `tickUs` grid on the steady clock, as a sleep_for does on
    // Windows at the system timer's default period (15625 µs); 0 (the default) sleeps as asked.
    void setSleepTickForTest(uint32_t tickUs) noexcept { tickUs_ = tickUs; }
    void blockArrived() noexcept {
        idle_ = false;
        backoffUs_ = 0;
    }
    uint32_t prepare() const noexcept { return control_->wakeWord.load(std::memory_order_acquire); }
    // Returns when a block may be ready (or at the timeout in Signal mode, after one poll sleep in Poll mode).
    void wait(uint32_t token, uint32_t timeoutUs) noexcept;

private:
    void sleep(uint32_t us) noexcept;

    RingControl* control_ = nullptr;
    WakeEvent* event_ = nullptr;
    tuning::Napper* napper_ = nullptr;
    uint32_t tickUs_ = 0;
    WakeMode mode_ = WakeMode::Poll;
    uint32_t spins_ = 64;
    uint32_t sleepUs_ = 100;
    uint32_t backoffAfterUs_ = 0;
    uint32_t backoffMaxUs_ = 0;  // 0: no backoff
    uint32_t backoffUs_ = 0;     // the last backoff sleep, 0 before the first
    bool idle_ = false;
    std::chrono::steady_clock::time_point idleSince_{};
};

}  // namespace caw::isolation

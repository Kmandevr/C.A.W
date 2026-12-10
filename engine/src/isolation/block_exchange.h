// The engine's and the host's halves of the isolated audio exchange: one block per callback, one block late.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#include "isolation/spsc_ring.h"
#include "isolation/wake.h"

// Used by IsolatedProcessor (CAW_ISOLATED_HOST builds, the loader's Isolated path); nothing else in the engine calls it.
//
// Threads: AudioSide::process runs in the audio callback and never waits; AudioSide::processWaiting is for a worker
// thread only (play-ahead, export) and may sleep until the host answers or its timeout passes.
// AudioSide::process runs in the audio callback. It sends this block's input on ring 0 and plays the host's output
// a fixed `latencyFrames` later (the nominal block size: one block of delay), through a small output FIFO in process
// memory, so callbacks of any size up to that latency keep the delay constant. It never waits: when the host's output
// for this block's span has not arrived, the block is bypassed and a miss is counted. A bypass plays the input
// delayed by the same latency (a dry delay line beside the FIFO) or silence, so the timeline never jumps; each change
// between the host's output and the bypass is smoothed over kFadeFrames (a crossfade from the bypass back to the
// host's output; from the host's output to the bypass, whose samples are gone, a ramp from the last sample played).
// Host samples are sanitised as they arrive (NaN and infinities to 0, subnormals flushed, magnitude clamped), and
// host events leave when their audio plays, at their frame within the callback's block. Only MIDI events come back
// from the host: any other kind (a Parameter event is the engine's to send) is dropped and counted in badEvents.
// HostSide::step runs on the host's thread: it takes one input block, calls the plug-in and sends the output on
// ring 1 with the input's sequence number. Each side checks what the other wrote (spsc_ring.h).
namespace caw::isolation {

enum class MissPolicy : uint8_t { Dry = 0, Silence = 1 };

inline constexpr uint32_t kFadeFrames = 64;     // the smoothing at each change between host output and bypass
inline constexpr float kMaxHostSample = 8.0f;  // host samples are clamped to +-8 (+18 dBFS)

struct ExchangeStats {
    std::atomic<uint64_t> blocks{0};        // process() calls
    std::atomic<uint64_t> misses{0};        // blocks bypassed: the host's output was not there in time
    std::atomic<uint64_t> dropped{0};       // input blocks not sent: ring 0 was full (a stalled host)
    std::atomic<uint64_t> late{0};          // host blocks or events that came after their time had passed
    std::atomic<uint64_t> faults{0};        // out-of-range counters, headers, sequence numbers or sizes from the host
    std::atomic<uint64_t> badEvents{0};     // events out of range, or over this side's event buffers
    std::atomic<uint64_t> configErrors{0};  // calls refused: more channels than the ring, or more frames than the latency
};

class AudioSide {
public:
    // Setup, off the audio thread (it allocates the FIFO, the dry delay line and the event queue): `memory` is a
    // region formatted with formatRegion (the engine creates it); `latencyFrames` from 1 to the ring's frames (0: the
    // ring's frames).
    bool init(void* memory, std::size_t bytes, uint32_t latencyFrames, WakeEvent* wake, std::string* error);

    // The callback's step. `channels` up to the ring's, `frames` up to the latency: a larger call is a configuration
    // error (silence out, nothing sent, counted in configErrors). `in` and `out` may be the same buffers. Never
    // allocates, locks, waits or logs; in the optional Signal wake mode it makes one non-blocking system call when the
    // host sleeps.
    void process(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                 const BlockEvent* events, uint32_t eventCount) noexcept;
    // process(), but when the host's output for this block's span has not come yet it waits for it, up to
    // `timeoutUs` microseconds (polling ring 1, then short sleeps), before bypassing as process() would. NEVER on the
    // audio callback's thread: only a worker that renders ahead of the callback (play-ahead) or offline (export),
    // where waiting costs time rather than a glitch. It does not allocate, lock, log or do I/O, but it sleeps.
    void processWaiting(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                        const BlockEvent* events, uint32_t eventCount, uint32_t timeoutUs) noexcept;

    // The callback's (or the worker's), between blocks: forgets everything from before (a component reset: back from a
    // bypass). The FIFO, the dry delay line and the queued host events are cleared, answers to blocks sent before are
    // dropped as they come, and the next `latencyFrames` frames play silence as at init (not counted as misses).
    // Bounded: it clears the FIFO and the delay line once. Never allocates, locks, waits or logs.
    void reset() noexcept;

    // Host events due in the last process() call's block (frames within it), in order.
    const BlockEvent* events() const noexcept { return outEvents_.data(); }
    uint32_t eventCount() const noexcept { return outEventCount_; }

    void setMissPolicy(MissPolicy p) noexcept { policy_.store(p, std::memory_order_relaxed); }
    Waker& waker() noexcept { return waker_; }
    const ExchangeStats& stats() const noexcept { return stats_; }
    uint32_t latencyFrames() const noexcept { return latency_; }
    bool answerReady() const noexcept { return fromHost_.ready(); }  // an answer is waiting in ring 1
    // The last block sent has its answer, taken or waiting in ring 1 (not just an older one): for tests' waits.
    bool lastBlockAnswered() const noexcept {
        if (nextSeq_ == 0 || answered_ >= nextSeq_) return true;
        uint64_t newest = 0;
        return fromHost_.newestSeq(&newest) && newest + 1 >= nextSeq_;
    }
    uint64_t answered() const noexcept { return answered_; }  // blocks up to this sequence number have been answered
    bool lastBlockHit() const noexcept { return lastHit_; }    // the last block played the host's output
    bool lastBlockSent() const noexcept { return lastSent_; }  // the last block (and its events) went into ring 0
    uint32_t maxEvents() const noexcept { return params_.events; }  // events a block carries at most
    // Counts events a caller could not pass on (IsolatedProcessor's re-sends and its caller's together past
    // maxEvents), as process() counts its own excess.
    void countDroppedEvents(uint32_t n) noexcept { bump(stats_.badEvents, n); }
    uint32_t lastFadedFrames() const noexcept { return faded_; }  // its leading frames that a fade changed
    // The host's heartbeat (ring 1's control): any thread may read it; a count that stops moving is a hung host.
    uint64_t hostHeartbeat() const noexcept {
        return ready_ ? view_.ring[1].control->heartbeat.load(std::memory_order_relaxed) : 0;
    }

private:
    struct Sent {
        uint64_t seq = ~uint64_t{0};
        uint64_t start = 0;
        uint32_t frames = 0;
        bool sent = false;
    };
    struct QueuedEvent {
        uint64_t pos = 0;  // stream position it plays at
        BlockEvent event;
    };
    static constexpr uint32_t kHistory = 64;  // more than both rings' slots and one block in the host
    static_assert(kHistory >= 2 * kMaxRingSlots + 2);

    void run(const float* const* in, float* const* out, uint32_t channels, uint32_t frames, const BlockEvent* events,
             uint32_t eventCount, uint32_t waitUs) noexcept;
    void drain() noexcept;  // takes whatever the host has finished (at most a ring's worth)
    bool spanReady(uint32_t frames) const noexcept { return writePos_ >= pos_ + frames && validFrom_ <= pos_; }
    void take(const BlockView& b) noexcept;
    void silence(float* const* out, uint32_t channels, uint32_t frames) noexcept;
    float* fifo(uint32_t c) noexcept { return fifo_.data() + std::size_t{c} * cap_; }
    float* dry(uint32_t c) noexcept { return dry_.data() + std::size_t{c} * cap_; }
    float drySample(uint32_t c, uint64_t outPos) noexcept;  // the input `latency_` frames before outPos
    static void bump(std::atomic<uint64_t>& v, uint64_t by = 1) noexcept {
        v.store(v.load(std::memory_order_relaxed) + by, std::memory_order_relaxed);
    }

    RegionView view_;
    BlockProducer toHost_;
    BlockConsumer fromHost_;
    Waker waker_;
    RingParams params_;
    uint32_t latency_ = 0;
    std::vector<float> fifo_;  // params_.channels x cap_ host samples, indexed by stream position % cap_
    std::vector<float> dry_;   // params_.channels x cap_ input samples, the same way (the bypass's delay line)
    uint64_t cap_ = 0;          // a power of two of at least latency + 2 blocks
    uint64_t pos_ = 0;          // the stream position of this callback's first frame (input and output alike)
    uint64_t writePos_ = 0;     // the FIFO holds output up to here
    uint64_t validFrom_ = 0;    // positions before this are a gap the host never filled
    uint64_t nextSeq_ = 0;
    uint64_t staleBefore_ = 0;  // answers to blocks before this sequence number are dropped (reset)
    uint64_t answered_ = 0;
    Sent sent_[kHistory];
    std::vector<QueuedEvent> queue_;  // host events waiting for their position, a ring
    uint32_t queueHead_ = 0;
    uint32_t queueSize_ = 0;
    std::vector<BlockEvent> outEvents_;
    uint32_t outEventCount_ = 0;
    // Smoothing: the last sample played per channel, a ramp offset decaying over kFadeFrames, a bypass-to-host
    // crossfade's progress (kFadeFrames: none).
    float lastOut_[kMaxRingChannels] = {};
    float offset_[kMaxRingChannels] = {};
    uint32_t offsetLeft_ = 0;
    uint32_t xfade_ = kFadeFrames;
    bool lastHit_ = true;  // the delay line's first silence counts as the host's output
    bool lastSent_ = false;
    uint32_t faded_ = 0;
    std::atomic<MissPolicy> policy_{MissPolicy::Dry};
    bool ready_ = false;
    ExchangeStats stats_;
};

class HostSide {
public:
    enum class Step : uint8_t { Processed, Idle, Busy, Fault };
    // Setup in the host process: checks the region the engine made (attachRegion).
    bool init(void* memory, std::size_t bytes, WakeEvent* wake, std::string* error);

    // Takes one input block, if one is waiting and ring 1 has room, and calls
    // `fn(const BlockView& in, const SlotWriter& out) -> uint32_t` to write in.frames frames of in.channels channels
    // and return how many events it wrote (up to the ring's events). Idle: nothing waiting; Busy: ring 1 full;
    // Fault: a bad block from the engine (skipped).
    template <class Fn>
    Step step(Fn&& fn) {
        BlockView in;
        const auto status = input_.front(&in);
        if (status == BlockConsumer::Status::Empty) return Step::Idle;
        if (status == BlockConsumer::Status::Corrupt) {
            input_.pop();
            return Step::Fault;
        }
        SlotWriter out;
        if (!output_.begin(&out)) return Step::Busy;
        const uint32_t events = fn(static_cast<const BlockView&>(in), static_cast<const SlotWriter&>(out));
        output_.commit(in.seq, in.frames, in.channels, events);
        input_.pop();
        return Step::Processed;
    }

    Waiter& waiter() noexcept { return waiter_; }
    // Drops every input block waiting unanswered (a restarted host: the crashed host's backlog is stale). Their
    // answers never come, so the engine bypasses those spans as misses.
    uint64_t skipPending() noexcept { return input_.skipAll(); }
    const RingParams& params() const noexcept { return input_.layout().params; }
    uint64_t faults() const noexcept { return input_.faults() + output_.faults(); }
    // One beat of the host's loop, every pass whether or not a block was waiting (the engine watches it).
    void beat() noexcept { view_.ring[1].control->heartbeat.fetch_add(1, std::memory_order_relaxed); }

private:
    RegionView view_;
    BlockConsumer input_;
    BlockProducer output_;
    Waiter waiter_;
};

}  // namespace caw::isolation

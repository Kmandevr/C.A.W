// The engine's and the host's halves of the isolated audio exchange: one block per callback, one block late.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#include "isolation/spsc_ring.h"
#include "isolation/wake.h"

// Not wired: nothing in the engine calls this yet (the host process and the loader's Isolated path come later).
//
// AudioSide::process runs in the audio callback. It sends this block's input on ring 0 and plays the host's output
// a fixed `latencyFrames` later (the nominal block size: one block of delay), through a small output FIFO in process
// memory, so callbacks of any size up to that latency keep the delay constant. It never waits: when the host's output
// for this block's span has not arrived, the block is bypassed (the dry input or silence) and a miss is counted.
// HostSide::step runs on the host's thread: it takes one input block, calls the plug-in and sends the output on
// ring 1 with the input's sequence number. Each side checks what the other wrote (spsc_ring.h).
namespace caw::isolation {

enum class MissPolicy : uint8_t { Dry = 0, Silence = 1 };

struct ExchangeStats {
    std::atomic<uint64_t> blocks{0};       // process() calls
    std::atomic<uint64_t> misses{0};       // blocks bypassed: the host's output was not there in time
    std::atomic<uint64_t> dropped{0};      // input blocks not sent: ring 0 was full (a stalled host)
    std::atomic<uint64_t> late{0};         // host blocks that came after their time had passed
    std::atomic<uint64_t> faults{0};       // out-of-range counters, headers, sequence numbers or sizes from the host
    std::atomic<uint64_t> badEvents{0};    // host events out of range, or over this side's event buffer
};

class AudioSide {
public:
    // Setup, off the audio thread (it allocates the FIFO): `memory` is a region formatted with formatRegion (the
    // engine creates it); `latencyFrames` from 1 to the ring's frames (0: the ring's frames).
    bool init(void* memory, std::size_t bytes, uint32_t latencyFrames, WakeEvent* wake, std::string* error);

    // The callback's step. `channels` and `frames` up to the ring's maxima (more: bypassed and counted as a miss);
    // `in` and `out` may be the same buffers. Never allocates, locks, waits or logs; in the optional Signal wake mode
    // it makes one non-blocking system call when the host sleeps.
    void process(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                 const BlockEvent* events, uint32_t eventCount) noexcept;

    // Events the host sent with the blocks taken during the last process() (frames within their own block).
    const BlockEvent* events() const noexcept { return outEvents_.data(); }
    uint32_t eventCount() const noexcept { return outEventCount_; }

    void setMissPolicy(MissPolicy p) noexcept { policy_ = p; }
    Waker& waker() noexcept { return waker_; }
    const ExchangeStats& stats() const noexcept { return stats_; }
    uint32_t latencyFrames() const noexcept { return latency_; }
    bool answerReady() const noexcept { return fromHost_.ready(); }  // an answer is waiting in ring 1
    uint64_t answered() const noexcept { return answered_; }  // blocks up to this sequence number have been answered

private:
    struct Sent {
        uint64_t seq = ~uint64_t{0};
        uint64_t start = 0;
        uint32_t frames = 0;
        bool sent = false;
    };
    static constexpr uint32_t kHistory = 64;  // more than both rings' slots and one block in the host
    static_assert(kHistory >= 2 * kMaxRingSlots + 2);

    void take(const BlockView& b) noexcept;
    void bypass(const float* const* in, float* const* out, uint32_t channels, uint32_t frames) noexcept;
    float* fifo(uint32_t c) noexcept { return fifo_.data() + std::size_t{c} * cap_; }
    static void bump(std::atomic<uint64_t>& v) noexcept { v.store(v.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed); }

    RegionView view_;
    BlockProducer toHost_;
    BlockConsumer fromHost_;
    Waker waker_;
    RingParams params_;
    uint32_t latency_ = 0;
    std::vector<float> fifo_;  // params_.channels x cap_ samples, indexed by stream position % cap_
    uint64_t cap_ = 0;          // a power of two of at least latency + 2 blocks
    uint64_t pos_ = 0;          // the stream position of this callback's first frame (input and output alike)
    uint64_t writePos_ = 0;     // the FIFO holds output up to here
    uint64_t validFrom_ = 0;    // positions before this are a gap the host never filled
    uint64_t nextSeq_ = 0;
    uint64_t answered_ = 0;
    Sent sent_[kHistory];
    std::vector<BlockEvent> outEvents_;
    uint32_t outEventCount_ = 0;
    MissPolicy policy_ = MissPolicy::Dry;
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
    const RingParams& params() const noexcept { return input_.layout().params; }
    uint64_t faults() const noexcept { return input_.faults() + output_.faults(); }

private:
    RegionView view_;
    BlockConsumer input_;
    BlockProducer output_;
    Waiter waiter_;
};

}  // namespace caw::isolation

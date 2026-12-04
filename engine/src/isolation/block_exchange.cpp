// The isolated audio exchange's engine side (the callback's step, its output FIFO) and host side setup.
#include "isolation/block_exchange.h"

#include <cstring>

namespace caw::isolation {

namespace {

bool fail(std::string* error, const char* text) {
    if (error) *error = text;
    return false;
}

}  // namespace

bool AudioSide::init(void* memory, std::size_t bytes, uint32_t latencyFrames, WakeEvent* wake, std::string* error) {
    ready_ = false;
    if (!attachRegion(memory, bytes, &view_, error)) return false;
    params_ = view_.ring[0].layout.params;
    latency_ = latencyFrames ? latencyFrames : params_.frames;
    if (latency_ > params_.frames) return fail(error, "latency over the ring's block size");
    cap_ = 1;
    while (cap_ < uint64_t{latency_} + 2u * params_.frames) cap_ <<= 1;
    fifo_.assign(std::size_t{params_.channels} * cap_, 0.0f);
    outEvents_.assign(params_.events ? params_.events : 1, BlockEvent{});
    toHost_.bind(view_.ring[0]);
    fromHost_.bind(view_.ring[1]);
    waker_.bind(view_.ring[0].control, wake);
    pos_ = 0;
    writePos_ = latency_;  // the delay line starts full of silence: the first block is not a miss
    validFrom_ = 0;
    nextSeq_ = 0;
    answered_ = 0;
    for (Sent& s : sent_) s = Sent{};
    outEventCount_ = 0;
    ready_ = true;
    return true;
}

void AudioSide::bypass(const float* const* in, float* const* out, uint32_t channels, uint32_t frames) noexcept {
    for (uint32_t c = 0; c < channels; ++c) {
        if (policy_ == MissPolicy::Dry) {
            if (out[c] != in[c]) std::memmove(out[c], in[c], frames * sizeof(float));
        } else {
            std::memset(out[c], 0, frames * sizeof(float));
        }
    }
}

void AudioSide::take(const BlockView& b) noexcept {
    // The sequence number must be one this side sent, with the same frame count. One older than the history is the
    // answer to a block sent before a long stall (input dropped since): far behind the playhead, so late.
    if (b.seq >= nextSeq_) {
        bump(stats_.faults);
        return;
    }
    if (nextSeq_ - b.seq > kHistory) {
        bump(stats_.late);
        return;
    }
    const Sent& s = sent_[b.seq % kHistory];
    if (s.seq != b.seq || !s.sent || s.frames != b.frames) {
        bump(stats_.faults);
        return;
    }
    const uint64_t outStart = s.start + latency_;
    const uint64_t outEnd = outStart + b.frames;
    if (outEnd <= writePos_) {  // behind what is already here (or already played)
        bump(stats_.late);
        return;
    }
    if (outEnd - pos_ > cap_) {  // cannot happen for a block this side sent; checked all the same
        bump(stats_.faults);
        return;
    }
    const uint32_t channels = params_.channels;
    const uint64_t mask = cap_ - 1;
    if (outStart > writePos_) {  // a block before this one never came: a gap
        for (uint32_t c = 0; c < channels; ++c)
            for (uint64_t p = writePos_; p < outStart; ++p) fifo(c)[p & mask] = 0.0f;
        writePos_ = outStart;
        validFrom_ = outStart;
    }
    const uint64_t from = writePos_;  // >= outStart
    for (uint32_t c = 0; c < channels; ++c) {
        float* dst = fifo(c);
        if (c < b.channels) {
            const float* src = b.channel(c);
            for (uint64_t p = from; p < outEnd; ++p) dst[p & mask] = src[p - outStart];
        } else {
            for (uint64_t p = from; p < outEnd; ++p) dst[p & mask] = 0.0f;
        }
    }
    writePos_ = outEnd;
    if (b.seq + 1 > answered_) answered_ = b.seq + 1;
    const uint32_t cap = static_cast<uint32_t>(outEvents_.size());
    for (uint32_t i = 0; i < b.eventCount; ++i) {
        BlockEvent e;
        if (!b.event(i, &e) || outEventCount_ >= cap) {
            bump(stats_.badEvents);
            continue;
        }
        outEvents_[outEventCount_++] = e;
    }
}

void AudioSide::process(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                        const BlockEvent* events, uint32_t eventCount) noexcept {
    bump(stats_.blocks);
    outEventCount_ = 0;
    if (!ready_ || channels == 0 || channels > params_.channels || frames == 0 || frames > params_.frames) {
        bypass(in, out, channels, frames);  // the caller's buffers, whatever the ring's maxima
        bump(stats_.misses);
        return;
    }
    // 1. Send this block.
    const uint64_t seq = nextSeq_++;
    Sent& s = sent_[seq % kHistory];
    s.seq = seq;
    s.start = pos_;
    s.frames = frames;
    if (!events) eventCount = 0;
    if (eventCount > params_.events) {
        stats_.badEvents.store(stats_.badEvents.load(std::memory_order_relaxed) + (eventCount - params_.events),
                               std::memory_order_relaxed);
        eventCount = params_.events;
    }
    const uint64_t producerFaults = toHost_.faults();
    s.sent = toHost_.push(seq, in, channels, frames, events, eventCount);
    if (!s.sent) bump(toHost_.faults() != producerFaults ? stats_.faults : stats_.dropped);
    if (s.sent) waker_.notify();  // nothing new for a host that has not kept up
    // 2. Take whatever the host has finished (at most a ring's worth: bounded).
    for (uint32_t i = 0; i < params_.slots; ++i) {
        BlockView b;
        const auto status = fromHost_.front(&b);
        if (status == BlockConsumer::Status::Empty) break;
        if (status == BlockConsumer::Status::Corrupt) {
            bump(stats_.faults);
            fromHost_.pop();  // skips a bad slot; does nothing when the counters themselves are out of range
            continue;
        }
        take(b);
        fromHost_.pop();
    }
    // 3. Play this block's span from the FIFO, or bypass it.
    if (writePos_ >= pos_ + frames && validFrom_ <= pos_) {
        const uint64_t mask = cap_ - 1;
        for (uint32_t c = 0; c < channels; ++c) {
            const float* src = fifo(c);
            float* dst = out[c];
            for (uint32_t i = 0; i < frames; ++i) dst[i] = src[(pos_ + i) & mask];
        }
    } else {
        bypass(in, out, channels, frames);
        bump(stats_.misses);
    }
    pos_ += frames;
    if (writePos_ < pos_) writePos_ = pos_;  // output that never came for this span is skipped, not played late
}

bool HostSide::init(void* memory, std::size_t bytes, WakeEvent* wake, std::string* error) {
    if (!attachRegion(memory, bytes, &view_, error)) return false;
    input_.bind(view_.ring[0]);
    output_.bind(view_.ring[1]);
    waiter_.bind(view_.ring[0].control, wake);
    return true;
}

}  // namespace caw::isolation

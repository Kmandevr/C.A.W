// The isolated audio exchange's engine side (the callback's step, its output FIFO) and host side setup.
#include "isolation/block_exchange.h"

#include <algorithm>
#include <chrono>
#include <cstring>
#include <thread>

namespace caw::isolation {

namespace {

bool fail(std::string* error, const char* text) {
    if (error) *error = text;
    return false;
}

// A host sample made safe to play: NaN, infinities, zeros and subnormals to 0 (by the exponent bits, so no
// floating-point flag can change it), the rest clamped to +-kMaxHostSample.
float sanitize(float x) noexcept {
    uint32_t bits;
    std::memcpy(&bits, &x, sizeof bits);
    const uint32_t exponent = (bits >> 23) & 0xffu;
    if (exponent == 0xffu || exponent == 0) return 0.0f;
    if (x > kMaxHostSample) return kMaxHostSample;
    if (x < -kMaxHostSample) return -kMaxHostSample;
    return x;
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
    dry_.assign(std::size_t{params_.channels} * cap_, 0.0f);
    // Room for every event of the blocks in flight (both rings and the host's) at the ring's maximum, at least 256.
    const uint32_t queueCap = std::max<uint32_t>(256, params_.events * (2 * params_.slots + 2));
    queue_.assign(queueCap, QueuedEvent{});
    outEvents_.assign(queueCap, BlockEvent{});
    queueHead_ = queueSize_ = 0;
    toHost_.bind(view_.ring[0]);
    fromHost_.bind(view_.ring[1]);
    waker_.bind(view_.ring[0].control, wake);
    pos_ = 0;
    writePos_ = latency_;  // the delay line starts full of silence: the first block is not a miss
    validFrom_ = 0;
    nextSeq_ = 0;
    staleBefore_ = 0;
    answered_ = 0;
    for (Sent& s : sent_) s = Sent{};
    outEventCount_ = 0;
    for (uint32_t c = 0; c < kMaxRingChannels; ++c) lastOut_[c] = offset_[c] = 0.0f;
    offsetLeft_ = 0;
    xfade_ = kFadeFrames;
    lastHit_ = true;
    faded_ = 0;
    ready_ = true;
    return true;
}

void AudioSide::silence(float* const* out, uint32_t channels, uint32_t frames) noexcept {
    for (uint32_t c = 0; c < channels; ++c) std::memset(out[c], 0, frames * sizeof(float));
}

float AudioSide::drySample(uint32_t c, uint64_t outPos) noexcept {
    return outPos < latency_ ? 0.0f : dry(c)[(outPos - latency_) & (cap_ - 1)];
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
    if (b.seq < staleBefore_) {  // sent before a reset(): its audio is from before it, dropped
        if (b.seq + 1 > answered_) answered_ = b.seq + 1;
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
            for (uint64_t p = from; p < outEnd; ++p) dst[p & mask] = sanitize(src[p - outStart]);
        } else {
            for (uint64_t p = from; p < outEnd; ++p) dst[p & mask] = 0.0f;
        }
    }
    writePos_ = outEnd;
    if (b.seq + 1 > answered_) answered_ = b.seq + 1;
    // Events wait for their audio: stream position = the block's output start + their frame.
    const auto queueCap = static_cast<uint32_t>(queue_.size());
    for (uint32_t i = 0; i < b.eventCount; ++i) {
        BlockEvent e;
        if (!b.event(i, &e) || e.kind != static_cast<uint16_t>(BlockEventKind::Midi)) {
            bump(stats_.badEvents);
            continue;
        }
        const uint64_t at = outStart + e.frame;
        if (at < from) {  // its audio was already played (or skipped)
            bump(stats_.late);
            continue;
        }
        if (queueSize_ >= queueCap) {
            bump(stats_.badEvents);
            continue;
        }
        // In position order (a block's events need not be sorted): back from the tail past later ones, keeping the
        // arrival order of equal positions. Bounded by the queue's size.
        uint32_t i2 = queueSize_;
        while (i2 > 0 && queue_[(queueHead_ + i2 - 1) % queueCap].pos > at) {
            queue_[(queueHead_ + i2) % queueCap] = queue_[(queueHead_ + i2 - 1) % queueCap];
            --i2;
        }
        QueuedEvent& q = queue_[(queueHead_ + i2) % queueCap];
        q.pos = at;
        q.event = e;
        ++queueSize_;
    }
}

void AudioSide::reset() noexcept {
    if (!ready_) return;
    staleBefore_ = nextSeq_;
    std::fill(fifo_.begin(), fifo_.end(), 0.0f);
    std::fill(dry_.begin(), dry_.end(), 0.0f);
    writePos_ = pos_ + latency_;  // as at init: the delay line full of silence, the first block not a miss
    validFrom_ = pos_;
    queueHead_ = queueSize_ = 0;
    for (uint32_t c = 0; c < kMaxRingChannels; ++c) lastOut_[c] = offset_[c] = 0.0f;
    offsetLeft_ = 0;
    xfade_ = kFadeFrames;
    lastHit_ = true;
}

void AudioSide::drain() noexcept {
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
}

void AudioSide::process(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                        const BlockEvent* events, uint32_t eventCount) noexcept {
    run(in, out, channels, frames, events, eventCount, 0);
}

void AudioSide::processWaiting(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                               const BlockEvent* events, uint32_t eventCount, uint32_t timeoutUs) noexcept {
    run(in, out, channels, frames, events, eventCount, timeoutUs);
}

void AudioSide::run(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                    const BlockEvent* events, uint32_t eventCount, uint32_t waitUs) noexcept {
    bump(stats_.blocks);
    outEventCount_ = 0;
    faded_ = 0;
    if (!ready_ || channels == 0 || channels > params_.channels || frames == 0 || frames > latency_) {
        silence(out, channels, frames);  // the caller's buffers; nothing sent, the stream does not move
        bump(stats_.configErrors);
        lastSent_ = false;
        return;
    }
    const uint64_t mask = cap_ - 1;
    // 1. The input into the dry delay line (before `out` is written: it may be `in`).
    for (uint32_t c = 0; c < params_.channels; ++c) {
        float* line = dry(c);
        if (c < channels) {
            for (uint32_t i = 0; i < frames; ++i) line[(pos_ + i) & mask] = in[c][i];
        } else {
            for (uint32_t i = 0; i < frames; ++i) line[(pos_ + i) & mask] = 0.0f;
        }
    }
    // 2. Send this block.
    const uint64_t seq = nextSeq_++;
    Sent& s = sent_[seq % kHistory];
    s.seq = seq;
    s.start = pos_;
    s.frames = frames;
    if (!events) eventCount = 0;
    if (eventCount > params_.events) {
        bump(stats_.badEvents, eventCount - params_.events);
        eventCount = params_.events;
    }
    const uint64_t producerFaults = toHost_.faults();
    s.sent = toHost_.push(seq, in, channels, frames, events, eventCount);
    lastSent_ = s.sent;
    if (!s.sent) bump(toHost_.faults() != producerFaults ? stats_.faults : stats_.dropped);
    if (s.sent) waker_.notify();  // nothing new for a host that has not kept up
    // 3. Take whatever the host has finished (at most a ring's worth: bounded). processWaiting only: until this
    // block's span is there or the timeout passes (a worker thread's wait; process() never comes in here).
    drain();
    if (waitUs && !spanReady(frames)) {
        using Clock = std::chrono::steady_clock;
        const auto deadline = Clock::now() + std::chrono::microseconds(waitUs);
        for (uint32_t spins = 0; !spanReady(frames); ++spins) {
            if (Clock::now() >= deadline) break;
            if (spins < 64) std::this_thread::yield();
            else std::this_thread::sleep_for(std::chrono::microseconds(50));
            drain();
        }
    }
    // 4. This block's span: the host's output, or the bypass (the input `latency_` frames late, or silence).
    const bool hit = spanReady(frames);
    const bool dryBypass = policy_.load(std::memory_order_relaxed) == MissPolicy::Dry;
    if (hit && !lastHit_) xfade_ = 0;  // bypass to host: crossfade, both sides are here
    if (!hit) xfade_ = kFadeFrames;
    for (uint32_t c = 0; c < channels; ++c) {
        float* dst = out[c];
        if (hit) {
            const float* src = fifo(c);
            for (uint32_t i = 0; i < frames; ++i) dst[i] = src[(pos_ + i) & mask];
            for (uint32_t i = 0; xfade_ + i < kFadeFrames && i < frames; ++i) {
                const float g = static_cast<float>(xfade_ + i + 1) / static_cast<float>(kFadeFrames + 1);
                const float bypass = dryBypass ? drySample(c, pos_ + i) : 0.0f;
                dst[i] = bypass + (dst[i] - bypass) * g;
            }
        } else if (dryBypass) {
            for (uint32_t i = 0; i < frames; ++i) dst[i] = drySample(c, pos_ + i);
        } else {
            std::memset(dst, 0, frames * sizeof(float));
        }
    }
    if (hit && xfade_ < kFadeFrames) {
        const uint32_t n = std::min(kFadeFrames - xfade_, frames);
        xfade_ += n;
        faded_ = n;
    }
    if (!hit) bump(stats_.misses);
    // Host to bypass: the host's next samples are gone, so ramp from the last sample played to the bypass.
    if (!hit && lastHit_) {
        for (uint32_t c = 0; c < channels; ++c) offset_[c] = lastOut_[c] - out[c][0];
        offsetLeft_ = kFadeFrames;
    }
    if (offsetLeft_) {
        const uint32_t n = std::min(offsetLeft_, frames);
        for (uint32_t c = 0; c < channels; ++c)
            for (uint32_t i = 0; i < n; ++i)
                out[c][i] += offset_[c] * (static_cast<float>(offsetLeft_ - i) / static_cast<float>(kFadeFrames));
        offsetLeft_ -= n;
        faded_ = std::max(faded_, n);
    }
    for (uint32_t c = 0; c < channels; ++c) lastOut_[c] = out[c][frames - 1];
    lastHit_ = hit;
    // 5. Host events due in this span, at their frame within it.
    const auto queueCap = static_cast<uint32_t>(queue_.size());
    const auto outCap = static_cast<uint32_t>(outEvents_.size());
    while (queueSize_ && queue_[queueHead_].pos < pos_ + frames) {
        const QueuedEvent& q = queue_[queueHead_];
        if (q.pos < pos_) {
            bump(stats_.late);
        } else if (outEventCount_ < outCap) {
            outEvents_[outEventCount_] = q.event;
            outEvents_[outEventCount_].frame = static_cast<uint32_t>(q.pos - pos_);
            ++outEventCount_;
        } else {
            bump(stats_.badEvents);
        }
        queueHead_ = (queueHead_ + 1) % queueCap;
        --queueSize_;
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

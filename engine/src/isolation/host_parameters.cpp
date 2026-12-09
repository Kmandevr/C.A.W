// The isolated host's parameters: a block's Parameter ring events to per-frame values, without allocating.
#include "isolation/host_parameters.h"

#include <algorithm>
#include <cmath>

namespace caw::isolation {

namespace {
constexpr uint32_t kMinPool = 128;
}

void HostParameters::configure(const ParameterDescriptor* parameters, uint32_t count) {
    resolvers_.assign(count, ParameterResolver{});
    for (uint32_t i = 0; i < count; ++i) resolvers_[i].configure(parameters[i]);
    values_.assign(count, ParameterValue{});
    isTouched_.assign(count, 0);
}

void HostParameters::prepare(uint32_t maxFrames, uint32_t maxEvents) {
    maxFrames_ = maxFrames;
    poolSize_ = std::min(count(), std::max(kMinPool, 2 * maxEvents));
    pool_.assign(std::size_t{poolSize_} * maxFrames, 0.0);
    changes_.assign(maxEvents, Change{});
    touched_.assign(std::min(count(), maxEvents), 0);
}

void HostParameters::setInitial(uint32_t index, double value) noexcept {
    if (index < count()) resolvers_[index].setInitial(value);
}

double* HostParameters::takeBuffer() noexcept {
    return poolUsed_ < poolSize_ ? pool_.data() + std::size_t{poolUsed_++} * maxFrames_ : nullptr;
}

const ParameterValue* HostParameters::resolve(uint32_t frames, const BlockEvent* events, uint32_t eventCount) noexcept {
    const uint32_t n = count();
    if (frames > maxFrames_) frames = maxFrames_;
    poolUsed_ = 0;
    // The block's changes in frame order (arrival order within a frame), and the parameters they touch.
    uint32_t changes = 0, touched = 0;
    const auto room = static_cast<uint32_t>(changes_.size());
    for (uint32_t i = 0; i < eventCount && changes < room; ++i) {
        uint32_t index = 0;
        float v = 0.0f;
        if (!readParameterEvent(events[i], &index, &v) || index >= n || !std::isfinite(v) || events[i].frame >= frames)
            continue;
        uint32_t k = changes;
        for (; k > 0 && changes_[k - 1].frame > events[i].frame; --k) changes_[k] = changes_[k - 1];
        changes_[k] = Change{events[i].frame, index, v};
        ++changes;
        if (!isTouched_[index] && touched < touched_.size()) {
            isTouched_[index] = 1;
            touched_[touched++] = index;
        }
    }
    // Touched parameters: in stretches between their own changes, into a buffer of their own.
    for (uint32_t t = 0; t < touched; ++t) {
        const uint32_t p = touched_[t];
        ParameterResolver& r = resolvers_[p];
        double* buf = takeBuffer();
        if (!buf) {  // the pool is used up: every change lands at the block's start
            for (uint32_t c = 0; c < changes; ++c)
                if (changes_[c].index == p) r.setInitial(changes_[c].value);
            values_[p] = r.resolve(frames, nullptr, nullptr, nullptr);
            continue;
        }
        uint32_t pos = 0;
        auto fill = [&](uint32_t end) {
            if (end <= pos) return;
            const ParameterValue v = r.resolve(end - pos, nullptr, nullptr, buf + pos);
            if (!v.samples)
                for (uint32_t i = pos; i < end; ++i) buf[i] = v.value;
            pos = end;
        };
        for (uint32_t c = 0; c < changes; ++c) {
            if (changes_[c].index != p) continue;
            fill(changes_[c].frame);
            r.setBase(changes_[c].value);
        }
        fill(frames);
        values_[p] = ParameterValue{buf, buf[0]};
    }
    // The rest: once for the whole block (a constant, or a ramp still running from an earlier block).
    for (uint32_t p = 0; p < n; ++p) {
        if (isTouched_[p]) continue;
        ParameterResolver& r = resolvers_[p];
        double* buf = r.ramping() ? takeBuffer() : nullptr;
        if (r.ramping() && !buf) r.setInitial(r.target());  // no buffer left: jump instead of freezing the ramp
        values_[p] = r.resolve(frames, nullptr, nullptr, buf);
    }
    for (uint32_t t = 0; t < touched; ++t) isTouched_[touched_[t]] = 0;
    return values_.data();
}

}  // namespace caw::isolation

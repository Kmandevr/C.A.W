// The isolated host's parameters: a block's Parameter ring events to the values its component reads, real-time safe.
#pragma once

#include <cstdint>
#include <vector>

#include "isolation/spsc_ring.h"
#include "params.h"

// caw_plugin_host's (plugin_host.cpp), kept apart so a real-time test can drive it. One ParameterResolver per
// parameter (the engine's smoothing). Per block a parameter that got no event is resolved once for the whole block
// (a constant, or its ramp), as in-process; only one that got events is resolved in stretches between them, so a
// block costs O(parameters + events x their parameters), never events x all parameters. A change takes effect from
// its frame; events at one frame apply in arrival order. Per-frame values live in a pool of buffers sized at prepare
// for the parameters that move in a block (at most max(128, 2 x the ring's events) of them, never one per parameter):
// a parameter that needs one when the pool is used up jumps to its target at the block's start instead of ramping.
namespace caw::isolation {

class HostParameters {
public:
    // Off the audio thread: the component's parameters (their descriptors must outlive this), at their defaults.
    void configure(const ParameterDescriptor* parameters, uint32_t count);
    // Off the audio thread: buffers for blocks of up to `maxFrames` frames with up to `maxEvents` events.
    void prepare(uint32_t maxFrames, uint32_t maxEvents);
    // Off the audio thread (before it runs): a restored value, no ramp.
    void setInitial(uint32_t index, double value) noexcept;
    uint32_t count() const noexcept { return static_cast<uint32_t>(resolvers_.size()); }
    uint32_t bufferCount() const noexcept { return poolSize_; }

    // Audio thread: the values for a block of `frames` frames (at most prepare's) given its events (the ring's,
    // already checked: Parameter events with an index out of range or a value that is not finite are left out, as
    // are other kinds and any past prepare's maxEvents). Never allocates. The result holds count() values and stays
    // valid until the next call.
    const ParameterValue* resolve(uint32_t frames, const BlockEvent* events, uint32_t eventCount) noexcept;

private:
    struct Change {
        uint32_t frame = 0, index = 0;
        float value = 0.0f;
    };
    double* takeBuffer() noexcept;

    std::vector<ParameterResolver> resolvers_;
    std::vector<ParameterValue> values_;
    std::vector<double> pool_;       // poolSize_ x maxFrames_
    std::vector<Change> changes_;    // a block's Parameter events, in frame order
    std::vector<uint32_t> touched_;  // the indices that got one, each once
    std::vector<uint8_t> isTouched_;
    uint32_t maxFrames_ = 0;
    uint32_t poolSize_ = 0;
    uint32_t poolUsed_ = 0;
};

}  // namespace caw::isolation

// The isolated exchange's callback step and the host's parameter path allocate nothing (and give the right values).
#include <limits>
#include <string>
#include <vector>

#include "alloc_counter.h"
#include "isolation/block_exchange.h"
#include "isolation/host_parameters.h"
#include "isolation/shm_region.h"
#include "test.h"

using namespace caw::isolation;

TEST(isolation_audio_side_allocates_nothing) {
    const RingParams p{2, 128, 8, 4};
    RingLayout layout;
    std::string error;
    CHECK(computeLayout(p, &layout, &error));
    for (const WakeMode mode : {WakeMode::Poll, WakeMode::Signal}) {
        ShmRegion region = ShmRegion::create(layout.totalBytes, nullptr, &error);
        CHECK(region.valid());
        if (!region.valid()) return;
        RegionView view;
        CHECK(formatRegion(region.data(), region.size(), p, &view, &error));
        WakeEvent wake = WakeEvent::create(&error);
        AudioSide audio;
        CHECK(audio.init(region.data(), region.size(), 128, &wake, &error));
        audio.waker().setMode(mode);
        HostSide host;
        CHECK(host.init(region.data(), region.size(), &wake, &error));
        const auto echo = [](const BlockView& in, const SlotWriter& out) -> uint32_t {
            for (uint32_t c = 0; c < in.channels; ++c)
                for (uint32_t i = 0; i < in.frames; ++i) out.channel(c)[i] = in.channel(c)[i];
            return 0;
        };
        std::vector<float> a(128, 0.25f), b(128, -0.25f), o0(128), o1(128);
        const float* in[2] = {a.data(), b.data()};
        float* out[2] = {o0.data(), o1.data()};
        BlockEvent ev[2];
        ev[1].frame = 5;
        cawtest::AllocationScope scope;
        for (int n = 0; n < 500; ++n) {
            audio.process(in, out, 2, 64 + static_cast<uint32_t>(n % 65), ev, 2);
            if (n % 3 != 0) host.step(echo);  // the host keeps up two blocks in three; the ring fills, blocks miss
        }
        CHECK_EQ(scope.count(), std::size_t{0});
        CHECK(audio.stats().misses.load() > 0);
    }
}

// The host's parameter path (host_parameters.h) under a block full of events: out of order, several at one frame,
// several parameters, one ramping, others still: no allocation, and every frame's value right.
TEST(isolation_host_parameters_allocate_nothing) {
    caw::ParameterDescriptor d[3];
    for (auto& p : d) {
        p.minimum = 0.0;
        p.maximum = 4.0;
        p.defaultValue = 1.0;
    }
    d[0].id = "jump";
    d[1].id = "ramp";
    d[1].smoothingFrames = 8;
    d[2].id = "still";
    HostParameters hp;
    hp.configure(d, 3);
    hp.prepare(128, 16);
    // Out of frame order, two at frame 100 (the later one wins), one for the ramping parameter, and some to leave out:
    // an index out of range, a NaN, a frame past the block, a MIDI event.
    BlockEvent ev[8];
    ev[0] = parameterEvent(100, 0, 2.0f);
    ev[1] = parameterEvent(10, 0, 0.5f);
    ev[2] = parameterEvent(100, 0, 3.0f);
    ev[3] = parameterEvent(20, 1, 2.0f);
    ev[4] = parameterEvent(5, 7, 1.0f);
    ev[5] = parameterEvent(5, 2, std::numeric_limits<float>::quiet_NaN());
    ev[6] = parameterEvent(200, 2, 3.0f);
    ev[7].size = 1;
    const caw::ParameterValue* v = nullptr;
    {
        cawtest::AllocationScope scope;
        v = hp.resolve(128, ev, 8);
        CHECK_EQ(scope.count(), std::size_t{0});
    }
    CHECK(v[0].samples != nullptr);
    bool jump = true;
    for (uint32_t i = 0; i < 128; ++i) jump = jump && v[0].samples[i] == (i < 10 ? 1.0 : i < 100 ? 0.5 : 3.0);
    CHECK(jump);
    // The ramp: 1 until frame 20, then over 8 frames to 2, landing exactly.
    CHECK(v[1].samples != nullptr);
    if (v[1].samples) {
        CHECK_EQ(v[1].samples[19], 1.0);
        CHECK(v[1].samples[20] > 1.0 && v[1].samples[20] < 2.0);
        CHECK_EQ(v[1].samples[27], 2.0);
        CHECK_EQ(v[1].samples[127], 2.0);
    }
    CHECK(v[2].samples == nullptr);  // untouched and still: one value for the block, as in-process
    CHECK_EQ(v[2].value, 1.0);
    // Many blocks more, each full of events; still nothing allocated.
    cawtest::AllocationScope scope;
    for (int n = 0; n < 200; ++n) {
        for (uint32_t k = 0; k < 8; ++k) ev[k] = parameterEvent((n * 37u + k * 29u) % 64u, k % 3, 0.5f * (k % 5));
        v = hp.resolve(64, ev, 8);
    }
    CHECK_EQ(scope.count(), std::size_t{0});
    CHECK(hp.bufferCount() <= 3u);
}

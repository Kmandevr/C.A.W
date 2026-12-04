// The isolated exchange's callback step allocates nothing: hits, misses, a full ring and the optional wake alike.
#include <string>
#include <vector>

#include "alloc_counter.h"
#include "isolation/block_exchange.h"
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

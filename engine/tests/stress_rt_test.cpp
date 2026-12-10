// The Benchmark's timed loop allocates nothing: timing, progress and the load history are all preallocated.
#include <atomic>
#include <vector>

#include "alloc_counter.h"
#include "engine.h"
#include "route_math.h"
#include "stress_run.h"
#include "stress_scenarios.h"
#include "test.h"

using namespace caw;
using namespace caw::stress;

TEST(stress_timed_loop_never_allocates) {
    for (const char* id : {"three_tracks", "drums_kit", "flagship_heavy16"}) {
        Engine e(48000);
        e.setShedding(false);
        const std::vector<SuiteScenario> all = benchmarkScenarios();
        CHECK(e.setProject(findScenario(all, id)->make("")).find("\"ok\":true") != std::string::npos);
        constexpr int kFrames = 256;
        std::vector<float> l(kFrames), r(kFrames);
        for (int c = 0; c < 48000 / 4 / kFrames; ++c) e.process(l.data(), r.data(), kFrames);
        e.play();
        for (int c = 0; c < 20; ++c) e.process(l.data(), r.data(), kFrames);  // first notes: voices start
        const int64_t calls = 48000 / kFrames;
        std::vector<double> us(static_cast<size_t>(calls));
        Progress p;
        LoadHistory h;
        std::atomic<int32_t> cancel{0};
        int64_t n = 0;
        size_t count = 0;
        {
            cawtest::AllocationScope scope;
            n = timeCallbacks(e, kFrames, calls, us.data(), l.data(), r.data(), &p, &h, &cancel);
            count = scope.count();
        }
        CHECK_EQ(n, calls);
        CHECK_EQ(count, size_t{0});
        CHECK(h.written() > 0);
    }
}

// Idle tracks (2026-12-09): a 16-track song falling silent (chains asleep through whole chunks, silent nodes and routes
// skipped), a knob turned on a sleeping track and a preview waking one, then the loop's notes waking them all: no
// allocation or free on the audio thread anywhere in it.
TEST(idle_skips_and_waking_never_allocate) {
    ProjectSpec p = bigSong(16, false);
    p.loopBars = 4;
    for (LayerSpec& l : p.layers)
        for (ClipSpec& c : l.clips) {
            c.lengthSteps = 4;
            c.loop = false;
        }
    Engine e(48000);
    e.setShedding(false);
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    constexpr int kFrames = 256;
    std::vector<float> l(kFrames), r(kFrames);
    for (int c = 0; c < 48000 / 4 / kFrames; ++c) e.process(l.data(), r.data(), kFrames);
    e.play();
    for (int c = 0; c < 48000 / kFrames; ++c) e.process(l.data(), r.data(), kFrames);  // voices and tails started
    const ComponentSpec& fx = p.layers[1].components.front();
    idleSkipCountsForTest.clear();
    idleSkipsCountingForTest.store(true);
    size_t count = 0;
    for (int part = 0; part < 4; ++part) {
        if (part == 1) e.setComponentParam(p.layers[1].id, 0, fx.params.front().first, fx.params.front().second * 0.5);
        if (part == 2) e.noteOn(p.layers[0].id, 3, 62, 0.9);
        if (part == 3) e.noteOff(3);
        cawtest::AllocationScope scope;
        for (int c = 0; c < 2 * 48000 / kFrames; ++c) e.process(l.data(), r.data(), kFrames);  // through the loop at 8 s
        count += scope.count();
    }
    CHECK_EQ(count, size_t{0});
    CHECK(idleSkipCountsForTest.total() > 1000);
    idleSkipsCountingForTest.store(false);
}


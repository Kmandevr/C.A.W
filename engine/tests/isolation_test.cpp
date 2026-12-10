// The isolated host's shared-memory audio ring: two-process ping-pong, a producer that never waits, stress, bad input.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cmath>
#include <cstring>
#include <limits>
#include <memory>
#include <new>
#include <random>
#include <string>
#include <thread>
#include <vector>

#if !defined(_WIN32)
#include <sys/stat.h>
#include <unistd.h>
#endif

#include "child_process.h"
#include "isolation/block_exchange.h"
#include "isolation/shm_region.h"
#include "isolation/spsc_ring.h"
#include "isolation/wake.h"
#include "test.h"
#include "thread_tuning.h"

using namespace caw::isolation;

namespace {

using Clock = std::chrono::steady_clock;

// The host's "plug-in": exact in float (a sign flip and a halving), so the expected output is bit-exact anywhere.
float hostOut(float x) { return -(x * 0.5f); }
uint8_t hostEventByte(uint8_t b) { return static_cast<uint8_t>(b ^ 0xFF); }

uint32_t echo(const BlockView& in, const SlotWriter& out) {
    for (uint32_t c = 0; c < in.channels; ++c) {
        const float* src = in.channel(c);
        float* dst = out.channel(c);
        for (uint32_t i = 0; i < in.frames; ++i) dst[i] = hostOut(src[i]);
    }
    uint32_t n = 0;
    for (uint32_t i = 0; i < in.eventCount; ++i) {
        BlockEvent e;
        if (!in.event(i, &e)) continue;
        e.bytes[0] = hostEventByte(e.bytes[0]);
        out.events()[n++] = e;
    }
    return n;
}

bool sameBits(float a, float b) { return std::memcmp(&a, &b, sizeof a) == 0; }

// A region sized and formatted for `p`.
struct Region {
    ShmRegion shm;
    bool ok = false;
    explicit Region(const RingParams& p) {
        RingLayout layout;
        std::string error;
        if (!computeLayout(p, &layout, &error)) return;
        shm = ShmRegion::createIsolated(layout.totalBytes, &error);
        if (!shm.valid()) {
            std::printf("  region: %s\n", error.c_str());
            return;
        }
        RegionView view;
        ok = formatRegion(shm.data(), shm.size(), p, &view, &error);
    }
};

// 64-byte aligned scratch memory for header tests.
struct Aligned {
    std::size_t size;
    unsigned char* p;
    explicit Aligned(std::size_t n) : size(n), p(static_cast<unsigned char*>(::operator new(n, std::align_val_t{64}))) {
        std::memset(p, 0, n);
    }
    ~Aligned() { ::operator delete(p, std::align_val_t{64}); }
    Aligned(const Aligned&) = delete;
    Aligned& operator=(const Aligned&) = delete;
};

// The audio side's whole stream, to check what comes back at a delay of `latency` frames.
struct Stream {
    uint32_t channels;
    uint32_t latency;
    std::vector<std::vector<float>> input;
    std::mt19937 rng;
    Stream(uint32_t ch, uint32_t lat, uint32_t seed) : channels(ch), latency(lat), input(ch), rng(seed) {}

    // Fills `block` with the next `frames` input samples and records them.
    void next(std::vector<std::vector<float>>& block, uint32_t frames) {
        std::uniform_real_distribution<float> d(-1.0f, 1.0f);
        for (uint32_t c = 0; c < channels; ++c) {
            block[c].resize(frames);
            for (uint32_t i = 0; i < frames; ++i) {
                block[c][i] = d(rng);
                input[c].push_back(block[c][i]);
            }
        }
    }
    float expected(uint32_t c, uint64_t pos) const {
        return pos < latency ? 0.0f : hostOut(input[c][pos - latency]);
    }
    float dry(uint32_t c, uint64_t pos) const { return pos < latency ? 0.0f : input[c][pos - latency]; }
};

// Checks the block the last process() call played at stream position `pos`: the host's output where it hit, the
// input `latency` frames late (or silence) where it missed, bit for bit after the leading frames a fade changed;
// those only bounded. Returns the samples that differ.
int wrongSamples(const AudioSide& audio, const Stream& stream, const std::vector<std::vector<float>>& out,
                 uint64_t pos, uint32_t frames, MissPolicy policy = MissPolicy::Dry) {
    int wrong = 0;
    const bool hit = audio.lastBlockHit();
    for (uint32_t c = 0; c < stream.channels; ++c)
        for (uint32_t i = 0; i < frames; ++i) {
            const float got = out[c][i];
            if (i < audio.lastFadedFrames()) {
                // A ramp adds at most the step it removes (last sample played minus the bypass's first): with
                // samples within +-1, at most 3.
                if (!(got >= -3.0f && got <= 3.0f)) ++wrong;
                continue;
            }
            const float want = hit ? stream.expected(c, pos + i)
                                   : (policy == MissPolicy::Dry ? stream.dry(c, pos + i) : 0.0f);
            if (!sameBits(got, want)) {
                ++wrong;
            }
        }
    return wrong;
}

struct Ptrs {
    std::vector<const float*> in;
    std::vector<float*> out;
    Ptrs(std::vector<std::vector<float>>& i, std::vector<std::vector<float>>& o) {
        for (auto& v : i) in.push_back(v.data());
        for (auto& v : o) out.push_back(v.data());
    }
};

// A busy wait: sleeps are a millisecond or more on Windows, far longer than these.
void spinFor(std::chrono::microseconds d) {
    const auto end = Clock::now() + d;
    while (Clock::now() < end) std::this_thread::yield();
}

int argInt(const char* s) { return static_cast<int>(std::strtol(s, nullptr, 10)); }

}  // namespace

// The host side in a child process: attaches the region it inherited, echoes `count` blocks through hostOut and exits.
// args: region handle, wake handle, "poll" or "signal", count. Exit codes: 0 done, 2 bad args, 3 attach, 4 fault,
// 5 idle for 20 s.
CAW_TEST_CHILD(isolation_echo) {
    if (argc != 4) return 2;
    NativeHandle regionHandle = invalidHandle();
    if (!parseHandle(argv[0], &regionHandle)) return 2;
    NativeHandle wakeHandle = invalidHandle();
    const bool hasWake = std::strcmp(argv[1], "none") != 0;
    if (hasWake && !parseHandle(argv[1], &wakeHandle)) return 2;
    const bool signal = std::strcmp(argv[2], "signal") == 0;
    const int count = argInt(argv[3]);
    std::string error;
    ShmRegion region = ShmRegion::attach(regionHandle, 0, &error);
    if (!region.valid()) {
        std::fprintf(stderr, "child: %s\n", error.c_str());
        return 3;
    }
    WakeEvent wake = WakeEvent::attach(wakeHandle, &error);
    HostSide host;
    if (!host.init(region.data(), region.size(), &wake, &error)) {
        std::fprintf(stderr, "child: %s\n", error.c_str());
        return 3;
    }
    host.waiter().setMode(signal ? WakeMode::Signal : WakeMode::Poll);
    host.waiter().setPolling(4096, 50);  // the next block follows the answer at once; sleeps are coarse on Windows
    int done = 0;
    auto lastWork = Clock::now();
    while (done < count) {
        const uint32_t token = host.waiter().prepare();
        const auto step = host.step(echo);
        if (step == HostSide::Step::Processed) {
            ++done;
            lastWork = Clock::now();
            continue;
        }
        if (step == HostSide::Step::Fault) return 4;
        if (Clock::now() - lastWork > std::chrono::seconds(20)) return 5;
        host.waiter().wait(token, signal ? 2000000u : 200u);
    }
    return 0;
}

namespace {

// The engine side of a two-process run: N blocks (random sizes up to the latency when `randomSizes`), each one's
// answer awaited before the next callback, so nothing may miss; every sample and event checked bit for bit.
void pingPong(WakeMode mode, bool randomSizes, int blocks) {
    const RingParams p{2, 256, 8, 4};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    WakeEvent wake = WakeEvent::create(&error);
    CHECK(wake.valid());
    AudioSide audio;
    CHECK(audio.init(r.shm.data(), r.shm.size(), 256, &wake, &error));
    audio.waker().setMode(mode);

    std::vector<NativeHandle> inherit{r.shm.handle()};
    if (wake.handle() != invalidHandle()) inherit.push_back(wake.handle());
    CHECK(r.shm.setInheritable(true));
    if (wake.handle() != invalidHandle()) CHECK(wake.setInheritable(true));
    cawtest::ChildProcess child;
    const bool started = child.start({"isolation_echo", handleToText(r.shm.handle()),
                                      wake.handle() != invalidHandle() ? handleToText(wake.handle()) : "none",
                                      mode == WakeMode::Signal ? "signal" : "poll", std::to_string(blocks)},
                                     inherit, &error);
    r.shm.setInheritable(false);
    wake.setInheritable(false);
    CHECK(started);
    if (!started) {
        std::printf("  %s\n", error.c_str());
        return;
    }

    Stream stream(2, 256, 7);
    std::vector<std::vector<float>> in(2), out(2, std::vector<float>(256));
    std::mt19937 sizes(11);
    struct Timed {
        uint64_t pos;
        BlockEvent e;
    };
    std::vector<Timed> sentEvents;  // at their input positions
    std::vector<Timed> received;    // at the positions they played
    uint64_t pos = 0;
    int badSamples = 0, badEvents = 0;
    bool timedOut = false;
    for (int n = 0; n < blocks && !timedOut; ++n) {
        const uint32_t frames = randomSizes ? 1 + sizes() % 256 : 256;
        stream.next(in, frames);
        std::vector<BlockEvent> ev;
        for (uint32_t k = 0; k < 1 + static_cast<uint32_t>(n % 3); ++k) {
            BlockEvent e;
            e.frame = (k * 37u) % frames;
            e.size = 3;
            e.bytes[0] = static_cast<uint8_t>(0x90 + k);
            e.bytes[1] = static_cast<uint8_t>(n & 0x7f);
            e.bytes[2] = 100;
            ev.push_back(e);
        }
        for (const BlockEvent& e : ev) sentEvents.push_back({pos + e.frame, e});
        Ptrs ptr(in, out);
        audio.process(ptr.in.data(), ptr.out.data(), 2, frames, ev.data(), static_cast<uint32_t>(ev.size()));
        for (uint32_t c = 0; c < 2; ++c)
            for (uint32_t i = 0; i < frames; ++i)
                if (!sameBits(out[c][i], stream.expected(c, pos + i))) ++badSamples;
        // The host's events due in this block, each with its first byte flipped by the host.
        for (uint32_t k = 0; k < audio.eventCount(); ++k)
            received.push_back({pos + audio.events()[k].frame, audio.events()[k]});
        pos += frames;
        // Not the audio callback: the test waits for the host so that no block may miss.
        const auto deadline = Clock::now() + std::chrono::seconds(10);
        while (audio.answered() <= static_cast<uint64_t>(n) && !audio.answerReady()) {
            if (Clock::now() > deadline) {
                timedOut = true;
                std::printf("  no answer to block %d of %d\n", n, blocks);
                break;
            }
            std::this_thread::yield();
        }
    }
    CHECK(!timedOut);
    // Every event came back in order, playing exactly `latency` frames after it was sent (with its audio); those not
    // yet due are still queued.
    std::stable_sort(sentEvents.begin(), sentEvents.end(), [](const Timed& a, const Timed& b) { return a.pos < b.pos; });
    std::size_t due = 0;
    for (const Timed& t : sentEvents)
        if (t.pos + 256 < pos) ++due;
    CHECK(received.size() >= due);
    if (received.size() < due)
        std::printf("  events: %zu of %zu due; late %llu, bad %llu\n", received.size(), due,
                    static_cast<unsigned long long>(audio.stats().late.load()),
                    static_cast<unsigned long long>(audio.stats().badEvents.load()));
    for (std::size_t k = 0; k < received.size() && k < sentEvents.size(); ++k) {
        const Timed& got = received[k];
        const Timed& want = sentEvents[k];
        if (got.pos != want.pos + 256 || got.e.size != want.e.size || got.e.bytes[0] != hostEventByte(want.e.bytes[0]) ||
            got.e.bytes[1] != want.e.bytes[1] || got.e.bytes[2] != want.e.bytes[2])
            ++badEvents;
    }
    CHECK_EQ(badSamples, 0);
    CHECK_EQ(badEvents, 0);
    CHECK_EQ(audio.stats().misses.load(), uint64_t{0});
    CHECK_EQ(audio.stats().dropped.load(), uint64_t{0});
    CHECK_EQ(audio.stats().faults.load(), uint64_t{0});
    CHECK_EQ(audio.stats().badEvents.load(), uint64_t{0});
    CHECK_EQ(child.wait(20000), 0);
    if (mode == WakeMode::Signal && WakeEvent::supported()) CHECK(audio.waker().signals() > 0);
    if (mode == WakeMode::Poll) CHECK_EQ(audio.waker().signals(), uint64_t{0});
}

}  // namespace

TEST(isolation_ping_pong_two_processes_poll) { pingPong(WakeMode::Poll, false, 400); }
TEST(isolation_ping_pong_two_processes_signal) { pingPong(WakeMode::Signal, false, 400); }
TEST(isolation_ping_pong_two_processes_random_sizes) {
    pingPong(WakeMode::Poll, true, 600);
    pingPong(WakeMode::Signal, true, 600);
}

// A host that never answers (stalled): every call returns at once, bypasses and counts a miss; no call waits.
TEST(isolation_producer_never_waits) {
    const RingParams p{2, 128, 4, 4};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    WakeEvent wake = WakeEvent::create(&error);
    for (const MissPolicy policy : {MissPolicy::Dry, MissPolicy::Silence}) {
        for (const WakeMode mode : {WakeMode::Poll, WakeMode::Signal}) {
            Region fresh(p);
            AudioSide audio;
            CHECK(audio.init(fresh.shm.data(), fresh.shm.size(), 128, &wake, &error));
            audio.setMissPolicy(policy);
            audio.waker().setMode(mode);
            Stream stream(2, 128, 3);
            std::vector<std::vector<float>> in(2), out(2, std::vector<float>(128));
            const int blocks = 2000;
            Clock::duration worst{};
            int wrong = 0;
            for (int n = 0; n < blocks; ++n) {
                stream.next(in, 128);
                Ptrs ptr(in, out);
                const auto t0 = Clock::now();
                audio.process(ptr.in.data(), ptr.out.data(), 2, 128, nullptr, 0);
                const auto took = Clock::now() - t0;
                if (took > worst) worst = took;
                wrong += wrongSamples(audio, stream, out, static_cast<uint64_t>(n) * 128, 128, policy);
                if (n > 0 && audio.lastBlockHit()) ++wrong;
            }
            CHECK_EQ(wrong, 0);
            // The first block plays the delay line's silence; every later one misses.
            CHECK_EQ(audio.stats().misses.load(), static_cast<uint64_t>(blocks - 1));
            CHECK_EQ(audio.stats().dropped.load(), static_cast<uint64_t>(blocks - static_cast<int>(p.slots)));
            CHECK_EQ(audio.stats().faults.load(), uint64_t{0});
            // Generous for sanitizer builds and busy runners; a wait would be the host's whole lifetime.
            CHECK(worst < std::chrono::milliseconds(20));
            // The host sleeps on nothing here, so even the Signal mode makes no system call.
            CHECK_EQ(audio.waker().signals(), uint64_t{0});
        }
    }
}

// The host on another thread at its own uneven pace, the callback at random block sizes and event counts: every
// block either plays the host's output bit for bit at the fixed delay, or is bypassed dry and counted as a miss.
TEST(isolation_stress_random_block_sizes) {
    const RingParams p{3, 512, 16, 8};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    WakeEvent wake = WakeEvent::create(&error);
    for (const WakeMode mode : {WakeMode::Poll, WakeMode::Signal}) {
        Region fresh(p);
        AudioSide audio;
        const uint32_t latency = 384;
        CHECK(audio.init(fresh.shm.data(), fresh.shm.size(), latency, &wake, &error));
        audio.waker().setMode(mode);
        HostSide host;
        CHECK(host.init(fresh.shm.data(), fresh.shm.size(), &wake, &error));
        host.waiter().setMode(mode);
        host.waiter().setPolling(20000, 20);  // rarely sleeps: a sleep is a millisecond or more on Windows
        std::atomic<bool> stop{false};
        std::atomic<int> hostFaults{0};
        std::thread hostThread([&] {
            std::mt19937 rng(5);
            while (!stop.load(std::memory_order_relaxed)) {
                const uint32_t token = host.waiter().prepare();
                const auto step = host.step(echo);
                if (step == HostSide::Step::Fault) hostFaults.fetch_add(1);
                if (step == HostSide::Step::Processed) {
                    if (rng() % 64 == 0) spinFor(std::chrono::microseconds(rng() % 400));  // a slow block
                    continue;
                }
                host.waiter().wait(token, 2000);
            }
        });
        Stream stream(3, latency, 21);
        std::vector<std::vector<float>> in(3), out(3, std::vector<float>(512));
        std::mt19937 rng(9);
        uint64_t pos = 0, hits = 0, misses = 0;
        int wrong = 0;
        const int blocks = 4000;
        for (int n = 0; n < blocks; ++n) {
            const uint32_t frames = 1 + rng() % latency;
            stream.next(in, frames);
            std::vector<BlockEvent> ev(rng() % 20);  // over 16 at times: the excess is counted, not sent
            for (auto& e : ev) {
                e.frame = rng() % frames;
                e.size = 1;
            }
            const uint64_t before = audio.stats().misses.load();
            Ptrs ptr(in, out);
            audio.process(ptr.in.data(), ptr.out.data(), 3, frames, ev.data(), static_cast<uint32_t>(ev.size()));
            const bool missed = audio.stats().misses.load() != before;
            (missed ? misses : hits) += 1;
            if (missed == audio.lastBlockHit()) ++wrong;
            wrong += wrongSamples(audio, stream, out, pos, frames);
            pos += frames;
            spinFor(std::chrono::microseconds(rng() % 200));  // a callback's pacing, roughly
        }
        stop.store(true);
        hostThread.join();
        CHECK_EQ(wrong, 0);
        CHECK_EQ(hits + misses, static_cast<uint64_t>(blocks));
        CHECK(hits > 0);  // the hit path is exercised (most blocks hit on an idle machine; a loaded one misses more)
        CHECK_EQ(audio.stats().faults.load(), uint64_t{0});
        CHECK_EQ(hostFaults.load(), 0);
        CHECK_EQ(host.faults(), uint64_t{0});
    }
}

// The host's loop as caw_plugin_host runs it (Poll: 64 yields, then 100 µs sleeps; the idle backoff; its naps) against
// the Engine's 64-frame blocks (played 512 late, 16 slots) in device callbacks of 256 frames at a device's pace.
// [Fact, run 48359838675] On Windows the host's sleep_for(100 µs) lasted the system timer's tick (about 15.6 ms)
// and missed 397 of 760 blocks. Sleeping through tuning::nap (a high-resolution timer on Windows) the loop misses at
// most a quarter, isolated_module_test's bound for the real host; with its sleeps ending on 15.625 ms ticks
// (setSleepTickForTest: Windows' sleep_for) it misses about a third on any system.
TEST(isolation_poll_host_keeps_up_with_paced_callbacks) {
    const char* timing = std::getenv("CAW_TIMING_TESTS");
    const bool timingRun = timing && std::strcmp(timing, "1") == 0;
    uint64_t napMissed = 0;
    for (const uint32_t tick : {0u, 15625u}) {
        const RingParams p{2, 512, 0, 16};  // as IsolatedModuleProcessor makes it: blocks of up to 512 frames
        Region r(p);
        CHECK(r.ok);
        if (!r.ok) return;
        std::string error;
        AudioSide audio;
        const uint32_t latency = 512;
        CHECK(audio.init(r.shm.data(), r.shm.size(), latency, nullptr, &error));
        HostSide host;
        CHECK(host.init(r.shm.data(), r.shm.size(), nullptr, &error));
        std::atomic<bool> stop{false};
        std::thread hostThread([&] {
            caw::tuning::Napper* napper = caw::tuning::napOpen();
            Waiter& w = host.waiter();
            w.setNapper(napper);
            w.setPolling(64, 100);
            w.setIdleBackoff(50000, 2000);
            w.setSleepTickForTest(tick);
            while (!stop.load(std::memory_order_acquire)) {
                const uint32_t token = w.prepare();
                const auto step = host.step(echo);
                if (step == HostSide::Step::Processed) w.blockArrived();
                else if (step == HostSide::Step::Idle) w.wait(token, 2000);
                else if (step == HostSide::Step::Busy) caw::tuning::nap(napper, 100000);
            }
            w.setNapper(nullptr);
            caw::tuning::napClose(napper);
        });
        caw::tuning::Napper* pace = caw::tuning::napOpen();
        Stream stream(2, latency, 17);
        std::vector<std::vector<float>> in(2), out(2, std::vector<float>(64));
        const int period = 256, count = 48000 / period;  // a second
        const auto start = Clock::now();
        int wrong = 0;
        uint64_t pos = 0;
        for (int k = 0; k < count; ++k) {
            const auto due = start + std::chrono::microseconds(int64_t{k} * period * 1000000 / 48000);
            const auto now = Clock::now();
            if (due > now)
                caw::tuning::nap(pace, std::chrono::duration_cast<std::chrono::nanoseconds>(due - now).count());
            for (int c = 0; c < period / 64; ++c) {  // the Engine's 64-frame steps within the callback
                stream.next(in, 64);
                Ptrs ptr(in, out);
                audio.process(ptr.in.data(), ptr.out.data(), 2, 64, nullptr, 0);
                wrong += wrongSamples(audio, stream, out, pos, 64);
                pos += 64;
            }
        }
        caw::tuning::napClose(pace);
        stop.store(true, std::memory_order_release);
        hostThread.join();
        const uint64_t missed = audio.stats().misses.load(), blocks = audio.stats().blocks.load();
        std::printf("  host sleeps %s: %llu of %llu blocks missed\n", tick ? "on 15.625 ms ticks" : "through nap",
                    static_cast<unsigned long long>(missed), static_cast<unsigned long long>(blocks));
        CHECK_EQ(wrong, 0);
        CHECK_EQ(blocks, static_cast<uint64_t>(count * period / 64));
        CHECK_EQ(audio.stats().faults.load(), uint64_t{0});
        if (!tick) {
            napMissed = missed;
            CHECK(missed * 4 <= blocks);
        } else if (napMissed == 0 && timingRun) {
            // Measured idle: about 232 of 748 (a block waits up to a tick, 15.6 ms, for a deadline 10.7 ms away). On a
            // busy machine the 64 yields keep the host awake longer and the count varies (12 to 217 with every core
            // busy; 28 with the nap run clean beside ctest -j3, #366), so a clean nap run does not show an idle
            // machine: it is checked only alone (CAW_TIMING_TESTS=1: ctest's RUN_SERIAL caw_isolation_timing), when
            // the run with naps was clean, and against an eighth.
            CHECK(missed * 8 > blocks);
        }
    }
}

// A host stalled for longer than the engine's history of sent blocks, then catching up: its old answers are late,
// not faults, and once it keeps up again every block plays its output bit for bit.
TEST(isolation_recovers_after_a_long_stall) {
    const RingParams p{1, 64, 0, 4};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    AudioSide audio;
    CHECK(audio.init(r.shm.data(), r.shm.size(), 64, nullptr, &error));
    HostSide host;
    CHECK(host.init(r.shm.data(), r.shm.size(), nullptr, &error));
    Stream stream(1, 64, 13);
    std::vector<std::vector<float>> in(1), out(1, std::vector<float>(64));
    uint64_t pos = 0;
    auto callback = [&] {
        stream.next(in, 64);
        Ptrs ptr(in, out);
        const uint64_t before = audio.stats().misses.load();
        audio.process(ptr.in.data(), ptr.out.data(), 1, 64, nullptr, 0);
        const bool missed = audio.stats().misses.load() != before;
        CHECK_EQ(wrongSamples(audio, stream, out, pos, 64), 0);
        pos += 64;
        return missed;
    };
    for (int n = 0; n < 200; ++n) callback();  // the host stalls: ring 0 fills, later blocks are dropped
    while (host.step(echo) == HostSide::Step::Processed) {}  // it answers the four blocks it had
    callback();  // takes those answers: 196 blocks old
    CHECK_EQ(audio.stats().faults.load(), uint64_t{0});
    CHECK(audio.stats().late.load() >= 4);
    int misses = 0;
    for (int n = 0; n < 50; ++n) {
        host.step(echo);
        misses += callback() ? 1 : 0;
    }
    CHECK(misses <= 1);  // at most the block whose predecessor was dropped
    CHECK_EQ(audio.stats().faults.load(), uint64_t{0});
}

// Every header field another process could get wrong is refused on attach, naming the problem.
TEST(isolation_attach_refuses_malformed_headers) {
    const RingParams p{2, 64, 4, 4};
    RingLayout layout;
    std::string error;
    CHECK(computeLayout(p, &layout, &error));
    Aligned mem(layout.totalBytes + 4096);
    RegionView view;
    CHECK(formatRegion(mem.p, mem.size, p, &view, &error));
    CHECK(attachRegion(mem.p, mem.size, &view, &error));
    RegionHeader good;
    std::memcpy(&good, mem.p, sizeof good);

    auto refuses = [&](const char* what, auto&& corrupt, std::size_t bytes, const char* expect) {
        std::memcpy(mem.p, &good, sizeof good);
        RegionHeader h = good;
        corrupt(h);
        std::memcpy(mem.p, &h, sizeof h);
        std::string why;
        RegionView v;
        const bool attached = attachRegion(mem.p, bytes, &v, &why);
        if (attached || why.find(expect) == std::string::npos) {
            std::printf("  %s: attached=%d error='%s'\n", what, attached ? 1 : 0, why.c_str());
            cawtest::fail(__FILE__, __LINE__, what);
        }
    };
    const std::size_t full = mem.size;
    refuses("magic", [](RegionHeader& h) { h.magic ^= 1; }, full, "magic");
    refuses("version", [](RegionHeader& h) { h.version = kRegionVersion + 1; }, full, "version");
    refuses("old version", [](RegionHeader& h) { h.version = 1; }, full, "version");
    refuses("header size", [](RegionHeader& h) { h.headerBytes = 8; }, full, "header size");
    refuses("no channels", [](RegionHeader& h) { h.channels = 0; }, full, "channels");
    refuses("too many channels", [](RegionHeader& h) { h.channels = kMaxRingChannels + 1; }, full, "channels");
    refuses("too many frames", [](RegionHeader& h) { h.frames = kMaxRingFrames + 1; }, full, "frames");
    refuses("too many events", [](RegionHeader& h) { h.events = kMaxRingEvents + 1; }, full, "events");
    refuses("slots not a power of two", [](RegionHeader& h) { h.slots = 3; }, full, "slots");
    refuses("too many slots", [](RegionHeader& h) { h.slots = 32; }, full, "slots");
    refuses("total size", [](RegionHeader& h) { h.totalBytes += 64; }, full, "offsets");
    refuses("slot size", [](RegionHeader& h) { h.slotBytes = 64; }, full, "offsets");
    refuses("ring offset", [](RegionHeader& h) { h.ringOffset[1] = 1u << 30; }, full, "offsets");
    refuses("larger than the region", [](RegionHeader&) {}, layout.totalBytes - 1, "larger than the region");
    refuses("bigger parameters than the region", [](RegionHeader& h) {
        RingLayout big;
        h.frames = 4096;
        h.channels = 16;
        computeLayout(RingParams{16, 4096, h.events, h.slots}, &big, nullptr);
        h.totalBytes = big.totalBytes;
        h.slotBytes = big.slotBytes;
        h.ringOffset[0] = big.ringOffset[0];
        h.ringOffset[1] = big.ringOffset[1];
    }, full, "larger than the region");
    refuses("smaller than a header", [](RegionHeader&) {}, sizeof(RegionHeader) - 1, "smaller than its header");

    // Counters too far apart, or the read counter ahead of the write counter.
    std::memcpy(mem.p, &good, sizeof good);
    CHECK(attachRegion(mem.p, mem.size, &view, &error));
    view.ring[0].control->writeSeq.store(p.slots + 1);
    CHECK(!attachRegion(mem.p, mem.size, &view, &error));
    CHECK(error.find("counters") != std::string::npos);
    view.ring[0].control->writeSeq.store(0);
    view.ring[1].control->readSeq.store(1);
    CHECK(!attachRegion(mem.p, mem.size, &view, &error));
    view.ring[1].control->readSeq.store(0);
    CHECK(attachRegion(mem.p, mem.size, &view, &error));
    // A misaligned pointer.
    CHECK(!attachRegion(mem.p + 8, mem.size - 8, &view, &error));
    CHECK(!attachRegion(nullptr, mem.size, &view, &error));
}

// Out-of-range counters, slot headers, events and sequence numbers at run time: refused and counted, never followed.
TEST(isolation_out_of_range_indices) {
    const RingParams p{2, 64, 4, 4};
    RingLayout layout;
    std::string error;
    computeLayout(p, &layout, &error);
    Aligned mem(layout.totalBytes);
    RegionView view;
    CHECK(formatRegion(mem.p, mem.size, p, &view, &error));
    RingView& ring = view.ring[0];

    // The consumer: the producer's counter more than a ring ahead.
    BlockConsumer consumer;
    consumer.bind(ring);
    BlockView b;
    CHECK(consumer.front(&b) == BlockConsumer::Status::Empty);
    ring.control->writeSeq.store(p.slots + 1);
    CHECK(consumer.front(&b) == BlockConsumer::Status::Corrupt);
    consumer.pop();  // does nothing: the counters are out of range
    CHECK_EQ(ring.control->readSeq.load(), uint64_t{0});
    ring.control->writeSeq.store(1);
    // A slot header over the maxima, field by field.
    SlotHeader* s = ring.slot(0);
    auto expectCorrupt = [&](uint32_t frames, uint32_t channels, uint32_t events) {
        s->frames.store(frames);
        s->channels.store(channels);
        s->eventCount.store(events);
        return consumer.front(&b) == BlockConsumer::Status::Corrupt;
    };
    CHECK(expectCorrupt(65, 1, 0));
    CHECK(expectCorrupt(0, 1, 0));
    CHECK(expectCorrupt(64, 3, 0));
    CHECK(expectCorrupt(64, 0, 0));
    CHECK(expectCorrupt(64, 2, 5));
    CHECK(!expectCorrupt(64, 2, 4));
    CHECK(consumer.faults() >= 6);
    // Events out of range are refused one by one.
    auto* events = reinterpret_cast<BlockEvent*>(reinterpret_cast<unsigned char*>(s) + layout.eventsOffset);
    events[0] = BlockEvent{63, 3, 0, {1, 2, 3}};
    events[1] = BlockEvent{64, 3, 0, {}};
    events[2] = BlockEvent{0, 9, 0, {}};
    events[3] = BlockEvent{0xFFFFFFFFu, 0, 0, {}};
    CHECK(consumer.front(&b) == BlockConsumer::Status::Ok);
    BlockEvent e;
    CHECK(b.event(0, &e));
    CHECK(!b.event(1, &e));
    CHECK(!b.event(2, &e));
    CHECK(!b.event(3, &e));
    CHECK(!b.event(4, &e));  // past the count
    // A kind this side does not know, and a Parameter event of the wrong size, are refused too.
    events[1] = BlockEvent{1, 3, 3, {}};
    events[2] = parameterEvent(2, 7, 0.5f);
    events[3] = parameterEvent(3, 7, 0.5f);
    events[3].size = 4;
    CHECK(consumer.front(&b) == BlockConsumer::Status::Ok);
    CHECK(!b.event(1, &e));
    CHECK(b.event(2, &e));
    uint32_t index = 0;
    float value = 0.0f;
    CHECK(readParameterEvent(e, &index, &value));
    CHECK_EQ(index, 7u);
    CHECK_EQ(value, 0.5f);
    CHECK(!b.event(3, &e));
    CHECK(!readParameterEvent(events[0], &index, &value));  // a MIDI event is not one
    consumer.pop();
    CHECK_EQ(ring.control->readSeq.load(), uint64_t{1});

    // The producer: the consumer's counter ahead of its own.
    BlockProducer producer;
    view.ring[1].control->readSeq.store(5);
    producer.bind(view.ring[1]);  // write counter 0
    SlotWriter w;
    CHECK(!producer.begin(&w));
    CHECK_EQ(producer.faults(), uint64_t{1});
    view.ring[1].control->readSeq.store(0);
    float zero[64] = {};
    const float* chans[2] = {zero, zero};
    CHECK(!producer.push(0, chans, 3, 64, nullptr, 0));   // over the channels
    CHECK(!producer.push(0, chans, 2, 65, nullptr, 0));   // over the frames
    CHECK(!producer.push(0, chans, 2, 64, nullptr, 5));   // over the events
    CHECK(producer.push(0, chans, 2, 64, nullptr, 0));

    // The audio side: answers with sequence numbers or sizes it never sent are faults and play nothing.
    for (RingView& v : view.ring) {
        v.control->writeSeq.store(0);
        v.control->readSeq.store(0);
    }
    AudioSide audio;
    CHECK(audio.init(mem.p, mem.size, 64, nullptr, &error));
    BlockProducer fake;  // a hostile host
    fake.bind(view.ring[1]);
    float in0[64], in1[64], out0[64], out1[64];
    for (int i = 0; i < 64; ++i) in0[i] = in1[i] = static_cast<float>(i);
    const float* ins[2] = {in0, in1};
    float* outs[2] = {out0, out1};
    audio.process(ins, outs, 2, 64, nullptr, 0);  // block 0 sent
    CHECK(fake.push(7, chans, 2, 64, nullptr, 0));         // never sent
    CHECK(fake.push(0, chans, 2, 32, nullptr, 0));         // block 0 with the wrong size
    CHECK(fake.push(~uint64_t{0}, chans, 2, 64, nullptr, 0));
    audio.process(ins, outs, 2, 64, nullptr, 0);
    CHECK_EQ(audio.stats().faults.load(), uint64_t{3});
    CHECK_EQ(audio.stats().misses.load(), uint64_t{1});  // block 1 bypassed dry
    CHECK(sameBits(out0[5], 5.0f));
    // A host counter far ahead: refused every callback, nothing read.
    view.ring[1].control->writeSeq.store(1000);
    audio.process(ins, outs, 2, 64, nullptr, 0);
    CHECK(audio.stats().faults.load() > 3);
    // Calls over the latency (here the ring's frames) or the ring's channels are configuration errors: silence out,
    // nothing sent, not misses.
    float big[128];
    for (float& x : big) x = 1.0f;
    const float* bigIn[2] = {big, big};
    float bigOut0[128], bigOut1[128];
    float* bigOut[2] = {bigOut0, bigOut1};
    const uint64_t missesBefore = audio.stats().misses.load();
    const uint64_t blocksSent = audio.answered();
    audio.process(bigIn, bigOut, 2, 128, nullptr, 0);
    CHECK_EQ(audio.stats().misses.load(), missesBefore);
    CHECK_EQ(audio.stats().configErrors.load(), uint64_t{1});
    CHECK(sameBits(bigOut0[0], 0.0f) && sameBits(bigOut1[127], 0.0f));
    CHECK_EQ(audio.answered(), blocksSent);

    // The host side skips a malformed block from the engine.
    for (RingView& v : view.ring) {
        v.control->writeSeq.store(0);
        v.control->readSeq.store(0);
    }
    HostSide host;
    CHECK(host.init(mem.p, mem.size, nullptr, &error));
    view.ring[0].slot(0)->frames.store(1000);
    view.ring[0].slot(0)->channels.store(1);
    view.ring[0].control->writeSeq.store(1);
    CHECK(host.step(echo) == HostSide::Step::Fault);
    CHECK(host.step(echo) == HostSide::Step::Idle);
}

// Region handles: text round trips, and attach refuses bad handles and regions over the caller's limit.
TEST(isolation_region_handles) {
    NativeHandle h = invalidHandle();
    CHECK(!parseHandle("", &h));
    CHECK(!parseHandle("-1", &h));
    CHECK(!parseHandle("12a", &h));
    CHECK(!parseHandle("99999999999999999999999", &h));
    std::string error;
    CHECK(!ShmRegion::attach(invalidHandle(), 0, &error).valid());
    CHECK(!error.empty());
    CHECK(!ShmRegion::create(0, nullptr, &error).valid());
    CHECK(!ShmRegion::create(kMaxRegionBytes + 1, nullptr, &error).valid());

    ShmRegion a = ShmRegion::create(100000, nullptr, &error);
    CHECK(a.valid());
    if (!a.valid()) return;
    CHECK(a.size() >= 100000);
    NativeHandle back = invalidHandle();
    CHECK(parseHandle(handleToText(a.handle()).c_str(), &back));
    CHECK(back == a.handle());
    static_cast<unsigned char*>(a.data())[a.size() - 1] = 42;

    // A named region seen through a second mapping (not on Android, which has none).
#if !defined(__ANDROID__)
    std::random_device rd;
#if defined(_WIN32)
    const std::string name = "Local\\caw-test-" + std::to_string(rd());
#else
    const std::string name = "/caw-test-" + std::to_string(rd());
#endif
    ShmRegion named = ShmRegion::create(8192, name.c_str(), &error);
    CHECK(named.valid());
    CHECK(!ShmRegion::create(8192, name.c_str(), &error).valid());  // the name is taken
    ShmRegion other = ShmRegion::openNamed(name.c_str(), 0, &error);
    CHECK(other.valid());
    if (named.valid() && other.valid()) {
        static_cast<unsigned char*>(named.data())[100] = 7;
        CHECK_EQ(static_cast<unsigned char*>(other.data())[100], 7);
        CHECK(other.size() >= 8192);
    }
    CHECK(!ShmRegion::openNamed(name.c_str(), 4096, &error).valid());  // over the caller's limit
#endif
}

// The wake: Poll mode never touches the region; Signal mode wakes a sleeping host at once and never loses a wake
// that comes between the host's check and its sleep.
TEST(isolation_wake_modes) {
    const RingParams p{1, 32, 0, 2};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    WakeEvent wake = WakeEvent::create(&error);
    CHECK(wake.valid());
    RegionView view;
    CHECK(attachRegion(r.shm.data(), r.shm.size(), &view, &error));
    RingControl* ctl = view.ring[0].control;
    Waker waker;
    waker.bind(ctl, &wake);
    CHECK(waker.mode() == WakeMode::Poll);  // the default
    ctl->consumerWaiting.store(1);
    waker.notify();
    CHECK_EQ(ctl->wakeWord.load(), 0u);
    CHECK_EQ(waker.signals(), uint64_t{0});
    ctl->consumerWaiting.store(0);

    // Poll: the waiter's sleep is short and bounded.
    Waiter poller;
    poller.bind(ctl, &wake);
    poller.setPolling(4, 200);
    auto t0 = Clock::now();
    poller.wait(poller.prepare(), 1000000);
    CHECK(Clock::now() - t0 < std::chrono::milliseconds(500));

    if (!WakeEvent::supported()) return;
    waker.setMode(WakeMode::Signal);
    Waiter waiter;
    waiter.bind(ctl, &wake);
    waiter.setMode(WakeMode::Signal);

    // A wake between prepare() and wait(): the wait returns at once instead of sleeping 5 s.
    uint32_t token = waiter.prepare();
    waker.notify();
    t0 = Clock::now();
    waiter.wait(token, 5000000);
    CHECK(Clock::now() - t0 < std::chrono::seconds(2));

    // A sleeping host is woken by the notify, long before its 5 s timeout.
    std::atomic<bool> woke{false};
    Clock::duration slept{};
    std::thread host([&] {
        const uint32_t t = waiter.prepare();
        const auto s0 = Clock::now();
        waiter.wait(t, 5000000);
        slept = Clock::now() - s0;
        woke.store(true);
    });
    const auto deadline = Clock::now() + std::chrono::seconds(5);
    while (ctl->consumerWaiting.load() == 0 && Clock::now() < deadline) std::this_thread::yield();
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    const uint64_t before = waker.signals();
    waker.notify();
    host.join();
    CHECK(woke.load());
    CHECK(waker.signals() == before + 1);
    CHECK(slept < std::chrono::seconds(2));
}

// The engine's region is sealed (Linux and Android) or a section (Windows): its size cannot change under the
// engine's mapping, and the mapping is locked in memory where the system allows (not fatal otherwise).
TEST(isolation_region_is_sealed_and_locked) {
    std::string error;
    ShmRegion r = ShmRegion::createIsolated(100000, &error);
#if defined(__linux__) || defined(_WIN32)
    CHECK(r.valid());
    CHECK(r.sealed());
    if (!r.locked()) std::printf("  not locked in memory (allowed): %s\n", r.lockError().c_str());
#else
    // Elsewhere there is no sealable shared memory: Isolated is refused, with a reason.
    if (!r.valid()) CHECK(!error.empty());
#endif
}

#if !defined(_WIN32)
// A hostile host: tries to shrink the region to nothing and to grow it. Exit 0: both refused; 1: one worked.
CAW_TEST_CHILD(isolation_truncate) {
    if (argc != 1) return 2;
    NativeHandle h = invalidHandle();
    if (!parseHandle(argv[0], &h)) return 2;
    std::string error;
    ShmRegion region = ShmRegion::attach(h, 0, &error);
    if (!region.valid()) return 3;
    const bool shrank = ftruncate(region.handle(), 0) == 0;
    const bool grew = ftruncate(region.handle(), static_cast<off_t>(region.size() * 2)) == 0;
    return shrank || grew ? 1 : 0;
}

// The host process truncating the shared region fails, and the engine keeps reading every page and playing.
TEST(isolation_host_cannot_truncate_the_region) {
#if defined(__linux__)
    const RingParams p{2, 256, 8, 4};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    AudioSide audio;
    CHECK(audio.init(r.shm.data(), r.shm.size(), 256, nullptr, &error));
    CHECK(r.shm.setInheritable(true));
    cawtest::ChildProcess child;
    const bool started = child.start({"isolation_truncate", handleToText(r.shm.handle())}, {r.shm.handle()}, &error);
    r.shm.setInheritable(false);
    CHECK(started);
    if (!started) return;
    const int code = child.wait(20000);
    CHECK_EQ(code, 0);
    if (code != 0) return;  // reading on would raise SIGBUS
    struct stat st {};
    CHECK(fstat(r.shm.handle(), &st) == 0);
    CHECK_EQ(static_cast<std::size_t>(st.st_size), r.shm.size());
    // Every page still readable, and the callback still plays.
    unsigned sum = 0;
    const auto* bytes = static_cast<const volatile unsigned char*>(r.shm.data());
    for (std::size_t i = 0; i < r.shm.size(); i += 64) sum += bytes[i];
    (void)sum;
    std::vector<float> a(256, 0.5f), o0(256), o1(256);
    const float* in[2] = {a.data(), a.data()};
    float* out[2] = {o0.data(), o1.data()};
    for (int n = 0; n < 10; ++n) audio.process(in, out, 2, 256, nullptr, 0);
    CHECK_EQ(audio.stats().blocks.load(), uint64_t{10});
#endif
}
#endif

// Forced host, bypass, host changes on a smooth signal: no step in the output larger than the signal's own steps
// (plus the ramp's share), for the dry bypass and for silence. Without the smoothing a change jumps by up to 0.75.
TEST(isolation_no_click_between_host_and_bypass) {
    for (const MissPolicy policy : {MissPolicy::Dry, MissPolicy::Silence}) {
        const RingParams p{1, 128, 0, 4};
        Region r(p);
        CHECK(r.ok);
        if (!r.ok) return;
        std::string error;
        AudioSide audio;
        CHECK(audio.init(r.shm.data(), r.shm.size(), 128, nullptr, &error));
        audio.setMissPolicy(policy);
        HostSide host;
        CHECK(host.init(r.shm.data(), r.shm.size(), nullptr, &error));
        const double w = 2.0 * 3.141592653589793 * 200.0 / 48000.0;
        std::vector<float> in(128), out(128);
        const float* ip[1] = {in.data()};
        float* op[1] = {out.data()};
        float prev = 0.0f, worst = 0.0f;
        uint64_t pos = 0;
        int changes = 0;
        bool lastHit = true;
        for (int n = 0; n < 60; ++n) {
            for (uint32_t i = 0; i < 128; ++i) in[i] = static_cast<float>(0.5 * std::sin(w * static_cast<double>(pos + i)));
            audio.process(ip, op, 1, 128, nullptr, 0);
            if (n < 10 || n >= 14) {  // the host stalls for blocks 10 to 13, then catches up
                while (host.step(echo) == HostSide::Step::Processed) {}
            }
            if (audio.lastBlockHit() != lastHit) ++changes;
            lastHit = audio.lastBlockHit();
            for (uint32_t i = 0; i < 128; ++i) {
                worst = std::max(worst, std::fabs(out[i] - prev));
                prev = out[i];
            }
            pos += 128;
        }
        CHECK(changes >= 2);  // host to bypass and back
        // The sine's own largest step is 0.5 * w = 0.013; a full-size jump is 0.75 / 64 per sample over the ramp.
        const float ownStep = static_cast<float>(0.5 * w);
        if (!(worst <= 3.0f * ownStep)) {
            std::printf("  policy %d: largest step %g, the signal's own %g\n", static_cast<int>(policy), worst, ownStep);
            CHECK(worst <= 3.0f * ownStep);
        }
    }
}

// Host samples are made safe as they arrive: NaN and infinities to 0, subnormals flushed, the rest clamped to +-8.
TEST(isolation_host_samples_sanitised) {
    const RingParams p{1, 16, 0, 4};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    RegionView view;
    CHECK(attachRegion(r.shm.data(), r.shm.size(), &view, &error));
    AudioSide audio;
    CHECK(audio.init(r.shm.data(), r.shm.size(), 16, nullptr, &error));
    BlockProducer hostile;
    hostile.bind(view.ring[1]);
    std::vector<float> in(16, 0.0f), out(16);
    const float* ip[1] = {in.data()};
    float* op[1] = {out.data()};
    audio.process(ip, op, 1, 16, nullptr, 0);  // block 0 sent
    const float inf = std::numeric_limits<float>::infinity();
    const float bad[16] = {std::numeric_limits<float>::quiet_NaN(), inf, -inf, 1e-40f, -1e-42f, 100.0f, -100.0f, 0.25f,
                           -0.0f, 8.0f, -8.5f, std::numeric_limits<float>::denorm_min(), 1e-30f, 3.0f, -1.0f, 0.0f};
    const float want[16] = {0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 8.0f, -8.0f, 0.25f, 0.0f, 8.0f, -8.0f, 0.0f, 1e-30f, 3.0f, -1.0f, 0.0f};
    const float* bp[1] = {bad};
    CHECK(hostile.push(0, bp, 1, 16, nullptr, 0));
    audio.process(ip, op, 1, 16, nullptr, 0);  // plays block 0's answer
    CHECK(audio.lastBlockHit());
    for (int i = 0; i < 16; ++i)
        if (!sameBits(out[static_cast<std::size_t>(i)], want[i])) {
            std::printf("  sample %d: %g, want %g\n", i, out[static_cast<std::size_t>(i)], want[i]);
            CHECK(false);
        }
}

// Host events leave with their audio: an event at input position P plays at P + latency, at its frame in the
// callback block holding that position, whatever the block sizes.
TEST(isolation_host_events_play_with_their_audio) {
    const RingParams p{1, 128, 8, 8};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    AudioSide audio;
    const uint32_t latency = 100;
    CHECK(audio.init(r.shm.data(), r.shm.size(), latency, nullptr, &error));
    HostSide host;
    CHECK(host.init(r.shm.data(), r.shm.size(), nullptr, &error));
    std::vector<float> in(100, 0.0f), out(100);
    const float* ip[1] = {in.data()};
    float* op[1] = {out.data()};
    // Block 0 (30 frames, positions 0..29) carries an event at frame 10: position 10, plays at 110, which is in
    // block 3 (positions 90..119) at frame 20. Block 1 (positions 30..59) carries one at frame 29: plays at 159.
    const uint32_t sizes[] = {30, 30, 30, 30, 30, 30, 30};
    uint64_t pos = 0;
    std::vector<std::pair<uint64_t, uint8_t>> played;
    for (int n = 0; n < 7; ++n) {
        BlockEvent e;
        e.size = 1;
        e.frame = n == 0 ? 10 : 29;
        e.bytes[0] = static_cast<uint8_t>(n);
        audio.process(ip, op, 1, sizes[n], &e, n < 2 ? 1 : 0);
        for (uint32_t k = 0; k < audio.eventCount(); ++k)
            played.push_back({pos + audio.events()[k].frame, audio.events()[k].bytes[0]});
        if (n == 3) {
            CHECK_EQ(audio.eventCount(), 1u);
            if (audio.eventCount() == 1) CHECK_EQ(audio.events()[0].frame, 20u);
        }
        host.step(echo);
        pos += sizes[n];
    }
    CHECK_EQ(played.size(), std::size_t{2});
    if (played.size() == 2) {
        CHECK_EQ(played[0].first, uint64_t{110});
        CHECK_EQ(played[0].second, hostEventByte(0));
        CHECK_EQ(played[1].first, uint64_t{159});
        CHECK_EQ(played[1].second, hostEventByte(1));
    }
    CHECK_EQ(audio.stats().misses.load(), uint64_t{0});
}

// Host to engine, only MIDI events pass: a Parameter event (the engine's to send) is dropped and counted.
TEST(isolation_host_parameter_events_are_dropped) {
    const RingParams p{1, 64, 8, 4};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    AudioSide audio;
    CHECK(audio.init(r.shm.data(), r.shm.size(), 64, nullptr, &error));
    HostSide host;
    CHECK(host.init(r.shm.data(), r.shm.size(), nullptr, &error));
    std::vector<float> in(64, 0.0f), out(64);
    const float* ip[1] = {in.data()};
    float* op[1] = {out.data()};
    const auto both = [](const BlockView& b, const SlotWriter& w) -> uint32_t {
        std::memset(w.channel(0), 0, b.frames * sizeof(float));
        BlockEvent midi;
        midi.frame = 1;
        midi.size = 1;
        midi.bytes[0] = 0x90;
        w.events()[0] = midi;
        w.events()[1] = parameterEvent(2, 0, 0.5f);
        return 2;
    };
    uint32_t played = 0;
    for (int n = 0; n < 4; ++n) {
        audio.process(ip, op, 1, 64, nullptr, 0);
        for (uint32_t k = 0; k < audio.eventCount(); ++k) {
            CHECK_EQ(audio.events()[k].kind, static_cast<uint16_t>(BlockEventKind::Midi));
            ++played;
        }
        host.step(both);
    }
    CHECK_EQ(played, 3u);  // the answers to blocks 0..2 have played by block 3
    CHECK(audio.stats().badEvents.load() >= 3u);
}

// A restarted host skips the blocks queued for the crashed one (stale), and its step then finds none.
TEST(isolation_host_skips_a_stale_backlog) {
    const RingParams p{1, 64, 8, 4};
    Region r(p);
    CHECK(r.ok);
    if (!r.ok) return;
    std::string error;
    AudioSide audio;
    CHECK(audio.init(r.shm.data(), r.shm.size(), 64, nullptr, &error));
    std::vector<float> in(64, 0.0f), out(64);
    const float* ip[1] = {in.data()};
    float* op[1] = {out.data()};
    for (int n = 0; n < 3; ++n) audio.process(ip, op, 1, 64, nullptr, 0);
    HostSide host;
    CHECK(host.init(r.shm.data(), r.shm.size(), nullptr, &error));
    CHECK_EQ(host.skipPending(), uint64_t{3});
    const auto never = [](const BlockView&, const SlotWriter&) -> uint32_t { return 0; };
    CHECK(host.step(never) == HostSide::Step::Idle);
    audio.process(ip, op, 1, 64, nullptr, 0);  // the next block is the host's to answer
    CHECK(host.step(never) == HostSide::Step::Processed);
}

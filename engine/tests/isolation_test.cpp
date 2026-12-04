// The isolated host's shared-memory audio ring: two-process ping-pong, a producer that never waits, stress, bad input.
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <new>
#include <random>
#include <string>
#include <thread>
#include <vector>

#include "child_process.h"
#include "isolation/block_exchange.h"
#include "isolation/shm_region.h"
#include "isolation/spsc_ring.h"
#include "isolation/wake.h"
#include "test.h"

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
        shm = ShmRegion::create(layout.totalBytes, nullptr, &error);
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
};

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
    std::vector<std::vector<BlockEvent>> sentEvents;
    std::vector<BlockEvent> received;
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
        sentEvents.push_back(ev);
        Ptrs ptr(in, out);
        audio.process(ptr.in.data(), ptr.out.data(), 2, frames, ev.data(), static_cast<uint32_t>(ev.size()));
        for (uint32_t c = 0; c < 2; ++c)
            for (uint32_t i = 0; i < frames; ++i)
                if (!sameBits(out[c][i], stream.expected(c, pos + i))) ++badSamples;
        // The events of the answers taken (in block order), each with its first byte flipped by the host.
        for (uint32_t k = 0; k < audio.eventCount(); ++k) received.push_back(audio.events()[k]);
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
    // Every block's events came back, in order, except those of answers still waiting at the end.
    std::size_t k = 0;
    for (const auto& block : sentEvents)
        for (const BlockEvent& want : block) {
            if (k >= received.size()) break;
            const BlockEvent& got = received[k++];
            if (got.frame != want.frame || got.size != want.size || got.bytes[0] != hostEventByte(want.bytes[0]) ||
                got.bytes[1] != want.bytes[1] || got.bytes[2] != want.bytes[2])
                ++badEvents;
        }
    std::size_t allButLast = 0;
    for (std::size_t i = 0; i + 1 < sentEvents.size(); ++i) allButLast += sentEvents[i].size();
    CHECK(received.size() >= allButLast);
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
                for (uint32_t c = 0; c < 2; ++c)
                    for (uint32_t i = 0; i < 128; ++i) {
                        const float want = n == 0 ? 0.0f : (policy == MissPolicy::Dry ? in[c][i] : 0.0f);
                        if (!sameBits(out[c][i], want)) ++wrong;
                    }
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
            for (uint32_t c = 0; c < 3; ++c)
                for (uint32_t i = 0; i < frames; ++i) {
                    const float want = missed ? in[c][i] : stream.expected(c, pos + i);
                    if (!sameBits(out[c][i], want)) ++wrong;
                }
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
        int wrong = 0;
        for (uint32_t i = 0; i < 64; ++i)
            if (!sameBits(out[0][i], missed ? in[0][i] : stream.expected(0, pos + i))) ++wrong;
        pos += 64;
        CHECK_EQ(wrong, 0);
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
    refuses("version", [](RegionHeader& h) { h.version = 2; }, full, "version");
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
    events[0] = BlockEvent{63, 3, {1, 2, 3}};
    events[1] = BlockEvent{64, 3, {}};
    events[2] = BlockEvent{0, 9, {}};
    events[3] = BlockEvent{0xFFFFFFFFu, 0, {}};
    CHECK(consumer.front(&b) == BlockConsumer::Status::Ok);
    BlockEvent e;
    CHECK(b.event(0, &e));
    CHECK(!b.event(1, &e));
    CHECK(!b.event(2, &e));
    CHECK(!b.event(3, &e));
    CHECK(!b.event(4, &e));  // past the count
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
    // Calls over the ring's maxima are bypassed, not sent.
    float big[128] = {};
    const float* bigIn[2] = {big, big};
    float bigOut0[128], bigOut1[128];
    float* bigOut[2] = {bigOut0, bigOut1};
    const uint64_t missesBefore = audio.stats().misses.load();
    audio.process(bigIn, bigOut, 2, 128, nullptr, 0);
    CHECK_EQ(audio.stats().misses.load(), missesBefore + 1);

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

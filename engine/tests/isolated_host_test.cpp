// The isolated plug-in host process (CAW_ISOLATED_HOST): control frames, round trip, crash, hang, give-up, parent death.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>
#include <string>
#include <thread>
#include <vector>

#if defined(__linux__)
#include <fcntl.h>
#include <unistd.h>
#endif

#include "child_process.h"
#include "isolation/control_protocol.h"
#include "isolation/host_process.h"
#include "isolation/isolated_processor.h"
#include "isolation/shm_region.h"
#include "native_component_test_path.h"
#include "test.h"

using namespace caw::isolation;

namespace {

using Clock = std::chrono::steady_clock;
constexpr const char* kFixtureId = "org.caw.tests.native-loader";  // native_component_fixture.cpp: out = 2 * in
constexpr uint32_t kFrames = 128;

IsolatedConfig fixtureConfig() {
    IsolatedConfig c;
    c.hostPath = CAW_PLUGIN_HOST_PATH;
    const char* lib = caw::test::nativeComponentPath();
    c.libraryPath = lib ? lib : "";
    c.componentId = kFixtureId;
    c.sampleRate = 48000.0;
    c.maxFrames = kFrames;
    c.channels = 2;
    c.allowTestFaults = true;
    c.restartBackoffMs = 20;
    return c;
}

// Drives an IsolatedProcessor as an audio callback would, with a smooth stereo input, and keeps what it played.
// While the host runs, each block waits for the host's answer (so a loaded machine cannot make a block miss); while it
// does not, blocks go on at about a millisecond each, as the callback would go on without it.
struct Stream {
    IsolatedProcessor& proc;
    std::vector<float> in[2], out[2];
    std::vector<bool> hit;    // per block: played the host's output
    std::vector<uint32_t> faded;
    uint64_t n = 0;           // blocks so far
    std::vector<BlockEvent> events;  // sent with the next block, then cleared
    bool noWait = false;             // blocks go on at once, whether or not the host answers

    explicit Stream(IsolatedProcessor& p) : proc(p) {}

    static float input(uint32_t c, uint64_t frame) {
        const double t = static_cast<double>(frame) / 48000.0;
        const double v = 0.4 * std::sin(2.0 * 3.14159265358979 * 220.0 * t);
        return static_cast<float>(c == 0 ? v : -0.5 * v);
    }

    void block() {
        float inBuf[2][kFrames], outBuf[2][kFrames];
        for (uint32_t c = 0; c < 2; ++c)
            for (uint32_t i = 0; i < kFrames; ++i) inBuf[c][i] = input(c, n * kFrames + i);
        const float* ins[2] = {inBuf[0], inBuf[1]};
        float* outs[2] = {outBuf[0], outBuf[1]};
        proc.process(ins, outs, 2, kFrames, events.data(), static_cast<uint32_t>(events.size()));
        events.clear();
        for (uint32_t c = 0; c < 2; ++c) {
            in[c].insert(in[c].end(), inBuf[c], inBuf[c] + kFrames);
            out[c].insert(out[c].end(), outBuf[c], outBuf[c] + kFrames);
        }
        hit.push_back(proc.exchange().lastBlockHit());
        faded.push_back(proc.exchange().lastFadedFrames());
        const uint64_t seq = n++;
        const auto deadline = Clock::now() + std::chrono::milliseconds(2000);
        if (noWait) return;
        if (proc.state() == HostState::Running) {
            while (proc.state() == HostState::Running && !proc.exchange().answerReady() &&
                   proc.exchange().answered() <= seq && Clock::now() < deadline)
                std::this_thread::sleep_for(std::chrono::microseconds(50));
        } else {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }

    // Runs blocks until `done()` or `ms` pass; false on the timeout.
    template <class F>
    bool until(F&& done, int ms) {
        const auto deadline = Clock::now() + std::chrono::milliseconds(ms);
        while (!done()) {
            if (Clock::now() >= deadline) return false;
            block();
        }
        return true;
    }

    // The largest change between neighbouring samples played, over both channels.
    float maxStep() const {
        float m = 0.0f;
        for (uint32_t c = 0; c < 2; ++c)
            for (std::size_t i = 1; i < out[c].size(); ++i) m = std::max(m, std::fabs(out[c][i] - out[c][i - 1]));
        return m;
    }

    // Whether block b played `gain` times the input one block (the latency) earlier, exactly.
    bool blockIs(uint64_t b, float gain) const { return channelIs(b, 0, gain) && channelIs(b, 1, gain); }
    // The same for one channel, and frames [from, to) of the block only.
    bool channelIs(uint64_t b, uint32_t c, float gain, uint32_t from = 0, uint32_t to = kFrames) const {
        for (uint32_t i = from; i < to; ++i) {
            const uint64_t f = b * kFrames + i;
            const float want = f < kFrames ? 0.0f : gain * in[c][f - kFrames];
            if (out[c][f] != want) return false;
        }
        return true;
    }
};

// The input's own largest step at twice its level (0.4 at 220 Hz, doubled) is about 0.023; a fade between the host's
// output and the dry bypass (0.4 apart at most) adds at most 0.4 / 64 a sample. A cut with no fade would jump by up
// to 0.4.
constexpr float kMaxStepWithFades = 0.035f;

bool waitState(IsolatedProcessor& p, Stream& s, HostState want, int ms) {
    return s.until([&] { return p.state() == want; }, ms);
}

constexpr const char* kGainId = "org.caw.tests.native-loader.gain";  // left/right gains 0..4, state: blocks processed

IsolatedConfig gainConfig() {
    IsolatedConfig c = fixtureConfig();
    c.componentId = kGainId;
    return c;
}

std::vector<uint8_t> u64State(uint64_t v) {
    std::vector<uint8_t> b(8);
    std::memcpy(b.data(), &v, 8);
    return b;
}

uint64_t savedBlocks(IsolatedProcessor& p, bool* ok) {
    std::vector<uint8_t> bytes;
    uint32_t version = 0;
    std::string error;
    *ok = p.saveState(&bytes, &version, &error) && bytes.size() == 8 && version == 7;
    if (!*ok) std::fprintf(stderr, "saveState: %s (%zu bytes, version %u)\n", error.c_str(), bytes.size(), version);
    uint64_t v = 0;
    if (bytes.size() == 8) std::memcpy(&v, bytes.data(), 8);
    return v;
}

// A description with many parameters and long strings, so it takes several pages.
IsolatedDescriptor bigDescription() {
    IsolatedDescriptor d;
    d.id = "org.example.big";
    d.name = std::string(kMaxDescribedName, 'n');
    d.role = 3;
    d.version = 4;
    d.inputChannels = 2;
    d.outputChannels = 6;
    d.latencyFrames = 64;
    d.tailFrames = 0xffffffffu;
    d.maxStateBytes = 1u << 20;
    for (uint32_t i = 0; i < 600; ++i) {
        DescribedParameter p;
        p.id = "p" + std::to_string(i) + std::string(200, 'x');
        p.name = std::string(kMaxDescribedName, 'a' + static_cast<char>(i % 26));
        p.unit = "Hz";
        p.minimum = 20.0;
        p.maximum = 20000.0;
        p.defaultValue = 440.0 + i;
        p.curve = 1;
        p.smoothingFrames = i;
        p.flags = kDescribedAutomatable | kDescribedMidiMappable;
        d.parameters.push_back(p);
    }
    DescribedParameter choice;
    choice.id = "mode";
    choice.minimum = 0.0;
    choice.maximum = 2.0;
    choice.step = 1.0;
    choice.choiceCount = 3;
    d.parameters.push_back(choice);
    return d;
}

// Encodes every page of `d` and decodes them again, as the engine reads them.
bool pageRoundTrip(const IsolatedDescriptor& d, IsolatedDescriptor* out, uint32_t* pages, std::string* error) {
    std::vector<DescribedParameter> params;
    IsolatedDescriptor head;
    *pages = 0;
    for (uint32_t first = 0;;) {
        ControlWriter w;
        uint32_t count = 0;
        if (!encodeDescribePage(d, first, &w, &count)) return false;
        CHECK(w.bytes().size() <= kMaxReplyBody);
        ControlReader r(w.bytes().data(), w.bytes().size());
        uint32_t total = 0;
        if (!decodeDescribePage(r, first, &head, &total, &params, error)) return false;
        ++*pages;
        first = static_cast<uint32_t>(params.size());
        if (first >= total) break;
    }
    *out = head;
    out->parameters = params;
    return checkDescribed(*out, error);
}

// One page of a description changed by `edit` after encoding: decoding it must fail.
template <class Edit>
bool pageRefused(Edit&& edit, const std::string& reasonPart) {
    IsolatedDescriptor d;
    d.id = "org.example.small";
    DescribedParameter p;
    p.id = "gain";
    p.maximum = 2.0;
    p.defaultValue = 1.0;
    d.parameters.push_back(p);
    edit(d);
    ControlWriter w;
    uint32_t count = 0;
    if (!encodeDescribePage(d, 0, &w, &count)) return true;  // refused already when writing
    ControlReader r(w.bytes().data(), w.bytes().size());
    IsolatedDescriptor head;
    std::vector<DescribedParameter> params;
    uint32_t total = 0;
    std::string error;
    if (decodeDescribePage(r, 0, &head, &total, &params, &error)) {
        IsolatedDescriptor all = head;
        all.parameters = params;
        if (checkDescribed(all, &error)) return false;
    }
    if (error.find(reasonPart) == std::string::npos) {
        std::fprintf(stderr, "refused for '%s', not '%s'\n", error.c_str(), reasonPart.c_str());
        return false;
    }
    return true;
}

}  // namespace

TEST(isolation_process_control_frames_are_bounded) {
    ControlWriter w;
    w.u16(7);
    w.u32(0xdeadbeefu);
    w.u64(0x0123456789abcdefull);
    w.f64(48000.5);
    w.str("path/to/x", kMaxControlPath);
    CHECK(w.ok());
    const auto frame = encodeFrame(ControlType::Load, 42, w);
    CHECK_EQ(frame.size(), kControlHeaderBytes + w.bytes().size());
    ControlHeader h;
    std::string error;
    CHECK(decodeHeader(frame.data(), &h, &error));
    CHECK_EQ(h.type, static_cast<uint16_t>(ControlType::Load));
    CHECK_EQ(h.requestId, 42u);
    CHECK_EQ(h.version, kControlVersion);
    ControlReader r(frame.data() + kControlHeaderBytes, h.payloadBytes);
    CHECK_EQ(r.u16(), 7u);
    CHECK_EQ(r.u32(), 0xdeadbeefu);
    CHECK_EQ(r.u64(), 0x0123456789abcdefull);
    CHECK_EQ(r.f64(), 48000.5);
    CHECK_EQ(r.str(kMaxControlPath), std::string("path/to/x"));
    CHECK(r.done());
    CHECK_EQ(r.u32(), 0u);  // past the end: zero, and failed for good
    CHECK(!r.ok());

    // A bad magic and an oversized payload are refused.
    auto bad = frame;
    bad[0] ^= 1;
    CHECK(!decodeHeader(bad.data(), &h, &error));
    ControlHeader big;
    big.payloadBytes = kMaxControlPayload + 1;
    unsigned char raw[kControlHeaderBytes];
    encodeHeader(big, raw);
    CHECK(!decodeHeader(raw, &h, &error));

    // A string over its limit, longer than what is left, or holding a NUL is refused.
    ControlWriter s;
    s.str("abcdef", 16);
    ControlReader shortLimit(s.bytes().data(), s.bytes().size());
    CHECK(shortLimit.str(5).empty());
    CHECK(!shortLimit.ok());
    ControlReader cut(s.bytes().data(), s.bytes().size() - 1);
    CHECK(cut.str(16).empty());
    CHECK(!cut.ok());
    const unsigned char withNul[] = {3, 0, 'a', 0, 'b'};
    ControlReader nul(withNul, sizeof withNul);
    CHECK(nul.str(16).empty());
    CHECK(!nul.ok());

    // The writer stops at the payload limit, and encodeFrame then gives nothing.
    ControlWriter full;
    for (uint32_t i = 0; i < kMaxControlPayload / 8 + 1; ++i) full.u64(i);
    CHECK(!full.ok());
    CHECK(encodeFrame(ControlType::Load, 1, full).empty());
    // A Reply's text: NULs dropped, cut at a character boundary.
    CHECK_EQ(safeReplyText(std::string("a\0b", 3)), std::string("ab"));
    CHECK_EQ(safeReplyText("ab\xe2\x82\xac", 4), std::string("ab"));  // the euro sign would be cut: left out
    CHECK_EQ(safeReplyText("ab\xe2\x82\xac", 5), std::string("ab\xe2\x82\xac"));
    ControlWriter longPath;
    longPath.str(std::string(kMaxControlPath + 1, 'x'), kMaxControlPath);
    CHECK(!longPath.ok());
}

// The fixture component (out = 2 * in) in the host process: every block comes back exactly, one block late.
TEST(isolation_process_round_trip) {
    IsolatedProcessor proc;
    std::string error;
    const bool started = proc.start(fixtureConfig(), &error);
    if (!started) std::fprintf(stderr, "isolated start: %s\n", error.c_str());
    CHECK(started);
    if (!started) return;
    CHECK(proc.state() == HostState::Running);
    const IsolatedStatus st = proc.status();
    CHECK(st.hostPid > 0);
    CHECK(st.hostPid != currentProcessId());
    CHECK(processAlive(st.hostPid));
    Stream s(proc);
    for (int b = 0; b < 200; ++b) s.block();
    bool exact = true;
    for (uint64_t b = 0; b < s.n; ++b) exact = exact && s.hit[b] && s.blockIs(b, 2.0f);
    CHECK(exact);
    CHECK_EQ(proc.exchange().stats().misses.load(), 0u);
    CHECK_EQ(proc.exchange().stats().faults.load(), 0u);
    CHECK_EQ(proc.status().crashes, 0u);
    proc.stop();
    CHECK(proc.state() == HostState::Stopped);
    CHECK(!processAlive(st.hostPid));
}

// A load the host cannot do fails start() at once, with the host's reason, and leaves no host behind.
TEST(isolation_process_refuses_a_bad_component) {
    IsolatedConfig c = fixtureConfig();
    c.componentId = "org.caw.tests.not-this-one";
    IsolatedProcessor proc;
    std::string error;
    CHECK(!proc.start(c, &error));
    CHECK(error.find("load failed") != std::string::npos);
    CHECK(proc.state() == HostState::Failed);
    CHECK_EQ(proc.status().hostPid, 0);
    // Its audio still plays the dry bypass.
    Stream s(proc);
    for (int b = 0; b < 8; ++b) s.block();
    CHECK(s.blockIs(7, 1.0f));
}

// The host crashing mid-stream: the blocks bypass (the input one block late) with fades and nothing louder, the
// supervisor restarts it, and the host's output comes back.
TEST(isolation_process_crash_bypasses_with_fades_then_restarts) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(fixtureConfig(), &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 40; ++b) s.block();
    const int64_t firstPid = proc.status().hostPid;
    CHECK(proc.sendTestFault(ControlFault::Crash, 0, &error));
    CHECK(s.until([&] { return proc.status().crashes >= 1; }, 5000));
    CHECK(waitState(proc, s, HostState::Running, 10000));
    // Its output again, for a good stretch.
    for (int b = 0; b < 60; ++b) s.block();
    const IsolatedStatus st = proc.status();
    CHECK_EQ(st.crashes, 1u);
    CHECK_EQ(st.restarts, 1u);
    CHECK(st.hostPid != firstPid);
    CHECK(!processAlive(firstPid));
    CHECK(proc.exchange().stats().misses.load() > 0);
    bool back = true;
    for (uint64_t b = s.n - 20; b < s.n; ++b) back = back && s.hit[b] && s.blockIs(b, 2.0f);
    CHECK(back);
    // Bypassed blocks with no fade in them play the input one block late, exactly (the dry delay).
    uint64_t dry = 0;
    bool dryExact = true;
    for (uint64_t b = 1; b < s.n; ++b)
        if (!s.hit[b] && !s.hit[b - 1] && s.faded[b] == 0) {
            ++dry;
            dryExact = dryExact && s.blockIs(b, 1.0f);
        }
    CHECK(dry > 0);
    CHECK(dryExact);
    const float step = s.maxStep();
    if (step > kMaxStepWithFades) std::fprintf(stderr, "largest step %g\n", step);
    CHECK(step <= kMaxStepWithFades);
    proc.stop();
}

// A host whose audio stops (its heartbeat stands still) is taken as hung: killed, bypassed with fades, restarted.
TEST(isolation_process_hang_is_detected_by_the_heartbeat) {
    IsolatedConfig c = fixtureConfig();
    c.heartbeatTimeoutMs = 300;
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 40; ++b) s.block();
    const int64_t hungPid = proc.status().hostPid;
    const auto faultAt = Clock::now();
    CHECK(proc.sendTestFault(ControlFault::Hang, 0, &error));
    CHECK(s.until([&] { return proc.status().crashes >= 1; }, 5000));
    const auto detectedMs =
        std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - faultAt).count();
    CHECK(detectedMs >= 250);  // not before the timeout
    CHECK(proc.status().lastError.find("heartbeat") != std::string::npos);
    CHECK(waitState(proc, s, HostState::Running, 10000));
    for (int b = 0; b < 60; ++b) s.block();
    CHECK(!processAlive(hungPid));  // killed, not left behind
    CHECK_EQ(proc.status().restarts, 1u);
    bool back = true;
    for (uint64_t b = s.n - 20; b < s.n; ++b) back = back && s.hit[b] && s.blockIs(b, 2.0f);
    CHECK(back);
    CHECK(s.maxStep() <= kMaxStepWithFades);
    proc.stop();
}

// Three crashes and the supervisor gives up: Failed, no host, the audio bypassing for good.
TEST(isolation_process_gives_up_after_three_crashes) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(fixtureConfig(), &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (uint32_t crash = 1; crash <= 3; ++crash) {
        CHECK(waitState(proc, s, HostState::Running, 10000));
        for (int b = 0; b < 10; ++b) s.block();
        CHECK(proc.sendTestFault(ControlFault::Crash, 0, &error));
        CHECK(s.until([&] { return proc.status().crashes >= crash; }, 5000));
    }
    // It stays failed: nothing more is started.
    for (int b = 0; b < 200; ++b) s.block();
    const IsolatedStatus st = proc.status();
    CHECK(st.state == HostState::Failed);
    CHECK_EQ(st.crashes, 3u);
    CHECK_EQ(st.restarts, 2u);
    CHECK_EQ(st.hostPid, 0);
    bool dry = true;
    for (uint64_t b = s.n - 20; b < s.n; ++b) dry = dry && !s.hit[b] && s.blockIs(b, 1.0f);
    CHECK(dry);
    CHECK(s.maxStep() <= kMaxStepWithFades);
    std::string refused;
    CHECK(!proc.sendTestFault(ControlFault::Crash, 0, &refused));
    proc.stop();
    CHECK(proc.state() == HostState::Failed);
}

// The parent of the host for the test below: starts a host, writes its process id, then waits to be killed.
CAW_TEST_CHILD(isolation_process_parent) {
    if (argc != 1) return 2;
    IsolatedProcessor proc;
    std::string error;
    if (!proc.start(fixtureConfig(), &error)) {
        std::fprintf(stderr, "child: %s\n", error.c_str());
        return 3;
    }
    const std::string path = argv[0];
    {
        std::ofstream f(path + ".tmp");
        f << proc.status().hostPid << "\n";
    }
    std::error_code ec;
    std::filesystem::rename(path + ".tmp", path, ec);
    if (ec) return 4;
    std::this_thread::sleep_for(std::chrono::seconds(60));
    return 0;
}

// Killing the engine's process (no cleanup at all) takes its host with it: PR_SET_PDEATHSIG on Linux, the Job
// Object on Windows (and the control channel's end elsewhere).
TEST(isolation_process_dies_with_its_parent) {
    const auto file = std::filesystem::temp_directory_path() /
                      ("caw_isolation_parent_" + std::to_string(currentProcessId()) + ".pid");
    std::filesystem::remove(file);
    cawtest::ChildProcess parent;
    std::string error;
    CHECK(parent.start({"isolation_process_parent", file.string()}, {}, &error));
    if (!parent.running()) return;
    int64_t hostPid = 0;
    const auto deadline = Clock::now() + std::chrono::seconds(20);
    while (Clock::now() < deadline && hostPid == 0) {
        std::ifstream f(file);
        if (f) f >> hostPid;
        if (hostPid == 0) std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    CHECK(hostPid > 0);
    CHECK(processAlive(hostPid));
    parent.wait(0);  // killed: SIGKILL, or TerminateProcess
    bool gone = false;
    const auto until = Clock::now() + std::chrono::seconds(5);
    while (Clock::now() < until && !(gone = !processAlive(hostPid)))
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    CHECK(gone);
    std::filesystem::remove(file);
}

// A frozen engine (its supervisor not running, while the host's beat also stood still, as in a suspended machine) is
// not taken for a hung host: the heartbeat's timeout starts again when the supervisor runs again.
TEST(isolation_process_freeze_is_not_a_hang) {
    IsolatedConfig c = fixtureConfig();
    c.heartbeatTimeoutMs = 400;
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 20; ++b) s.block();
    // The host stops beating for 1 s; the supervisor sleeps 0.9 s of it, then sees under 0.1 s more: within the
    // timeout. Without the freeze check it would count the 0.9 s and kill a host that was about to go on.
    CHECK(proc.sendTestFault(ControlFault::Pause, 1000, &error));
    std::this_thread::sleep_for(std::chrono::milliseconds(50));  // the supervisor has seen the beat stand still
    proc.stallSupervisorForTest(900);
    const auto until = Clock::now() + std::chrono::milliseconds(2000);
    while (Clock::now() < until) s.block();
    const IsolatedStatus st = proc.status();
    CHECK(st.state == HostState::Running);
    CHECK_EQ(st.totalCrashes, 0u);
    bool back = true;
    for (uint64_t b = s.n - 20; b < s.n; ++b) back = back && s.hit[b] && s.blockIs(b, 2.0f);
    CHECK(back);
    proc.stop();
}

// A crash is forgiven after a quiet spell (crashDecayMs): the give-up counts recent crashes only.
TEST(isolation_process_crashes_are_forgiven_after_a_quiet_spell) {
    IsolatedConfig c = fixtureConfig();
    c.crashDecayMs = 300;
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(proc.sendTestFault(ControlFault::Crash, 0, &error));
    CHECK(s.until([&] { return proc.status().totalCrashes >= 1; }, 5000));
    CHECK(waitState(proc, s, HostState::Running, 10000));
    CHECK(s.until([&] { return proc.status().crashes == 0; }, 5000));
    const IsolatedStatus st = proc.status();
    CHECK_EQ(st.totalCrashes, 1u);
    CHECK_EQ(st.restarts, 1u);
    proc.stop();
}

// stop() while a restarted host never answers Load returns at once (the request is cut short, the host killed), not
// after Load's 30 s timeout.
TEST(isolation_process_stop_during_a_hung_load_returns_quickly) {
    IsolatedConfig c = fixtureConfig();
    c.testHostMode = "hang-load";
    c.testHostModeOnRestart = true;
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(proc.sendTestFault(ControlFault::Crash, 0, &error));
    CHECK(s.until([&] { return proc.status().totalCrashes >= 1; }, 5000));
    // The backoff is 20 ms; by 300 ms the new host has been asked to Load and hangs there.
    const auto loadAt = Clock::now() + std::chrono::milliseconds(300);
    while (Clock::now() < loadAt) s.block();
    CHECK(proc.state() == HostState::Restarting);
    const auto t0 = Clock::now();
    proc.stop();
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
    std::printf("isolation stop during a hung Load: %lld ms\n", static_cast<long long>(ms));
    CHECK(ms <= 500);
    CHECK(proc.state() == HostState::Stopped);
    CHECK_EQ(proc.status().totalCrashes, 1u);  // being stopped mid-launch is not a crash
}

// A reason holding a NUL byte and a character cut at the limit still arrives, as LoadFailed, made safe.
TEST(isolation_process_reply_text_with_a_nul_arrives_as_load_failed) {
    IsolatedConfig c = fixtureConfig();
    c.testHostMode = "nul-load-error";
    IsolatedProcessor proc;
    std::string error;
    CHECK(!proc.start(c, &error));
    CHECK(error.find("load failed: badname ") != std::string::npos);
    CHECK(error.find('\0') == std::string::npos);
    const std::string prefix = "control: load failed: ";
    CHECK(error.size() <= prefix.size() + kMaxReplyText);
    CHECK(error.back() == 'x');  // the euro sign past the limit is left out whole
    CHECK(proc.state() == HostState::Failed);
}

// A host that rewrites the region's header before it dies: no other host is started on that region.
TEST(isolation_process_changed_header_refuses_the_relaunch) {
    IsolatedConfig c = fixtureConfig();
    c.testHostMode = "scribble-header";
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(proc.sendTestFault(ControlFault::Crash, 0, &error));
    CHECK(waitState(proc, s, HostState::Failed, 5000));
    for (int b = 0; b < 50; ++b) s.block();
    const IsolatedStatus st = proc.status();
    CHECK(st.state == HostState::Failed);
    CHECK(st.lastError.find("header") != std::string::npos);
    CHECK_EQ(st.restarts, 0u);
    CHECK_EQ(st.hostPid, 0);
    CHECK(s.blockIs(s.n - 1, 1.0f));  // the audio keeps bypassing
    proc.stop();
}

// An idle host (the engine not calling) backs its polling off; the first block after the lull still comes back.
TEST(isolation_process_idle_host_backs_off) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(fixtureConfig(), &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    auto rate = [&](int ms) {
        const uint64_t a = proc.exchange().hostHeartbeat();
        std::this_thread::sleep_for(std::chrono::milliseconds(ms));
        return static_cast<double>(proc.exchange().hostHeartbeat() - a) * 1000.0 / ms;
    };
    const double polling = rate(40);  // within 50 ms of the last block: still polling at full speed
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    const double idle = rate(1000);
    // The first block after the lull: how long its answer takes.
    const auto t0 = Clock::now();
    s.block();
    const double wakeMs = std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
    std::printf("isolation idle host: %.0f loop passes/s polling, %.0f/s idle, first answer after a lull %.2f ms\n",
                polling, idle, wakeMs);
    CHECK(idle < 1000.0);
    // Still beating: an idle host is not taken for a hung one. The bound follows the hang detector (at least 10 beats
    // in each heartbeat timeout), not the timer: a 2 ms sleep lasts ~15.6 ms on Windows' default timer (~64 beats/s).
    CHECK(idle * IsolatedConfig{}.heartbeatTimeoutMs / 1000.0 >= 10.0);
    CHECK(wakeMs < 50.0);
    for (int b = 0; b < 20; ++b) s.block();
    CHECK(s.blockIs(s.n - 1, 2.0f));
    proc.stop();
}

#if defined(__linux__)
// Only the shared handles reach the host: a descriptor this process has open without close-on-exec does not, with
// close_range and with the /proc/self/fd listing used where close_range fails.
TEST(isolation_process_host_inherits_no_other_descriptor) {
    const auto path = std::filesystem::temp_directory_path() /
                      ("caw_isolation_fd_" + std::to_string(currentProcessId()) + ".txt");
    const int leak = ::open(path.c_str(), O_CREAT | O_RDWR, 0600);  // no O_CLOEXEC on purpose
    CHECK(leak >= 0);
    for (int forced = 0; forced < 2; ++forced) {
        forceFdListCloseForTest(forced != 0);
        IsolatedProcessor proc;
        std::string error;
        CHECK(proc.start(fixtureConfig(), &error));
        forceFdListCloseForTest(false);
        const int64_t pid = proc.status().hostPid;
        CHECK(pid > 0);
        int shared = 0;
        bool leaked = false;
        std::error_code ec;
        for (const auto& e : std::filesystem::directory_iterator("/proc/" + std::to_string(pid) + "/fd", ec)) {
            const auto target = std::filesystem::read_symlink(e.path(), ec);
            if (target == path) leaked = true;
            const std::string t = target.string();
            if (t.find("memfd:") != std::string::npos || t.find("socket:") != std::string::npos) ++shared;
        }
        CHECK(!leaked);
        CHECK(shared >= 2);  // the region and the control socket did arrive
        proc.stop();
    }
    ::close(leak);
    std::filesystem::remove(path);
}
#endif

// The description's pages: a large one crosses several frames and comes back whole; each bad field is refused.
TEST(isolation_process_describe_pages_are_bounded) {
    const IsolatedDescriptor big = bigDescription();
    IsolatedDescriptor back;
    uint32_t pages = 0;
    std::string error;
    CHECK(pageRoundTrip(big, &back, &pages, &error));
    CHECK(pages > 1);
    CHECK(back == big);
    // A header-only description (no parameters) is one page.
    IsolatedDescriptor none;
    none.id = "org.example.none";
    CHECK(pageRoundTrip(none, &back, &pages, &error));
    CHECK_EQ(pages, 1u);
    CHECK(back == none);

    const double nan = std::nan("");
    const double inf = std::numeric_limits<double>::infinity();
    CHECK(pageRefused([&](IsolatedDescriptor& d) { d.parameters[0].defaultValue = nan; }, "not finite"));
    CHECK(pageRefused([&](IsolatedDescriptor& d) { d.parameters[0].maximum = inf; }, "not finite"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].minimum = 3.0; }, "inverted"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].defaultValue = 5.0; }, "default"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].step = -1.0; }, "step"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].curve = 1; }, "curve"));  // exponential from 0
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].flags = 8; }, "flags"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].choiceCount = 5; }, "choice"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].smoothingFrames = kMaxDescribedSmoothing + 1; },
                      "smoothing"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].id.clear(); }, "no id"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters.push_back(d.parameters[0]); }, "duplicate"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.role = 7; }, "role"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.version = 0; }, "version"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.outputChannels = kMaxDescribedChannels + 1; }, "channels"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.latencyFrames = kMaxDescribedLatency + 1; }, "latency"));
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.id.clear(); }, "component id"));
    // Values travel as f32: one past the float range would be undefined to convert.
    CHECK(pageRefused([](IsolatedDescriptor& d) { d.parameters[0].maximum = 1e300; }, "float range"));
    CHECK(pageRefused([](IsolatedDescriptor& d) {
        d.parameters[0].minimum = -1e39;
        d.parameters[0].defaultValue = 0.0;
    }, "float range"));

    // Raw pages a hostile host could send: too many parameters, a count past the total, a page starting elsewhere,
    // a state size over the cap, a string longer than its limit, bytes left over, a page cut short.
    auto header = [](uint32_t total, uint32_t first, uint32_t count, uint32_t stateBytes = 0) {
        ControlWriter w;
        w.str("org.example.raw", kMaxControlId);
        w.str("", kMaxDescribedName);
        for (uint32_t v : {0u, 1u, 2u, 2u, 0u, 0u, stateBytes}) w.u32(v);
        w.u32(total);
        w.u32(first);
        w.u32(count);
        return w;
    };
    auto refused = [](const ControlWriter& w, uint32_t first) {
        ControlReader r(w.bytes().data(), w.bytes().size());
        IsolatedDescriptor head;
        std::vector<DescribedParameter> params;
        uint32_t total = 0;
        std::string error;
        return !decodeDescribePage(r, first, &head, &total, &params, &error) && !error.empty();
    };
    CHECK(refused(header(kMaxDescribedParameters + 1, 0, 0), 0));
    CHECK(refused(header(1, 0, 2), 0));
    CHECK(refused(header(1, 0, 0), 0));  // parameters left, none on the page
    CHECK(refused(header(4, 1, 1), 2));
    CHECK(refused(header(0, 0, 0, static_cast<uint32_t>(kMaxIsolatedStateBytes) + 1), 0));
    ControlWriter longName = header(1, 0, 1);
    longName.u16(static_cast<uint16_t>(kMaxDescribedName + 1));
    longName.raw(std::string(kMaxDescribedName + 1, 'x').data(), kMaxDescribedName + 1);
    CHECK(refused(longName, 0));
    ControlWriter extra = header(0, 0, 0);
    extra.u32(0);
    CHECK(refused(extra, 0));
    ControlWriter cut = header(1, 0, 1);
    cut.str("p", kMaxDescribedName);
    CHECK(refused(cut, 0));
}

// The real host describes the component it loaded, as its descriptor says.
// A plug-in file's listing (List) is bounded both ways: the encoder refuses what is over a limit, the decoder fails
// closed on counts, empty or duplicate ids, NUL bytes, over-long strings and bytes left over.
TEST(isolation_process_plugin_listing_is_bounded) {
    const std::vector<ListedPlugin> two{{"org.example.a", "A"}, {"vst3.0123456789ABCDEF0123456789ABCDEF", "B"}};
    ControlWriter w;
    CHECK(encodeList(two, {"one skipped"}, &w));
    {
        ControlReader r(w.bytes().data(), w.bytes().size());
        std::vector<ListedPlugin> plugins;
        std::vector<std::string> skipped;
        std::string error;
        CHECK(decodeList(r, &plugins, &skipped, &error));
        CHECK(plugins == two);
        CHECK(skipped.size() == 1 && skipped[0] == "one skipped");
    }
    auto refused = [](const ControlWriter& raw) {
        ControlReader r(raw.bytes().data(), raw.bytes().size());
        std::vector<ListedPlugin> plugins;
        std::vector<std::string> skipped;
        std::string error;
        const bool decoded = decodeList(r, &plugins, &skipped, &error);
        return !decoded && !error.empty() && plugins.empty();
    };
    ControlWriter tooMany;
    tooMany.u32(kMaxListedPlugins + 1);
    CHECK(refused(tooMany));
    ControlWriter emptyId;
    emptyId.u32(1);
    emptyId.str("", kMaxControlId);
    emptyId.str("x", kMaxDescribedName);
    emptyId.u32(0);
    CHECK(refused(emptyId));
    ControlWriter longName;
    longName.u32(1);
    longName.str("id", kMaxControlId);
    longName.str(std::string(kMaxDescribedName + 1, 'n'), kMaxDescribedName + 1);
    longName.u32(0);
    CHECK(refused(longName));
    ControlWriter tooManySkipped;
    tooManySkipped.u32(0);
    tooManySkipped.u32(kMaxListedSkipped + 1);
    CHECK(refused(tooManySkipped));
    ControlWriter leftOver = w;
    leftOver.u32(7);
    CHECK(refused(leftOver));
    // A NUL byte anywhere (written raw, as a hostile host could) and an id listed twice fail the whole listing.
    auto rawString = [](ControlWriter& out, const std::string& s) {
        out.u16(static_cast<uint16_t>(s.size()));
        out.raw(s.data(), s.size());
    };
    const std::string withNul("org.example\0x", 13);
    ControlWriter nulId;
    nulId.u32(1);
    rawString(nulId, withNul);
    nulId.str("x", kMaxDescribedName);
    nulId.u32(0);
    CHECK(refused(nulId));
    ControlWriter nulName;
    nulName.u32(1);
    nulName.str("id", kMaxControlId);
    rawString(nulName, withNul);
    nulName.u32(0);
    CHECK(refused(nulName));
    ControlWriter nulSkipped;
    nulSkipped.u32(0);
    nulSkipped.u32(1);
    rawString(nulSkipped, withNul);
    CHECK(refused(nulSkipped));
    ControlWriter twice;
    twice.u32(2);
    for (int i = 0; i < 2; ++i) {
        twice.str("org.example.same", kMaxControlId);
        twice.str("Same", kMaxDescribedName);
    }
    twice.u32(0);
    CHECK(refused(twice));
    // The encoder: no empty or over-long id, no more than the limits.
    ControlWriter out;
    CHECK(!encodeList({{"", "x"}}, {}, &out));
    ControlWriter out2;
    CHECK(!encodeList({{std::string(kMaxControlId + 1, 'i'), "x"}}, {}, &out2));
    ControlWriter out3;
    CHECK(!encodeList(std::vector<ListedPlugin>(kMaxListedPlugins + 1, ListedPlugin{"a", "b"}), {}, &out3));
}

TEST(isolation_process_describes_the_component) {
    IsolatedProcessor proc;
    std::string error;
    const bool started = proc.start(gainConfig(), &error);
    if (!started) std::fprintf(stderr, "isolated start: %s\n", error.c_str());
    CHECK(started);
    if (!started) return;
    const IsolatedDescriptor& d = proc.descriptor();
    CHECK_EQ(d.id, std::string(kGainId));
    CHECK_EQ(d.inputChannels, 2u);
    CHECK_EQ(d.outputChannels, 2u);
    CHECK_EQ(d.maxStateBytes, 8u);
    CHECK_EQ(d.latencyFrames, 0u);
    CHECK_EQ(d.parameters.size(), std::size_t{2});
    if (d.parameters.size() == 2) {
        CHECK_EQ(d.parameters[0].id, std::string("left"));
        CHECK_EQ(d.parameters[1].id, std::string("right"));
        CHECK_EQ(d.parameters[0].smoothingFrames, 8u);
        CHECK_EQ(d.parameters[1].minimum, 0.0);
        CHECK_EQ(d.parameters[1].maximum, 4.0);
        CHECK_EQ(d.parameters[1].defaultValue, 1.0);
        CHECK_EQ(d.parameters[1].flags, kDescribedAutomatable | kDescribedModulatable | kDescribedMidiMappable);
    }
    CHECK_EQ(proc.parameterValue(1), 1.0f);  // the default until an event says otherwise
    proc.stop();
    // The fixture without parameters describes none.
    IsolatedProcessor plain;
    CHECK(plain.start(fixtureConfig(), &error));
    CHECK_EQ(plain.descriptor().id, std::string(kFixtureId));
    CHECK(plain.descriptor().parameters.empty());
    plain.stop();
}

// A host whose description breaks a limit (here a NaN default) fails start(): nothing of it is used.
TEST(isolation_process_refuses_a_malformed_description) {
    IsolatedConfig c = fixtureConfig();
    c.testHostMode = "bad-describe";
    IsolatedProcessor proc;
    std::string error;
    CHECK(!proc.start(c, &error));
    CHECK(error.find("not finite") != std::string::npos);
    CHECK(proc.state() == HostState::Failed);
    CHECK_EQ(proc.status().hostPid, 0);
}

// The state goes both ways in chunks, checked; a state over the component's (or the hard) limit is refused.
TEST(isolation_process_state_round_trip) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(gainConfig(), &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 30; ++b) s.block();
    bool ok = false;
    const uint64_t counted = savedBlocks(proc, &ok);
    CHECK(ok);
    CHECK(counted >= 29 && counted <= 30);  // every block answered (the last perhaps not yet counted)
    const auto state = u64State(5000000);
    CHECK(proc.loadState(state.data(), state.size(), 7, &error));
    for (int b = 0; b < 10; ++b) s.block();
    const uint64_t loaded = savedBlocks(proc, &ok);
    CHECK(ok);
    CHECK(loaded >= 5000000 + 9 && loaded <= 5000000 + 10);
    // Refused: a wrong version (the component says no), a state over its maxStateBytes (refused here).
    CHECK(!proc.loadState(state.data(), state.size(), 6, &error));
    CHECK(error.find("state failed") != std::string::npos);
    const std::vector<uint8_t> nine(9, 0);
    CHECK(!proc.loadState(nine.data(), nine.size(), 7, &error));
    CHECK(proc.state() == HostState::Running);
    CHECK_EQ(proc.status().totalCrashes, 0u);
    // The audio went on through the loads.
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(s.blockIs(s.n - 1, 1.0f));
    proc.stop();

    // A host that claims a state over kMaxIsolatedStateBytes: refused before any byte of it is read.
    IsolatedConfig c = gainConfig();
    c.testHostMode = "huge-state";
    IsolatedProcessor huge;
    CHECK(huge.start(c, &error));
    std::vector<uint8_t> bytes;
    uint32_t version = 0;
    CHECK(!huge.saveState(&bytes, &version, &error));
    CHECK(error.find("over") != std::string::npos);
    CHECK(huge.state() == HostState::Running);  // the channel is still in step
    CHECK(huge.loadState(state.data(), state.size(), 7, &error));
    huge.stop();
}

// A parameter event changes the value from its frame on; one out of range or not finite is ignored.
TEST(isolation_process_parameter_events_apply) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(gainConfig(), &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(s.blockIs(s.n - 1, 1.0f));
    s.events = {parameterEvent(64, 1, 0.5f), parameterEvent(0, 9, 3.0f), parameterEvent(0, 0, std::nanf(""))};
    const uint64_t changed = s.n;
    s.block();
    for (int b = 0; b < 5; ++b) s.block();
    // The block after `changed` plays its output: right at 1 before frame 64 and 0.5 from it, left untouched.
    CHECK(s.channelIs(changed + 1, 0, 1.0f));
    CHECK(s.channelIs(changed + 1, 1, 1.0f, 0, 64));
    CHECK(s.channelIs(changed + 1, 1, 0.5f, 64, kFrames));
    CHECK(s.channelIs(s.n - 1, 1, 0.5f));
    CHECK(s.channelIs(s.n - 1, 0, 1.0f));
    CHECK_EQ(proc.parameterValue(1), 0.5f);
    CHECK_EQ(proc.parameterValue(0), 1.0f);
    CHECK_EQ(proc.parameterValue(9), 0.0f);
    proc.stop();
}

// A restarted host gets the last state saved or loaded and the parameters' last values before its first block.
TEST(isolation_process_restart_restores_state_and_parameters) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(gainConfig(), &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    const auto state = u64State(7000000);
    CHECK(proc.loadState(state.data(), state.size(), 7, &error));
    s.events = {parameterEvent(0, 1, 3.0f)};
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(s.channelIs(s.n - 1, 1, 3.0f));
    const int64_t firstPid = proc.status().hostPid;
    CHECK(proc.sendTestFault(ControlFault::Crash, 0, &error));
    CHECK(s.until([&] { return proc.status().crashes >= 1; }, 5000));
    CHECK(waitState(proc, s, HostState::Running, 10000));
    CHECK(proc.status().hostPid != firstPid);
    for (int b = 0; b < 20; ++b) s.block();
    bool ok = false;
    const uint64_t blocks = savedBlocks(proc, &ok);
    CHECK(ok);
    // The loaded count, plus only the blocks the new host processed (a fresh one would be far below it).
    CHECK(blocks >= 7000000 && blocks <= 7000000 + s.n);
    CHECK(s.channelIs(s.n - 1, 1, 3.0f));
    CHECK(s.channelIs(s.n - 1, 0, 1.0f));
    proc.stop();
}

// processWaiting (a worker's step): with a host every block plays its output without sleeping between calls; with
// one that does not answer the call gives up after its timeout and bypasses; with none it does not wait.
TEST(isolation_process_waiting_step) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(fixtureConfig(), &error));
    if (proc.state() != HostState::Running) return;
    float inBuf[2][kFrames], outBuf[2][kFrames];
    const float* ins[2] = {inBuf[0], inBuf[1]};
    float* outs[2] = {outBuf[0], outBuf[1]};
    std::vector<float> prev[2];
    bool exact = true;
    for (uint64_t b = 0; b < 300; ++b) {
        for (uint32_t c = 0; c < 2; ++c)
            for (uint32_t i = 0; i < kFrames; ++i) inBuf[c][i] = Stream::input(c, b * kFrames + i);
        proc.processWaiting(ins, outs, 2, kFrames, 2000000);
        exact = exact && proc.exchange().lastBlockHit();
        for (uint32_t c = 0; c < 2; ++c)
            for (uint32_t i = 0; i < kFrames; ++i)
                exact = exact && outBuf[c][i] == (b == 0 ? 0.0f : 2.0f * prev[c][i]);
        for (uint32_t c = 0; c < 2; ++c) prev[c].assign(inBuf[c], inBuf[c] + kFrames);
    }
    CHECK(exact);
    CHECK_EQ(proc.exchange().stats().misses.load(), 0u);
    // The host is running but not answering (paused). One plain step first (the last block's answer may have come
    // before the pause); the next block's span needs that step's answer, which does not come in time: the wait times
    // out, and the block bypasses.
    CHECK(proc.sendTestFault(ControlFault::Pause, 400, &error));
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    proc.process(ins, outs, 2, kFrames);
    const uint64_t missesBefore = proc.exchange().stats().misses.load();
    auto t0 = Clock::now();
    proc.processWaiting(ins, outs, 2, kFrames, 30000);
    double ms = std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
    std::printf("isolation processWaiting with a paused host: %.1f ms for a 30 ms timeout\n", ms);
    CHECK(ms >= 29.0);
    CHECK(ms < 1000.0);
    CHECK(!proc.exchange().lastBlockHit());
    CHECK_EQ(proc.exchange().stats().misses.load(), missesBefore + 1);
    // With no host at all (stopped) it does not wait: there is nothing to wait for.
    proc.stop();
    t0 = Clock::now();
    proc.processWaiting(ins, outs, 2, kFrames, 30000);
    ms = std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
    CHECK(ms < 10.0);
    CHECK(!proc.exchange().lastBlockHit());
}

// A host that stretches its description over many slow pages (each within the per-request timeout) is cut off by the
// description's one deadline: start() fails in about controlTimeoutMs, not pages x the timeout.
TEST(isolation_process_slow_description_has_one_deadline) {
    IsolatedConfig c = fixtureConfig();
    c.testHostMode = "slow-describe";  // 200 one-parameter pages, 30 ms each: 6 s in all
    c.controlTimeoutMs = 500;
    IsolatedProcessor proc;
    std::string error;
    const auto t0 = Clock::now();
    CHECK(!proc.start(c, &error));
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
    std::printf("isolation slow description cut off after %lld ms: %s\n", static_cast<long long>(ms), error.c_str());
    CHECK(error.find("in time") != std::string::npos);
    CHECK(ms < 2500);
    CHECK(proc.state() == HostState::Failed);
    CHECK_EQ(proc.status().hostPid, 0);
}

// A state read slowly (each chunk within the per-request timeout) is cut off by the transfer's deadline; the host is
// dropped and restarted, so the control lock is not held for the whole slow transfer.
TEST(isolation_process_slow_state_transfer_is_cut_off) {
    IsolatedConfig c = gainConfig();
    c.testHostMode = "slow-state";  // every state request answered 100 ms late
    c.controlTimeoutMs = 250;
    c.stateChunkBytes = 1;          // the 8-byte state in 8 chunks: 900 ms in all
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 5; ++b) s.block();
    std::vector<uint8_t> bytes;
    uint32_t version = 0;
    const auto t0 = Clock::now();
    CHECK(!proc.saveState(&bytes, &version, &error));
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
    std::printf("isolation slow state cut off after %lld ms: %s\n", static_cast<long long>(ms), error.c_str());
    CHECK(error.find("in time") != std::string::npos);
    CHECK(ms < 600);
    CHECK(s.until([&] { return proc.status().totalCrashes >= 1; }, 5000));  // the stuck host was replaced
    proc.stop();
}

// A parameter change in a block ring 0 had no room for (the host paused) still reaches the host, in a later block.
TEST(isolation_process_parameter_change_survives_a_full_ring) {
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(gainConfig(), &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(proc.sendTestFault(ControlFault::Pause, 300, &error));
    std::this_thread::sleep_for(std::chrono::milliseconds(20));  // the host's loop is in its pause
    s.noWait = true;
    for (int b = 0; b < 8; ++b) s.block();  // ring 0 (4 slots) fills
    s.events = {parameterEvent(0, 1, 0.25f)};
    s.block();
    CHECK(!proc.exchange().lastBlockSent());  // that block, and its change, did not go
    s.noWait = false;
    CHECK(s.until([&] { return proc.exchange().lastBlockHit() && s.channelIs(s.n - 1, 1, 0.25f); }, 5000));
    for (int b = 0; b < 5; ++b) s.block();
    CHECK(s.channelIs(s.n - 1, 1, 0.25f));
    CHECK(s.channelIs(s.n - 1, 0, 1.0f));
    CHECK_EQ(proc.status().totalCrashes, 0u);
    proc.stop();
}

// A project's values reach the host before its first block and hold from frame 0 (no ramp from the defaults: "left"
// smooths over 8 frames, so an event would ramp it); an unknown id fails start().
TEST(isolation_process_initial_parameters_jump) {
    IsolatedConfig c = gainConfig();
    c.initialParameters = {{"left", 3.0}, {"right", 9.0}};  // right clamped to its maximum, 4
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    CHECK_EQ(proc.parameterValue(0), 3.0f);
    CHECK_EQ(proc.parameterValue(1), 4.0f);
    Stream s(proc);
    for (int b = 0; b < 4; ++b) s.block();
    CHECK(s.channelIs(1, 0, 3.0f));
    CHECK(s.channelIs(1, 1, 4.0f));
    proc.stop();
    IsolatedConfig bad = gainConfig();
    bad.initialParameters = {{"nope", 1.0}};
    IsolatedProcessor refused;
    CHECK(!refused.start(bad, &error));
    CHECK(error.find("unknown parameter") != std::string::npos);
}

// While the host restarts: processWaiting does not wait (no host to wait for), and a loaded state is kept and given
// to the new host.
TEST(isolation_process_while_restarting) {
    IsolatedConfig c = gainConfig();
    c.restartBackoffMs = 1500;
    IsolatedProcessor proc;
    std::string error;
    CHECK(proc.start(c, &error));
    if (proc.state() != HostState::Running) return;
    Stream s(proc);
    for (int b = 0; b < 10; ++b) s.block();
    CHECK(proc.sendTestFault(ControlFault::Crash, 0, &error));
    CHECK(s.until([&] { return proc.status().crashes >= 1; }, 5000));
    CHECK(proc.state() == HostState::Restarting);
    float inBuf[2][kFrames] = {}, outBuf[2][kFrames];
    const float* ins[2] = {inBuf[0], inBuf[1]};
    float* outs[2] = {outBuf[0], outBuf[1]};
    const auto t0 = Clock::now();
    for (int b = 0; b < 5; ++b) proc.processWaiting(ins, outs, 2, kFrames, 200000);
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t0).count();
    CHECK(ms < 100);  // five blocks at a 200 ms timeout each would take a second
    const auto state = u64State(9000000);
    bool pending = false;
    CHECK(proc.loadState(state.data(), state.size(), 7, &error, &pending));
    CHECK(pending);
    CHECK(waitState(proc, s, HostState::Running, 10000));
    for (int b = 0; b < 5; ++b) s.block();
    bool ok = false;
    const uint64_t blocks = savedBlocks(proc, &ok);
    CHECK(ok);
    CHECK(blocks >= 9000000 && blocks <= 9000000 + s.n + 5);
    proc.stop();
}

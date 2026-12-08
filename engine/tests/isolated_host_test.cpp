// The isolated plug-in host process (CAW_ISOLATED_HOST): control frames, round trip, crash, hang, give-up, parent death.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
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
        proc.process(ins, outs, 2, kFrames);
        for (uint32_t c = 0; c < 2; ++c) {
            in[c].insert(in[c].end(), inBuf[c], inBuf[c] + kFrames);
            out[c].insert(out[c].end(), outBuf[c], outBuf[c] + kFrames);
        }
        hit.push_back(proc.exchange().lastBlockHit());
        faded.push_back(proc.exchange().lastFadedFrames());
        const uint64_t seq = n++;
        const auto deadline = Clock::now() + std::chrono::milliseconds(2000);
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
    bool blockIs(uint64_t b, float gain) const {
        for (uint32_t c = 0; c < 2; ++c)
            for (uint32_t i = 0; i < kFrames; ++i) {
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

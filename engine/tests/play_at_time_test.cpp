// Scheduled play start (API 56): caw_engine_play_at_time starts the transport at an exact sample on the MIDI clock.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "caw.h"
#include "detmath.h"
#include "engine.h"
#include "engine_test_harness.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;
using namespace engine_test;

namespace {

constexpr int64_t kSr = 48000;
constexpr int64_t kT0 = 5'000'000'000;  // the first callback's start on the (test) MIDI clock

// The MIDI-clock time of frame k after kT0, rounded down to a nanosecond: frame k is the first sample at or after it.
int64_t timeOf(int64_t k) { return kT0 + k * 1'000'000'000 / kSr; }

// Callbacks of `block` frames, each starting at the test clock's time for its first frame (blocks of 480 and 96
// frames are 10 ms and 2 ms, whole nanoseconds). `at` (frames from kT0) is where this run starts.
std::vector<float> runTimed(Engine& e, int64_t& at, int64_t frames, int block) {
    std::vector<float> l(static_cast<size_t>(frames)), r(static_cast<size_t>(frames));
    for (int64_t i = 0; i < frames; i += block) {
        const int n = static_cast<int>(std::min<int64_t>(block, frames - i));
        e.setMidiClockForTest(timeOf(at));
        e.process(l.data() + i, r.data() + i, n);
        at += n;
    }
    return l;
}

int64_t firstSound(const std::vector<float>& v) {
    for (size_t i = 0; i < v.size(); ++i)
        if (v[i] != 0.0f) return static_cast<int64_t>(i);
    return -1;
}

}  // namespace

// The first sample of the song lands exactly on the scheduled frame, inside an engine block, on an engine block's
// edge (128 frames), on a callback's edge and in a later callback, at either callback size; the frames before it are
// silent and from it the output is an immediate Play's, shifted.
TEST(play_at_time_starts_on_the_scheduled_sample) {
    const ProjectSpec p = heldProject(dc(0.25));
    const double level = 0.25 * std::cos(kPi / 4.0);
    for (int block : {480, 96}) {
        for (int64_t k : {int64_t{0}, int64_t{1}, int64_t{100}, int64_t{128}, int64_t{480}, int64_t{1000}, int64_t{1500}}) {
            Engine e(48000);
            e.setMasterBypass(true);
            e.setProject(p);
            int64_t at = 0;
            CHECK(e.playAtTime(0, timeOf(k)));
            CHECK_EQ(e.playAtTimeLate(), int64_t{-1});  // not taken yet
            const std::vector<float> out = runTimed(e, at, 4800, block);
            CHECK_EQ(firstSound(out), k);
            CHECK_NEAR(out[static_cast<size_t>(k)], level, 1e-6);
            CHECK_NEAR(out.back(), level, 1e-6);
            CHECK_EQ(e.playAtTimeLate(), int64_t{0});
            CHECK(e.meters().playing);
            CHECK_EQ(e.meters().position, 4800 - k);
        }
    }
}

// From a step past 0 (a 10 ms fade in, as play_at's): the output is the immediate Play's, sample for sample, shifted to
// the scheduled frame; on a whole sample's time, position_at(time) reads the step's frame (the inverse of position_at).
TEST(play_at_time_from_a_step_is_play_at_shifted_and_inverts_position_at) {
    std::string notes = "---\nkind: pattern\nlength: 16\n---\n";
    for (int k = 0; k < 16; ++k) notes += std::to_string(k) + " C4 1 " + std::to_string((k + 1) / 16.0) + "\n";
    ProjectSpec p = project({});
    p.modules.push_back({"pat", notes});
    p.layers.push_back(cawtest::testSignalNotesLayer("l0", Shape::Saw, "pat", {{"level", 0.5}, {"freq", 220.0}}));
    const double step = 5.5;  // 33000 frames at 6000 a step
    Engine ref(48000);
    ref.setMasterBypass(true);
    ref.setProject(p);
    ref.play(step);
    const std::vector<float> want = run(ref, 9600, 480);
    for (int64_t k : {int64_t{96}, int64_t{480}, int64_t{1008}}) {  // 2, 10 and 21 ms: whole nanoseconds
        Engine e(48000);
        e.setMasterBypass(true);
        e.setProject(p);
        int64_t at = 0;
        CHECK(e.playAtTime(step, timeOf(k)));
        const std::vector<float> out = runTimed(e, at, 9600 + k, 480);
        for (int64_t i = 0; i < k; ++i) CHECK_EQ(out[static_cast<size_t>(i)], 0.0f);
        double worst = 0;
        for (int64_t i = 0; i < 9600; ++i)
            worst = std::max(worst, std::fabs(static_cast<double>(out[static_cast<size_t>(k + i)]) - want[static_cast<size_t>(i)]));
        CHECK(worst < 1e-6);
        CHECK_EQ(e.positionAt(timeOf(k)), int64_t{33000});
    }
}

// A time already past when the command arrives starts at once (the callback's first sample) and reads how late.
TEST(play_at_time_late_starts_at_once_and_says_how_late) {
    const ProjectSpec p = heldProject(dc(0.25));
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    int64_t at = 0;
    runTimed(e, at, 960, 480);  // two callbacks: the clock is now 20 ms after kT0
    CHECK(e.playAtTime(0, timeOf(480)));  // 10 ms ago
    const std::vector<float> out = runTimed(e, at, 960, 480);
    CHECK_EQ(firstSound(out), int64_t{0});
    CHECK_EQ(e.playAtTimeLate(), int64_t{10'000'000});
    CHECK_EQ(e.meters().position, int64_t{960});
    // Exactly now is on time.
    e.stop();
    runTimed(e, at, 480, 480);
    CHECK(e.playAtTime(0, timeOf(at)));
    runTimed(e, at, 480, 480);
    CHECK_EQ(e.playAtTimeLate(), int64_t{0});
    // Times out of range do not overflow: a time before the clock's zero is late, one far ahead waits (a Stop ends it).
    e.stop();
    runTimed(e, at, 480, 480);
    CHECK(e.playAtTime(0, INT64_MIN));
    runTimed(e, at, 480, 480);
    CHECK(e.meters().playing);
    CHECK(e.playAtTimeLate() > 0);
    e.stop();
    runTimed(e, at, 480, 480);
    CHECK(e.playAtTime(0, INT64_MAX));
    CHECK(firstSound(runTimed(e, at, 4800, 480)) < 0);
    CHECK(!e.meters().playing);
    CHECK_EQ(e.playAtTimeLate(), int64_t{0});
}

// A Stop, Pause or another Play before the time cancels the scheduled start; a scheduled start while playing stops at
// once (as a Stop: the transport and tails) and starts again at its time.
TEST(play_at_time_is_cancelled_by_stop_or_play_and_stops_a_playing_transport_first) {
    const ProjectSpec p = heldProject(dc(0.25));
    {
        Engine e(48000);
        e.setMasterBypass(true);
        e.setProject(p);
        int64_t at = 0;
        CHECK(e.playAtTime(0, timeOf(2400)));
        runTimed(e, at, 960, 480);
        CHECK(e.stop());
        const std::vector<float> out = runTimed(e, at, 4800, 480);
        CHECK_EQ(firstSound(out), int64_t{-1});
        CHECK(!e.meters().playing);
    }
    {
        Engine e(48000);
        e.setMasterBypass(true);
        e.setProject(p);
        int64_t at = 0;
        CHECK(e.playAtTime(0, timeOf(2400)));
        runTimed(e, at, 960, 480);
        CHECK(e.pause());
        CHECK_EQ(firstSound(runTimed(e, at, 4800, 480)), int64_t{-1});
        CHECK(!e.meters().playing);
    }
    {
        Engine e(48000);
        e.setMasterBypass(true);
        e.setProject(p);
        int64_t at = 0;
        CHECK(e.playAtTime(0, timeOf(2400)));
        runTimed(e, at, 960, 480);
        CHECK(e.play(0));  // starts now; the scheduled start is gone, so the position runs on through 2400
        runTimed(e, at, 4800, 480);
        CHECK_EQ(e.meters().position, int64_t{4800});
    }
    {
        Engine e(48000);
        e.setMasterBypass(true);
        e.setProject(p);
        int64_t at = 0;
        CHECK(e.play(0));
        runTimed(e, at, 4800, 480);
        CHECK(e.playAtTime(0, timeOf(at + 1234)));
        const std::vector<float> out = runTimed(e, at, 4800, 480);
        CHECK_EQ(out[1233], 0.0f);
        CHECK(std::fabs(out[1234]) > 0.0f);
        CHECK_EQ(e.meters().position, int64_t{4800 - 1234});
    }
}

// The C API: the status of the queue (1 queued, 0 full or no engine) and the late reading (-1 with no engine).
TEST(play_at_time_capi_reports_its_status) {
    CHECK_EQ(caw_engine_play_at_time(nullptr, 0, 0), 0);
    CHECK_EQ(caw_engine_play_at_time_late(nullptr), int64_t{-1});
    CawEngine* ce = caw_engine_create(48000);
    CHECK(ce != nullptr);
    CHECK_EQ(caw_engine_play_at_time(ce, 4, caw_midi_clock_ns() + 1'000'000'000), 1);
    CHECK_EQ(caw_engine_play_at_time_late(ce), int64_t{-1});
    caw_engine_destroy(ce);
    Engine e(48000);
    int queued = 0;
    while (queued < 2048 && e.playAtTime(0, 0)) ++queued;
    CHECK(queued >= 1000 && queued < 2048);
}

namespace {

// Callbacks of `block` frames, callback k starting at clockOf(k) on the test clock; returns the left channel.
template <class ClockOf>
std::vector<float> runClocked(Engine& e, int callbacks, int block, ClockOf clockOf) {
    std::vector<float> l(static_cast<size_t>(callbacks) * static_cast<size_t>(block)), r(static_cast<size_t>(block));
    for (int k = 0; k < callbacks; ++k) {
        e.setMidiClockForTest(clockOf(k));
        e.process(l.data() + static_cast<size_t>(k) * static_cast<size_t>(block), r.data(), block);
    }
    return l;
}

}  // namespace

// The wait follows the clock, not a count of frames fixed when the command was taken: callbacks the device skipped
// (a stall of 30 ms) bring the start forward in frames so it still lands at its time.
TEST(play_at_time_follows_the_clock_through_skipped_callbacks) {
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(heldProject(dc(0.25)));
    CHECK(e.playAtTime(0, kT0 + 100'000'000));
    // 10 ms callbacks; from the fourth on, 30 ms later than counted (three callbacks the device never asked for).
    const std::vector<float> out = runClocked(e, 12, 480, [](int k) {
        return kT0 + int64_t{k} * 10'000'000 + (k >= 3 ? 30'000'000 : 0);
    });
    CHECK_EQ(firstSound(out), int64_t{7 * 480});  // callback 7 starts at 100 ms
    CHECK_EQ(e.playAtTimeLate(), int64_t{0});
}

// A device clock 0.1 % slow against the MIDI clock, over a 30 s wait: the start lands on the device frame that plays
// at its time (within 2 frames), not 30 ms late as a count fixed at the take would; and with each callback woken up
// to 2 ms early or late, the smoothed callback clock keeps the start within a quarter of that.
TEST(play_at_time_follows_drift_and_smooths_wakeup_jitter) {
    {
        Engine e(48000);
        e.setMasterBypass(true);
        e.setProject(heldProject(dc(0.25)));
        const double period = 10.01e6;  // ns a 480-frame callback lasts on this device
        CHECK(e.playAtTime(0, kT0 + 30'000'000'000));
        const std::vector<float> out =
            runClocked(e, 3005, 480, [&](int k) { return kT0 + static_cast<int64_t>(std::llround(k * period)); });
        const double want = std::ceil(30e9 / (period / 480.0));  // the device frame at 30 s
        const int64_t got = firstSound(out);
        std::printf("     drift: first sound at %lld, the device frame at 30 s is %.0f\n", static_cast<long long>(got), want);
        CHECK(std::fabs(static_cast<double>(got) - want) <= 2.0);
    }
    {
        Engine e(48000);
        e.setMasterBypass(true);
        e.setProject(heldProject(dc(0.25)));
        uint32_t s = 12345;
        auto jitter = [&]() {
            s = s * 1664525u + 1013904223u;
            return static_cast<double>(s >> 8) / 8388608.0 - 1.0;
        };
        CHECK(e.playAtTime(0, kT0 + 20'000'000'000));
        const std::vector<float> out = runClocked(e, 2005, 480, [&](int k) {
            return kT0 + int64_t{k} * 10'000'000 + static_cast<int64_t>(jitter() * 2e6);
        });
        const int64_t got = firstSound(out);
        std::printf("     jitter: first sound at %lld, want %d\n", static_cast<long long>(got), 20 * 48000);
        CHECK(std::llabs(got - 20 * 48000) <= 24);  // 0.5 ms
    }
}

// A scheduled start taken mid-click of a count-in it cancels: the click stops there, and none of it is heard at the
// start (before, its rest played on top of the song's first samples).
TEST(play_at_time_ends_a_count_in_click_it_cancels) {
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(heldProject(dc(0.25)));
    int64_t at = 0;
    CHECK(e.playCountIn(0, 4));
    runTimed(e, at, 480, 480);  // 10 ms into the first click (30 ms long)
    CHECK(e.playAtTime(0, timeOf(at + 480)));
    const std::vector<float> out = runTimed(e, at, 2400, 480);
    const double level = 0.25 * std::cos(kPi / 4.0);
    CHECK_EQ(firstSound(out), int64_t{480});
    double worst = 0;
    for (size_t i = 480; i < out.size(); ++i) worst = std::max(worst, std::fabs(out[i] - level));
    CHECK(worst < 1e-6);
}

// A scheduled start behind a held jump (a Play while playing, its old position fading out) cancels the jump instead
// of landing it: MIDI clock out sends Stop for the jump and one Start at the scheduled time, never a Start (or Song
// Position and Continue) for the jump followed by a Stop.
TEST(play_at_time_behind_a_jump_cancels_it) {
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(heldProject(dc(0.25)));
    e.setMidiOutActive(true);
    e.setMidiClockOut(1);
    int64_t at = 0;
    CHECK(e.play(0));
    runTimed(e, at, 4800, 480);
    MidiOutMessage buf[256];
    while (e.midiOutDrain(buf, 256) > 0) {}
    CHECK(e.play(4));  // a jump: held while the old position fades out
    const int64_t startAt = at + 2400;
    CHECK(e.playAtTime(0, timeOf(startAt)));
    const std::vector<float> out = runTimed(e, at, 4800, 480);
    std::vector<MidiOutMessage> got;
    for (int32_t c; (c = e.midiOutDrain(buf, 256)) > 0;) got.insert(got.end(), buf, buf + c);
    int starts = 0, stops = 0;
    for (const MidiOutMessage& m : got) {
        if (m.data[0] == 0xFA || m.data[0] == 0xFB) {
            ++starts;
            CHECK(m.timeNs >= timeOf(startAt) - 1);
        }
        if (m.data[0] == 0xFC) ++stops;
    }
    CHECK_EQ(starts, 1);
    CHECK_EQ(stops, 1);
    CHECK_EQ(e.meters().position, at - startAt);  // played from step 0 at its time; the jump never landed
    CHECK(std::fabs(out.back()) > 0.0f);
}

// An engine updated offline (setProjectOffline applies the queue on the control thread, with no callback's clock)
// takes a scheduled start as a Play at once.
TEST(play_at_time_taken_offline_starts_at_once) {
    Engine e(48000);
    e.setMasterBypass(true);
    CHECK(e.playAtTime(0, Engine::midiClockNs() + 3'600'000'000'000));
    e.setProjectOffline(heldProject(dc(0.25)));
    const std::vector<float> out = run(e, 960, 480);
    CHECK_EQ(firstSound(out), int64_t{0});
    CHECK_EQ(e.playAtTimeLate(), int64_t{0});
}

// The late reading is for the last scheduled start sent: -1 until a callback takes that one.
TEST(play_at_time_late_reads_the_last_one_sent) {
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(heldProject(dc(0.25)));
    int64_t at = 0;
    CHECK(e.playAtTime(0, timeOf(at + 960)));
    runTimed(e, at, 480, 480);
    CHECK_EQ(e.playAtTimeLate(), int64_t{0});
    CHECK(e.playAtTime(0, timeOf(at + 960)));
    CHECK_EQ(e.playAtTimeLate(), int64_t{-1});  // sent, not taken
    runTimed(e, at, 480, 480);
    CHECK_EQ(e.playAtTimeLate(), int64_t{0});
}

// Play-ahead's per-device stages (engine_ahead.cpp, aheadRenderStaged): an edit to one device of a track ahead alone
// lands at that device's own frontier with the live render's bits, the track stays ahead (nothing drains, nothing is
// rendered twice), a held device keeps its stage near the playhead, and automation of one device lands at its frontier.
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "caw.h"
#include "engine.h"
#include "engine_test_harness.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"

// A sanitizer build (address or thread) runs the callback and the ahead thread several times slower: only there may the
// moving-knob test accept an underrun that brings the instrument back live.
#if defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
static constexpr bool kSanitized = true;
#elif defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
static constexpr bool kSanitized = true;
#else
static constexpr bool kSanitized = false;
#endif
#else
static constexpr bool kSanitized = false;
#endif

// The moving-knob measurement's pace: 2 (twice real time) normally, 1 on an AddressSanitizer build, which runs the
// callback several times slower, so the ahead thread could not keep a ring at twice real time there.
#if defined(__SANITIZE_ADDRESS__)
static constexpr long long kPaceDivisor = 1;
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
static constexpr long long kPaceDivisor = 1;
#else
static constexpr long long kPaceDivisor = 2;
#endif
#else
static constexpr long long kPaceDivisor = 2;
#endif

using namespace caw;
using namespace engine_test;

namespace {

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

struct AheadScope {
    int was;
    explicit AheadScope(int extra) : was(Engine::playAheadForTest()) { Engine::setPlayAheadForTest(extra); }
    ~AheadScope() { Engine::setPlayAheadForTest(was); }
};

struct StagesScope {
    explicit StagesScope(bool on) { Engine::setPlayAheadStagesForTest(on); }
    ~StagesScope() { Engine::setPlayAheadStagesForTest(true); }
};

ComponentSpec comp(const std::string& id, std::vector<std::pair<std::string, double>> params = {}) {
    ComponentSpec c;
    c.id = id;
    c.params = std::move(params);
    return c;
}

// The owner's case: a Kestrel pad with four effects (its cutoff automated), and a test signal beside it.
ProjectSpec kestrelFour() {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 2);
    p.modules.push_back({"pad", "---\nkind: pattern\nlength: 12\n---\n0 C3 3.5 0.9\n0 G3 3.5 0.8\n4.3 D#3 2 0.7\n7.1 A#3 4.4 1\n"});
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    LayerSpec pad;
    pad.id = pad.name = "pad";
    pad.hasInstrument = true;
    pad.pattern = "pad";
    pad.volume = 0.8;
    pad.instrument = comp("org.caw.synth.flagship", {{"osc1_unison", 3}, {"env1_release", 0.6}});
    pad.components = {comp("org.caw.drive", {{"drive", 6.0}}), comp("org.caw.compressor"),
                      comp("org.caw.delay.pingpong"), comp("org.caw.compressor", {{"threshold", -12.0}})};
    p.layers.push_back(pad);
    p.layers.push_back(cawtest::testSignalNotesLayer("sig", cawtest::Shape::Saw, "beat", {{"level", 0.3}}));
    ProjectAutomationLaneSpec lane;
    lane.targetType = "instrument";
    lane.target = "flt1_cutoff";
    lane.moduleId = "pad";
    lane.points = {{0.0, 400.0}, {20.0, 6000.0}, {32.0, 900.0}};
    p.automation.push_back(lane);
    return p;
}

size_t firstDiff(const std::vector<float>& a, const std::vector<float>& b) {
    for (size_t i = 0; i < std::min(a.size(), b.size()); ++i)
        if (std::memcmp(&a[i], &b[i], sizeof(float)) != 0) return i;
    return a.size() == b.size() ? SIZE_MAX : std::min(a.size(), b.size());
}

// An edit: a value of one device (as setComponentParam takes it), or (param empty) a project with `project`.
struct Edit {
    int64_t at = 0;  // ahead: the callback start it is made at; live: the frame it lands at
    uint32_t component = 0;
    std::string param;
    double value = 0;
    const ProjectSpec* project = nullptr;
    uint32_t landsOn = 0;  // a project's edit lands at this device's frontier
    int64_t hold = -1;     // >= 0: a device hold on `component` from this callback start on (ahead only)
};

void apply(Engine& e, const Edit& x) {
    if (x.project) CHECK(ok(e.setProject(*x.project)));
    else CHECK(e.setComponentParam("pad", x.component, x.param, x.value));
}

// Ahead (stages on, rings filled `extra` frames past each chunk): each edit made at the first callback start at or
// after its `at`; returns where each landed (frames from Play) and checks the pad never came back live.
std::vector<float> renderAhead(const ProjectSpec& p, int extra, int block, int64_t frames, std::vector<Edit>& edits,
                               std::vector<float>* right, Engine::AheadStats* stats = nullptr,
                               std::vector<int64_t>* lands = nullptr) {
    AheadScope scope(extra);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> out, l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
    size_t next = 0;
    bool held = false;
    for (int64_t done = 0; done < frames;) {
        for (Edit& x : edits)
            if (x.hold >= 0 && !held && done >= x.hold) {
                CHECK(e.playAheadDeviceIntent("pad", x.component, Engine::AheadIntent::Hold));
                held = true;
            }
        while (next < edits.size() && done >= edits[next].at) {
            Edit& x = edits[next++];
            const int64_t in = e.aheadLandsInForTest("pad", x.project ? x.landsOn : x.component);
            CHECK(in >= 0);  // ahead with stages
            if (lands) lands->push_back(in);
            x.at = done + in;
            apply(e, x);
        }
        const int n = static_cast<int>(std::min<int64_t>(block, frames - done));
        e.process(l.data(), r.data(), n);
        out.insert(out.end(), l.begin(), l.begin() + n);
        if (right) right->insert(right->end(), r.begin(), r.begin() + n);
        done += n;
    }
    if (stats) *stats = e.aheadStats();
    return out;
}

// Live: each edit at exactly its frame (a callback cut there).
std::vector<float> renderLive(const ProjectSpec& p, int block, int64_t frames, const std::vector<Edit>& edits,
                              std::vector<float>* right) {
    AheadScope scope(-1);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> out, l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
    std::vector<Edit> sorted = edits;
    std::stable_sort(sorted.begin(), sorted.end(), [](const Edit& a, const Edit& b) { return a.at < b.at; });
    size_t next = 0;
    for (int64_t done = 0; done < frames;) {
        while (next < sorted.size() && sorted[next].at <= done) apply(e, sorted[next++]);
        int64_t n = std::min<int64_t>(block, frames - done);
        if (next < sorted.size()) n = std::min<int64_t>(n, sorted[next].at - done);
        e.process(l.data(), r.data(), static_cast<int>(n));
        out.insert(out.end(), l.begin(), l.begin() + n);
        if (right) right->insert(right->end(), r.begin(), r.begin() + n);
        done += n;
    }
    return out;
}

bool sameBits(const ProjectSpec& p, int extra, int block, int64_t frames, std::vector<Edit> edits,
              Engine::AheadStats* stats = nullptr, std::vector<int64_t>* lands = nullptr) {
    std::vector<float> aheadR, liveR;
    const std::vector<float> ahead = renderAhead(p, extra, block, frames, edits, &aheadR, stats, lands);
    const std::vector<float> live = renderLive(p, block, frames, edits, &liveR);
    const size_t d = firstDiff(live, ahead), dr = firstDiff(liveR, aheadR);
    if (d != SIZE_MAX || dr != SIZE_MAX)
        std::printf("     block %d extra %d: first differing frame %zu (left) %zu (right)\n", block, extra, d, dr);
    return d == SIZE_MAX && dr == SIZE_MAX;
}

}  // namespace

// An edit to the instrument, the first, a middle and the last effect, alone and in a row, at many buffer sizes: each
// lands at its device's frontier with the live bits, and the pad never comes back live.
TEST(play_ahead_stage_edits_land_with_the_live_bits) {
    const ProjectSpec p = kestrelFour();
    const int64_t frames = 48000 * 3;
    struct Case {
        uint32_t component;
        const char* param;
        double a, b;
    };
    const Case cases[] = {{Engine::kInstrumentIndex, "osc1_unison", 1, 5}, {0, "mix", 0.4, 0.9}, {1, "threshold", -30, -8},
                          {2, "mix", 0.8, 0.1}, {3, "threshold", -36, -3}};
    for (int block : {1024, 441, 256, 37}) {
        for (const Case& c : cases) {
            Engine::AheadStats st;
            std::vector<int64_t> lands;
            // The first edit lands at the ring's depth; the next ones (its stage now near the playhead) sooner.
            std::vector<Edit> edits = {{24000, c.component, c.param, c.a}, {48000, c.component, c.param, c.b},
                                       {60000, c.component, c.param, c.a}};
            CHECK(sameBits(p, 3000, block, frames, edits, &st, &lands));
            CHECK_EQ(st.handBacks, uint64_t{0});  // never back live
            CHECK_EQ(st.underruns, uint64_t{0});
            CHECK(st.tracks >= 1);
            CHECK_EQ(lands.size(), size_t{3});
            if (lands.size() == 3) {
                // The first at the ring's depth (filled 3000 past each chunk); the next near the playhead: within the
                // held stage's distance (the lead, at least two callbacks, the fade and two chunks) and a chunk.
                const int64_t near = std::max<int64_t>(1920, 2 * block + 240 + 128) + 64;  // 40 ms or two callbacks
                if (lands[1] > near || lands[2] > near)
                    std::printf("     block %d device %u: lands in %lld, %lld, %lld (near: %lld)\n", block, c.component,
                                static_cast<long long>(lands[0]), static_cast<long long>(lands[1]),
                                static_cast<long long>(lands[2]), static_cast<long long>(near));
                CHECK(lands[0] >= 3000);
                CHECK(lands[1] <= near && lands[2] <= near);
            }
        }
    }
}

// An edit to a later effect leaves the earlier stages at the ring's depth: only the edited device and those after it
// are held near the playhead; edits to two devices in one callback each land at their own frontier.
TEST(play_ahead_stage_edit_keeps_earlier_devices_deep) {
    const ProjectSpec p = kestrelFour();
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(512), r(512);
    for (int i = 0; i < 60; ++i) e.process(l.data(), r.data(), 512);
    CHECK_EQ(e.aheadLandsInForTest("pad", 2), e.aheadLandsInForTest("pad", Engine::kInstrumentIndex));
    CHECK(e.setComponentParam("pad", 2, "mix", 0.7));
    for (int i = 0; i < 20; ++i) e.process(l.data(), r.data(), 512);
    const int64_t inst = e.aheadLandsInForTest("pad", Engine::kInstrumentIndex), first = e.aheadLandsInForTest("pad", 0),
                  edited = e.aheadLandsInForTest("pad", 2), last = e.aheadLandsInForTest("pad", 3);
    std::printf("     lands in: instrument %lld, effect 0 %lld, effect 2 %lld, effect 3 %lld frames\n",
                static_cast<long long>(inst), static_cast<long long>(first), static_cast<long long>(edited),
                static_cast<long long>(last));
    CHECK(inst >= 3000 && first >= 3000);  // the instrument and the effects before the edited one: the ring's depth
    CHECK(edited < 2000 && last <= edited);
    CHECK_EQ(e.aheadStats().handBacks, uint64_t{0});
    // Two devices in one callback, then a project update that changes one effect's value: each lands where it should.
    ProjectSpec q = p;
    q.layers[0].components[1].params = {{"threshold", -24.0}};
    std::vector<Edit> edits = {{30000, 0, "mix", 0.5}, {30000, 3, "threshold", -20}, {50000, 0, "", 0, &q, 1}};
    for (int block : {512, 100}) CHECK(sameBits(p, 3000, block, 48000 * 2, edits));
}

// The app's device hold: the held device's stage stays near the playhead while the instrument keeps the ring's depth;
// its edits land within tens of ms, with the live bits; the track never comes back live.
TEST(play_ahead_device_hold_keeps_the_track_ahead) {
    const ProjectSpec p = kestrelFour();
    for (int block : {256, 480}) {
        Engine::AheadStats st;
        std::vector<int64_t> lands;
        std::vector<Edit> edits = {{36000, 1, "threshold", -28}, {40000, 1, "threshold", -20}, {41000, 1, "threshold", -14}};
        edits.front().hold = 4800;  // the page opens 0.1 s in: the track goes ahead with that stage held
        CHECK(sameBits(p, 3000, block, 48000 * 2, edits, &st, &lands));
        CHECK_EQ(st.handBacks, uint64_t{0});
        CHECK(st.tracks >= 1);
        for (int64_t in : lands) CHECK(in < 3000);  // held: never the ring's depth
    }
    // Held through the C API too: 1, and the layer stays ahead.
    AheadScope scope(3000);
    CawEngine* ce = caw_engine_create(48000);
    CHECK_EQ(caw_engine_play_ahead_device_intent(ce, "pad", 1, CAW_AHEAD_HOLD), 1);
    CHECK_EQ(caw_engine_play_ahead_device_intent(ce, "pad", 1, 7), 0);
    CHECK_EQ(caw_engine_play_ahead_device_intent(nullptr, "pad", 1, CAW_AHEAD_HOLD), 0);
    CHECK_EQ(caw_engine_play_ahead_device_intent(ce, "pad", 1, CAW_AHEAD_RELEASE), 1);
    caw_engine_destroy(ce);
}

// Automation of one effect (a project update with a new lane on it) lands at that effect's frontier: the instrument
// and the effects before it read the same lanes, so their render stands; the bits are the live render's with the
// update made there.
TEST(play_ahead_stage_automation_of_one_device) {
    const ProjectSpec p = kestrelFour();
    ProjectSpec q = p;
    ProjectAutomationLaneSpec lane;
    lane.targetType = "component";
    lane.moduleId = "pad";
    lane.component = 2;
    lane.target = "mix";
    lane.points = {{0.0, 0.1}, {8.0, 0.9}, {24.0, 0.2}};
    q.automation.push_back(lane);
    ProjectSpec r = q;  // then a point moved inside what the ring holds
    r.automation.back().points = {{0.0, 0.1}, {9.0, 0.6}, {24.0, 0.2}};
    for (int block : {1024, 441, 64}) {
        Engine::AheadStats st;
        std::vector<Edit> edits = {{30000, 0, "", 0, &q, 2}, {52000, 0, "", 0, &r, 2}};
        CHECK(sameBits(p, 3000, block, 48000 * 2, edits, &st));
        CHECK_EQ(st.handBacks, uint64_t{0});
    }
}

// The same edits with stages off drain the track and bring it back live (the old way): the counters tell them apart.
TEST(play_ahead_stages_off_drains_as_before) {
    const ProjectSpec p = kestrelFour();
    StagesScope off(false);
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(512), r(512);
    for (int i = 0; i < 60; ++i) e.process(l.data(), r.data(), 512);
    CHECK_EQ(e.aheadLandsInForTest("pad", 2), int64_t{-1});  // no stages
    CHECK(e.setComponentParam("pad", 2, "mix", 0.7));
    for (int i = 0; i < 20; ++i) e.process(l.data(), r.data(), 512);
    CHECK(e.aheadStats().handBacks >= 1);
    CHECK_EQ(e.aheadStats().causes[Engine::kAheadEdit], uint64_t{1});
}

// The real thread: a Kestrel and four effects with an effect's page held and its knob turned every 50 ms for 4 s.
// With stages the track stays ahead and the callback renders only what the ring holds; without, the hold brings it
// back live. Prints the callback's time and the thread's work both ways. A busy machine (CI's shards side by side) may
// starve the thread into an underrun, the one way back: such an attempt is tried again.
TEST(play_ahead_thread_moving_knob_keeps_the_instrument_ahead) {
    const ProjectSpec p = kestrelFour();
    for (int attempt = 0; attempt < 3; ++attempt)
    for (bool stages : {true, false}) {
        StagesScope scope(stages);
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(256), r(256);
        const int callbacks = 48000 * 6 / 256;
        double cbNs = 0, cbNsAfter = 0;
        for (int i = 0; i < callbacks; ++i) {
            const bool turning = i >= callbacks / 3;
            // From 2 s on: a device hold (the page open) and a turn every 50 ms (about 9 callbacks).
            if (i == callbacks / 3) e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Hold);
            if (turning && i % 9 == 0) e.setComponentParam("pad", 2, "mix", 0.2 + 0.05 * (i % 13));
            const auto t0 = std::chrono::steady_clock::now();
            e.process(l.data(), r.data(), 256);
            const double ns = static_cast<double>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - t0).count());
            cbNs += ns;
            if (turning) cbNsAfter += ns;
            // Twice real time; real time on a sanitizer build, whose callback alone takes about half of it.
            std::this_thread::sleep_until(t0 + std::chrono::microseconds(256 * 1000000LL / 48000 / kPaceDivisor));
        }
        const Engine::AheadStats st = e.aheadStats();
        const double audioS = callbacks * 256.0 / 48000.0, turnS = audioS * 2.0 / 3.0;
        std::printf("     stages %s: callback %.0f us per s of audio (%.0f while turning), thread %.0f us per s; tracks ahead %d, "
                    "hand-backs %llu, underruns %llu, leads %llu, catch-ups %llu\n",
                    stages ? "on " : "off", cbNs / 1000.0 / audioS, cbNsAfter / 1000.0 / turnS,
                    static_cast<double>(st.workNs) / 1000.0 / audioS, st.tracks,
                    static_cast<unsigned long long>(st.handBacks), static_cast<unsigned long long>(st.underruns),
                    static_cast<unsigned long long>(st.leads), static_cast<unsigned long long>(st.stageCatchUps));
        if (stages) {
            CHECK(st.tracks >= 1 || (kSanitized && st.underruns > 0));  // (only a sanitizer build may starve it into an underrun: back live)
            CHECK(st.handBacks <= st.underruns);  // only an underrun brings it back
            if (st.handBacks > 0 && attempt < 2) break;
            if (st.handBacks == 0) attempt = 3;  // clean: the stages-off run below, then done
        } else {
            CHECK(st.handBacks >= 1);
        }
    }
}

// A copy of kestrelFour with insert `component`'s `param` at `value` (the project the app sends at a gesture's end).
ProjectSpec withParam(const ProjectSpec& p, uint32_t component, const std::string& param, double value) {
    ProjectSpec q = p;
    for (LayerSpec& l : q.layers) {
        if (l.id != "pad") continue;
        std::vector<std::pair<std::string, double>>& ps = l.components[component].params;
        bool found = false;
        for (auto& [k, v] : ps)
            if (k == param) v = value, found = true;
        if (!found) ps.push_back({param, value});
    }
    return q;
}

// The app's way to turn an effect's knob while its page is open (project_ops.dart _deviceLive, arrange_fx.dart
// commitNativeParams): the page's device hold, then per step the device's Edit intent and setComponentParam, and at
// the gesture's end a project update carrying the values the steps set. Nothing comes back live, and every track
// (the other one too) stays ahead.
TEST(play_ahead_app_knob_gesture_keeps_tracks_ahead) {
    const ProjectSpec p = kestrelFour();
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(256), r(256);
    for (int i = 0; i < 120; ++i) e.process(l.data(), r.data(), 256);
    CHECK_EQ(e.aheadStats().tracks, 2);
    CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Hold));
    double v = 0.3;
    for (int gesture = 0; gesture < 4; ++gesture) {
        for (int step = 0; step < 8; ++step) {
            v = 0.2 + 0.07 * ((gesture * 8 + step) % 11);
            CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Edit));
            CHECK(e.setComponentParam("pad", 2, "mix", v));
            for (int i = 0; i < 9; ++i) e.process(l.data(), r.data(), 256);
        }
        CHECK(ok(e.setProject(withParam(p, 2, "mix", v))));  // the gesture's end: commitNativeParams
        for (int i = 0; i < 9; ++i) e.process(l.data(), r.data(), 256);
    }
    const Engine::AheadStats st = e.aheadStats();
    std::printf("     app knob gesture: tracks ahead %d, hand-backs %llu (project %llu, edit %llu, hold %llu), stage edits %llu\n",
                st.tracks, static_cast<unsigned long long>(st.handBacks),
                static_cast<unsigned long long>(st.causes[Engine::kAheadProject]),
                static_cast<unsigned long long>(st.causes[Engine::kAheadEdit]),
                static_cast<unsigned long long>(st.causes[Engine::kAheadHold]), static_cast<unsigned long long>(st.stageEdits));
    CHECK_EQ(st.handBacks, uint64_t{0});
    CHECK_EQ(st.tracks, 2);
    CHECK(e.aheadLandsInForTest("pad", 2) >= 0);
    CHECK(e.aheadLandsInForTest("pad", 2) < 3000);  // the held device near the playhead
}

// The owner's report (2026-12-03, a phone): an effect's page open and its knob turned while playing cost about 40 %
// CPU where it had cost about 12 %. A held stage is only ~40 ms ahead of the playhead, so a producer thread held off the
// CPU for longer than that (a phone's time-shared thread behind the UI) ran it short, and the underrun brought the whole
// track back live, its instrument too, for as long as the page stayed open. Now the callback renders the held stages'
// shortfall itself from the instrument's frames in the ring (as a group's catch-up): the producer stalled for ~43 ms
// of audio every second, the track stays ahead and the callback runs only the held device and those after it.
TEST(play_ahead_thread_held_stage_survives_a_stalled_thread) {
    AheadScope threaded(-1);  // the thread, also in a run whose Engines are all synchronous (--play-ahead N)
    const ProjectSpec p = kestrelFour();
    for (int attempt = 0; attempt < 3; ++attempt) {
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(256), r(256);
        const int callbacks = 48000 * 8 / 256;
        double cbNs = 0, cbTurn = 0;
        int turnCalls = 0, before = 0;
        double v = 0.3;
        for (int i = 0; i < callbacks; ++i) {
            const bool turning = i >= callbacks / 4;
            if (i == callbacks / 4) {
                before = e.aheadStats().tracks;
                CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Hold));  // the page opens
            }
            if (turning && i % 9 == 0) {  // a knob step every 50 ms, as the app sends it (project_ops.dart _deviceLive)
                v = 0.2 + 0.05 * (i % 13);
                CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Edit));
                CHECK(e.setComponentParam("pad", 2, "mix", v));
            }
            if (turning && i % 90 == 45) CHECK(ok(e.setProject(withParam(p, 2, "mix", v))));  // a gesture's end
            // The thread off the CPU for 8 callbacks (43 ms of audio) once a second, playing or not.
            if (i % 188 == 100) e.stickPlayAheadForTest(true);
            if (i % 188 == 108) e.stickPlayAheadForTest(false);
            const auto t0 = std::chrono::steady_clock::now();
            e.process(l.data(), r.data(), 256);
            const double ns = static_cast<double>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - t0).count());
            cbNs += ns;
            if (turning) cbTurn += ns, ++turnCalls;
            std::this_thread::sleep_until(t0 + std::chrono::microseconds(256 * 1000000LL / 48000 / kPaceDivisor));
        }
        e.stickPlayAheadForTest(false);
        const Engine::AheadStats st = e.aheadStats();
        std::printf("     stalled thread, page held: callback %.0f us per s of audio while turning; tracks ahead %d (%d before), "
                    "hand-backs %llu, underruns %llu, catch-ups %llu\n",
                    cbTurn / 1000.0 / (turnCalls * 256.0 / 48000.0), st.tracks, before,
                    static_cast<unsigned long long>(st.handBacks), static_cast<unsigned long long>(st.underruns),
                    static_cast<unsigned long long>(st.stageCatchUps));
        if (kSanitized) break;  // (a sanitizer build's thread may be too slow to keep any ring: only the run is checked)
        // A busy machine may starve the instrument's own ring (300 ms) too: tried again.
        if (st.handBacks > 0 && attempt < 2) continue;
        CHECK_EQ(before, 2);
        CHECK_EQ(st.handBacks, uint64_t{0});
        CHECK_EQ(st.tracks, 2);
        CHECK(st.stageCatchUps >= 1);  // the callback covered the stalls
        break;
    }
}

// The thread preempted inside one of a held track's chunks (it holds `producing`, so the callback cannot run the
// stages) for 10 callbacks (53 ms of audio): the held stage runs short and the track comes back live, but only for a
// moment (a second, no strike): it goes ahead again while the page is still open and the knob still turns, with more
// slack for its held stage, instead of staying live until the page closes. The miss is counted.
TEST(play_ahead_thread_held_stage_preempted_in_a_chunk_goes_ahead_again) {
    AheadScope threaded(-1);  // the thread, also in a run whose Engines are all synchronous (--play-ahead N)
    const ProjectSpec p = kestrelFour();
    for (int attempt = 0; attempt < 3; ++attempt) {
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(256), r(256);
        const int callbacks = 48000 * 8 / 256;
        double lateNs = 0;
        int lateCalls = 0;
        uint64_t backAt = 0;
        double v = 0.3;
        for (int i = 0; i < callbacks; ++i) {
            const bool turning = i >= callbacks / 4;
            if (i == callbacks / 4) CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Hold));
            if (turning && i % 9 == 0) {
                v = 0.2 + 0.05 * (i % 13);
                CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Edit));
                CHECK(e.setComponentParam("pad", 2, "mix", v));
            }
            if (i == callbacks / 3) Engine::holdAheadStageChunkForTest(10);  // 1 s into the hold
            if (i == callbacks / 3 + 40) backAt = e.aheadStats().handBacks;
            const auto t0 = std::chrono::steady_clock::now();
            e.process(l.data(), r.data(), 256);
            const double ns = static_cast<double>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - t0).count());
            if (i >= callbacks * 3 / 4) lateNs += ns, ++lateCalls;  // the last 2 s: still held, still turning
            std::this_thread::sleep_until(t0 + std::chrono::microseconds(256 * 1000000LL / 48000 / kPaceDivisor));
        }
        Engine::holdAheadStageChunkForTest(0);
        const Engine::AheadStats st = e.aheadStats();
        std::printf("     preempted in a chunk, page held: tracks ahead %d, hand-backs %llu (%llu after the miss), underruns %llu, "
                    "stage catch-ups %llu, misses %llu; callback %.0f us per s of audio over the last 2 s\n",
                    st.tracks, static_cast<unsigned long long>(st.handBacks), static_cast<unsigned long long>(backAt),
                    static_cast<unsigned long long>(st.underruns), static_cast<unsigned long long>(st.stageCatchUps),
                    static_cast<unsigned long long>(st.stageCatchUpMisses), lateNs / 1000.0 / (lateCalls * 256.0 / 48000.0));
        if (kSanitized) break;
        if (st.underruns != 1 && attempt < 2) continue;  // (a busy machine: another underrun, or none where it was meant)
        CHECK(st.stageCatchUpMisses >= 1);
        CHECK_EQ(st.tracks, 2);  // ahead again, the page still open
        break;
    }
}

// The audio review (2026-12-03): the callback's catch-up of a held stage is the playhead's pace, about one callback's
// frames per callback (whole chunks, so a chunk over at most), at 96 and at 1024 frames, also right after the thread
// was preempted inside a chunk (a long chunk that must not move the catch-up's mark near the hold's limit, the callback
// then refilling most of 40 ms at once) and then kept off the CPU (the callback catching up alone).
TEST(play_ahead_thread_held_stage_catch_up_stays_within_a_callback) {
    AheadScope threaded(-1);  // the thread, also in a run whose Engines are all synchronous (--play-ahead N)
    const ProjectSpec p = kestrelFour();
    for (const int block : {96, 1024}) {
        const int calls = 48000 * 4 / block, holdAt = calls / 4, preemptAt = calls / 2;
        const int preempt = std::max(1, 480 / block), stick = std::max(3, 2880 / block);  // 10 ms, then 60 ms
        const uint64_t bound = static_cast<uint64_t>(std::max(block, 64) + 64);
        for (int attempt = 0; attempt < 3; ++attempt) {
            Engine e(48000);
            e.setPlayAhead(true);
            CHECK(ok(e.setProject(p)));
            e.play();
            std::vector<float> l(block), r(block);
            uint64_t prev = 0, most = 0, mostAfter = 0;
            for (int i = 0; i < calls; ++i) {
                if (i == holdAt) CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Hold));
                if (i == preemptAt) Engine::holdAheadStageChunkForTest(static_cast<uint32_t>(preempt));
                if (i == preemptAt + preempt + 2) e.stickPlayAheadForTest(true);
                if (i == preemptAt + preempt + 2 + stick) e.stickPlayAheadForTest(false);
                const auto t0 = std::chrono::steady_clock::now();
                e.process(l.data(), r.data(), block);
                const uint64_t now = e.aheadStats().stageCatchUpFrames, did = now - prev;
                prev = now;
                most = std::max(most, did);
                if (i >= preemptAt) mostAfter = std::max(mostAfter, did);
                std::this_thread::sleep_until(t0 + std::chrono::microseconds(block * 1000000LL / 48000 / kPaceDivisor));
            }
            Engine::holdAheadStageChunkForTest(0);
            e.stickPlayAheadForTest(false);
            const Engine::AheadStats st = e.aheadStats();
            std::printf("     %d-frame callbacks, preempted then stalled: stage catch-ups %llu (%llu frames), most in one callback "
                        "%llu (%llu after the preemption; bound %llu), hand-backs %llu, underruns %llu\n",
                        block, static_cast<unsigned long long>(st.stageCatchUps),
                        static_cast<unsigned long long>(st.stageCatchUpFrames), static_cast<unsigned long long>(most),
                        static_cast<unsigned long long>(mostAfter), static_cast<unsigned long long>(bound),
                        static_cast<unsigned long long>(st.handBacks), static_cast<unsigned long long>(st.underruns));
            CHECK(most <= bound);  // whatever the machine: the cap is the callback's
            if (kSanitized) break;
            if ((st.handBacks > 0 || st.stageCatchUps == 0) && attempt < 2) continue;  // (a busy machine: tried again)
            CHECK_EQ(st.handBacks, uint64_t{0});
            CHECK(st.stageCatchUps >= 1);  // the stall was covered, a callback's frames at a time
            break;
        }
    }
}

// A parameter edit and an automation change made while the thread is stalled and the callback runs the held stages
// (1024-frame callbacks): each lands at its device's frontier, read while the thread is still, and what plays is the
// live render with the edits made at those frames, bit for bit.
TEST(play_ahead_thread_edits_during_a_stage_catch_up_keep_the_bits) {
    AheadScope threaded(-1);  // the thread, also in a run whose Engines are all synchronous (--play-ahead N)
    const ProjectSpec p = kestrelFour();
    ProjectSpec q = p;  // the automation change: a lane on the last effect
    ProjectAutomationLaneSpec lane;
    lane.targetType = "component";
    lane.moduleId = "pad";
    lane.component = 3;
    lane.target = "threshold";
    lane.points = {{0.0, -30.0}, {8.0, -6.0}, {24.0, -20.0}};
    q.automation.push_back(lane);
    const int block = 1024, calls = 48000 * 5 / block, stickAt = 100;
    for (int attempt = 0; attempt < 3; ++attempt) {
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, outR, l(block), r(block);
        std::vector<Edit> edits;
        bool ahead = true;
        for (int i = 0; i < calls; ++i) {
            const int64_t done = static_cast<int64_t>(i) * block;
            if (i == 10) CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Hold));
            if (i == stickAt) e.stickPlayAheadForTest(true);
            if (i == stickAt + 7) e.stickPlayAheadForTest(false);
            if (i == stickAt + 2 || i == stickAt + 4) {  // the thread still (stuck since two callbacks): its frontiers read
                Edit x;
                if (i == stickAt + 2) {
                    x.component = 2;
                    x.param = "mix";
                    x.value = 0.85;
                } else {
                    x.project = &q;
                    x.landsOn = 3;
                }
                const int64_t in = e.aheadLandsInForTest("pad", x.project ? x.landsOn : x.component);
                ahead = ahead && in >= 0;
                x.at = done + std::max<int64_t>(0, in);
                if (!x.project) CHECK(e.playAheadDeviceIntent("pad", 2, Engine::AheadIntent::Edit));
                apply(e, x);
                edits.push_back(x);
            }
            const auto t0 = std::chrono::steady_clock::now();
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            outR.insert(outR.end(), r.begin(), r.end());
            std::this_thread::sleep_until(t0 + std::chrono::microseconds(block * 1000000LL / 48000 / kPaceDivisor));
        }
        e.stickPlayAheadForTest(false);
        const Engine::AheadStats st = e.aheadStats();
        std::printf("     1024-frame callbacks, edits during a stalled catch-up: stage catch-ups %llu (%llu frames), hand-backs %llu, "
                    "underruns %llu, landed %lld and %lld frames ahead\n",
                    static_cast<unsigned long long>(st.stageCatchUps), static_cast<unsigned long long>(st.stageCatchUpFrames),
                    static_cast<unsigned long long>(st.handBacks), static_cast<unsigned long long>(st.underruns),
                    static_cast<long long>(edits[0].at - (stickAt + 2) * int64_t{block}),
                    static_cast<long long>(edits[1].at - (stickAt + 4) * int64_t{block}));
        if (kSanitized) break;
        if ((st.handBacks > 0 || !ahead) && attempt < 2) continue;  // (a busy machine starved a ring: tried again)
        CHECK(ahead);
        CHECK_EQ(st.handBacks, uint64_t{0});
        CHECK(st.stageCatchUps >= 1);
        std::vector<float> liveR;
        const std::vector<float> live = renderLive(p, block, static_cast<int64_t>(calls) * block, edits, &liveR);
        const size_t d = firstDiff(live, out), dr = firstDiff(liveR, outR);
        if (d != SIZE_MAX || dr != SIZE_MAX) std::printf("     first differing frame %zu (left) %zu (right)\n", d, dr);
        CHECK(d == SIZE_MAX);
        CHECK(dr == SIZE_MAX);
        break;
    }
}

// The callback's catch-up of a held stage runs the producer's own chunks: with the page held and the thread stalled
// past the hold's margin now and then, what plays is the live render bit for bit.
TEST(play_ahead_thread_held_stage_catch_up_keeps_the_bits) {
    AheadScope threaded(-1);  // the thread, also in a run whose Engines are all synchronous (--play-ahead N)
    const ProjectSpec p = kestrelFour();
    const int block = 256, calls = 48000 * 5 / block;
    const std::vector<Edit> none;
    std::vector<float> liveR;
    const std::vector<float> live = renderLive(p, block, static_cast<int64_t>(calls) * block, none, &liveR);
    for (int attempt = 0; attempt < 3; ++attempt) {
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, outR, l(block), r(block);
        for (int i = 0; i < calls; ++i) {
            if (i == 40) CHECK(e.playAheadDeviceIntent("pad", 1, Engine::AheadIntent::Hold));
            if (i >= 200 && i % 120 == 60) e.stickPlayAheadForTest(true);  // (once the rings have grown)
            if (i % 120 == 68) e.stickPlayAheadForTest(false);
            const auto t0 = std::chrono::steady_clock::now();
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            outR.insert(outR.end(), r.begin(), r.end());
            std::this_thread::sleep_until(t0 + std::chrono::microseconds(block * 1000000LL / 48000 / kPaceDivisor));
        }
        e.stickPlayAheadForTest(false);
        const Engine::AheadStats st = e.aheadStats();
        std::printf("     catch-ups %llu, hand-backs %llu, underruns %llu, tracks ahead %d\n", static_cast<unsigned long long>(st.stageCatchUps),
                    static_cast<unsigned long long>(st.handBacks), static_cast<unsigned long long>(st.underruns), st.tracks);
        if (st.handBacks > 0)
            for (const auto& [id, why] : e.aheadReasons()) std::printf("       %s: %s\n", id.c_str(), why.c_str());
        // (A busy machine may starve a ring into an underrun, whose fade is no live bit: such a run is tried again.)
        if (st.handBacks > 0 && attempt < 2) continue;
        if (st.handBacks == 0) {
            CHECK(firstDiff(live, out) == SIZE_MAX);  // the live bits, through every catch-up
            CHECK(firstDiff(liveR, outR) == SIZE_MAX);
        }
        if (!kSanitized) {
            CHECK_EQ(st.handBacks, uint64_t{0});
            CHECK(st.stageCatchUps >= 1);
        }
        break;
    }
}

// An underrun while a stage is held near the playhead (one no catch-up covered) is no strike: the track is live for a
// second, then goes ahead again while the hold goes on; three such underruns never keep it live for good.
TEST(play_ahead_held_stage_underrun_is_no_strike) {
    const ProjectSpec p = kestrelFour();
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(512), r(512);
    auto calls = [&](int n) {
        for (int i = 0; i < n; ++i) e.process(l.data(), r.data(), 512);
    };
    for (int round = 0; round < 3; ++round) {
        calls(60);  // ahead (the first round: from Play; later: after the hold's 3 s ended)
        CHECK(e.aheadStats().tracks >= 1);
        CHECK(e.playAheadDeviceIntent("pad", 1, Engine::AheadIntent::Hold));
        calls(30);
        CHECK(e.aheadLandsInForTest("pad", 1) >= 0);  // still ahead, its stage held close
        const uint64_t before = e.aheadStats().underruns;
        e.stallPlayAheadForTest(true);
        calls(4);
        e.stallPlayAheadForTest(false);
        CHECK_EQ(e.aheadStats().underruns, before + 1);
        calls(20);  // live a moment (the start's ban, 1 s)
        CHECK_EQ(e.aheadLandsInForTest("pad", 1), int64_t{-1});
        calls(130);  // then ahead again with the page still open
        CHECK(e.aheadLandsInForTest("pad", 1) >= 0);
        CHECK_EQ(e.aheadStats().underruns, before + 1);
        calls(250);
        CHECK(e.playAheadDeviceIntent("pad", 1, Engine::AheadIntent::Release));
        calls(320);  // the 3 s after the hold
    }
    calls(60);
    CHECK(e.aheadLandsInForTest("pad", 1) >= 0);  // ahead again: never banned for good
}

// The audio review (2026-12-03): a thread that stays starved through a long hold (off the CPU 200 ms of every 1.8 s,
// past even the widened slack) must not cycle the track through going ahead, an underrun's fade and live every second
// or two. The first underrun in the hold is a second live; the second keeps it live until the hold and its 3 s end;
// then it goes ahead again.
TEST(play_ahead_held_stage_starved_thread_underruns_twice_at_most) {
    ProjectSpec p = kestrelFour();
    p.layers.pop_back();  // the held track alone (a stall that long would underrun the other track too)
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(512), r(512);
    auto calls = [&](int n) {
        for (int i = 0; i < n; ++i) e.process(l.data(), r.data(), 512);
    };
    calls(60);
    CHECK(e.aheadStats().tracks >= 1);
    CHECK(e.playAheadDeviceIntent("pad", 1, Engine::AheadIntent::Hold));
    calls(30);
    CHECK(e.aheadLandsInForTest("pad", 1) >= 0);
    const uint64_t before = e.aheadStats().underruns;
    for (int k = 0; k < 6; ++k) {  // 10.6 s of the page open
        e.stallPlayAheadForTest(true);
        calls(19);
        e.stallPlayAheadForTest(false);
        calls(150);
    }
    const uint64_t under = e.aheadStats().underruns - before;
    std::printf("     starved through a long hold: underruns %llu\n", static_cast<unsigned long long>(under));
    CHECK(under >= 1);
    CHECK(under <= 2);
    CHECK_EQ(e.aheadLandsInForTest("pad", 1), int64_t{-1});  // live while the hold lasts
    CHECK(e.playAheadDeviceIntent("pad", 1, Engine::AheadIntent::Release));
    calls(320);  // the 3 s after the hold
    calls(60);
    CHECK(e.aheadLandsInForTest("pad", 1) >= 0);  // ahead again
    CHECK_EQ(e.aheadStats().underruns - before, under);
}

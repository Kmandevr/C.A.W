// Play-ahead (play_ahead.h, engine_ahead.cpp): ahead renders match live bit for bit at any buffer, underruns fade and
// stay live, a drain mid-note, a seek's drop and a parked edit at the ring's end each equal the live render; the app's
// intent (API 50) brings a track live before its edit.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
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

using namespace caw;
using namespace engine_test;

namespace {

// `caw_tests --play-ahead N` (test_main.cpp): every Engine made from then on renders its untouched tracks ahead, its
// rings filled on the callback N frames past each chunk (caw_play_ahead_identity compares every reference render).
const bool kHookSet = (cawtest::playAheadHook = [](int extra) { Engine::setPlayAheadForTest(extra); }, true);

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

// Threaded tests' callbacks come at twice real time: faster, the callback empties a ring the thread has only begun
// (a new track's lead is 20..50 ms) quicker than any device would, and underruns no device would see.
std::chrono::microseconds pace(int block) { return std::chrono::microseconds(block * 1000000LL / 48000 / 2); }

// Sets the test play-ahead for the Engines made in its scope, and puts back what the run had.
struct AheadScope {
    int was;
    explicit AheadScope(int extra) : was(Engine::playAheadForTest()) { Engine::setPlayAheadForTest(extra); }
    ~AheadScope() { Engine::setPlayAheadForTest(was); }
};

ComponentSpec comp(const std::string& id, std::vector<std::pair<std::string, double>> params = {}) {
    ComponentSpec c;
    c.id = id;
    c.params = std::move(params);
    return c;
}

// The owner's case in small: a Flagship (Kestrel) pad with six inserts, its cutoff automated, beside a drum track
// (live) and a plain test-signal track; patterns of different lengths, so chunks are cut at both.
ProjectSpec heavyProject() {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 2);
    p.modules.push_back({"pad", "---\nkind: pattern\nlength: 12\n---\n0 C3 3.5 0.9\n0 G3 3.5 0.8\n4.3 D#3 2 0.7\n7.1 A#3 4.4 1\n"});
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    LayerSpec pad;
    pad.id = pad.name = "pad";
    pad.hasInstrument = true;
    pad.pattern = "pad";
    pad.volume = 0.8;
    pad.instrument = comp("org.caw.synth.flagship", {{"osc1_unison", 3}, {"env1_release", 0.6}});
    pad.components = {comp("org.caw.drive"), comp("org.caw.eq"), comp("org.caw.compressor"), comp("org.caw.tremolo"),
                      comp("org.caw.delay.pingpong"), comp("org.caw.limiter")};
    p.layers.push_back(pad);
    LayerSpec drums;
    drums.id = drums.name = "drums";
    drums.hasInstrument = true;
    drums.pattern = "beat";
    drums.instrument = comp("org.caw.drums");
    p.layers.push_back(drums);
    p.layers.push_back(cawtest::testSignalNotesLayer("sig", cawtest::Shape::Saw, "beat", {{"level", 0.3}}));
    ProjectAutomationLaneSpec lane;
    lane.targetType = "instrument";
    lane.target = "flt1_cutoff";
    lane.moduleId = "pad";
    lane.points = {{0.0, 400.0}, {20.0, 6000.0}, {32.0, 900.0}};
    p.automation.push_back(lane);
    return p;
}

std::vector<float> render(const ProjectSpec& p, int extra, int64_t frames, int block, Engine::AheadStats* stats = nullptr,
                          std::vector<float>* right = nullptr) {
    AheadScope scope(extra);
    Engine e(48000);
    if (!ok(e.setProject(p))) {
        cawtest::fail(__FILE__, __LINE__, "setProject failed");
        return {};
    }
    e.play();
    std::vector<float> out = run(e, frames, block, right);
    if (stats) *stats = e.aheadStats();
    return out;
}

size_t firstDiff(const std::vector<float>& a, const std::vector<float>& b) {
    for (size_t i = 0; i < std::min(a.size(), b.size()); ++i)
        if (std::memcmp(&a[i], &b[i], sizeof(float)) != 0) return i;
    return a.size() == b.size() ? SIZE_MAX : std::min(a.size(), b.size());
}

}  // namespace

// (a) Identity: the heavy track rendered ahead (its ring filled in chunks of its own) has the bits of the live render,
// at 1024- and 441-frame buffers and with a ring that runs 0 or 3000 frames past each chunk.
TEST(play_ahead_renders_the_live_bits_at_any_buffer) {
    const ProjectSpec p = heavyProject();
    const int64_t frames = 48000 * 6;
    for (int block : {1024, 441}) {
        std::vector<float> liveR, aheadR;
        const std::vector<float> live = render(p, -1, frames, block, nullptr, &liveR);
        for (int extra : {0, 3000}) {
            Engine::AheadStats st;
            const std::vector<float> ahead = render(p, extra, frames, block, &st, &aheadR);
            const size_t d = firstDiff(live, ahead), dr = firstDiff(liveR, aheadR);
            if (d != SIZE_MAX || dr != SIZE_MAX)
                std::printf("     block %d extra %d: first differing frame %zu (left) %zu (right)\n", block, extra, d, dr);
            CHECK(d == SIZE_MAX && dr == SIZE_MAX);
            CHECK(st.tracks >= 1);  // the pad (at least) played ahead
            CHECK_EQ(st.underruns, uint64_t{0});
        }
    }
}

namespace {

// One held DC note on the test signal (master bypassed): the output is a constant while it sounds.
ProjectSpec dcProject() { return heldProject(dc(0.5)); }

}  // namespace

// (b) An underrun (the producer stalled): what the ring held fades out over 5 ms, the track fades back in live over
// 5 ms, the counter counts it, and the track stays live from then on.
TEST(play_ahead_underrun_fades_out_and_stays_live) {
    AheadScope scope(3000);
    Engine e(48000);
    e.setMasterBypass(true);
    CHECK(ok(e.setProject(dcProject())));
    e.play();
    std::vector<float> l(512), r(512);
    for (int i = 0; i < 20; ++i) e.process(l.data(), r.data(), 512);
    CHECK_EQ(e.aheadStats().tracks, 1);
    const float level = l[100];
    CHECK(level > 0.1f);
    e.stallPlayAheadForTest(true);
    std::vector<float> out;
    for (int i = 0; i < 40; ++i) {
        e.process(l.data(), r.data(), 512);
        out.insert(out.end(), l.begin(), l.end());
    }
    e.stallPlayAheadForTest(false);
    for (int i = 0; i < 40; ++i) {
        e.process(l.data(), r.data(), 512);
        out.insert(out.end(), l.begin(), l.end());
        CHECK_EQ(e.aheadStats().tracks, 0);  // live for good
    }
    const Engine::AheadStats st = e.aheadStats();
    CHECK_EQ(st.underruns, uint64_t{1});
    // The dip: down to (almost) silence and back, in 240-frame linear ramps, never a step larger than a ramp's.
    size_t low = 0;
    for (size_t i = 0; i < out.size(); ++i)
        if (out[i] < out[low]) low = i;
    CHECK(out[low] < level * 0.01f);
    CHECK(maxStep(out, 0, out.size()) <= level / 240.0f * 1.01f);
    size_t first = 0, last = 0;  // the dip's extent
    for (size_t i = 0; i < out.size(); ++i)
        if (out[i] < level * 0.999f) {
            if (!first) first = i;
            last = i;
        }
    // At most a chunk of silence between the two fades: the fade starts with less than a chunk past it in the ring.
    std::printf("     dip from %zu to %zu, lowest %g at %zu\n", first, last, out[low], low);
    CHECK(last - first + 1 <= 2 * 240 + 64 + 2);
    CHECK(out.back() == level);  // live again, at the held level
}

// (c) A drain while a note is held across the ring's end: an edit (to the value it has) sends the track live; the
// render has the bits of one that never went ahead, with the same edit at the same callback.
TEST(play_ahead_drain_mid_note_matches_a_live_render) {
    const ProjectSpec p = heavyProject();
    auto renderWith = [&](int extra) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 160; ++i) {
            // 0.27 s in: the pad's first chord rings across the ring's end (3000 frames on).
            if (i == 13 && !e.setComponentParam("pad", 2, "threshold", -18.0)) {
                std::printf("%s\n", e.componentStatesJson("pad").substr(0, 600).c_str());
                CHECK(false);
            }
            if (i == 20 && extra >= 0) CHECK(e.aheadStats().tracks >= 1);
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        return out;
    };
    const std::vector<float> live = renderWith(-1), ahead = renderWith(3000);
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
}

// (e) A parameter edit parked for an ahead track lands at the ring's end: the render equals a live one with the edit
// made there (3000 frames after the callback it was made in).
TEST(play_ahead_parked_edit_lands_at_the_rings_end) {
    const ProjectSpec p = heavyProject();
    auto renderWith = [&](int extra, int at) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 120; ++i) {
            if (i == at) CHECK(e.setComponentParam("pad", 2, "threshold", -36.0));
            if (i == at) CHECK(e.setComponentParam("pad", Engine::kInstrumentIndex, "osc1_unison", 1));
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        return out;
    };
    const std::vector<float> ahead = renderWith(3000, 40), live = renderWith(-1, 43), early = renderWith(-1, 40);
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
    CHECK(firstDiff(early, ahead) != SIZE_MAX);  // the edit made a difference
}

// (d) A seek while tracks are ahead drops their rings: nothing rendered before it is heard after it, and after
// Play's 5 ms tail of the old pass (rendered from where the instrument had got to) the bits are the live render's.
TEST(play_ahead_seek_drops_the_rings) {
    ProjectSpec p = heavyProject();
    p.layers[0].components.clear();  // inserts would carry their (rendered ahead) tails into the new pass
    auto renderWith = [&](int extra, Engine::AheadStats* st) {
        AheadScope scope(extra);
        Engine e(48000);
        e.setMasterBypass(true);  // the master's limiter would carry the play tail's difference on
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 100; ++i) {
            if (i == 30) CHECK(e.play(9.5));  // a seek, mid-loop
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        if (st) *st = e.aheadStats();
        return out;
    };
    Engine::AheadStats st;
    const std::vector<float> live = renderWith(-1, nullptr), ahead = renderWith(3000, &st);
    CHECK(st.drops >= 1);
    const size_t seek = 30 * 1000, tail = 512;
    const size_t d = firstDiff(std::vector<float>(live.begin() + seek + tail, live.end()),
                               std::vector<float>(ahead.begin() + seek + tail, ahead.end()));
    if (d != SIZE_MAX) {
        size_t lastDiff = 0;
        double worst = 0;
        for (size_t i = seek; i < live.size(); ++i)
            if (live[i] != ahead[i]) {
                lastDiff = i;
                worst = std::max(worst, std::fabs(static_cast<double>(live[i]) - ahead[i]));
            }
        std::printf("     first differing frame %zu after the seek's tail, last %zu, worst %g\n", d, lastDiff - seek, worst);
    }
    CHECK(d == SIZE_MAX);
    CHECK(firstDiff(live, ahead) >= seek);  // the same up to the seek too
}

// The ahead thread for real (the ThreadSanitizer job's): callbacks paced near real time, edits from another thread
// while the tracks are ahead, a seek. With no underrun the render is the live one's up to the first edit.
TEST(play_ahead_thread_renders_beside_the_callback) {
    const ProjectSpec p = heavyProject();
    const int block = 1024, calls = 48000 * 7 / block;
    std::vector<float> live;
    {
        AheadScope off(-1);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        live = run(e, static_cast<int64_t>(calls) * block, block);
    }
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(e.playAhead());
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> out, l(block), r(block);
    int aheadSeen = 0;
    for (int i = 0; i < calls; ++i) {
        e.process(l.data(), r.data(), block);
        out.insert(out.end(), l.begin(), l.end());
        aheadSeen = std::max(aheadSeen, e.aheadStats().tracks);
        paceAhead(std::chrono::milliseconds(4));  // the ahead thread gets the core meanwhile
    }
    const Engine::AheadStats st = e.aheadStats();
    CHECK(aheadSeen >= 1);  // after 3 s untouched and the lead
    CHECK(st.workFrames > 0);
    if (st.underruns == 0) CHECK(firstDiff(live, out) == SIZE_MAX);
    else std::printf("     %llu underruns on this machine: bits not compared\n", static_cast<unsigned long long>(st.underruns));
    // Edits from another thread while ahead, then a seek: nothing crashes or races, and the tracks come back.
    std::atomic<bool> done{false};
    std::thread editor([&] {
        for (int k = 0; !done.load(); ++k) {
            e.setComponentParam("pad", 2, "threshold", -20.0 - (k % 10));
            std::this_thread::sleep_for(std::chrono::milliseconds(7));
        }
    });
    int aheadAtSeek = 0;
    uint64_t underrunsAtSeek = 0, backsAtSeek = 0;
    for (int i = 0; i < 60; ++i) {
        if (i == 30) {
            aheadAtSeek = e.aheadStats().tracks;  // the drums and the signal, unless they underran (a slow build)
            underrunsAtSeek = e.aheadStats().underruns;
            backsAtSeek = e.aheadStats().handBacks;
            CHECK(e.play(4));
        }
        e.process(l.data(), r.data(), block);
        paceAhead(std::chrono::milliseconds(4));
    }
    done.store(true);
    editor.join();
    // (An underrun around the seek may have brought the track back first.)
    // (On a busy machine an edit's staggered hand-back may land between the count and the seek: every track ahead
    // at the seek came back, by the seek's drop or so.)
    if (aheadAtSeek > 0 && e.aheadStats().underruns == underrunsAtSeek)
        CHECK(e.aheadStats().drops >= 1 || e.aheadStats().handBacks - backsAtSeek >= static_cast<uint64_t>(aheadAtSeek));
    std::printf("     %d ahead at the seek, %llu underruns, %llu drops\n", aheadAtSeek,
                static_cast<unsigned long long>(e.aheadStats().underruns), static_cast<unsigned long long>(e.aheadStats().drops));
}

// A seek and a Stop while the ahead thread holds the track: what its ring holds fades out over 5 ms before the
// command lands (never a cut to silence), and the track comes back with a fade in.
TEST(play_ahead_thread_drop_fades_instead_of_cutting) {
    AheadScope off(-1);
    Engine::setAheadMemoryBudgetForTest(0);  // no history: the jump drops the ring (a jump back inside history keeps it)
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(dcProject())));
    e.play();
    std::vector<float> out, l(256), r(256);
    auto play = [&](int calls) {
        for (int i = 0; i < calls; ++i) {
            e.process(l.data(), r.data(), 256);
            out.insert(out.end(), l.begin(), l.end());
            paceAhead(pace(256));
        }
    };
    play(48000 * 4 / 256);  // 3 s untouched, then the lead
    CHECK_EQ(e.aheadStats().tracks, 1);
    const float level = out.back();
    const size_t from = out.size();
    CHECK(e.play(4));  // a seek
    play(100);
    CHECK(e.aheadStats().drops >= 1);
    {
        size_t at = from;
        for (size_t i = from; i < out.size(); ++i)
            if (std::fabs(out[i] - out[i - 1]) > std::fabs(out[at] - out[at - 1])) at = i;
        std::printf("     seek: level %g, largest step %g at %zu frames after it (%g -> %g)\n", level,
                    std::fabs(out[at] - out[at - 1]), at - from, out[at - 1], out[at]);
    }
    CHECK(maxStep(out, from - 1, out.size()) <= level / 240.0f * 1.05f);
    play(48000 * 4 / 256);  // ahead again
    const size_t stopAt = out.size();
    CHECK(e.stop());
    play(100);
    // A Stop with the track ahead: its ring fades out over 5 ms (240 frames) and its tail (the released note: none)
    // fades in after it.
    CHECK(maxStep(out, stopAt - 1, out.size()) <= level / 240.0f * 1.05f);
    CHECK(out.back() == 0.0f);
    Engine::setAheadMemoryBudgetForTest(-1);
}

// #317 with play-ahead on: a jump while the held tone plays live (just after Play) and again once it is ahead (with the
// thread, a jump back into its history) fades the old position out before the new one fades in, without the thread (tests) and
// with it, paced as a device would call back.
TEST(play_ahead_jump_fades_the_old_position_out_first) {
    const ProjectSpec p = project({sine(110, 0.5)}, 4);
    const double pi = 3.14159265358979323846;
    const float own = static_cast<float>(0.5 * std::cos(pi / 4.0) * 2.0 * pi * 110.0 / 48000.0);  // the wave's largest step
    for (const bool threaded : {false, true}) {
        AheadScope scope(threaded ? -1 : 3000);
        Engine e(48000);
        if (threaded) e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        const int block = 256;
        std::vector<float> out, l(block), r(block);
        auto play = [&](int calls) {
            for (int i = 0; i < calls; ++i) {
                e.process(l.data(), r.data(), block);
                out.insert(out.end(), l.begin(), l.end());
                if (threaded) paceAhead(pace(block));
            }
        };
        play(1);  // 5 ms: still live (a track goes ahead after 10 ms untouched)
        int ahead[2] = {0, 0};
        float most[2] = {0, 0};
        for (int k = 0; k < 2; ++k) {
            ahead[k] = e.aheadStats().tracks;
            const size_t from = out.size();
            CHECK(e.play(k == 0 ? 5.3 : 6.0));  // the second inside what was heard after the first
            play(40);
            most[k] = maxStep(out, from > 1000 ? from - 1000 : 0, out.size());
            play(48000 * 4 / block);  // 4 s untouched: ahead
        }
        std::printf("     %s: largest step %g live (%d ahead), %g ahead (%d ahead, %llu rewinds; the wave's own %g)\n",
                    threaded ? "thread" : "no thread", static_cast<double>(most[0]), ahead[0], static_cast<double>(most[1]),
                    ahead[1], static_cast<unsigned long long>(e.aheadStats().rewinds), static_cast<double>(own));
        CHECK(ahead[1] >= 1);
        if (threaded) CHECK(e.aheadStats().rewinds >= 1);  // the second jump played on from the history
        CHECK(most[0] < 2.0f * own);
        CHECK(most[1] < 2.0f * own);
    }
}

// #317 with the thread holding the track and no history (the jump drops the ring): the thread lets go as the old
// position fades out, so the jump lands with no silence beyond the callback it lands in, then fades in (before, the
// ring's own 5 ms fade only began once the master was silent, and the jump waited a callback or more in silence).
TEST(play_ahead_thread_drop_jump_lands_without_a_gap) {
    AheadScope off(-1);
    Engine::setAheadMemoryBudgetForTest(0);  // no history: the jump drops the ring
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(dcProject())));
    e.play();
    const int block = 256;
    std::vector<float> out, l(block), r(block);
    auto play = [&](int calls) {
        for (int i = 0; i < calls; ++i) {
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            paceAhead(pace(block));
        }
    };
    int silentMost = 0;
    for (int k = 0; k < 3; ++k) {
        play(48000 / block);  // 1 s untouched: ahead
        CHECK_EQ(e.aheadStats().tracks, 1);
        const size_t from = out.size();
        CHECK(e.play(k == 1 ? 0.0 : 4.0 + k));
        play(20);
        int silent = 0;
        for (size_t i = from; i < out.size(); ++i) silent += out[i] == 0.0f ? 1 : 0;
        std::printf("     jump %d: %d silent frames, largest step %g\n", k, silent,
                    static_cast<double>(maxStep(out, from - 1, out.size())));
        silentMost = std::max(silentMost, silent);
        CHECK(maxStep(out, from - 1, out.size()) <= std::fabs(out[from - 1]) / 240.0f * 1.05f);  // one 5 ms fade
    }
    CHECK(e.aheadStats().drops >= 3);
    CHECK(silentMost <= block);  // at most the rest of the callback where the fade ended (its first sample, too)
    Engine::setAheadMemoryBudgetForTest(-1);
}

// #317: a count-in asked while playing is ignored, so that Play is a jump as play() makes it: tracks whose history
// holds where it lands play on from it, the rest are dropped, and a later tempo change takes every track back. (The
// first fix's fade marked the tracks to keep at the jump's start and the count-in's landing neither rewound nor
// dropped them: their rings played the old position on, and every later drop passed over them.)
TEST(play_ahead_thread_count_in_while_playing_is_the_same_jump) {
    ProjectSpec p = cawtest::testSignalProject({}, 120, 4);
    std::string riff = "---\nkind: pattern\nlength: 16\n---\n";
    const char* names[] = {"C3", "D3", "E3", "G3", "A3", "C4", "B3", "F3"};
    for (int k = 0; k < 16; ++k) riff += std::to_string(k) + " " + names[k % 8] + " 0.9 0.8\n";
    p.modules.push_back({"riff", riff});
    p.layers.push_back(cawtest::testSignalNotesLayer("a", cawtest::Shape::Saw, "riff", {{"level", 0.2}}));
    p.layers.push_back(cawtest::testSignalNotesLayer("b", cawtest::Shape::Square, "riff", {{"level", 0.1}}));
    const int block = 256, jumpAt = 48000 * 3 / block, tempoAt = 48000 * 4 / block, calls = 48000 * 5 / block;
    auto render = [&](bool countIn, Engine::AheadStats& st, int& aheadAfter) {
        AheadScope off(-1);
        Engine e(48000);
        e.setMasterBypass(true);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(block), r(block);
        for (int i = 0; i < calls; ++i) {
            if (i == jumpAt) CHECK(countIn ? e.playCountIn(4.0, 2) : e.play(4.0));  // step 4: 0.5 s, in the history
            if (i == tempoAt) {
                ProjectSpec q = p;
                q.bpm = 100;
                CHECK(ok(e.setProject(q)));
            }
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            if (i == tempoAt + 1) aheadAfter = e.aheadStats().tracks;
            paceAhead(pace(block));
        }
        st = e.aheadStats();
        return out;
    };
    Engine::AheadStats a, b;
    int aheadA = -1, aheadB = -1;
    const std::vector<float> played = render(false, a, aheadA), counted = render(true, b, aheadB);
    const size_t d = firstDiff(played, counted);
    std::printf("     play(): %llu rewinds, %llu drops, %d ahead after the tempo change; count-in: %llu, %llu, %d; first "
                "difference %zd (underruns %llu, %llu)\n",
                static_cast<unsigned long long>(a.rewinds), static_cast<unsigned long long>(a.drops), aheadA,
                static_cast<unsigned long long>(b.rewinds), static_cast<unsigned long long>(b.drops), aheadB,
                d == SIZE_MAX ? -1 : static_cast<ptrdiff_t>(d), static_cast<unsigned long long>(a.underruns),
                static_cast<unsigned long long>(b.underruns));
    CHECK(a.rewinds >= 1);
    CHECK_EQ(b.rewinds, a.rewinds);
    CHECK_EQ(aheadB, 0);  // the tempo change took every track back
    if (a.underruns == 0 && b.underruns == 0) CHECK(d == SIZE_MAX);
}

// #317: a cursor dragged while the thread holds the tracks: the first Play lands inside their history (kept), the
// one that replaces it before it lands does not (dropped), so the thread lets go for the second too, and the jump
// lands with no silence beyond the callback the fade ends in.
TEST(play_ahead_thread_dragged_jumps_land_without_a_gap) {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(project({dc(0.5), dc(0.25)}, 8))));  // free-running: 16 s of song
    e.play();
    std::vector<float> out, l(256), r(256);
    auto play = [&](int calls, int block) {
        for (int i = 0; i < calls; ++i) {
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.begin() + block);
            paceAhead(pace(block));
        }
    };
    int silentMost = 0;
    for (int k = 0; k < 3; ++k) {
        play(48000 * 3 / 256, 256);  // 3 s untouched: ahead, with history
        CHECK_EQ(e.aheadStats().tracks, 2);
        const size_t from = out.size();
        const uint64_t drops = e.aheadStats().drops;
        const double now = static_cast<double>(e.meters().position) / 6000.0;  // in steps (120 bpm)
        CHECK(e.play(now - 8.0));   // 1 s back: inside the history ...
        CHECK(e.play(now + 20.0));  // ... then 2.5 s on, past the song's end, so its start: out of the history, dropped
        // 64-frame callbacks: the fade out spans four, and the thread (paced, as a device's callbacks leave it time)
        // has let go of every track the second Play drops by the end of it, so it lands as the fade ends.
        play(40, 64);
        int silent = 0;
        for (size_t i = from; i < out.size(); ++i) silent += out[i] == 0.0f ? 1 : 0;
        std::printf("     drag %d: %d silent frames, %llu dropped\n", k, silent,
                    static_cast<unsigned long long>(e.aheadStats().drops - drops));
        CHECK(e.aheadStats().drops - drops >= 1);
        silentMost = std::max(silentMost, silent);
    }
    CHECK(silentMost <= 1);  // only the fade in's first frame (0): no callback waited in silence
}

// #324: a jump while the tracks are already draining, staggered (held at once: each later one renders a callback more
// first, drainAt set, and keeps its bits, exact set): the jump's let-go takes them all at once, so it lands with no
// callback waited in silence, as for tracks not draining. The thread is stalled from the hold on (it still lets go,
// but renders nothing), so no drain reaches its frame or its stages the instrument's on its own: only the jump's
// let-go releases them. (Paced and not stalled, the thread got there within the 5 ms fade by itself, and the test
// passed with draining tracks left out of aheadJumpLetGo, 2026-12-03.)
TEST(play_ahead_thread_jump_lets_go_of_a_staggered_drain) {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(project({dc(0.5), dc(0.25), dc(0.125), dc(0.0625)}, 8))));  // free-running: 16 s of song
    e.play();
    std::vector<float> out, l(256), r(256);
    auto play = [&](int calls, int block) {
        for (int i = 0; i < calls; ++i) {
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.begin() + block);
            paceAhead(pace(block));
        }
    };
    play(48000 * 2 / 256, 256);  // 2 s untouched: ahead
    CHECK_EQ(e.aheadStats().tracks, 4);
    const uint64_t backs = e.aheadStats().handBacks, drops = e.aheadStats().drops;
    e.stallPlayAheadForTest(true);
    for (const char* id : {"l0", "l1", "l2", "l3"}) e.playAheadIntent(id, Engine::AheadIntent::Hold);
    play(1, 256);  // the drains begin, a 256-frame callback apart: each later ring renders that much more first
    const size_t from = out.size();
    const double now = static_cast<double>(e.meters().position) / 6000.0;  // in steps (120 bpm)
    CHECK(e.play(now + 8.0));  // 1 s on, past every ring: dropped
    play(40, 64);
    int silent = 0;
    for (size_t i = from; i < out.size(); ++i) silent += out[i] == 0.0f ? 1 : 0;
    std::printf("     %d silent frames, %llu handed back, %llu dropped\n", silent,
                static_cast<unsigned long long>(e.aheadStats().handBacks - backs),
                static_cast<unsigned long long>(e.aheadStats().drops - drops));
    CHECK(e.aheadStats().drops - drops >= 1);
    CHECK(silent <= 1);  // only the fade in's first frame (0)
    e.stallPlayAheadForTest(false);
    for (const char* id : {"l0", "l1", "l2", "l3"}) e.playAheadIntent(id, Engine::AheadIntent::Release);
}

// (10) A mute while ahead, then an unmute: the track comes back live as the live path does once its fader reached
// silence (Silent: its instrument idles, the unmute starts it afresh and chases), so the bits are the live render's.
TEST(play_ahead_mute_and_unmute_match_a_live_render) {
    const ProjectSpec p = heavyProject();
    auto renderWith = [&](int extra) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 150; ++i) {
            if (i == 40) e.setLayerMix("pad", 0.8, 0.0, true, false);
            if (i == 75) e.setLayerMix("pad", 0.8, 0.0, false, false);
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        return out;
    };
    const std::vector<float> live = renderWith(-1), ahead = renderWith(3000);
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
}

// The lead (as with the thread: the callback renders a track's first 4096 frames itself, a little more each
// callback) has the live bits too.
TEST(play_ahead_lead_renders_the_live_bits) {
    const ProjectSpec p = heavyProject();
    const int64_t frames = 48000 * 4;
    for (int block : {1024, 441}) {
        const std::vector<float> live = render(p, -1, frames, block);
        Engine::setPlayAheadLeadForTest(true);
        for (int extra : {0, 3000}) {
            Engine::AheadStats st;
            const std::vector<float> ahead = render(p, extra, frames, block, &st);
            CHECK(firstDiff(live, ahead) == SIZE_MAX);
            CHECK(st.tracks >= 1);
        }
        Engine::setPlayAheadLeadForTest(false);
    }
}

// (h) The app's intent (API 50): a hold before an edit brings the track back live by the drain, so the edit lands on
// time with the live render's bits; without it the edit waits for the ring's end. Holds are counted, keep the track
// live while held, and an unknown layer is refused.
TEST(play_ahead_intent_brings_the_track_live_before_an_edit) {
    const ProjectSpec p = heavyProject();
    auto renderWith = [&](int extra, bool intent) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 120; ++i) {
            if (intent && i == 30) {
                CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Hold));  // the device page opens
                CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Hold));  // a finger down on a knob
            }
            if (extra >= 0 && i == 29) CHECK(e.aheadStats().tracks >= 1);  // the pad was ahead
            if (intent && extra >= 0 && i == 38) CHECK(e.aheadStats().tracks == 2);  // drums, sig; the pad is held live
            if (i == 40) {
                if (intent) CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Edit));
                CHECK(e.setComponentParam("pad", 2, "threshold", -36.0));
                CHECK(e.setComponentParam("pad", Engine::kInstrumentIndex, "osc1_unison", 1));
            }
            if (intent && i == 50) CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Release));  // the finger lifts
            if (intent && extra >= 0 && i == 60) CHECK(e.aheadStats().tracks == 2);  // still held by the page
            if (intent && i == 70) CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Release));  // the page closes
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        if (intent && extra >= 0) CHECK(e.aheadStats().tracks == 3);  // released: it goes ahead again (tests: no quiet)
        return out;
    };
    const std::vector<float> live = renderWith(-1, false), ahead = renderWith(3000, true), late = renderWith(3000, false);
    CHECK(firstDiff(live, ahead) == SIZE_MAX);  // on time, with the live bits
    CHECK(firstDiff(live, late) != SIZE_MAX);   // without the intent it lands at the ring's end
}

// The C call (API 50): any layer id, the three intents, nothing for a null engine, layer or unknown intent.
TEST(play_ahead_intent_c_api) {
    CHECK_EQ(caw_engine_play_ahead_intent(nullptr, "t", CAW_AHEAD_HOLD), 0);
    CawEngine* e = caw_engine_create(48000);
    CHECK(e != nullptr);
    if (!e) return;
    char* r = caw_engine_set_project(
        e, R"({"caw_project":1,"bpm":120,"layers":[{"id":"t","instrument":{"id":"org.caw.test.osc","params":{"level":0.5}}}]})");
    CHECK(r && std::string(r).find("\"ok\":true") != std::string::npos);
    caw_free(r);
    CHECK_EQ(caw_engine_play_ahead_intent(e, "t", CAW_AHEAD_HOLD), 1);
    CHECK_EQ(caw_engine_play_ahead_intent(e, "t", CAW_AHEAD_EDIT), 1);
    CHECK_EQ(caw_engine_play_ahead_intent(e, "t", CAW_AHEAD_RELEASE), 1);
    CHECK_EQ(caw_engine_play_ahead_intent(e, "t", CAW_AHEAD_RELEASE), 1);  // one too many: nothing held, still a touch
    CHECK_EQ(caw_engine_play_ahead_intent(e, "x", CAW_AHEAD_HOLD), 1);  // kept for when a layer "x" gets a slot
    CHECK_EQ(caw_engine_play_ahead_intent(e, nullptr, CAW_AHEAD_HOLD), 0);
    CHECK_EQ(caw_engine_play_ahead_intent(e, "t", 3), 0);
    caw_engine_destroy(e);
}

// (i) A preview (an on-screen key or pad) aimed at an ahead track brings it back fast, as a device note does: the
// ring fades out over 5 ms and the note plays from the next callback, not a ring's depth later.
TEST(play_ahead_preview_brings_the_track_back_fast) {
    AheadScope scope(30000);
    Engine e(48000);
    CHECK(ok(e.setProject(heavyProject())));
    e.play();
    std::vector<float> l(1000), r(1000);
    for (int i = 0; i < 30; ++i) e.process(l.data(), r.data(), 1000);
    CHECK_EQ(e.aheadStats().tracks, 3);
    CHECK_EQ(e.noteOn("pad", 7, 64, 0.8), 1);
    for (int i = 0; i < 2; ++i) e.process(l.data(), r.data(), 1000);
    CHECK_EQ(e.aheadStats().tracks, 2);  // the pad is live after 2 callbacks, though its ring was full (300 ms)
    CHECK_EQ(e.noteOff(7), 1);
}

// (j) A hold made before the project has the layer (the app's holds sent to a new engine, a track with no instrument
// yet) applies once a project update gives the layer a slot: the track never goes ahead while held.
TEST(play_ahead_intent_held_before_the_layer_exists) {
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Hold));
    CHECK(ok(e.setProject(heavyProject())));
    e.play();
    std::vector<float> l(1000), r(1000);
    for (int i = 0; i < 40; ++i) {
        e.process(l.data(), r.data(), 1000);
        if (i >= 2) CHECK_EQ(e.aheadStats().tracks, 2);  // drums and sig; the pad stays live
    }
    CHECK(ok(e.setProject(heavyProject())));  // a project update keeps it held
    for (int i = 0; i < 10; ++i) e.process(l.data(), r.data(), 1000);
    CHECK_EQ(e.aheadStats().tracks, 2);
    CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Release));
    for (int i = 0; i < 3; ++i) e.process(l.data(), r.data(), 1000);
    CHECK_EQ(e.aheadStats().tracks, 3);
}

// (k) Stop while tracks are ahead: the live ones stop at once and ring on; an ahead one fades its ring out (its
// producer ran past the stop, so it cannot hand back the state there) and comes back with its tail (owner, 2026-12-04).
// Without the thread (tests) its producer is at the playhead: it hands back the stop's own state, with no fade. The bits
// are the live render's up to the stop, and the stopped tail stays close to the live one, with no dip.
TEST(play_ahead_stop_plays_the_rings_under_the_fade) {
    const ProjectSpec p = heavyProject();
    auto renderWith = [&](int extra) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(256), r(256);
        for (int i = 0; i < 400; ++i) {
            if (i == 150) {
                if (extra >= 0) CHECK_EQ(e.aheadStats().tracks, 3);
                e.stop();
            }
            e.process(l.data(), r.data(), 256);
            out.insert(out.end(), l.begin(), l.end());
            out.insert(out.end(), r.begin(), r.end());
        }
        if (extra >= 0) CHECK_EQ(e.aheadStats().tracks, 0);  // stopped: every track is back
        return out;
    };
    const std::vector<float> live = renderWith(-1), ahead = renderWith(3000);
    // Up to the stop (interleaved here): the live bits. Then the ahead rings' fade out and their tails' fade in (5 ms each).
    const size_t stopAt = 150 * 256 * 2;
    const size_t fadeEnd = (150 * 256 + 480) * 2;
    const size_t d = firstDiff(live, ahead);
    if (d < stopAt) std::printf("     first differing sample %zu (stop at %zu)\n", d, stopAt);
    CHECK(d >= stopAt);
    // The stopped tail (its notes released, its effects ringing from where the producer had got to, up to a ring
    // ahead, so not the live bits: docs/engine.md): within 3 dB of the live one over its first 0.5 s (+1.9 dB here,
    // a note the ring had already started), and never a dip to silence after the fade.
    auto rms = [](const std::vector<float>& v, size_t from, size_t n) {
        double e = 0;
        for (size_t i = from; i < from + n; ++i) e += static_cast<double>(v[i]) * v[i];
        return std::sqrt(e / static_cast<double>(n));
    };
    const size_t half = 48000;  // 0.5 s of stereo frames, interleaved
    const double liveTail = rms(live, fadeEnd, half), aheadTail = rms(ahead, fadeEnd, half);
    std::printf("     stopped tail rms: live %.5f ahead %.5f\n", liveTail, aheadTail);
    CHECK(liveTail > 0.001);
    CHECK(std::fabs(20 * std::log10(aheadTail / liveTail)) < 3.0);
    for (size_t at = fadeEnd; at + 960 <= fadeEnd + half; at += 960) CHECK(rms(ahead, at, 960) > 0.2 * rms(live, at, 960));
}

namespace {

// The ahead thread for real: callbacks paced near real time until a track goes ahead (3 s untouched, then its lead).
struct ThreadedRun {
    Engine& e;
    int block;
    std::vector<float> out, l, r;
    ThreadedRun(Engine& engine, int b) : e(engine), block(b), l(static_cast<size_t>(b)), r(static_cast<size_t>(b)) {}
    void calls(int n) {
        for (int i = 0; i < n; ++i) {
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            paceAhead(pace(block));
        }
    }
    // Calls until `done` holds, at most `most` (a busy machine starves the ahead thread for a while: the waits are
    // bounded, the checks after them unchanged).
    // Each callback it waits past the test's own count is allowed only while the ahead thread is starved (fewer turns
    // of its loop than callbacks: it turns about every millisecond, two or more a callback here).
    template <typename Done>
    bool until(Done done, int most) {
        const uint64_t loops = Engine::aheadThreadLoopsForTest();
        int waited = 0;
        for (; waited < most && !done(); ++waited) calls(1);
        const uint64_t turns = Engine::aheadThreadLoopsForTest() - loops;
        if (waited > 0) std::printf("     waited %d more callbacks (the ahead threads turned %llu times)\n", waited,
                                    static_cast<unsigned long long>(turns));
        CHECK(waited == 0 || turns < static_cast<uint64_t>(waited));
        return done();
    }
    bool untilAhead(int most) {
        for (int i = 0; i < most; ++i) {
            calls(1);
            if (e.aheadStats().tracks > 0) {
                calls(20);  // the lead handed to the thread, its ring filling
                return e.aheadStats().tracks > 0;
            }
        }
        return false;
    }
    float peakFrom(size_t from) const {
        float p = 0;
        for (size_t i = from; i < out.size(); ++i) p = std::max(p, std::fabs(out[i]));
        return p;
    }
};

}  // namespace

// A drop with the producer stuck (it never lets go meanwhile): the ring fades out over 5 ms and stays silent, never
// cut while heard (tries count only once nothing of it is heard), and the seek lands within a few callbacks once the
// producer lets go.
TEST(play_ahead_thread_drop_never_cuts_a_ring_heard) {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(dcProject())));
    CHECK(e.play());
    ThreadedRun run(e, 256);
    CHECK(run.untilAhead(48000 * 5 / 256));
    e.stickPlayAheadForTest(true);
    const size_t from = run.out.size();
    CHECK(e.play(4));  // a seek: it waits for the producer
    run.calls(60);     // past the 32 tries
    CHECK_EQ(e.aheadStats().tracks, 1);  // still waiting for the producer
    float step = 0;
    for (size_t i = from + 1; i < run.out.size(); ++i) step = std::max(step, std::fabs(run.out[i] - run.out[i - 1]));
    std::printf("     largest step while the producer is stuck: %g, last sample %g\n", step, run.out.back());
    CHECK(step < 0.01f);  // the 5 ms fade's steps are 0.0015 at this level
    CHECK(std::fabs(run.out.back()) < 1e-6f);  // faded out
    e.stickPlayAheadForTest(false);
    int landed = -1;
    for (int i = 0; i < 40 && landed < 0; ++i) {
        run.calls(1);
        if (e.aheadStats().tracks == 0) landed = i + 1;
    }
    std::printf("     the seek landed %d callbacks after the producer could let go\n", landed);
    CHECK(landed > 0 && landed <= 34);
    CHECK(e.meters().playing);
}

// Audio review, 2026-12-04: a Stop with a track ahead fades only that track's ring (5 ms) and brings its tail in after
// it; the master and the live tracks stay at full level. Two free-running tones (they ring on after a Stop): l0 held
// live, l1 ahead on the thread. Before, the whole song faded out over 3 ms and the tails back in: a 6 ms dip to silence.
TEST(play_ahead_thread_stop_fades_only_the_ahead_rings) {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(e.playAheadIntent("l0", Engine::AheadIntent::Hold));
    CHECK(ok(e.setProject(project({dc(0.25), dc(0.2)}))));
    CHECK(e.play());
    ThreadedRun run(e, 256);
    CHECK(run.untilAhead(48000 * 5 / 256));
    CHECK_EQ(e.aheadStats().tracks, 1);  // l1
    const float level = run.out.back();
    const float live = static_cast<float>(0.25 * std::cos(3.14159265358979323846 / 4.0));
    const size_t from = run.out.size();
    CHECK(e.stop());
    run.calls(20);
    CHECK_EQ(e.aheadStats().tracks, 0);  // back, with its tail
    float least = 1;
    for (size_t i = from; i < run.out.size(); ++i) least = std::min(least, run.out[i]);
    std::printf("     before the stop %g; after it the least %g (the live track alone %g), last %g\n", level, least,
                live, run.out.back());
    CHECK(least >= live * 0.999f);  // the live track never dips
    CHECK(maxStep(run.out, from - 1, run.out.size()) <= (level - live) / 240.0f * 1.1f);  // the ring's 5 ms fades
    CHECK_NEAR(run.out.back(), level, 1e-4);  // both ring on at full level
}

// A scheduled start (API 56) while playing stops as a Stop does, in the callback that takes it: the ahead track's ring
// fades over its own 5 ms and comes back with its tail while the live track never dips (before, it took the drop-all
// route of a seek: the song played on, unstopped, for the callbacks the drop waited). Then it starts at its time.
TEST(play_ahead_thread_scheduled_start_while_playing_stops_as_a_stop) {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(e.playAheadIntent("l0", Engine::AheadIntent::Hold));
    CHECK(ok(e.setProject(project({dc(0.25), dc(0.2)}))));
    CHECK(e.play());
    ThreadedRun run(e, 256);
    CHECK(run.untilAhead(48000 * 5 / 256));
    CHECK_EQ(e.aheadStats().tracks, 1);  // l1
    const float level = run.out.back();
    const float live = static_cast<float>(0.25 * std::cos(3.14159265358979323846 / 4.0));
    const size_t from = run.out.size();
    CHECK(e.playAtTime(0, Engine::midiClockNs() + 2'000'000'000));
    run.calls(1);
    CHECK(!e.meters().playing);  // stopped in the callback that took it
    run.calls(20);
    CHECK_EQ(e.aheadStats().tracks, 0);  // back, with its tail
    float least = 1;
    for (size_t i = from; i < run.out.size(); ++i) least = std::min(least, run.out[i]);
    CHECK(least >= live * 0.999f);
    CHECK(maxStep(run.out, from - 1, run.out.size()) <= (level - live) / 240.0f * 1.1f);
    CHECK_NEAR(run.out.back(), level, 1e-4);
    CHECK(!e.meters().playing);  // waiting for its time
    CHECK_EQ(e.playAtTimeLate(), int64_t{0});
}

// Play during a stop's tail (a pause and a quick resume): the tracks go ahead again at once. The stop's tail kept
// every track previewing, and so live, for up to 30 s while the song sounded (previewing_).
TEST(play_ahead_thread_quick_resume_goes_ahead) {
    // A busy machine (the CI's shards side by side) can starve the ahead thread past its 70 % busy gate, and no track
    // goes ahead meanwhile: the scenario runs again on a fresh engine, twice at most (one retry); the second must pass whole.
    for (int attempt = 1; attempt <= 2; ++attempt) {
    const int failuresBefore = cawtest::failureCount();
    {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(dcProject())));
    CHECK(e.play());
    ThreadedRun run(e, 256);
    CHECK(run.untilAhead(48000 * 5 / 256));
    CHECK(e.stop());
    run.calls(6);  // the stop's fade (10 ms) and its tail
    CHECK(e.play());
    int ahead = -1;
    for (int i = 0; i < 100 && ahead < 0; ++i) {
        run.calls(1);
        if (e.aheadStats().tracks > 0) ahead = i + 1;
    }
    std::printf("     ahead again %d callbacks after the resume (attempt %d)\n", ahead, attempt);
    if (!(ahead > 0 && ahead <= 10) && attempt < 2) continue;
    CHECK(ahead > 0 && ahead <= 10);
    }
    if (cawtest::failureCount() == failuresBefore) break;
    }
}

// The 1.1.3-alpha.9 hang: Stop while the ahead thread held a track, then Play. The stop's drop asked the ring to fade
// out over 5 ms, but only a playing callback consumes that fade, so stopped, the drop never finished and the next
// Play (and every command queued behind it: a seek, a project load) waited for it for good: the playhead never moved
// and nothing sounded. Play, a seek and a project change must land within a few callbacks whatever play-ahead holds.
TEST(play_ahead_thread_play_after_stop_starts) {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(dcProject())));
    CHECK(e.play());
    ThreadedRun run(e, 256);
    CHECK(run.untilAhead(48000 * 5 / 256));
    CHECK(e.stop());
    run.calls(40);  // the stop's fade and a few callbacks stopped
    CHECK(!e.meters().playing);
    run.until([&] { return e.aheadStats().tracks == 0; }, 400);
    CHECK_EQ(e.aheadStats().tracks, 0);  // every track back once stopped
    run.calls(200);  // the stopped tail rings out
    // Play again: the transport starts within a few callbacks, moves and sounds.
    CHECK(e.play());
    const size_t from = run.out.size();
    run.calls(8);
    run.until([&] { return e.meters().playing && e.meters().position > 0 && run.peakFrom(from) > 0.1f; }, 400);
    const Meters m = e.meters();
    CHECK(m.playing);
    CHECK(m.position > 0);
    CHECK(run.peakFrom(from) > 0.1f);
    // Stopped again with the track ahead, then a seek while stopped and Play from a step: both land.
    CHECK(run.untilAhead(48000 * 5 / 256));
    CHECK(e.stop());
    run.calls(40);
    CHECK(e.play(4));
    const size_t from2 = run.out.size();
    run.calls(8);
    run.until([&] { return e.meters().playing && run.peakFrom(from2) > 0.1f; }, 400);
    CHECK(e.meters().playing);
    CHECK(run.peakFrom(from2) > 0.1f);
}

// The owner's sequence: a project plays until tracks go ahead, Stop, another project opens and Play: it sounds and
// its playhead moves. And a project opened while tracks are ahead (still playing) takes over at once.
TEST(play_ahead_thread_project_switch_then_play) {
    AheadScope off(-1);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(heavyProject())));
    CHECK(e.play());
    ThreadedRun run(e, 256);
    CHECK(run.untilAhead(48000 * 5 / 256));
    CHECK(e.stop());
    run.calls(40);
    CHECK(ok(e.setProject(dcProject())));
    CHECK(e.play());
    size_t from = run.out.size();
    run.calls(12);
    CHECK(e.meters().playing);
    CHECK(e.meters().position > 0);
    CHECK(run.peakFrom(from) > 0.1f);
    // Switched while playing ahead: the new project's notes sound within a few callbacks.
    CHECK(run.untilAhead(48000 * 5 / 256));
    CHECK(ok(e.setProject(heavyProject())));
    CHECK(e.play());
    from = run.out.size();
    run.calls(40);
    CHECK(e.meters().playing);
    CHECK(run.peakFrom(from) > 0.01f);
    CHECK(ok(e.setProject(dcProject())));
    CHECK(e.stop());
    run.calls(40);
    CHECK(e.play());
    from = run.out.size();
    run.calls(12);
    CHECK(e.meters().playing);
    CHECK(run.peakFrom(from) > 0.1f);
}

// The app's sequence through the C API (engine_sync.dart, the transport): play-ahead on, a project with a folder and
// a send plays until its tracks go ahead, Stop, another project opens, Play: it sounds and its playhead moves; then
// Stop and Play at once (the tail still ringing), and a Play from a step while stopped.
TEST(play_ahead_c_api_app_sequence_plays_every_project) {
    AheadScope off(-1);
    CawEngine* e = caw_engine_create(48000);
    CHECK(e != nullptr);
    if (!e) return;
    caw_engine_set_play_ahead(e, 1);
    CHECK_EQ(caw_engine_play_ahead(e), 1);
    auto load = [&](const char* json) {
        char* r = caw_engine_set_project(e, json);
        CHECK(r && std::string(r).find("\"ok\":true") != std::string::npos);
        caw_free(r);
    };
    std::vector<float> l(256), r(256);
    float peak = 0;
    auto calls = [&](int n) {
        peak = 0;
        for (int i = 0; i < n; ++i) {
            caw_engine_process(e, l.data(), r.data(), 256);
            for (int k = 0; k < 256; ++k) peak = std::max({peak, std::fabs(l[static_cast<size_t>(k)]), std::fabs(r[static_cast<size_t>(k)])});
            paceAhead(pace(256));
        }
    };
    auto aheadTracks = [&] {
        CawAheadStats st{};
        caw_engine_play_ahead_stats(e, &st);
        return st.tracks;
    };
    auto untilAhead = [&] {
        for (int i = 0; i < 48000 * 5 / 256; ++i) {
            calls(1);
            if (aheadTracks() > 0) {
                calls(20);
                return true;
            }
        }
        return false;
    };
    auto playsFor = [&](int n) {
        // A busy machine (the CI's shards side by side) may starve the ahead thread for a while before it lets go:
        // the command lands once it does, within a second here (a hang never does).
        int waited = 0;
        const uint64_t loops = Engine::aheadThreadLoopsForTest();
        for (; waited < 48000 / 256; ++waited) {
            CawMeters mm{};
            caw_engine_meters(e, &mm);
            if (mm.playing == 1) break;
            calls(1);
        }
        // A few callbacks, unless the ahead thread was starved meanwhile (fewer turns of its loop than callbacks: it
        // turns about every millisecond, two or more a callback here).
        const uint64_t turns = Engine::aheadThreadLoopsForTest() - loops;
        if (waited > 4) std::printf("     the command took %d callbacks (the ahead threads turned %llu times)\n", waited,
                                    static_cast<unsigned long long>(turns));
        CHECK(waited <= 4 || turns < static_cast<uint64_t>(waited));
        CawMeters m0{};
        caw_engine_meters(e, &m0);
        calls(n);
        CawMeters m{};
        caw_engine_meters(e, &m);
        CHECK(m.playing == 1);
        CHECK(m.position != m0.position || m0.playing == 0);
        CHECK(peak > 0.05f);
    };
    // A: three tone tracks, one in a folder, one sending to a bus.
    load(R"({"caw_project":1,"bpm":120,"layers":[
        {"id":"a1","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"f","folder":true,"bus":true,"volume":0.8},
        {"id":"a2","parent":"f","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"fx","folder":true,"bus":true},
        {"id":"a3","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}},"sends":[{"to":"fx"}]}]})");
    CHECK_EQ(caw_engine_play(e), 1);
    CHECK(untilAhead());
    CHECK_EQ(caw_engine_stop(e), 1);
    calls(20);
    // B: opened stopped, then Play.
    load(R"({"caw_project":1,"bpm":97,"layers":[
        {"id":"b1","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.4}}},
        {"id":"g","folder":true,"bus":true},
        {"id":"b2","parent":"g","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.4}}}]})");
    CHECK_EQ(caw_engine_play(e), 1);
    calls(4);
    playsFor(8);
    // Stop and Play straight away, then Play from a step while stopped.
    CHECK(untilAhead());
    CHECK_EQ(caw_engine_stop(e), 1);
    calls(3);
    CHECK_EQ(caw_engine_play(e), 1);
    calls(4);
    playsFor(8);
    CHECK_EQ(caw_engine_stop(e), 1);
    calls(20);
    CHECK_EQ(caw_engine_play_at(e, 8), 1);
    calls(4);
    playsFor(8);
    // A again while B plays (a project change mid-play), then Stop and Play.
    load(R"({"caw_project":1,"bpm":120,"layers":[
        {"id":"a1","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}}]})");
    calls(4);
    playsFor(8);
    CHECK_EQ(caw_engine_stop(e), 1);
    calls(20);
    CHECK_EQ(caw_engine_play(e), 1);
    calls(4);
    playsFor(8);
    caw_engine_destroy(e);
}

// The owner's trigger (1.1.3-alpha.9): a project played until its tracks went ahead, another opened the way the app
// switches (AppState._switchTo: caw_engine_stop and at once caw_engine_set_project, no callback between), then Play.
// At the switch the ahead tracks are a lead (just handed over), on the thread, or fading out (a seek just before), and
// the new project has fewer or more slots (an ahead track's slot removed, or reused by another layer). Every time the
// new project plays: its playhead moves and it sounds within a few callbacks. A switch while still playing too.
TEST(play_ahead_c_api_project_switch_at_every_ahead_state) {
    AheadScope off(-1);
    const char* big = R"({"caw_project":1,"bpm":120,"layers":[
        {"id":"m1","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.2}}},
        {"id":"m2","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.2}}},
        {"id":"f","folder":true,"bus":true},
        {"id":"m3","parent":"f","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.2}}},
        {"id":"m4","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.2}},"sends":[{"to":"f"}]},
        {"id":"m5","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.2}}}]})";
    const char* small = R"({"caw_project":1,"bpm":90,"layers":[
        {"id":"s1","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.4}}}]})";
    const char* other = R"({"caw_project":1,"bpm":140,"layers":[
        {"id":"o1","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"g","folder":true,"bus":true},
        {"id":"o2","parent":"g","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"o3","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"o4","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"o5","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"o6","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}},
        {"id":"o7","instrument":{"id":"org.caw.test.osc","params":{"shape":4,"level":0.3}}}]})";
    enum At { Lead, Worker, Fading, Playing };
    // The phone's callbacks (1024 frames: longer than Stop's 10 ms fade) and the CI's; the new project's commands
    // at once or a few callbacks after the Stop (the app awaits a save and the project's build between them).
    for (int block : {1024, 256})
    for (int gap : {0, 3})
    for (int at : {Lead, Worker, Fading, Playing}) {
        for (const char* next : {small, other}) {
            CawEngine* e = caw_engine_create(48000);
            CHECK(e != nullptr);
            if (!e) return;
            caw_engine_set_play_ahead(e, 1);
            auto load = [&](const char* json) {
                char* r = caw_engine_set_project(e, json);
                CHECK(r && std::string(r).find("\"ok\":true") != std::string::npos);
                caw_free(r);
            };
            std::vector<float> l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
            float peak = 0;
            auto calls = [&](int n) {
                peak = 0;
                for (int i = 0; i < n; ++i) {
                    caw_engine_process(e, l.data(), r.data(), block);
                    for (int k = 0; k < block; ++k)
                        peak = std::max({peak, std::fabs(l[static_cast<size_t>(k)]), std::fabs(r[static_cast<size_t>(k)])});
                    paceAhead(pace(block));
                }
            };
            auto ahead = [&] {
                CawAheadStats st{};
                caw_engine_play_ahead_stats(e, &st);
                return st.tracks;
            };
            load(big);
            CHECK_EQ(caw_engine_play(e), 1);
            int waited = 0;
            while (ahead() == 0 && waited < 48000 * 5 / block) {
                calls(1);
                ++waited;
            }
            CHECK(ahead() > 0);
            if (at != Lead) calls(30 * 256 / block);  // the thread has them (more go ahead meanwhile)
            if (at == Fading) CHECK_EQ(caw_engine_play_at(e, 2), 1);  // a seek: the rings fade out
            if (at == Fading) calls(1);
            if (at != Playing) CHECK_EQ(caw_engine_stop(e), 1);
            calls(gap);
            load(next);
            if (at == Playing) {
                calls(6);
                CHECK_EQ(caw_engine_stop(e), 1);
                calls(1);
            }
            CHECK_EQ(caw_engine_play(e), 1);
            calls(std::max(2, 6 * 256 / block));
            // A busy machine (the CI's shards side by side) may starve the ahead thread for a while before it lets
            // go: the Play lands once it does, within a second here (a hang never does).
            auto untilPlaying = [&] {
                int waited = 0;
                const uint64_t loops = Engine::aheadThreadLoopsForTest();
                for (; waited < 48000 / block; ++waited) {
                    CawMeters mm{};
                    caw_engine_meters(e, &mm);
                    if (mm.playing == 1) break;
                    calls(1);
                }
                // A few callbacks, unless the ahead thread was starved meanwhile (fewer loop turns than callbacks).
                const uint64_t turns = Engine::aheadThreadLoopsForTest() - loops;
                if (waited > 4) std::printf("     the command took %d callbacks (the ahead threads turned %llu times)\n",
                                            waited, static_cast<unsigned long long>(turns));
                CHECK(waited <= 4 || turns < static_cast<uint64_t>(waited));
            };
            untilPlaying();
            CawMeters m0{}, m1{};
            caw_engine_meters(e, &m0);
            calls(std::max(3, 8 * 256 / block));
            caw_engine_meters(e, &m1);
            if (m1.playing != 1 || m1.position == m0.position || peak <= 0.03f)
                std::printf("     block %d gap %d, switch at %d to %s: playing %d, position %lld -> %lld, peak %g, %d ahead\n", block, gap, at,
                            next == small ? "fewer slots" : "more slots", m1.playing, static_cast<long long>(m0.position),
                            static_cast<long long>(m1.position), peak, ahead());
            CHECK(m1.playing == 1);
            CHECK(m1.position != m0.position);
            CHECK(peak > 0.03f);  // (the one-track project's tone: about 0.058 here, play-ahead or not)
            // And every later command flows: Stop, Play, a seek while playing, Stop and Play from a step.
            auto moves = [&] {
                untilPlaying();
                CawMeters a{}, b{};
                caw_engine_meters(e, &a);
                calls(std::max(3, 8 * 256 / block));
                caw_engine_meters(e, &b);
                return b.playing == 1 && b.position != a.position && peak > 0.03f;
            };
            CHECK_EQ(caw_engine_stop(e), 1);
            calls(std::max(3, 12 * 256 / block));
            CawMeters stopped{};
            caw_engine_meters(e, &stopped);
            CHECK(stopped.playing == 0);
            CHECK_EQ(caw_engine_play(e), 1);
            calls(2);
            CHECK(moves());
            CHECK_EQ(caw_engine_play_at(e, 6), 1);
            calls(2);
            CHECK(moves());
            CHECK_EQ(caw_engine_stop(e), 1);
            calls(2);
            CHECK_EQ(caw_engine_play_at(e, 3), 1);
            calls(2);
            CHECK(moves());
            caw_engine_destroy(e);
        }
    }
}

// An underrun holding the track (its producer stalled: the ring faded out and the track waits silent for the thread
// to let go) when the app switches project: Stop, the new project a few callbacks later, then Play, Stop, Play and a
// seek all land. And the same with the producer stalled for good: the stopped drop still asks it to let go, which the
// thread does whatever it was doing (it reads the drain flag before its stall).
TEST(play_ahead_thread_project_switch_while_underrun_holds_the_track) {
    for (bool keepStalled : {false, true}) {
        AheadScope off(-1);
        Engine e(48000);
        e.setMasterBypass(true);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(heavyProject())));
        CHECK(e.play());
        ThreadedRun run(e, 1024);
        CHECK(run.untilAhead(48000 * 5 / 1024));
        const uint64_t before = e.aheadStats().underruns;
        e.stallPlayAheadForTest(true);
        for (int i = 0; i < 40 && e.aheadStats().underruns == before; ++i) run.calls(1);
        CHECK(e.aheadStats().underruns > before);
        CHECK(e.stop());
        run.calls(3);
        CHECK(ok(e.setProject(dcProject())));
        if (!keepStalled) e.stallPlayAheadForTest(false);
        // The thread lets go at its next look, and it may sleep up to 5 ms between looks (play_ahead.cpp); these
        // callbacks are 0.5 ms apart, so allow 100 ms (a phone's 1024-frame callback alone is 21 ms).
        for (int i = 0; i < 200 && e.aheadStats().tracks != 0; ++i) run.calls(1);
        CHECK_EQ(e.aheadStats().tracks, 0);
        auto sounds = [&] {
            const size_t from = run.out.size();
            const int64_t at = e.meters().position;
            run.calls(4);
            return e.meters().playing && e.meters().position != at && run.peakFrom(from) > 0.1f;
        };
        CHECK(e.play());
        run.calls(1);
        CHECK(sounds());
        CHECK(e.stop());
        run.calls(4);
        CHECK(!e.meters().playing);
        CHECK(e.play());
        run.calls(1);
        CHECK(sounds());
        CHECK(e.play(4));
        run.calls(1);
        CHECK(sounds());
        e.stallPlayAheadForTest(false);
    }
}

// The app's pause (AppState.togglePlay): caw_engine_stop, then Play resumes with caw_engine_play_at at the step heard.
// With tracks ahead: pause mid-ring and resume once stopped, resume during the stop's fade, pause then seek (play from
// another step), and pause/resume over and over: each resume plays at once, and the transport keeps working after.
TEST(play_ahead_c_api_pause_and_resume) {
    AheadScope off(-1);
    for (int block : {1024, 256}) {
        CawEngine* e = caw_engine_create(48000);
        CHECK(e != nullptr);
        if (!e) return;
        caw_engine_set_play_ahead(e, 1);
        // Held notes (a stop releases them, so the stopped tail ends and tracks can go ahead again).
        char* res = caw_engine_set_project(e, R"({"caw_project":1,"bpm":120,
            "modules":[{"id":"hold","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"}],"layers":[
            {"id":"p1","pattern":"hold","instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":4,"level":0.3}}},
            {"id":"f","folder":true,"bus":true},
            {"id":"p2","parent":"f","pattern":"hold","instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":4,"level":0.3}}},
            {"id":"p3","pattern":"hold","instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":4,"level":0.3}}}]})");
        CHECK(res && std::string(res).find("\"ok\":true") != std::string::npos);
        caw_free(res);
        std::vector<float> l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
        float peak = 0;
        auto calls = [&](int n) {
            peak = 0;
            for (int i = 0; i < n; ++i) {
                caw_engine_process(e, l.data(), r.data(), block);
                for (int k = 0; k < block; ++k)
                    peak = std::max({peak, std::fabs(l[static_cast<size_t>(k)]), std::fabs(r[static_cast<size_t>(k)])});
                paceAhead(pace(block));
            }
        };
        auto ahead = [&] {
            CawAheadStats st{};
            caw_engine_play_ahead_stats(e, &st);
            return st.tracks;
        };
        auto untilAhead = [&] {
            for (int i = 0; i < 48000 * 5 / block && ahead() == 0; ++i) calls(1);
            calls(std::max(2, 20 * 256 / block));
            return ahead() > 0;
        };
        // Ahead again from a clean stop (a quick resume goes ahead too: play_ahead_thread_quick_resume_goes_ahead).
        auto aheadAgain = [&] {
            CHECK_EQ(caw_engine_stop(e), 1);
            calls(48000 / 2 / block);
            CHECK_EQ(caw_engine_play(e), 1);
            const bool ok = untilAhead();
            if (!ok) {
                CawAheadStats st{};
                caw_engine_play_ahead_stats(e, &st);
                std::printf("     block %d: not ahead again (%llu underruns, %llu drops)\n", block,
                            static_cast<unsigned long long>(st.underruns), static_cast<unsigned long long>(st.drops));
            }
            return ok;
        };
        auto resumes = [&](const char* what) {
            CawMeters a{}, b{};
            calls(2);
            caw_engine_meters(e, &a);
            calls(std::max(3, 8 * 256 / block));
            caw_engine_meters(e, &b);
            const bool ok = b.playing == 1 && b.position != a.position && peak > 0.03f;
            if (!ok)
                std::printf("     block %d, %s: playing %d, position %lld -> %lld, peak %g, %d ahead\n", block, what, b.playing,
                            static_cast<long long>(a.position), static_cast<long long>(b.position), peak, ahead());
            return ok;
        };
        CHECK_EQ(caw_engine_play(e), 1);
        // Paused mid-ring, resumed once stopped.
        CHECK(untilAhead());
        CHECK_EQ(caw_engine_stop(e), 1);
        calls(std::max(3, 12 * 256 / block));
        CHECK_EQ(caw_engine_play_at(e, 5.5), 1);
        CHECK(resumes("pause, resume once stopped"));
        // Resumed during the stop's fade (no callback between).
        CHECK(aheadAgain());
        CHECK_EQ(caw_engine_stop(e), 1);
        CHECK_EQ(caw_engine_play_at(e, 7), 1);
        CHECK(resumes("resume during the stop's fade"));
        // Resumed one callback in (the fade under way or just ended).
        CHECK(aheadAgain());
        CHECK_EQ(caw_engine_stop(e), 1);
        calls(1);
        CHECK_EQ(caw_engine_play_at(e, 7), 1);
        CHECK(resumes("resume a callback after the pause"));
        // Paused, then a seek while paused (the next play starts elsewhere).
        CHECK(aheadAgain());
        CHECK_EQ(caw_engine_stop(e), 1);
        calls(4);
        CHECK_EQ(caw_engine_play_at(e, 12), 1);
        CHECK(resumes("pause then seek"));
        // Over and over, from tracks ahead.
        CHECK(aheadAgain());
        for (int k = 0; k < 6; ++k) {
            calls(k % 2 == 0 ? 3 : 40);
            CHECK_EQ(caw_engine_stop(e), 1);
            calls(k % 3);
            CHECK_EQ(caw_engine_play_at(e, k), 1);
            CHECK(resumes("pause and resume, over and over"));
        }
        CHECK(aheadAgain());  // still goes ahead after it all
        caw_engine_destroy(e);
    }
}

// Play-ahead's fast way back (engine_ahead.cpp, aheadRanAhead): what the producer rendered past the playhead is never
// rendered a second time through the same instruments and effects (heard as a "small room": every echo and tail doubled).
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "engine.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"
#include "engine_test_harness.h"

using namespace caw;

namespace {

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

struct AheadScope {
    int was;
    explicit AheadScope(int extra) : was(Engine::playAheadForTest()) { Engine::setPlayAheadForTest(extra); }
    ~AheadScope() { Engine::setPlayAheadForTest(was); }
};

// A track sending (pre-fader) to a folder bus with a plain echo: one repeat 300 ms later, no feedback, all wet.
ProjectSpec echoSong(const std::string& pattern) {
    ProjectSpec p = cawtest::testSignalProject({}, 120, 2);
    p.modules.push_back({"notes", pattern});
    LayerSpec fx;
    fx.id = fx.name = "fx";
    fx.folder = true;
    fx.busEnabled = true;
    ComponentSpec echo;
    echo.id = "org.caw.delay.pingpong";
    echo.params = {{"sync", 0.0}, {"time", 300.0}, {"feedback", 0.0}, {"mix", 1.0}};
    fx.components = {echo};
    p.layers.push_back(fx);
    LayerSpec t = cawtest::testSignalNotesLayer("t", cawtest::Shape::Sine, "notes", {{"level", 0.5}, {"freq", 1000.0}});
    t.sends = {SendSpec{"fx", 1.0, true}};
    p.layers.push_back(t);
    return p;
}

// The mix over `calls` callbacks of `frames`; the track's fader moves before callback `at` (a member feeding another:
// the group comes back the fast way).
std::vector<float> render(const ProjectSpec& p, int extra, int calls, int frames, int at, int* aheadBefore = nullptr) {
    AheadScope scope(extra);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> out, l(static_cast<size_t>(frames)), r(static_cast<size_t>(frames));
    for (int k = 0; k < calls; ++k) {
        if (k == at) {
            if (aheadBefore) *aheadBefore = e.aheadStats().tracks;
            e.setLayerMix("t", 0.7, 0.0, false, false);
        }
        e.process(l.data(), r.data(), frames);
        out.insert(out.end(), l.begin(), l.end());
    }
    return out;
}

// Where the signal rises over `threshold` after at least 200 frames under it.
std::vector<size_t> onsets(const std::vector<float>& x, float threshold) {
    std::vector<size_t> at;
    size_t quiet = 200;
    for (size_t i = 0; i < x.size(); ++i) {
        if (std::fabs(x[i]) > threshold) {
            if (quiet >= 200) at.push_back(i);
            quiet = 0;
        } else {
            ++quiet;
        }
    }
    return at;
}

}  // namespace

// A note the producer rendered (and fed to the echo on the folder bus) before a fast return, and that plays after it:
// heard once, with one echo, as live. Before the fix the echo held the note from its first pass and the live render
// fed it again, so it repeated a ring's depth early (and a reverb's tail doubled: a small room that slowly went away).
TEST(play_ahead_fast_return_never_repeats_an_echo) {
    const ProjectSpec p = echoSong("---\nkind: pattern\nlength: 32\n---\n8 C5 0.25 1\n");  // one hit, at 1 s
    int ahead = 0;
    const std::vector<float> live = render(p, -1, 300, 500, 93);
    const std::vector<float> rendered = render(p, 3000, 300, 500, 93, &ahead);  // the fader moves 30 ms before the hit
    CHECK_EQ(ahead, 2);
    const std::vector<size_t> a = onsets(live, 0.01f), b = onsets(rendered, 0.01f);
    std::printf("     live onsets:");
    for (size_t x : a) std::printf(" %zu", x);
    std::printf("\n     ahead onsets:");
    for (size_t x : b) std::printf(" %zu", x);
    std::printf("\n");
    CHECK_EQ(a.size(), size_t{2});  // the hit and its echo
    CHECK(a == b);
}

// A jump while playing (a drop: the playhead moves) after the producer rendered a note the playhead had not reached:
// the echo held that note, so after the jump it sounded a repeat of a note nobody heard (the owner's "echo" when
// starting a project on 1.1.3-alpha.18). Dropped tracks forget what they rendered ahead, as a fast return does: after
// the jump the note and its echo are heard once each, as live.
TEST(play_ahead_jump_never_plays_an_echo_of_a_note_not_heard) {
    const ProjectSpec p = echoSong("---\nkind: pattern\nlength: 32\n---\n8 C5 0.25 1\n");  // one hit, at 1 s
    auto run = [&](int extra) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(128), r(128);
        int ahead = 0;
        for (int k = 0; k < 1000; ++k) {
            if (k == 360) {  // 40 ms before the hit (a ring of 3000 frames holds it): back to the start
                ahead = e.aheadStats().tracks;
                CHECK(e.play(0));
            }
            e.process(l.data(), r.data(), 128);
            out.insert(out.end(), l.begin(), l.end());
        }
        if (extra >= 0) CHECK_EQ(ahead, 2);
        return out;
    };
    const std::vector<float> live = run(-1), rendered = run(3000);
    const std::vector<size_t> a = onsets(live, 0.01f), b = onsets(rendered, 0.01f);
    std::printf("     live onsets:");
    for (size_t x : a) std::printf(" %zu", x);
    std::printf("\n     ahead onsets:");
    for (size_t x : b) std::printf(" %zu", x);
    std::printf("\n");
    CHECK_EQ(a.size(), size_t{2});  // after the jump: the hit and its echo
    CHECK(a == b);
}

// With the real thread: Play right after a Stop, while the thread still holds the tracks (it had not let go yet:
// stalled here, a busy phone there). Nothing they had rendered ahead (the hit, 40 ms on) sounds after the new Play:
// the hit and its echo come once each, as live. A guard for the path the owner's echo on starting a project
// (1.1.3-alpha.18) may take; it passed before the drop's forgetting too (the Stop takes the tracks back first), so
// the unthreaded play_ahead_jump_never_plays_an_echo_of_a_note_not_heard is the one that failed.
TEST(play_ahead_play_after_a_stop_never_plays_an_echo_of_a_note_not_heard) {
    const ProjectSpec p = echoSong("---\nkind: pattern\nlength: 32\n---\n8 C5 0.25 1\n");  // one hit, at 1 s
    auto run = [&](bool threaded) {
        AheadScope off(-1);
        Engine e(48000);
        if (threaded) e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(128), r(128);
        int ahead = 0;
        for (int k = 0; k < 1100; ++k) {
            if (k == 360) {  // 40 ms before the hit, the rings past it
                ahead = e.aheadStats().tracks;
                if (threaded) e.stallPlayAheadForTest(true);
                e.stop();
            }
            if (k == 380) CHECK(e.play(0));
            if (k == 385 && threaded) e.stallPlayAheadForTest(false);
            e.process(l.data(), r.data(), 128);
            if (k >= 380) out.insert(out.end(), l.begin(), l.end());
            if (threaded) engine_test::paceAhead(std::chrono::microseconds(1333));
        }
        if (threaded) CHECK_EQ(ahead, 2);
        return out;
    };
    const std::vector<float> live = run(false), threaded = run(true);
    const std::vector<size_t> a = onsets(live, 0.01f), b = onsets(threaded, 0.01f);
    std::printf("     live onsets:");
    for (size_t x : a) std::printf(" %zu", x);
    std::printf("\n     threaded onsets:");
    for (size_t x : b) std::printf(" %zu", x);
    std::printf("\n");
    CHECK_EQ(a.size(), size_t{2});  // from the new Play: the hit and its echo
    CHECK_EQ(b.size(), a.size());
    for (size_t i = 0; i < std::min(a.size(), b.size()); ++i) CHECK(b[i] + 2048 >= a[i] && b[i] <= a[i] + 2048);
}

// A fast return whose producer was only a little ahead (as after an underrun: the thread was in the chunk the callback
// needed) waits that out in silence and comes back where its producer stopped, so a note it had started there goes on
// (its first frames lost in the fade) and the echo hears it once, on time.
TEST(play_ahead_short_fast_return_comes_back_where_its_producer_stopped) {
    const ProjectSpec p = echoSong("---\nkind: pattern\nlength: 32\n---\n8 C5 0.25 1\n");  // one hit, at 1 s
    int ahead = 0;
    const std::vector<float> live = render(p, -1, 600, 128, 373);
    // A ring 300 frames ahead: the fast return's 5 ms fade plays 240 of them and its producer stays about 100 ahead,
    // past the hit's start.
    const std::vector<float> rendered = render(p, 300, 600, 128, 373, &ahead);
    CHECK_EQ(ahead, 2);
    const std::vector<size_t> a = onsets(live, 0.01f), b = onsets(rendered, 0.01f);
    std::printf("     live onsets:");
    for (size_t x : a) std::printf(" %zu", x);
    std::printf("\n     ahead onsets:");
    for (size_t x : b) std::printf(" %zu", x);
    std::printf("\n");
    CHECK_EQ(a.size(), size_t{2});
    CHECK_EQ(b.size(), size_t{2});
    if (a.size() == 2 && b.size() == 2) {
        CHECK(b[0] >= a[0] && b[0] < a[0] + 480);  // the hit, faded back in
        CHECK_EQ(b[1], a[1]);                      // its echo, once and on time
    }
}

// A group with latency compensation (a folder whose first child has an effect with latency, so the second child's
// output is delayed to meet it) that comes back at its rings' end (a hold: no fast way) plays the live bits from there:
// the live compensation lines ran beside the producer's copies all along (each member's tail stays live), so nothing
// stale comes out of them.
TEST(play_ahead_group_with_latency_comes_back_with_the_live_bits) {
    ProjectSpec p = cawtest::testSignalProject({}, 120, 2);
    p.modules.push_back({"notes", "---\nkind: pattern\nlength: 16\n---\n0 C4 1 1\n3 E4 2 0.8\n8 G4 1 1\n11 C5 3 0.7\n"});
    LayerSpec f;
    f.id = f.name = "f";
    f.folder = true;
    f.busEnabled = true;
    p.layers.push_back(f);
    LayerSpec a = cawtest::testSignalNotesLayer("a", cawtest::Shape::Saw, "notes", {{"level", 0.3}});
    a.parentId = "f";
    ComponentSpec latent;
    latent.id = "org.caw.compressor";
    latent.params = {{"ratio", 1.0}, {"auto_makeup", 0.0}, {"makeup", 0.0}, {"threshold", 0.0}};
    a.components = {latent};
    p.layers.push_back(a);
    LayerSpec b = cawtest::testSignalNotesLayer("b", cawtest::Shape::Square, "notes", {{"level", 0.2}, {"freq", 300.0}});
    b.parentId = "f";
    p.layers.push_back(b);
    auto run = [&](int extra, int& most) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out(256);
        std::vector<float> all;
        float r[256];
        for (int k = 0; k < 900; ++k) {
            if (k == 200) e.playAheadIntent("b", Engine::AheadIntent::Hold);
            if (k == 260) e.playAheadIntent("b", Engine::AheadIntent::Release);
            e.process(out.data(), r, 256);
            all.insert(all.end(), out.begin(), out.end());
            most = std::max(most, e.aheadStats().tracks);
        }
        if (extra > 0) {
            std::printf("     hand-backs %llu, a's latency %lld frames\n", static_cast<unsigned long long>(e.aheadStats().handBacks),
                        static_cast<long long>(e.layerLatency("a")));
            CHECK(e.aheadStats().handBacks >= 3);
            CHECK(e.layerLatency("a") > 0);
        }
        return all;
    };
    int none = 0, most = 0;
    const std::vector<float> live = run(-1, none), ahead = run(3000, most);
    CHECK_EQ(most, 3);
    size_t first = SIZE_MAX;
    for (size_t i = 0; i < live.size() && first == SIZE_MAX; ++i)
        if (std::memcmp(&live[i], &ahead[i], sizeof(float)) != 0) first = i;
    if (first != SIZE_MAX) std::printf("     first differing frame %zu\n", first);
    CHECK(first == SIZE_MAX);
}

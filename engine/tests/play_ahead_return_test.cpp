// Play-ahead's fast way back (engine_ahead.cpp, aheadRanAhead): what the producer rendered past the playhead is never
// rendered a second time through the same instruments and effects (heard as a "small room": every echo and tail doubled).
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "engine.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"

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

// Swing tests: the swung positions for each grid and amount, snap and proportional off-grid notes, the song, track,
// pattern and clip settings, the project JSON, and live playback matching the export.
#include <cmath>
#include <string>
#include <vector>

#include "engine.h"
#include "json.h"
#include "pattern.h"
#include "project.h"
#include "render.h"
#include "swing.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;

namespace {

Swing swingOf(int amount, int grid, int offGrid = kSwingAuto) {
    Swing s;
    s.amount = amount;
    s.grid = grid;
    s.offGrid = offGrid;
    return s;
}

SwingSetting own(int amount, int grid, int offGrid = kSwingAuto) {
    SwingSetting s;
    s.mode = SwingSetting::Own;
    s.swing = swingOf(amount, grid, offGrid);
    return s;
}

SwingSetting off() {
    SwingSetting s;
    s.mode = SwingSetting::Off;
    return s;
}

// The frames where a DC test-signal track's notes start: each rise from silence.
std::vector<int64_t> onsets(const std::vector<float>& out) {
    std::vector<int64_t> at;
    for (size_t i = 0; i < out.size(); ++i)
        if (std::fabs(out[i]) > 1e-6f && (i == 0 || std::fabs(out[i - 1]) <= 1e-6f)) at.push_back(static_cast<int64_t>(i));
    return at;
}

// 120 BPM at 48 kHz: a step (16th) is 6000 frames. Four half-step notes on the 16ths of one beat, one bar looped.
ProjectSpec fourSixteenths(const std::string& source = "---\nkind: pattern\nlength: 16\n---\n0 A4 1/2\n1 A4 1/2\n2 A4 1/2\n3 A4 1/2\n") {
    ProjectSpec p = cawtest::testSignalProject({cawtest::testSignalNotesLayer("t", cawtest::Shape::Dc, "beat", {{"level", 0.5}})},
                                               120, 1);
    p.modules.push_back({"beat", source});
    return p;
}

std::vector<int64_t> play(const ProjectSpec& p, int64_t frames = 24000) {
    Engine e(48000);
    e.setMasterBypass(true);
    const std::string result = e.setProject(p);
    CHECK(result.find("\"ok\":true") != std::string::npos);
    e.play();
    std::vector<float> out(static_cast<size_t>(frames)), right(static_cast<size_t>(frames));
    for (int64_t i = 0; i < frames; i += 64) {
        const int n = static_cast<int>(std::min<int64_t>(64, frames - i));
        e.process(out.data() + i, right.data() + i, n);
    }
    return onsets(out);
}

}  // namespace

TEST(swing_moves_the_off_beat_by_grid_and_amount) {
    // 0 % is straight; 100 % puts the off-beat two thirds into its pair (a triplet feel).
    CHECK_EQ(swingStep(1.0, swingOf(0, 16), 0), 1.0);
    CHECK_NEAR(swingStep(1.0, swingOf(100, 16), 0), 4.0 / 3.0, 1e-12);
    CHECK_NEAR(swingStep(1.0, swingOf(50, 16), 0), 2.0 * 350 / 600, 1e-12);
    CHECK_NEAR(swingStep(2.0, swingOf(100, 8), 0), 8.0 / 3.0, 1e-12);
    CHECK_NEAR(swingStep(2.0, swingOf(25, 8), 0), 4.0 * 325 / 600, 1e-12);
    // On-beats stay; later pairs move the same way.
    CHECK_EQ(swingStep(0.0, swingOf(100, 8), 0), 0.0);
    CHECK_EQ(swingStep(4.0, swingOf(100, 8), 0), 4.0);
    CHECK_NEAR(swingStep(6.0, swingOf(100, 8), 0), 4.0 + 8.0 / 3.0, 1e-12);
    // Positions between follow in proportion: halfway to the off-beat lands halfway to the swung off-beat.
    CHECK_NEAR(swingStep(0.5, swingOf(100, 16), 0), 2.0 / 3.0, 1e-12);
    CHECK_NEAR(swingStep(1.5, swingOf(100, 16), 0), 4.0 / 3.0 + 1.0 / 3.0, 1e-12);
    // A pair the pattern's end cuts stays straight.
    CHECK_EQ(swingStep(5.0, swingOf(100, 8), 6.0), 5.0);
    CHECK_NEAR(swingStep(1.0, swingOf(100, 8), 6.0), 4.0 / 3.0, 1e-12);
    // The inverse gives the straight position back.
    for (double x : {0.25, 1.0, 1.7, 2.0, 3.0, 5.5})
        for (int grid : {8, 16}) CHECK_NEAR(unswingStep(swingStep(x, swingOf(70, grid), 0), swingOf(70, grid)), x, 1e-12);
}

TEST(swing_snaps_odd_sixteenths_onto_the_triplet_grid_under_eighth_swing) {
    PatternResult r = parsePattern("---\nkind: pattern\nlength: 8\n---\n0 C3 1\n1 C3 1\n3 E3 1\n4 C3 1\n6 G3 1\n7 G3 1\n");
    CHECK(r.pattern != nullptr);
    // Auto: snap for 1/8 swing at 50 % and over.
    CHECK(swingOf(50, 8).snaps());
    CHECK(!swingOf(49, 8).snaps());
    CHECK(!swingOf(100, 16).snaps());
    CHECK(swingOf(10, 8, kSwingSnap).snaps());
    CHECK(!swingOf(100, 8, kSwingProportional).snaps());
    auto swung = swingPattern(*r.pattern, swingOf(100, 8), 8);
    CHECK(swung != nullptr);
    std::vector<double> at;
    for (const PatternNote& n : swung->notes) at.push_back(n.at);
    CHECK_EQ(at.size(), size_t{6});
    // Step 1: the middle triplet. Step 3 (E3, no E3 on the off-beat): the swung off-beat. Step 6: the off-beat.
    // Step 7 (G3, a G3 on the off-beat): in proportion.
    CHECK_NEAR(at[0], 0.0, 1e-12);
    CHECK_NEAR(at[1], 4.0 / 3.0, 1e-12);
    CHECK_NEAR(at[2], 8.0 / 3.0, 1e-12);
    CHECK_NEAR(at[3], 4.0, 1e-12);
    CHECK_NEAR(at[4], 4.0 + 8.0 / 3.0, 1e-12);
    CHECK_NEAR(at[5], 4.0 + 8.0 / 3.0 + 2.0 / 3.0, 1e-12);
    // A snapped note keeps its proportional length; nothing is longer than its pair.
    CHECK_NEAR(swung->notes[2].len, swingStep(4.0, swingOf(100, 8), 8) - swingStep(3.0, swingOf(100, 8), 8), 1e-12);
    // Events are rebuilt in order.
    for (size_t k = 1; k < swung->events.size(); ++k) CHECK(swung->events[k - 1].step <= swung->events[k].step);
    // Proportional: step 3 lands at 8/3 + 2/3.
    auto prop = swingPattern(*r.pattern, swingOf(100, 8, kSwingProportional), 8);
    CHECK_NEAR(prop->notes[2].at, 8.0 / 3.0 + 2.0 / 3.0, 1e-12);
    // Straight: nothing to build.
    CHECK(swingPattern(*r.pattern, swingOf(0, 8), 8) == nullptr);
}

TEST(swing_keeps_a_slide_joined_to_the_note_it_slides_into) {
    PatternResult r = parsePattern("---\nkind: pattern\nlength: 4\n---\n0 C3 1 1 slide\n1 E3 1\n");
    CHECK(r.pattern != nullptr);
    auto swung = swingPattern(*r.pattern, swingOf(100, 8), 4);
    CHECK_EQ(swung->notes[0].slideTo, 1);
    CHECK_EQ(swung->notes[1].slideFrom, 0);
    CHECK_NEAR(swung->notes[0].at + swung->notes[0].len, swung->notes[1].at, 1e-12);
}

TEST(swing_plays_the_song_setting_on_every_pattern_at_exact_frames) {
    ProjectSpec p = fourSixteenths();
    // Swing off (the default): the 16ths on frames 0, 6000, 12000, 18000.
    CHECK(play(p) == (std::vector<int64_t>{0, 6000, 12000, 18000}));
    // 1/16 at 100 %: every second 16th two thirds into its pair (8000 = 4/3 of a step).
    p.swing = own(100, 16);
    CHECK(play(p) == (std::vector<int64_t>{0, 8000, 12000, 20000}));
    // 1/16 at 50 %: 7/6 of a step.
    p.swing = own(50, 16);
    CHECK(play(p) == (std::vector<int64_t>{0, 7000, 12000, 19000}));
    // 1/8 at 100 % (snap): the off 8th at 8/3; the 16th before it on the middle triplet; the last in proportion.
    p.swing = own(100, 8);
    CHECK(play(p) == (std::vector<int64_t>{0, 8000, 16000, 20000}));
    // 1/8 at 30 % (proportional): the off 8th at 4 * 330/600 steps = 13200 frames.
    p.swing = own(30, 8);
    CHECK(play(p) == (std::vector<int64_t>{0, 6600, 13200, 18600}));
}

TEST(swing_a_track_pattern_or_clip_setting_overrides_the_song) {
    ProjectSpec p = fourSixteenths();
    p.swing = own(100, 16);
    // The track straight ("off", a hi-hat): the song's swing doesn't reach it.
    p.layers[0].swing = off();
    CHECK(play(p) == (std::vector<int64_t>{0, 6000, 12000, 18000}));
    // The track's own swing.
    p.layers[0].swing = own(50, 16);
    CHECK(play(p) == (std::vector<int64_t>{0, 7000, 12000, 19000}));
    // The pattern's own beats the track's.
    p.modules[0].swing = own(100, 16);
    CHECK(play(p) == (std::vector<int64_t>{0, 8000, 12000, 20000}));
    // A clip's own beats the pattern's.
    p.layers[0].pattern.clear();
    ClipSpec clip{"c", "beat", 0, 16, 0, true};
    clip.swing = off();
    p.layers[0].clips.push_back(clip);
    CHECK(play(p) == (std::vector<int64_t>{0, 6000, 12000, 18000}));
    // A clip that follows plays the pattern's.
    p.layers[0].clips[0].swing = {};
    CHECK(play(p) == (std::vector<int64_t>{0, 8000, 12000, 20000}));
    // Two clips of one pattern on one track, one straight: each plays its own.
    p.modules[0].swing = {};
    p.layers[0].swing = {};
    ClipSpec later{"d", "beat", 16, 16, 0, true};
    later.swing = off();
    p.layers[0].clips.push_back(later);
    p.loopBars = 2;
    CHECK(play(p, 120000) == (std::vector<int64_t>{0, 8000, 12000, 20000, 96000, 102000, 108000, 114000}));
}

TEST(swing_reads_from_the_project_json_with_limits) {
    ProjectSpec p;
    std::string error;
    CHECK(parseProject(R"({"caw_project":1,"swing":{"amount":60,"grid":"1/8","offgrid":"proportional"},
        "modules":[{"id":"m","source":"","swing":"off"}],
        "layers":[{"id":"t","swing":{"amount":20},"clips":[{"id":"c","pattern":"m","swing":"follow"}]}]})", p, error));
    CHECK_EQ(p.swing.mode, SwingSetting::Own);
    CHECK_EQ(p.swing.swing.amount, 60);
    CHECK_EQ(p.swing.swing.grid, 8);
    CHECK_EQ(p.swing.swing.offGrid, int{kSwingProportional});
    CHECK_EQ(p.modules.at(0).swing.mode, SwingSetting::Off);
    CHECK_EQ(p.layers.at(0).swing.swing.grid, 16);
    CHECK_EQ(p.layers.at(0).clips.at(0).swing.mode, SwingSetting::Inherit);
    // An older project has none: straight everywhere.
    CHECK(parseProject(R"({"caw_project":1,"layers":[{"id":"t"}]})", p, error));
    CHECK_EQ(p.swing.mode, SwingSetting::Inherit);
    CHECK(!resolveSwing({&p.layers.at(0).swing, &p.swing}).on());
    // Out of range or malformed: refused, naming the problem.
    for (const char* bad : {R"({"swing":{"amount":101}})", R"({"swing":{"amount":12.5}})", R"({"swing":{"amount":-1}})",
                            R"({"swing":{"grid":"1/4"}})", R"({"swing":{"offgrid":"x"}})", R"({"swing":7})",
                            R"({"swing":"loose"})"}) {
        error.clear();
        CHECK(!parseProject(bad, p, error));
        CHECK(error.find("swing") != std::string::npos);
    }
}

TEST(swing_live_playback_matches_the_export_bit_for_bit) {
    ProjectSpec p = fourSixteenths("---\nkind: pattern\nlength: 16\n---\n0 A2 1/2\n1 C3 1/2\n3 E3 1/3\n5 G3 1/2\n6 A3 1\n"
                                   "9 C4 1/2 0.8 ratchet 2\n11 E3 1\n13/3 G2 1/3\n14 A2 1/2\n");
    p.layers[0] = cawtest::testSignalNotesLayer("t", cawtest::Shape::Saw, "beat", {{"level", 0.5}});
    p.swing = own(66, 8);
    RenderResult r;
    ExportOptions o;
    CHECK(renderExport(p, o, r));
    Engine e(48000);
    e.setProject(p);
    e.play();
    const int64_t len = r.frames;
    std::vector<float> l(static_cast<size_t>(2 * len)), rr(static_cast<size_t>(2 * len));
    for (int64_t i = 0; i < 2 * len; i += 441) {
        const int n = static_cast<int>(std::min<int64_t>(441, 2 * len - i));
        e.process(l.data() + i, rr.data() + i, n);
    }
    bool same = true;
    for (int64_t i = 0; i < len && same; ++i)
        same = r.samples[static_cast<size_t>(i) * 2] == l[static_cast<size_t>(len + i)] &&
               r.samples[static_cast<size_t>(i) * 2 + 1] == rr[static_cast<size_t>(len + i)];
    CHECK(same);
    // And the swing changed it: the straight export differs.
    ProjectSpec straight = p;
    straight.swing = {};
    RenderResult s;
    CHECK(renderExport(straight, o, s));
    CHECK(s.samples != r.samples);
}

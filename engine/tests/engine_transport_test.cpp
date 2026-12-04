// Mixer tests: block-size independence, loops, hot swap, mute/solo, faders, stop, play from a position, previews, count-in and live controls.
#include <algorithm>
#include <functional>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "caw.h"
#include "detmath.h"
#include "device_render.h"
#include "buffer_tuner.h"
#include "device_choice.h"
#include "device_period.h"
#include "engine.h"
#include "native_component_test_path.h"
#include "test.h"
#include "test_signal.h"
#include "engine_test_harness.h"

using namespace caw;
using namespace engine_test;

TEST(output_does_not_depend_on_block_size) {
    // Noise free-running, and a saw played by a pattern (notes off the block grid) through a filter.
    ProjectSpec p = project({{Shape::Noise, {{"level", 0.3}}}});
    p.modules.push_back({"pat", "---\nkind: pattern\nlength: 16\n---\n0 A2 1.3 1\n1.7 C3 2.1 0.7\n5 E3 3 0.9\n"});
    p.layers.push_back(cawtest::testSignalNotesLayer("b", Shape::Saw, "pat", {{"level", 0.4}},
                                                     {{"org.caw.filter", {}}}));
    std::vector<std::vector<float>> outs;
    for (int block : {64, 37, 512, 1}) {
        Engine e(48000);
        e.setProject(p);
        e.play();
        outs.push_back(run(e, 50000, block));
    }
    for (size_t i = 1; i < outs.size(); ++i) CHECK(outs[i] == outs[0]);
}

TEST(layers_loop_at_their_own_length) {
    // A 12-step pattern in a 16-step project restarts every 12 steps: its one-step note at 0 sounds again there,
    // and again when the project loop restarts every layer.
    ProjectSpec p = project({});
    p.modules.push_back({"pat", "---\nkind: pattern\nlength: 12\n---\n0 C4 1 1\n"});
    p.layers.push_back(cawtest::testSignalNotesLayer("l0", Shape::Dc, "pat", {{"level", 0.5}}));
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.play();
    // 120 BPM at 48 kHz: 6000 samples per 16th, so the layer loop is 72000 and the project loop 96000.
    std::vector<float> out = run(e, 200000);
    const double g = 0.5 * std::cos(kPi / 4.0);
    CHECK_EQ(e.loopLength(), int64_t{96000});
    CHECK_NEAR(out[0], g, 1e-6);
    CHECK_NEAR(out[5999], g, 1e-6);
    CHECK_NEAR(out[6000], 0.0, 1e-7);
    CHECK_NEAR(out[71999], 0.0, 1e-7);
    CHECK_NEAR(out[72000], g, 1e-6);    // layer restarts
    CHECK_NEAR(out[78000], 0.0, 1e-7);
    CHECK_NEAR(out[95999], 0.0, 1e-7);
    CHECK_NEAR(out[96000], g, 1e-6);    // project loop restarts every layer
    CHECK_NEAR(out[168000], g, 1e-6);
}

TEST(a_loop_range_loops_playback_inside_the_song) {
    // 120 BPM at 48 kHz: 6000 samples a step. The range is steps 4 to 8 (24000 to 48000) of a 16-step song.
    ProjectSpec p = project({dc(0.1)});
    p.loopRange = true;
    p.loopStartSteps = 4;
    p.loopEndSteps = 8;
    Engine e(48000);
    e.setMasterBypass(true);
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    e.play();
    run(e, 47999);
    CHECK_EQ(e.meters().position, int64_t{47999});
    run(e, 2);
    CHECK_EQ(e.meters().position, int64_t{24001});  // back to the range's start, not the song's
    run(e, 3 * 24000);
    CHECK_EQ(e.meters().position, int64_t{24001});  // and round again, never past its end
    // Played from after the range, the song plays to its end, then goes back to the range.
    e.play(12);
    run(e, kJumpFadeFrames + 24000 + 10);  // a jump: it lands after the old position's 5 ms fade out
    CHECK_EQ(e.meters().position, int64_t{24010});
    // Off: the whole song loops, as projects without a range always have.
    p.loopRange = false;
    e.setProject(p);
    e.play(4);
    run(e, kJumpFadeFrames + 96000);
    CHECK_EQ(e.meters().position, int64_t{24000});
}

TEST(project_file_loop_range_is_checked_and_reaches_the_song) {
    ProjectSpec p;
    std::string error;
    CHECK(parseProject(R"({"caw_project":1,"loop_bars":1,"loop_range":true,"loop_start_steps":16,"loop_end_steps":40})",
        p, error));
    CHECK(p.loopRange);
    CHECK_EQ(p.loopStartSteps, 16);
    CHECK_EQ(p.loopEndSteps, 40);
    CHECK_EQ(p.loopBars, 3);  // the song reaches the range's end
    CHECK(!parseProject(R"({"caw_project":1,"loop_range":true,"loop_start_steps":8,"loop_end_steps":8})", p, error));
    CHECK(error.find("loop_start_steps") != std::string::npos);
    // Off, the range's numbers are not read: older projects have none.
    CHECK(parseProject(R"({"caw_project":1,"loop_start_steps":8})", p, error));
    CHECK(!p.loopRange);
    CHECK_EQ(p.loopBars, 4);
}

TEST(an_instrument_swap_crossfades_without_a_click) {
    Engine e(48000);
    e.setMasterBypass(true);
    ProjectSpec p = project({sine(220, 0.5)});
    e.setProject(p);
    e.play();
    std::vector<float> before = run(e, 10000);
    // Another instrument (with no notes to play): the sine crossfades out over 20 ms.
    p.layers[0].instrument = {"org.caw.synth.flagship", {}};
    std::string res = e.setProject(p);
    CHECK(res.find("\"ok\":true") != std::string::npos);
    std::vector<float> after = run(e, 10000);
    std::vector<float> all = before;
    all.insert(all.end(), after.begin(), after.end());
    CHECK(maxStep(all, 9990, 10010) < 0.05f);
    CHECK(maxStep(all, 9990, 11000) < 0.05f);
    // After the fade only the new instrument plays: silence.
    CHECK(maxStep(after, 2000, 9000) < 1e-6f);
}

TEST(a_broken_pattern_keeps_the_old_notes) {
    ProjectSpec p = project({});
    p.modules.push_back({"pat", "---\nkind: pattern\nlength: 16\n---\n0 A4 2 1\n4 C5 2 0.5\n"});
    p.layers.push_back(cawtest::testSignalNotesLayer("l0", Shape::Sine, "pat", {{"level", 0.5}}));
    Engine a(48000), b(48000);
    a.setProject(p);
    b.setProject(p);
    a.play();
    b.play();
    std::vector<float> a1 = run(a, 5000), b1 = run(b, 5000);
    ProjectSpec broken = p;
    broken.modules[0].source = "---\nkind: pattern\nlength: 16\n---\n0 A4 2 1\n4 Q9 2 0.5\n";
    std::string res = a.setProject(broken);
    CHECK(res.find("\"ok\":false") != std::string::npos);
    CHECK(res.find("\"line\":6") != std::string::npos);
    std::vector<float> a2 = run(a, 40000), b2 = run(b, 40000);
    CHECK(a1 == b1);
    CHECK(a2 == b2);
}

TEST(mute_and_solo) {
    ProjectSpec p = project({dc(0.25), dc(0.5)});
    Engine e(48000);
    e.setMasterBypass(true);
    p.layers[1].solo = true;
    e.setProject(p);
    e.play();
    const double g = std::cos(kPi / 4.0);
    std::vector<float> out = run(e, 1000);
    CHECK_NEAR(out[999], 0.5 * g, 1e-6);
    e.setLayerMix("l1", 1.0, 0.0, true, false);  // mute b, unsolo
    out = run(e, 5000);
    CHECK_NEAR(out[4999], 0.25 * g, 1e-5);
    e.setLayerMix("l0", 1.0, -1.0, false, false);  // pan a hard left
    std::vector<float> right;
    out = run(e, 5000, 64, &right);
    CHECK_NEAR(out[4999], 0.25, 1e-5);
    CHECK_NEAR(right[4999], 0.0, 1e-5);
}

TEST(track_and_master_faders_reach_plus_12_db) {
    // Owner, 2026-11-10 (feel pass): faders like REAPER's, up to +12 dB (a gain of 3.981) on tracks and the
    // master; the safety limiter stays last. They were clamped at 0 dB (gain 1).
    const double kPlus12 = std::pow(10.0, 12.0 / 20.0);
    ProjectSpec p = project({dc(0.05)});
    p.master = 1.0;
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.play();
    const double g = std::cos(kPi / 4.0);
    e.setLayerMix("l0", 2.0, 0.0, false, false);
    std::vector<float> out = run(e, 5000);
    CHECK_NEAR(out[4999], 0.1 * g, 1e-5);
    e.setLayerMix("l0", 10.0, 0.0, false, false);  // past +12 dB: held there
    out = run(e, 5000);
    CHECK_NEAR(out[4999], 0.05 * kPlus12 * g, 1e-5);
    e.setLayerMix("l0", 1.0, 0.0, false, false);
    e.setMaster(2.0);
    out = run(e, 5000);
    CHECK_NEAR(out[4999], 0.1 * g, 1e-5);
    e.setMaster(10.0);
    out = run(e, 5000);
    CHECK_NEAR(out[4999], 0.05 * kPlus12 * g, 1e-5);
    // The project's own values too.
    ProjectSpec q;
    std::string error;
    CHECK(parseProject(R"({"caw_project":1,"master":3,"layers":[{"id":"t","volume":2.5},{"id":"u","volume":9}]})", q, error));
    CHECK_NEAR(q.master, 3.0, 1e-12);
    CHECK_EQ(q.layers.size(), 2u);
    if (q.layers.size() == 2) {
        CHECK_NEAR(q.layers[0].volume, 2.5, 1e-12);
        CHECK_NEAR(q.layers[1].volume, kPlus12, 1e-12);
    }
}

TEST(the_test_tone_goes_through_the_safety_limiter) {
    // A song already at the limiter's ceiling: the tone on top must not push the output past it (it used to be
    // added after the limiter and hard-clipped at 1).
    ProjectSpec p = heldProject({Shape::Sine, {}});
    p.master = 3.0;  // +9.5 dB: well into the limiter
    Engine e(48000);
    e.setProject(p);
    e.play();
    run(e, 4800);
    e.testTone(0.5);
    std::vector<float> right;
    const std::vector<float> left = run(e, 9600, 64, &right);
    float peak = 0;
    for (size_t i = 0; i < left.size(); ++i) peak = std::max({peak, std::fabs(left[i]), std::fabs(right[i])});
    CHECK(peak <= 0.9771f);
    CHECK(peak > 0.9f);
    // The tone carries on through the stop and after it, at its own level.
    e.stop();
    const std::vector<float> after = run(e, 4800);
    float tail = 0;
    for (size_t i = 2400; i < after.size(); ++i) tail = std::max(tail, std::fabs(after[i]));
    CHECK(std::fabs(tail - 0.25f) < 0.02f);
}

TEST(stop_releases_held_notes_to_silence_and_layers_can_be_removed) {
    ProjectSpec p = heldProject(dc(0.5));
    Engine e(48000);
    e.setMasterBypass(true);  // the master's DC blocker would ring on after the DC ends
    e.setProject(p);
    e.play();
    run(e, 2000);
    CHECK(e.meters().playing);
    e.stop();
    std::vector<float> out = run(e, 2000);
    CHECK_EQ(out[1999], 0.0f);
    CHECK(!e.meters().playing);
    // Removing every layer frees their slots for new ones.
    e.play();
    ProjectSpec empty = p;
    empty.layers.clear();
    e.setProject(empty);
    run(e, 5000);
    e.meters();
    ProjectSpec many;
    for (int i = 0; i < kInitialLayerCapacity; ++i)
        many.layers.push_back(cawtest::testSignalLayer("x" + std::to_string(i), Shape::Dc, {{"level", 0.001}}));
    e.setProject(many);
    run(e, 100);
    LayerMeter lm;
    CHECK(e.layerMeter(kInitialLayerCapacity - 1, lm) && lm.active);
}

TEST(effects_process_their_layer_only) {
    ProjectSpec p = project({dc(0.3), dc(0.3)});
    p.layers[0].components = {{"org.caw.utility", {{"gain", 20.0 * std::log10(2.0)}}}};
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.play();
    std::vector<float> out = run(e, 4000);
    CHECK_NEAR(out[3999], 0.9 * std::cos(kPi / 4.0), 1e-5);
}

TEST(a_track_runs_as_one_graph_node_with_its_inserts) {
    ProjectSpec p = project({dc(0.3)});
    p.layers[0].components = {{"org.caw.utility", {{"gain", 20.0 * std::log10(2.0)}}}, {"org.caw.utility", {}}};
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.play();
    std::vector<float> out = run(e, 4000);
    CHECK_NEAR(out[3999], 0.6 * std::cos(kPi / 4.0), 1e-5);
    CHECK_EQ(e.mixGraphNodesRun(), 2u);  // the track node (instrument and inserts) and master; idle slots never run
    CHECK_EQ(e.routingRejections(), 0u);
}

TEST(limiter_keeps_output_below_full_scale) {
    ProjectSpec p = project({{Shape::Saw, {{"freq", 110}}}, {Shape::Square, {{"freq", 170}}}, {Shape::Saw, {{"freq", 33}}}});
    Engine e(48000);
    e.setProject(p);
    e.play();
    std::vector<float> out = run(e, 48000);
    float peak = 0;
    for (float v : out) peak = std::max(peak, std::fabs(v));
    CHECK(peak <= 0.978f);
    CHECK(peak > 0.5f);
}

TEST(a_value_change_keeps_the_instrument_playing) {
    // Only the level changes: the same instrument takes the value and the sine keeps its phase, so the output is
    // exactly the new level times the same running sine, with no restart.
    ProjectSpec p = project({sine(220, 0.5)});
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.play();
    run(e, 9000);
    p.layers[0].instrument.params = {{"shape", 0}, {"freq", 220}, {"level", 0.25}};
    e.setProject(p);
    std::vector<float> y = run(e, 4000);
    const double g = std::cos(kPi / 4.0);
    for (int i = 2000; i < 4000; i += 37) {
        const double n = 9000.0 + i;
        CHECK_NEAR(y[static_cast<size_t>(i)] / g, 0.25 * detSin(kTwoPi * 220.0 * n / 48000.0), 1e-4);
    }
}

TEST(master_gain_updates_without_recompiling_and_ramps_smoothly) {
    ProjectSpec p = project({dc(0.5)});
    p.master = 1.0;
    Engine e(48000);
    e.setMasterBypass(true);
    const std::string projectResult = e.setProject(p);
    CHECK(projectResult.find("\"ok\":true") != std::string::npos);
    e.play();
    run(e, 256);

    e.setMaster(0.0);
    const auto faded = run(e, 512);
    CHECK_NEAR(faded.back(), 0.0, 1e-7);
    CHECK(maxStep(faded, 0, faded.size()) < 0.01f);

    e.setMaster(2.0); // up to +12 dB: louder than before the fade
    const auto restored = run(e, 512);
    CHECK(restored.back() > 0.34f);
}

TEST(play_from_a_position_resumes_mid_loop) {
    // As in layers_loop_at_their_own_length: a 12-step pattern (72000 samples) in a 96000-sample project loop, here
    // with a one-step note on every step, each louder than the one before (velocity (k + 1) / 12).
    std::string notes = "---\nkind: pattern\nlength: 12\n---\n";
    for (int k = 0; k < 12; ++k) notes += std::to_string(k) + " C4 1 " + std::to_string((k + 1) / 12.0) + "\n";
    ProjectSpec p = project({});
    p.modules.push_back({"pat", notes});
    p.layers.push_back(cawtest::testSignalNotesLayer("l0", Shape::Dc, "pat", {{"level", 0.5}}));
    const double g = 0.5 * std::cos(kPi / 4.0);
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.play(80000.0 / 6000.0);  // step 13.33 (6000 samples a step): 1.33 steps into the layer's second pass
    std::vector<float> out = run(e, 20000);
    // The note under the playhead began before it and sounds from the playhead (chased, #226), then the next one, at
    // layer step 2 (4000 on).
    CHECK_NEAR(out[1000], 2.0 / 12.0 * g, 1e-4);
    CHECK_NEAR(out[5000], 3.0 / 12.0 * g, 1e-4);
    CHECK_NEAR(out[15999], 4.0 / 12.0 * g, 1e-4);
    CHECK_NEAR(out[16000], 1.0 / 12.0 * g, 1e-4);  // the project loop wraps as usual
    Meters m = e.meters();
    CHECK_EQ(m.position, int64_t{4000});
    for (double bad : {-5.0, 16.0, 1e30, std::nan(""), static_cast<double>(INFINITY)}) {
        e.play(bad);  // outside the loop: from the start (a jump: after its 5 ms fade out)
        run(e, kJumpFadeFrames + 544);  // ... and past its 10 ms fade in, so the next fades out from full level
        CHECK_EQ(e.meters().position, int64_t{544});
    }
    // A tempo change before the play: the step lands on the same beat at the new tempo (12000 samples a step).
    p.bpm = 60;
    e.setProject(p);
    e.play(13.0);
    out = run(e, 2000);
    CHECK_NEAR(out[1000], 2.0 / 12.0 * g, 1e-4);  // it fades in over 10 ms (480 samples), so the jump doesn't click
    CHECK(std::fabs(out[100]) < std::fabs(out[1000]));
}

// #317: a jump (Play at another position while playing) fades the old position out over 5 ms before the new one fades
// in over 10 ms, so a held tone never steps (before, the old position was cut: the output fell to 0 in one sample). A
// jump back to the start fades out and in too. Through the C API (caw_engine_play_at, the app's) the same.
TEST(a_jump_while_playing_fades_the_old_position_out_first) {
    const ProjectSpec p = project({sine(110, 0.5)}, 4);
    const float own = static_cast<float>(0.5 * std::cos(kPi / 4.0) * 2.0 * kPi * 110.0 / 48000.0);  // the wave's largest step
    for (int block : {64, 441, 512})
        for (double to : {5.3, 0.0}) {
            Engine e(48000);
            e.setProject(p);
            e.play();
            // About 1 s, at a callback's end where the tone is far from zero (not a whole number of its cycles).
            std::vector<float> out = run(e, (48000 + 109) / block * block, block);
            const size_t from = out.size();
            CHECK(std::fabs(out.back()) > 0.2f);
            CHECK(e.play(to));
            const std::vector<float> after = run(e, 4800, block);
            out.insert(out.end(), after.begin(), after.end());
            const float most = maxStep(out, from - 1000, out.size());
            std::printf("     block %d, to step %g: largest step %g (the wave's own %g)\n", block, to, static_cast<double>(most),
                        static_cast<double>(own));
            CHECK(most < 2.0f * own);
            // It lands once the old position has faded out (5 ms, 240 frames), in the same callback.
            CHECK_EQ(e.meters().position, static_cast<int64_t>(std::llround(to * 6000.0)) + 4800 - kJumpFadeFrames);
        }
    {
        // A jump during the last one's fade in fades out from the level that reached, not from full level.
        Engine e(48000);
        e.setProject(p);
        e.play();
        std::vector<float> out = run(e, (48000 + 109) / 64 * 64);
        const size_t from = out.size();
        CHECK(e.play(5.3));
        std::vector<float> more = run(e, kJumpFadeFrames + 256);  // 256 frames into its 480-frame fade in
        out.insert(out.end(), more.begin(), more.end());
        CHECK(e.play(9.0));
        more = run(e, 2000);
        out.insert(out.end(), more.begin(), more.end());
        const float most = maxStep(out, from - 1000, out.size());
        std::printf("     a jump during a fade in: largest step %g\n", static_cast<double>(most));
        CHECK(most < 2.0f * own);
    }
    CawEngine* c = caw_engine_create(48000);
    CHECK(c != nullptr);
    if (!c) return;
    char* result = caw_engine_set_project(c,
        R"({"caw_project":1,"bpm":120,"master":1,
            "layers":[{"id":"s","instrument":{"id":"org.caw.test.osc","params":{"shape":0,"freq":110,"level":0.5}},"volume":1}]})");
    CHECK(result && std::string(result).find("\"ok\":true") != std::string::npos);
    caw_free(result);
    caw_engine_play(c);
    std::vector<float> out(48000 + 4096), r(512);
    for (int k = 0; k < 48000 / 512; ++k) caw_engine_process(c, out.data() + k * 512, r.data(), 512);
    const size_t from = 48000 / 512 * 512;
    CHECK_EQ(caw_engine_play_at(c, 5.3), 1);
    for (int k = 0; k < 8; ++k) caw_engine_process(c, out.data() + from + k * 512, r.data(), 512);
    const float most = maxStep(out, from - 1000, from + 8 * 512);
    std::printf("     C API: largest step %g\n", static_cast<double>(most));
    CHECK(most < 2.0f * own);
    caw_engine_destroy(c);
}

// #317: a burst of jumps (a cursor dragged, one Play per move) lands as its last within the callback, and a Stop behind
// it applies at the next; a Stop just after a jump fades out from the level the jump's fade in had reached.
TEST(a_burst_of_jumps_lands_its_last_and_a_stop_after_a_jump_fades_from_where_it_is) {
    const ProjectSpec p = project({sine(110, 0.5)}, 4);
    const float own = static_cast<float>(0.5 * std::cos(kPi / 4.0) * 2.0 * kPi * 110.0 / 48000.0);
    {
        Engine e(48000);
        e.setProject(p);
        e.play();
        std::vector<float> out = run(e, (48000 + 109) / 512 * 512, 512);
        const size_t from = out.size();
        for (int k = 0; k < 50; ++k) CHECK(e.play(1.0 + 0.25 * k));
        CHECK(e.stop());
        std::vector<float> more = run(e, 512, 512);
        out.insert(out.end(), more.begin(), more.end());
        CHECK_EQ(e.meters().position, int64_t{6000 * 1325 / 100} + 512 - kJumpFadeFrames);  // step 13.25, the last
        CHECK(e.meters().playing);
        more = run(e, 1024, 512);  // the Stop: at the next callback's start, a fade from the fade in's level
        out.insert(out.end(), more.begin(), more.end());
        CHECK(!e.meters().playing);  // (the free-running tone rings on after it, as any instrument still sounding)
        const float most = maxStep(out, from - 1000, out.size());
        std::printf("     50 jumps then a Stop: largest step %g (the wave's own %g)\n", static_cast<double>(most), static_cast<double>(own));
        CHECK(most < 2.0f * own);
    }
    for (int in : {64, 256}) {  // a Stop that far into the jump's 480-frame fade in
        Engine e(48000);
        e.setProject(p);
        e.play();
        std::vector<float> out = run(e, (48000 + 109) / 64 * 64);
        const size_t from = out.size();
        CHECK(e.play(5.3));
        std::vector<float> more = run(e, kJumpFadeFrames + in);
        out.insert(out.end(), more.begin(), more.end());
        CHECK(e.stop());
        more = run(e, 1000);
        out.insert(out.end(), more.begin(), more.end());
        const float most = maxStep(out, from - 1000, out.size());
        std::printf("     a Stop %d frames into the fade in: largest step %g\n", in, static_cast<double>(most));
        CHECK(most < 2.0f * own);
        CHECK(!e.meters().playing);
    }
}

TEST(play_from_a_position_reaches_a_later_clip_on_time) {
    ProjectSpec p;
    p.bpm = 400;
    p.loopBars = 80;
    p.master = 1.0;
    p.modules.push_back({"hit", "---\nkind: pattern\nlength: 4\n---\n0 A4 4 1\n"});
    LayerSpec layer = cawtest::testSignalNotesLayer("track", Shape::Dc, "", {{"level", 0.5}});
    layer.volume = 1.0;
    layer.clips.push_back({"late", "hit", 70 * 16, 4, 0, false});  // bar 71: sample 336000 at 8 kHz
    p.layers.push_back(std::move(layer));
    Engine e(8000);
    e.setMasterBypass(true);
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    e.play(330000.0 / 300.0);  // 300 samples a step
    const auto out = run(e, 6400);
    CHECK_NEAR(out[5900], 0.0, 1e-7);
    CHECK(out[6000 + 300] > 0.1f);
}

// ---- Note previews (#103) ----

namespace {
// A layer playing an empty pattern on the test signal in Notes mode at level 1: each held note outputs its
// velocity, so the level shows which notes are held (and a sum of two voices shows as a jump).
ProjectSpec previewProject() {
    ProjectSpec p = project({});
    p.modules.push_back({"phrase", "---\nkind: pattern\nlength: 16\n---\n"});
    p.layers.push_back(cawtest::testSignalNotesLayer("track", Shape::Dc, "phrase"));
    return p;
}
}  // namespace

TEST(a_preview_sounds_while_stopped_and_stops_at_its_note_off_without_moving_the_transport) {
    Engine e(48000);
    e.setMasterBypass(true);
    CHECK(e.setProject(previewProject()).find("\"ok\":true") != std::string::npos);
    const double pan = std::cos(kPi / 4.0);
    CHECK_NEAR(run(e, 2000).back(), 0.0, 1e-9);  // stopped and silent
    e.noteOn("track", 7, 64, 0.5);
    const std::vector<float> held = run(e, 4800);
    CHECK_NEAR(held.back(), 0.5 * pan, 1e-4);
    CHECK_EQ(e.meters().position, 0);  // the transport stays where it was
    e.noteOff(7);
    const std::vector<float> after = run(e, 4800);
    CHECK_NEAR(after.back(), 0.0, 1e-6);
    CHECK_EQ(e.meters().playing, false);
}

TEST(a_held_preview_glides_to_a_new_pitch_and_the_same_id_retriggers_instead_of_stacking) {
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(previewProject());
    const double pan = std::cos(kPi / 4.0);
    e.noteOn("track", 1, 60, 0.5);
    CHECK_NEAR(run(e, 2400).back(), 0.5 * pan, 1e-4);
    e.notePitch(1, 72);  // a bend being drawn: the same voice, a 5 ms glide
    CHECK_NEAR(run(e, 2400).back(), 0.5 * pan, 1e-4);
    e.noteOn("track", 1, 48, 0.25);  // the same id again: the old note ends, one voice sounds
    CHECK_NEAR(run(e, 4800).back(), 0.25 * pan, 1e-4);
    e.noteOn("track", 2, 50, 0.125);  // another id: a chord
    CHECK_NEAR(run(e, 2400).back(), 0.375 * pan, 1e-4);
    e.notesOff();
    CHECK_NEAR(run(e, 4800).back(), 0.0, 1e-6);
}

TEST(after_stop_a_preview_hears_neither_the_chord_that_was_playing_nor_a_jump_back_to_full_level) {
    Engine e(48000);
    e.setMasterBypass(true);
    ProjectSpec p = previewProject();
    p.modules[0].source = "---\nkind: pattern\nlength: 16\n---\n0 C4 16\n";  // a note held through the loop
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    const double pan = std::cos(kPi / 4.0);
    e.play();
    CHECK_NEAR(run(e, 2400).back(), 1.0 * pan, 1e-4);
    // A preview held across Stop: the stop fades out, then the preview alone fades back in, with no step.
    e.noteOn("track", 1, 72, 0.5);
    run(e, 2400);
    e.stop();
    const std::vector<float> across = run(e, 4800);
    float step = 0;
    for (size_t i = 1; i < across.size(); ++i) step = std::max(step, std::fabs(across[i] - across[i - 1]));
    CHECK(step < 0.01f);
    CHECK_NEAR(across.back(), 0.5 * pan, 1e-4);  // the pattern's C4 doesn't come back
    e.noteOff(1);
    CHECK_NEAR(run(e, 4800).back(), 0.0, 1e-6);
    e.noteOn("track", 2, 48, 0.25);  // a fresh preview while stopped: only its own note
    CHECK_NEAR(run(e, 2400).back(), 0.25 * pan, 1e-4);
    e.notesOff();
}

TEST(a_preview_held_across_play_keeps_its_instrument_running) {
    Engine e(48000);
    e.setMasterBypass(true);
    ProjectSpec p = previewProject();  // a reset at Play would end the held note: a drop to 0
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    e.noteOn("track", 1, 60, 1);
    std::vector<float> out = run(e, 4801);
    e.play();
    const std::vector<float> playing = run(e, 4800);
    out.insert(out.end(), playing.begin(), playing.end());
    float step = 0;
    for (size_t i = 2400; i < out.size(); ++i) step = std::max(step, std::fabs(out[i] - out[i - 1]));
    CHECK(step < 0.001f);
    CHECK(out.back() > 0.5f);
    e.notesOff();
}

TEST(previews_follow_the_layer_mix_and_play_on_top_of_playback) {
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(previewProject());
    const double pan = std::cos(kPi / 4.0);
    e.setLayerMix("track", 1.0, 0.0, true, false);  // muted: silent
    e.noteOn("track", 1, 64, 1);
    CHECK_NEAR(run(e, 4800).back(), 0.0, 1e-6);
    e.setLayerMix("track", 0.5, 0.0, false, false);  // a preview on a muted track ended: unmuting doesn't bring it back
    CHECK_NEAR(run(e, 4800).back(), 0.0, 1e-6);
    e.noteOn("track", 1, 64, 1);
    CHECK_NEAR(run(e, 9600).back(), 0.5 * pan, 1e-3);
    e.noteOff(1);
    e.play();
    run(e, 2400);
    e.noteOn("track", 2, 32, 0.5);  // while playing: heard, and the empty pattern adds nothing
    CHECK_NEAR(run(e, 4800).back(), 0.5 * 0.5 * pan, 1e-3);
    CHECK(e.meters().position > 0);
}

// ---- Metronome, count-in and released touches (the app's recording flow and automation Touch mode) ----

namespace {
float peakIn(const std::vector<float>& v, size_t from, size_t to) {
    float m = 0;
    for (size_t i = from; i < to && i < v.size(); ++i) m = std::max(m, std::fabs(v[i]));
    return m;
}
}  // namespace

TEST(count_in_clicks_each_beat_then_plays_on_the_sample_after_the_last) {
    // 120 BPM at 48 kHz: a sixteenth is 6000 samples, a beat 24000.
    ProjectSpec p = heldProject(dc(0.25));
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.playCountIn(0, 4);
    const auto out = run(e, 4 * 24000 + 4800);
    for (int beat = 0; beat < 4; ++beat) {
        const size_t at = static_cast<size_t>(beat) * 24000;
        CHECK(peakIn(out, at, at + 600) > 0.1f);              // a click on the beat
        CHECK(peakIn(out, at + 2000, at + 23990) == 0.0f);    // and silence until the next: the song waits
    }
    CHECK(peakIn(out, 0, 600) > peakIn(out, 24000, 24600));   // the bar's first beat is accented
    const double pan = std::cos(kPi / 4.0);
    CHECK_NEAR(out[4 * 24000 + 2000], 0.25 * pan, 1e-4);      // then the song, from step 0
    CHECK(e.meters().playing);
    // A stop during a count-in cancels it.
    e.stop();
    run(e, 4800);
    e.playCountIn(0, 2);
    run(e, 1000);
    e.stop();
    const auto after = run(e, 3 * 24000);
    CHECK(!e.meters().playing);
    CHECK(peakIn(after, 0, after.size()) == 0.0f);
}

TEST(metronome_clicks_on_every_beat_while_playing_and_not_when_off) {
    ProjectSpec p = project({dc(0)});
    Engine e(48000);
    e.setMasterBypass(true);
    e.setProject(p);
    e.play();
    CHECK(peakIn(run(e, 2 * 24000), 0, 2 * 24000) == 0.0f);  // off by default
    e.stop();
    run(e, 4800);
    e.setMetronome(true);
    e.play();
    const auto out = run(e, 2 * 24000 + 1200);
    CHECK(peakIn(out, 0, 600) > 0.1f);
    CHECK(peakIn(out, 24000, 24600) > 0.1f);
    CHECK(peakIn(out, 4000, 23990) == 0.0f);
}

TEST(released_touches_let_the_lanes_rule_again_while_playing) {
    // The test signal's level, automated by a flat lane at 0.3: a knob move is a touch over it until released.
    ProjectSpec p = project({dc(0.5)});
    ProjectAutomationLaneSpec lane;
    lane.targetType = "instrument";
    lane.moduleId = "l0";
    lane.component = 0;
    lane.target = "level";
    lane.points = {{0.0, 0.3}};
    p.automation.push_back(lane);
    Engine e(8000);
    e.setMasterBypass(true);
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    e.play();
    const double level = run(e, 512).back();
    CHECK(level > 0.05);
    CHECK(e.setComponentParam("l0", Engine::kInstrumentIndex, "level", 0.9));  // a touch overrides the lane
    CHECK_NEAR(run(e, 512).back() / level, 3.0, 1e-4);
    e.releaseTouches();  // let go: the lane again, without a restart
    CHECK_NEAR(run(e, 512).back() / level, 1.0, 1e-4);
    CHECK(e.meters().playing);
}

TEST(track_volume_lanes_reach_plus_12_db_as_the_faders) {
    const std::string json = R"({"caw_project":1,"bpm":120,"loop_bars":1,"master":1,
      "layers":[{"id":"track","volume":1,"automation":[
        {"target":"volume","points":[{"step":0,"value":3.0},{"step":16,"value":9.0}]}]}]})";
    ProjectSpec parsed;
    std::string error;
    CHECK(parseProject(json, parsed, error));
    CHECK_NEAR(parsed.layers[0].automation[0].points[0].value, 3.0, 1e-9);
    CHECK_NEAR(parsed.layers[0].automation[0].points[1].value, kMaxMixGain, 1e-9);  // held at +12 dB
}

TEST(play_and_stop_report_whether_they_reached_the_audio_thread) {
    // API 40: 1 when the command is queued for the audio thread, 0 when its queue stayed full (audio stalled).
    CHECK_EQ(caw_engine_play(nullptr), 0);
    CHECK_EQ(caw_engine_stop(nullptr), 0);
    CawEngine* ce = caw_engine_create(48000);
    CHECK(ce != nullptr);
    CHECK_EQ(caw_engine_play(ce), 1);
    CHECK_EQ(caw_engine_play_at(ce, 4), 1);
    CHECK_EQ(caw_engine_play_count_in(ce, 0, 4), 1);
    CHECK_EQ(caw_engine_play_count_in_bars(ce, 0, 1), 1);
    CHECK_EQ(caw_engine_stop(ce), 1);
    caw_engine_destroy(ce);
    // No callback runs: the command queue fills, and a stop past it reports the failure instead of vanishing.
    Engine e(48000);
    int queued = 0;
    while (queued < 2048 && e.play()) ++queued;
    CHECK(queued >= 1000 && queued < 2048);
    CHECK(!e.stop());
    std::vector<float> l(128), r(128);
    e.process(l.data(), r.data(), 128);  // the audio thread empties the queue
    CHECK(e.stop());
}

TEST(every_live_control_reports_a_full_command_queue) {
    // Engine::send gives up on a queue that stays full; every caller says so (API 40) instead of losing it silently.
    CHECK_EQ(caw_engine_note_on(nullptr, "a", 1, 60, 1), 0);
    CHECK_EQ(caw_engine_set_master(nullptr, 1), 0);
    Engine e(48000);
    ProjectSpec p = cawtest::testSignalProject({cawtest::testSignalLayer("a", cawtest::Shape::Dc, {{"level", 0.1}})});
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    std::vector<float> l(128), r(128);
    e.process(l.data(), r.data(), 128);
    CHECK_EQ(e.noteOn("a", 1, 60, 1), 1);
    CHECK_EQ(e.noteOn("missing", 2, 60, 1), -1);  // nothing to send
    CHECK_EQ(e.notePitch(9, 62), -1);
    e.setCommandRetriesForTest(2);  // a full queue gives up at once
    while (e.setMaster(1.0)) {}
    CHECK_EQ(e.noteOn("a", 3, 60, 1), 0);
    CHECK_EQ(e.notePitch(1, 62), 0);
    CHECK_EQ(e.noteOff(1), 0);
    CHECK_EQ(e.notesOff(), 0);
    CHECK(!e.setMetronome(true));
    CHECK(!e.releaseTouches());
    CHECK(!e.clearOverload());
    CHECK(!e.play());
    CHECK(!e.stop());
    e.process(l.data(), r.data(), 128);
    CHECK_EQ(e.noteOff(1), 1);  // the entry was kept, so the off still reaches the note
    CHECK_EQ(e.notesOff(), 1);
    CHECK(e.setMetronome(false));
    CHECK(e.releaseTouches());
    CHECK(e.clearOverload());
    CHECK(e.setMaster(1.0));
}

// Owner, 2026-12-04: Stop stops the transport at the press (the next callback's first sample) and the position stays
// there; nothing plays on, and what still sounds rings on at full level, with no fade dip. Play from that step goes on
// from the same sample. (Before: the song played on under a 10 ms fade, the tails were faded to silence and back in,
// and the app sent the next Play to the song start.)
TEST(stop_keeps_the_position_and_lets_the_tail_ring) {
    // A free-running tone: it ignores notes, so after the Stop it rings on as any instrument still sounding does.
    const ProjectSpec p = project({sine(110, 0.5)}, 4);
    const float own = static_cast<float>(0.5 * std::cos(kPi / 4.0) * 2.0 * kPi * 110.0 / 48000.0);
    for (int block : {64, 512}) {
        Engine e(48000);
        e.setProject(p);
        e.play();
        std::vector<float> out = run(e, (48000 + 109) / block * block, block);
        const int64_t at = e.meters().position;
        CHECK_EQ(at, static_cast<int64_t>(out.size()));
        const size_t from = out.size();
        // Under --play-ahead (every track ahead) the track's ring fades out and its tail fades in after it (5 ms each).
        const bool ahead = e.aheadStats().tracks > 0;
        CHECK(e.stop());
        const std::vector<float> after = run(e, 4800, block);
        out.insert(out.end(), after.begin(), after.end());
        CHECK(!e.meters().playing);
        CHECK_EQ(e.meters().position, at);  // stopped where it was, not 10 ms on
        CHECK(maxStep(out, from - 1000, out.size()) < 2.0f * own);  // no step
        // No dip: the old stop faded to 0 by 480 frames in and back in by 960.
        float least = 1;
        for (size_t i = 0; i + 240 < after.size(); i += 240) {
            float peak = 0;
            for (size_t k = i; k < i + 240; ++k) peak = std::max(peak, std::fabs(after[k]));
            least = std::min(least, peak);
        }
        std::printf("     block %d: the stopped tone's least 5 ms peak %g\n", block, static_cast<double>(least));
        if (!ahead) CHECK(least > 0.3f);
        // Play from the step it stopped at: on from that sample.
        CHECK(e.play(static_cast<double>(at) / 6000.0));
        run(e, block, block);
        CHECK_EQ(e.meters().position, at + block);
    }
    {
        // A held note on a built-in synth into a delay: the Stop releases the note at the stop sample and the echo
        // rings on after it.
        CawEngine* c = caw_engine_create(48000);
        CHECK(c != nullptr);
        if (!c) return;
        char* result = caw_engine_set_project(c,
            R"({"caw_project":1,"bpm":120,"modules":[{"id":"p","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"}],
                "layers":[{"id":"t","pattern":"p","instrument":{"id":"org.caw.synth.flagship"},
                           "components":[{"id":"org.caw.delay"}]}]})");
        CHECK(result && std::string(result).find("\"ok\":true") != std::string::npos);
        caw_free(result);
        CHECK_EQ(caw_engine_play(c), 1);
        std::vector<float> l(512), r(512);
        for (int k = 0; k < 48; ++k) caw_engine_process(c, l.data(), r.data(), 512);
        CawPosition before{};
        before.struct_size = sizeof(CawPosition);
        CHECK_EQ(caw_engine_position(c, &before), 0);
        CHECK_EQ(caw_engine_stop(c), 1);
        float tail = 0;
        for (int k = 0; k < 40; ++k) {  // 0.43 s after the stop
            caw_engine_process(c, l.data(), r.data(), 512);
            if (k >= 20)
                for (float v : l) tail = std::max(tail, std::fabs(v));
        }
        CawPosition now{};
        now.struct_size = sizeof(CawPosition);
        CHECK_EQ(caw_engine_position(c, &now), 0);
        CHECK_EQ(now.playing, 0);
        CHECK_EQ(now.frame, before.frame);
        std::printf("     the delay's tail 0.2-0.4 s after the stop: peak %g\n", static_cast<double>(tail));
        CHECK(tail > 1e-3f);
        caw_engine_destroy(c);
    }
}

// Audio review, 2026-12-04: a Stop keeps the state of every effect that runs on under the tails (a filter or a
// compressor with no tail of its own, on a track, a folder bus or the master), so the output carries on from the stop
// sample with no step: the largest sample-to-sample change across it stays at the tone's own (it stepped 0.07 with a
// filter, 0.14 with a compressor when they were reset at full level). Once nothing rings they start from silence.
TEST(a_stop_keeps_the_effects_under_the_tail_running) {
    const ProjectSpec base = project({sine(110, 0.5)}, 4);
    struct Case { const char* name; const char* id; int where; };  // where: 0 the track, 1 a folder bus, 2 the master
    const Case cases[] = {{"filter on the track", "org.caw.filter", 0}, {"compressor on the track", "org.caw.compressor", 0},
                          {"compressor on a folder bus", "org.caw.compressor", 1}, {"filter on the master", "org.caw.filter", 2},
                          {"compressor on the master", "org.caw.compressor", 2}};
    for (const Case& c : cases) {
        ProjectSpec p = base;
        if (c.where == 0) {
            p.layers[0].components = {{c.id, {}}};
        } else if (c.where == 1) {
            LayerSpec bus;
            bus.id = bus.name = "bus";
            bus.folder = true;
            bus.busEnabled = true;
            bus.components = {{c.id, {}}};
            p.layers[0].parentId = "bus";
            p.layers.push_back(bus);
        } else {
            p.masterComponents = {{c.id, {}}};
        }
        for (int block : {64, 512}) {
            Engine e(48000);
            e.setPlayAhead(false);  // the live tracks (a Stop with tracks ahead: play_ahead_test)
            CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
            e.play();
            std::vector<float> out = run(e, 48000 / block * block, block);
            const float own = maxStep(out, out.size() - 4800, out.size());
            const size_t from = out.size();
            CHECK(e.stop());
            const std::vector<float> after = run(e, 2400, block);
            out.insert(out.end(), after.begin(), after.end());
            const float step = maxStep(out, from - 4800, out.size());
            if (block == 64) std::printf("     %s: largest step across the stop %g (before it %g)\n", c.name,
                                         static_cast<double>(step), static_cast<double>(own));
            CHECK(step <= own * 1.05f + 1e-6f);
        }
    }
}

// A Play just after a Stop (the tone still ringing at full level) has no step: the new pass fades in at each track's
// source, before its effects, while what rings on from before (the instrument's play tail, the effects' state) carries
// on at full level. Before, the master's fade in took the ringing tail to 0 in one sample and back up over 10 ms.
TEST(play_just_after_a_stop_has_no_step) {
    struct Case { const char* name; Signal signal; bool filter; };
    const Case cases[] = {{"a DC level", dc(0.5), false}, {"a tone", sine(110, 0.5), false}, {"a filtered tone", sine(110, 0.5), true}};
    for (const Case& c : cases) {
        ProjectSpec p = project({c.signal}, 4);
        if (c.filter) p.layers[0].components = {{"org.caw.filter", {}}};
        Engine e(48000);
        e.setPlayAhead(false);
        e.setMasterBypass(true);  // (Play starts the master's DC filter afresh: a DC level would come back through it)
        CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
        e.play();
        std::vector<float> out = run(e, 24000);
        const float own = maxStep(out, out.size() - 4800, out.size());  // the signal's own largest step (0 for DC)
        CHECK(e.stop());
        std::vector<float> more = run(e, 960);
        out.insert(out.end(), more.begin(), more.end());
        const int64_t at = e.meters().position;
        CHECK(e.play(static_cast<double>(at) / 6000.0));
        more = run(e, 2400);
        out.insert(out.end(), more.begin(), more.end());
        const float step = maxStep(out, 24000 - 4800, out.size());
        std::printf("     %s: largest step %g (its own %g)\n", c.name, static_cast<double>(step), static_cast<double>(own));
        // DC: the play tail's 5 ms fade out under the new pass's 10 ms fade in moves at most 0.35 / 240 a sample.
        CHECK(step <= std::max(own * 1.05f, 0.0025f));
    }
}

// Owner, 2026-12-04: Pause fades out over whole blocks of about 2 ms, then freezes: zeros from there, the position
// held, meters at zero; Resume goes on from the frozen sample with a fade in of the same length, after which the output
// has the bits of a render never paused, shifted by the pause. Built-in synth notes, a delay, a reverb and a
// song-locked LFO, all mid-sound at the pause.
TEST(pause_freezes_at_its_sample_and_resume_is_bit_identical) {
    const char* project = R"({"caw_project":1,"bpm":120,"loop_bars":2,
        "modules":[{"id":"p","source":"---\nkind: pattern\nlength: 32\n---\n0 C4 3 1\n4 E4 6 0.8\n12 G4 10 0.9\n24 C5 6 0.7\n"}],
        "layers":[{"id":"t","pattern":"p","instrument":{"id":"org.caw.synth.flagship"},
                   "components":[{"id":"org.caw.delay"},{"id":"org.caw.reverb"}]},
                  {"id":"s","instrument":{"id":"org.caw.test.osc","params":{"shape":0,"freq":110,"level":0.2}}}]})";
    const int block = 256;
    const int64_t before = 256 * 150;  // 0.8 s: notes and tails sounding
    const int64_t total = 48000 * 5;
    auto make = [&] {
        CawEngine* c = caw_engine_create(48000);
        char* result = caw_engine_set_project(c, project);
        CHECK(result && std::string(result).find("\"ok\":true") != std::string::npos);
        caw_free(result);
        CHECK_EQ(caw_engine_play(c), 1);
        return c;
    };
    auto render = [&](CawEngine* c, int64_t frames, std::vector<float>& into) {
        std::vector<float> r(static_cast<size_t>(block));
        for (int64_t i = 0; i < frames; i += block) {
            const size_t at = into.size();
            into.resize(at + static_cast<size_t>(block));
            caw_engine_process(c, into.data() + at, r.data(), block);
        }
    };
    CawEngine* ref = make();
    std::vector<float> want;
    render(ref, total, want);
    caw_engine_destroy(ref);

    CawEngine* c = make();
    CHECK_EQ(caw_engine_paused(c), 0);
    std::vector<float> got;
    render(c, before, got);
    CHECK_EQ(caw_engine_pause(c), 1);
    const int fade = 128;  // 2 ms in whole 64-frame blocks at 48 kHz
    const size_t at = got.size();
    render(c, block * 40, got);  // 0.2 s paused
    CHECK_EQ(caw_engine_paused(c), 1);
    CawMeters m{};
    caw_engine_meters(c, &m);
    CHECK_EQ(m.playing, 0);
    CHECK_EQ(m.position, before + fade);  // frozen at the fade's end
    render(c, block, got);
    caw_engine_meters(c, &m);  // the meters fall: nothing ran since the last read
    CHECK_EQ(m.peak_l, 0.0f);
    CHECK_EQ(m.peak_r, 0.0f);
    CHECK_EQ(m.position, before + fade);
    for (size_t i = 0; i < at; ++i) CHECK_EQ(got[i], want[i]);  // the same up to the pause
    bool faded = true, silent = true;
    for (size_t i = at; i < at + static_cast<size_t>(fade); ++i) faded = faded && std::fabs(got[i]) <= std::fabs(want[i]) + 1e-7f;
    for (size_t i = at + static_cast<size_t>(fade); i < got.size(); ++i) silent = silent && got[i] == 0.0f;
    CHECK(faded);
    CHECK(silent);
    CHECK(std::fabs(got[at + static_cast<size_t>(fade) - 1]) < 0.01f);  // into silence from a level near 0: no click
    CHECK(std::fabs(want[at + static_cast<size_t>(fade)]) > 1e-3f);    // (it was sounding there)

    CHECK_EQ(caw_engine_resume(c, 0.0), 1);
    const size_t from = got.size();
    render(c, total - before - fade - block, got);
    CHECK_EQ(caw_engine_paused(c), 0);
    caw_engine_meters(c, &m);
    CHECK_EQ(m.playing, 1);
    const size_t shift = from - static_cast<size_t>(before + fade);  // where the unpaused render's sample lands
    size_t differ = 0;
    bool rampOk = true;
    for (size_t i = from; i < got.size() && i - shift < want.size(); ++i) {
        const float w = want[i - shift];
        if (i < from + static_cast<size_t>(fade)) rampOk = rampOk && std::fabs(got[i]) <= std::fabs(w) + 1e-7f;
        else if (got[i] != w) ++differ;
    }
    std::printf("     after the resume's fade in: %zu samples differ from the unpaused render\n", differ);
    CHECK(rampOk);
    CHECK_EQ(differ, size_t{0});
    // A pause while stopped does nothing; a resume with nothing paused plays from its step.
    CHECK_EQ(caw_engine_stop(c), 1);
    render(c, block, got);
    CHECK_EQ(caw_engine_pause(c), 1);
    render(c, block, got);
    CHECK_EQ(caw_engine_paused(c), 0);
    CHECK_EQ(caw_engine_resume(c, 8.0), 1);  // step 8: 48000 frames
    render(c, block, got);
    caw_engine_meters(c, &m);
    CHECK_EQ(m.playing, 1);
    CHECK_EQ(m.position, int64_t{48000} + block);
    caw_engine_destroy(c);
}

// A Stop while paused ends it silently (nothing frozen sounds again, not even a tail) and keeps the position; the
// next Play from there starts as from any stop. A Play while paused does the same, then plays. A pause during a
// count-in cancels it. A quick pause and resume (before the fade out ends) goes back up from where it got to.
TEST(stop_or_play_while_paused_ends_it_silently) {
    for (bool viaPlay : {false, true}) {
        CawEngine* c = caw_engine_create(48000);
        CHECK(c != nullptr);
        if (!c) return;
        char* result = caw_engine_set_project(c,
            R"({"caw_project":1,"bpm":120,"modules":[{"id":"p","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"}],
                "layers":[{"id":"t","pattern":"p","instrument":{"id":"org.caw.synth.flagship"},
                           "components":[{"id":"org.caw.delay"},{"id":"org.caw.reverb"}]}]})");
        CHECK(result && std::string(result).find("\"ok\":true") != std::string::npos);
        caw_free(result);
        std::vector<float> l(64), r(64);
        auto calls = [&](int n, float* peak) {
            for (int k = 0; k < n; ++k) {
                caw_engine_process(c, l.data(), r.data(), 64);
                if (peak)
                    for (int i = 0; i < 64; ++i) *peak = std::max({*peak, std::fabs(l[i]), std::fabs(r[i])});
            }
        };
        CHECK_EQ(caw_engine_play(c), 1);
        float playing = 0;
        calls(400, &playing);
        CHECK(playing > 0.01f);
        CHECK_EQ(caw_engine_pause(c), 1);
        calls(15, nullptr);
        CHECK_EQ(caw_engine_paused(c), 1);
        CawMeters m{};
        caw_engine_meters(c, &m);
        const int64_t at = m.position;
        if (viaPlay) {
            CHECK_EQ(caw_engine_play_at(c, static_cast<double>(at) / 6000.0), 1);
            calls(1, nullptr);
            caw_engine_meters(c, &m);
            CHECK_EQ(caw_engine_paused(c), 0);
            CHECK_EQ(m.playing, 1);
            CHECK_EQ(m.position, at + 64);
        } else {
            CHECK_EQ(caw_engine_stop(c), 1);
            float peak = 0;
            calls(150, &peak);  // 0.2 s: no tail from the frozen notes, delay or reverb
            caw_engine_meters(c, &m);
            CHECK_EQ(peak, 0.0f);
            CHECK_EQ(caw_engine_paused(c), 0);
            CHECK_EQ(m.playing, 0);
            CHECK_EQ(m.position, at);
        }
        caw_engine_destroy(c);
    }
    {
        Engine e(48000);
        e.setProject(project({sine(110, 0.5)}));
        CHECK(e.playCountIn(0, 4));
        run(e, 4800, 64);
        CHECK(e.pause());
        run(e, 48000, 64);
        CHECK(!e.meters().playing);
        CHECK(!e.paused());
    }
    {
        const ProjectSpec q = project({sine(110, 0.5)}, 4);
        const float own = static_cast<float>(0.5 * std::cos(kPi / 4.0) * 2.0 * kPi * 110.0 / 48000.0);
        Engine e(48000);
        e.setProject(q);
        e.play();
        std::vector<float> out = run(e, 48000, 64);
        const size_t from = out.size();
        CHECK(e.pause());
        std::vector<float> more = run(e, 64, 64);  // half the fade out
        out.insert(out.end(), more.begin(), more.end());
        CHECK(e.resume(0));
        more = run(e, 960, 64);
        out.insert(out.end(), more.begin(), more.end());
        CHECK(!e.paused());
        CHECK(maxStep(out, from - 100, out.size()) < 2.0f * own);
        CHECK(std::fabs(out.back()) > 0.0f);
    }
}

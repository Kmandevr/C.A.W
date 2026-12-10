// The loader's Isolated trust level (CAW_ISOLATED_HOST): a C.A.W component in caw_plugin_host, played by the Engine.
#include <algorithm>
#include <chrono>
#include <cstring>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "caw.h"
#include "engine.h"
#include "isolation/host_process.h"
#include "isolation/isolated_module.h"
#include "json.h"
#include "native_component_test_path.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"
#include "thread_tuning.h"

using namespace caw;
using caw::isolation::IsolatedModuleProcessor;
using caw::isolation::kIsolatedLatencyFrames;

namespace {

constexpr const char* kGain = "org.caw.tests.native-loader.gain";  // left/right gains 0..4 ("left" ramps 8 frames)
constexpr int kTestBlock = 64;
const double kCentre = std::cos(3.14159265358979323846 / 4.0);

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

ModuleLoadResult load(Engine& e, NativeModuleTrust trust) {
    const char* path = caw::test::nativeComponentPath();
    ModuleLoadResult r = e.loadNativeComponent(path ? path : "", kGain, trust);
    if (!r.success) std::fprintf(stderr, "load (trust %d): %s\n", static_cast<int>(trust), r.message.c_str());
    return r;
}

// Two free-running sines: "a" through the gain component, "b" plain (the compensation delays it with "a").
ProjectSpec twoTracks(std::vector<std::pair<std::string, double>> gain) {
    using cawtest::Shape;
    return cawtest::testSignalProject(
        {cawtest::testSignalLayer("a", Shape::Sine, {{"freq", 440.0}, {"level", 0.5}}, {{kGain, std::move(gain)}}),
         cawtest::testSignalLayer("b", Shape::Sine, {{"freq", 220.0}, {"level", 0.25}})},
        120, 4);
}

// Two tracks, each through its own instance of the gain component.
ProjectSpec twoInstances() {
    using cawtest::Shape;
    return cawtest::testSignalProject(
        {cawtest::testSignalLayer("a", Shape::Sine, {{"freq", 440.0}, {"level", 0.5}}, {{kGain, {}}}),
         cawtest::testSignalLayer("b", Shape::Sine, {{"freq", 220.0}, {"level", 0.25}}, {{kGain, {}}})},
        120, 4);
}

// One track playing a constant 0.5 through the gain component.
ProjectSpec constantTrack(std::vector<std::pair<std::string, double>> gain) {
    return cawtest::testSignalProject(
        {cawtest::testSignalLayer("t", cawtest::Shape::Dc, {{"level", 0.5}}, {{kGain, std::move(gain)}})}, 120, 4);
}

// Blocks as the device would call back, each played once every isolated host has answered the block before it (the
// engine never waits; only this stand-in for the device does).
void run(Engine& e, int blocks, std::vector<float>& l, std::vector<float>& r, bool wait = true) {
    float bl[kTestBlock], br[kTestBlock];
    for (int b = 0; b < blocks; ++b) {
        e.process(bl, br, kTestBlock);
        l.insert(l.end(), bl, bl + kTestBlock);
        r.insert(r.end(), br, br + kTestBlock);
        if (wait) CHECK(IsolatedModuleProcessor::waitForHostsForTest(5000));
    }
}

// Device callbacks of `period` frames, the engine never waiting. `paced`: at the device's pace (a callback every
// period / 48000 s), on time: through tuning::nap, since on Windows sleep_until ends on the system timer's tick
// (about 15.6 ms) and would call back in bursts of two or three no device makes, the last of which needs answers to
// blocks sent microseconds before; `answered`: each once the hosts have answered every block of the callback before
// it (a host that keeps up, however busy the machine running the test is).
void callbacks(Engine& e, int period, int count, std::vector<float>& l, std::vector<float>& r, bool paced,
               bool answered = false) {
    std::vector<float> bl(period), br(period);
    struct Nap {
        tuning::Napper* napper = tuning::napOpen();
        ~Nap() { tuning::napClose(napper); }
    } nap;
    const auto start = std::chrono::steady_clock::now();
    for (int k = 0; k < count; ++k) {
        if (paced) {
            const auto due = start + std::chrono::microseconds(static_cast<int64_t>(k) * period * 1000000 / 48000);
            const auto now = std::chrono::steady_clock::now();
            if (due > now) tuning::nap(nap.napper, std::chrono::duration_cast<std::chrono::nanoseconds>(due - now).count());
        }
        e.process(bl.data(), br.data(), period);
        l.insert(l.end(), bl.begin(), bl.end());
        r.insert(r.end(), br.begin(), br.end());
        if (answered) CHECK(IsolatedModuleProcessor::waitForHostsForTest(5000));
    }
}

// The worst difference between the isolated render and the in-process one `late` frames later, over what both have.
double worstAgainst(const std::vector<float>& tl, const std::vector<float>& tr, const std::vector<float>& il,
                    const std::vector<float>& ir, std::size_t late, std::size_t* at = nullptr) {
    double worst = 0.0;
    for (std::size_t i = 0; i + late < il.size() && i < tl.size(); ++i) {
        const double d = std::max(std::fabs(il[i + late] - tl[i]), std::fabs(ir[i + late] - tr[i]));
        if (d > worst) {
            worst = d;
            if (at) *at = i;
        }
    }
    return worst;
}

uint64_t misses(IsolatedModuleProcessor* p) {
    return p && p->host() ? p->host()->exchange().stats().misses.load() : ~uint64_t{0};
}

IsolatedModuleProcessor* lastLive() {
    const auto live = IsolatedModuleProcessor::liveForTest();
    return live.empty() ? nullptr : live.back();
}

// The gain component's state: how many blocks it has processed (8 bytes, version 7).
bool savedBlocks(Engine& e, const char* layer, uint64_t* blocks, std::vector<uint8_t>* bytes = nullptr) {
    Json j;
    std::string error;
    if (!parseJson(e.componentStatesJson(layer), j, error)) return false;
    const Json* list = j.get("components");
    if (!list || list->arr.empty() || !list->arr[0].boolean("ok", false) || list->arr[0].number("version", 0) != 7)
        return false;
    std::vector<uint8_t> state;
    if (!base64Decode(list->arr[0].string("state"), state) || state.size() != 8) return false;
    std::memcpy(blocks, state.data(), 8);
    if (bytes) *bytes = state;
    return true;
}

}  // namespace

// Isolated loads through the Engine (and the C API): scanned here, described by the host, listed with the exchange's
// delay (a whole device callback) more latency than the component declares and no smoothing of its own (the host smooths).
TEST(isolated_module_loads_through_the_engine) {
    Engine e(48000);
    const ModuleLoadResult r = load(e, NativeModuleTrust::Isolated);
    CHECK(r.success);
    if (!r.success) return;
    CHECK(!r.sha256.empty());
    CHECK(!r.scanVerdict.empty());
    const auto d = e.createNativeComponent(kGain);
    CHECK(d != nullptr);
    if (!d) return;
    CHECK_EQ(d->descriptor().latencyFrames, kIsolatedLatencyFrames);
    CHECK_EQ(d->descriptor().parameterCount, 2u);
    CHECK_EQ(d->descriptor().parameters[0].smoothingFrames, 0u);
    CHECK_EQ(d->descriptor().maxStateBytes, 8u);
    CHECK(e.nativeComponentsJson().find(kGain) != std::string::npos);
    // A second load of the id is a duplicate; a rebuild (reload) replaces it.
    CHECK(load(e, NativeModuleTrust::Isolated).error == ModuleLoadError::DuplicateId);

    const char* path = caw::test::nativeComponentPath();
    CawEngine* engine = caw_engine_create(48000);
    CHECK(engine != nullptr);
    if (!engine || !path) return;
    char* json = caw_engine_load_component(engine, path, "org.caw.tests.native-loader", CAW_NATIVE_TRUST_ISOLATED);
    CHECK(json != nullptr);
    if (json) {
        CHECK(std::string(json).find(R"("ok":true)") != std::string::npos);
        caw_free(json);
    }
    CHECK_EQ(caw_engine_unload_component(engine, "org.caw.tests.native-loader"), 1);
    caw_engine_destroy(engine);
}

// The isolated component plays in a project kIsolatedLatencyFrames late, compensated: the whole mix is the in-process
// render delayed by that much. Gains 0.5 and 2 and the ramp's values are exact in float, so it nulls to within float
// rounding of the host's ramp (measured: bit-identical on x86-64; the bound allows 1e-6). A parameter change changes
// the sound the same way in both.
TEST(isolated_module_nulls_against_the_in_process_render_one_callback_late) {
    Engine trusted(48000), isolated(48000);
    CHECK(load(trusted, NativeModuleTrust::Trusted).success);
    CHECK(load(isolated, NativeModuleTrust::Isolated).success);
    for (Engine* e : {&trusted, &isolated}) {
        e->setMasterBypass(true);
        CHECK(ok(e->setProject(twoTracks({{"left", 0.5}, {"right", 2.0}}))));
        e->play();
    }
    CHECK_EQ(isolated.layerLatency("a"), static_cast<int64_t>(kIsolatedLatencyFrames));
    CHECK_EQ(trusted.layerLatency("a"), 0);
    std::vector<float> tl, tr, il, ir;
    run(trusted, 40, tl, tr, false);
    run(isolated, 40, il, ir);
    for (Engine* e : {&trusted, &isolated}) {
        CHECK(e->setComponentParam("a", 0, "left", 3.0));  // "left" ramps over 8 frames
        CHECK(e->setComponentParam("a", 0, "right", 0.25));
    }
    run(trusted, 40, tl, tr, false);
    run(isolated, 40 + kIsolatedLatencyFrames / kTestBlock, il, ir);  // its last blocks play the in-process render's last
    IsolatedModuleProcessor* p = lastLive();
    CHECK(p != nullptr);
    std::size_t first = 0;
    const double worst = worstAgainst(tl, tr, il, ir, kIsolatedLatencyFrames, &first);
    if (worst > 1e-6) std::fprintf(stderr, "isolated null: worst %g at frame %zu\n", worst, first);
    CHECK(worst <= 1e-6);
    // The change was heard: the gains moved the track (a rough check that it is not the default gain of 1).
    float peakBefore = 0.0f, peakAfter = 0.0f;
    for (std::size_t i = 20 * kTestBlock; i < 40 * kTestBlock; ++i) peakBefore = std::max(peakBefore, std::fabs(tl[i]));
    for (std::size_t i = 60 * kTestBlock; i < 80 * kTestBlock; ++i) peakAfter = std::max(peakAfter, std::fabs(tl[i]));
    CHECK(peakAfter > peakBefore * 1.5f);
    for (std::size_t i = 0; i < kIsolatedLatencyFrames; ++i) CHECK_EQ(il[i], 0.0f);
    CHECK_EQ(misses(p), 0u);
}

// Whole device callbacks of 256 and 480 frames, the engine never waiting. A host that answers each callback's blocks
// before the next callback misses none (a delay of one engine block missed every block of a callback but its first,
// however fast the host), and the mix nulls against the in-process render kIsolatedLatencyFrames late. At the device's
// real pace a busy machine can still miss a few: measured 0 of 760 here alone and 4 to 44 with every core busy, where
// a delay of one engine block missed 469; the bound is a quarter.
TEST(isolated_module_plays_whole_device_callbacks_without_misses) {
    for (const int period : {256, 480}) {
        for (const bool paced : {false, true}) {
            Engine trusted(48000), isolated(48000);
            CHECK(load(trusted, NativeModuleTrust::Trusted).success);
            CHECK(load(isolated, NativeModuleTrust::Isolated).success);
            for (Engine* e : {&trusted, &isolated}) {
                e->setMasterBypass(true);
                CHECK(ok(e->setProject(twoTracks({{"left", 0.5}, {"right", 2.0}}))));
                e->play();
            }
            const int count = 48000 / period;  // a second
            std::vector<float> tl, tr, il, ir;
            callbacks(trusted, period, count, tl, tr, false);
            callbacks(isolated, period, count + static_cast<int>(kIsolatedLatencyFrames) / period + 1, il, ir, paced,
                      !paced);
            IsolatedModuleProcessor* p = lastLive();
            CHECK(p && p->host());
            if (!p || !p->host()) continue;
            const uint64_t missed = misses(p), blocks = p->host()->exchange().stats().blocks.load();
            if (missed) {
                const caw::isolation::IsolatedStatus st = p->host()->status();
                std::fprintf(stderr, "isolated %d-frame callbacks%s: %llu of %llu blocks missed (host restarts %u, crashes %u: %s)\n",
                             period, paced ? " (paced)" : "", static_cast<unsigned long long>(missed),
                             static_cast<unsigned long long>(blocks), st.restarts, st.totalCrashes, st.lastError.c_str());
            }
            if (!paced) CHECK_EQ(missed, 0u);
            CHECK(blocks > 0 && missed * 4 <= blocks);
            if (missed == 0) CHECK(worstAgainst(tl, tr, il, ir, kIsolatedLatencyFrames) <= 1e-6);
        }
    }
}

// An offline render (setProjectOffline: an export's, on the offline mix pool, in 512-frame chunks as fast as it
// goes) waits for each answer: no misses, the in-process render's sound, and the same samples each time.
TEST(isolated_module_offline_render_waits_and_repeats_exactly) {
    Engine trusted(48000);
    CHECK(load(trusted, NativeModuleTrust::Trusted).success);
    trusted.setMasterBypass(true);
    CHECK(ok(trusted.setProject(twoTracks({{"left", 0.5}, {"right", 2.0}}))));
    trusted.play();
    std::vector<float> tl, tr;
    callbacks(trusted, 512, 100, tl, tr, false);
    std::vector<float> first;
    for (int pass = 0; pass < 2; ++pass) {
        Engine e(48000);
        CHECK(load(e, NativeModuleTrust::Isolated).success);
        e.useOfflineMixPool();
        e.setMasterBypass(true);
        CHECK(ok(e.setProjectOffline(twoTracks({{"left", 0.5}, {"right", 2.0}}))));
        e.play();
        std::vector<float> il, ir;
        callbacks(e, 512, 101, il, ir, false);
        CHECK_EQ(misses(lastLive()), 0u);
        CHECK(worstAgainst(tl, tr, il, ir, kIsolatedLatencyFrames) <= 1e-6);
        if (pass == 0) first = il;
        else CHECK(il == first);
    }
}

// Per-frame automation reaches the host every kIsolatedEventSpacing frames: a lane from gain 0 to 4 over a 16th
// note follows the in-process render to within the 8-frame steps (a value sent once a 64-frame block would be off by
// about eight times as much).
TEST(isolated_module_automation_moves_within_a_block) {
    Engine trusted(48000), isolated(48000);
    CHECK(load(trusted, NativeModuleTrust::Trusted).success);
    CHECK(load(isolated, NativeModuleTrust::Isolated).success);
    ProjectSpec p = constantTrack({});
    ProjectAutomationLaneSpec lane;
    lane.targetType = "component";
    lane.moduleId = "t";
    lane.component = 0;
    lane.target = "right";  // no smoothing: the host steps at each event
    lane.points = {{0, 0.0}, {1, 4.0}};  // 6000 frames at 120 bpm
    p.automation.push_back(lane);
    for (Engine* e : {&trusted, &isolated}) {
        e->setMasterBypass(true);
        CHECK(ok(e->setProject(p)));
        e->play();
    }
    std::vector<float> tl, tr, il, ir;
    run(trusted, 120, tl, tr, false);
    run(isolated, 120 + kIsolatedLatencyFrames / kTestBlock, il, ir);
    // The ramp's slope at the output: 0.5 x cos(pi/4) x 4 / 6000 a frame; 8-frame steps are at most 7 frames behind.
    const double slope = 0.5 * kCentre * 4.0 / 6000.0;
    const double worst = worstAgainst(tl, tr, il, ir, kIsolatedLatencyFrames);
    if (worst > slope * 8) std::fprintf(stderr, "isolated automation: worst %g (slope %g a frame)\n", worst, slope);
    CHECK(worst <= slope * 8);
    CHECK(worst > 0.0);  // it did ramp (the steps are not the in-process per-frame values)
    CHECK_NEAR(tr.back(), 0.5 * 4.0 * kCentre, 1e-5);
    CHECK_EQ(misses(lastLive()), 0u);
}

// A reset (the chain's, back from a bypass) forgets the audio from before it, the next callback's span playing
// silence as at the start, and has the host reset the component (its block count starts again).
TEST(isolated_module_reset_drops_old_audio_and_resets_the_host) {
    Engine e(48000);
    CHECK(load(e, NativeModuleTrust::Isolated).success);
    e.setMasterBypass(true);
    CHECK(ok(e.setProject(constantTrack({{"left", 2.0}, {"right", 2.0}}))));
    e.play();
    std::vector<float> l, r;
    run(e, 40, l, r);
    const float wet = static_cast<float>(0.5 * 2.0 * kCentre);
    CHECK_NEAR(l.back(), wet, 1e-5);
    IsolatedModuleProcessor* p = lastLive();
    CHECK(p != nullptr);
    if (!p) return;
    p->reset();  // this thread is the engine's audio thread here
    std::vector<float> after, afterR;
    run(e, kIsolatedLatencyFrames / kTestBlock, after, afterR);
    bool silent = true;
    for (float v : after) silent = silent && v == 0.0f;
    CHECK(silent);
    run(e, 24, after, afterR);
    CHECK_NEAR(after.back(), wet, 1e-5);
    uint64_t blocks = 0;
    CHECK(savedBlocks(e, "t", &blocks));
    CHECK(blocks >= 24 && blocks <= kIsolatedLatencyFrames / kTestBlock + 26);  // since the reset, not all 72
    CHECK_EQ(misses(p), 0u);
}

// A component's state survives a saved project: saved from the host while it plays, then given to a new instance
// (a new host) in another Engine through the project, which carries on from it.
TEST(isolated_module_state_round_trips_through_a_saved_project) {
    Engine first(48000);
    CHECK(load(first, NativeModuleTrust::Isolated).success);
    first.setMasterBypass(true);
    CHECK(ok(first.setProject(constantTrack({}))));
    first.play();
    std::vector<float> l, r;
    run(first, 50, l, r);
    uint64_t saved = 0;
    std::vector<uint8_t> state;
    CHECK(savedBlocks(first, "t", &saved, &state));
    CHECK(saved >= 50);

    Engine second(48000);
    CHECK(load(second, NativeModuleTrust::Isolated).success);
    second.setMasterBypass(true);
    ProjectSpec p = constantTrack({});
    p.layers[0].components[0].hasState = true;
    p.layers[0].components[0].stateVersion = 7;
    p.layers[0].components[0].state = state;
    CHECK(ok(second.setProject(p)));
    second.play();
    run(second, 10, l, r);
    uint64_t resumed = 0;
    CHECK(savedBlocks(second, "t", &resumed));
    CHECK(resumed >= saved + 9 && resumed <= saved + 12);
    // A state the component refuses (another version) fails the project, as in-process.
    p.layers[0].components[0].stateVersion = 6;
    Engine third(48000);
    CHECK(load(third, NativeModuleTrust::Isolated).success);
    CHECK(!ok(third.setProject(p)));
}

// A host crash: the track plays dry (the input, one block late, not doubled) while the host restarts, then the
// component's output again with its parameters.
TEST(isolated_module_host_crash_plays_dry_then_recovers) {
    IsolatedModuleProcessor::allowTestFaultsForTest(true);
    Engine e(48000);
    CHECK(load(e, NativeModuleTrust::Isolated).success);
    e.setMasterBypass(true);
    CHECK(ok(e.setProject(constantTrack({{"left", 2.0}, {"right", 2.0}}))));
    IsolatedModuleProcessor::allowTestFaultsForTest(false);
    e.play();
    std::vector<float> l, r;
    run(e, 30, l, r);
    const float wet = static_cast<float>(0.5 * 2.0 * kCentre), dry = static_cast<float>(0.5 * kCentre);
    CHECK_NEAR(l.back(), wet, 1e-5);
    IsolatedModuleProcessor* p = lastLive();
    CHECK(p && p->host());
    if (!p || !p->host()) return;
    std::string error;
    CHECK(p->host()->sendTestFault(caw::isolation::ControlFault::Crash, 0, &error));
    // Blocks go on at about the device's pace whether or not the host answers.
    bool heardDry = false;
    const auto until = std::chrono::steady_clock::now() + std::chrono::seconds(10);
    while (std::chrono::steady_clock::now() < until) {
        run(e, 1, l, r, false);
        if (std::fabs(l.back() - dry) < 1e-5f) heardDry = true;
        if (heardDry && p->host()->status().crashes >= 1 && p->host()->state() == caw::isolation::HostState::Running)
            break;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    CHECK(heardDry);
    CHECK(p->host()->status().crashes >= 1);
    CHECK(p->host()->state() == caw::isolation::HostState::Running);
    run(e, 20, l, r);
    CHECK_NEAR(l.back(), wet, 1e-5);  // the restarted host got the parameters again
    CHECK_NEAR(r.back(), wet, 1e-5);
}

// While a project plays the component its unload is refused; once the project no longer uses it, allowed.
TEST(isolated_module_unload_waits_for_its_instances) {
    Engine e(48000);
    CHECK(load(e, NativeModuleTrust::Isolated).success);
    CHECK(ok(e.setProject(constantTrack({}))));
    e.play();
    std::vector<float> l, r;
    run(e, 5, l, r);
    CHECK(!e.unloadNativeComponent(kGain));
    CHECK(!e.unregisterForeignComponent(kGain));  // the registry's own entry: never the foreign path's
    CHECK(ok(e.setProject(cawtest::testSignalProject({}))));
    // The old chain fades out, then is retired and freed off the audio thread (unload drains it).
    bool unloaded = false;
    for (int b = 0; b < 200 && !unloaded; ++b) {
        run(e, 1, l, r, false);
        unloaded = e.unloadNativeComponent(kGain);
    }
    CHECK(unloaded);
    CHECK(e.createNativeComponent(kGain) == nullptr);
    CHECK(IsolatedModuleProcessor::liveForTest().empty());
}

// A host program that is not there: Isolated is unavailable (as without the option), nothing is registered.
TEST(isolated_module_without_a_host_program_is_unavailable) {
    caw::isolation::setIsolatedHostPathForTest(std::string(CAW_PLUGIN_HOST_PATH) + ".missing");
    Engine e(48000);
    const ModuleLoadResult r = load(e, NativeModuleTrust::Isolated);
    caw::isolation::setIsolatedHostPathForTest("");
    CHECK(!r.success);
    CHECK(r.error == ModuleLoadError::IsolationUnavailable);
    CHECK(r.message.find("missing beside the engine") != std::string::npos);  // what the app shows
    CHECK(e.createNativeComponent(kGain) == nullptr);
}

// The host is the caw_plugin_host beside the engine's binary (here caw_tests, the build's); one that is a link to
// elsewhere is refused.
TEST(isolated_module_finds_its_host_beside_the_engine) {
    namespace fs = std::filesystem;
    const std::string host = caw::isolation::isolatedHostPath();
    std::error_code ec;
    CHECK(!host.empty() && fs::equivalent(fs::path(host), fs::path(CAW_PLUGIN_HOST_PATH), ec));
    CHECK(fs::equivalent(fs::path(host).parent_path(), fs::path(caw::isolation::engineBinaryPath()).parent_path(), ec));
    CHECK(caw::isolation::hostPathBeside("").empty());
#ifndef _WIN32
    const fs::path dir = fs::temp_directory_path() / ("caw_isolated_host_path_" + std::to_string(caw::isolation::currentProcessId()));
    fs::remove_all(dir, ec);
    fs::create_directories(dir / "elsewhere", ec);
    std::ofstream(dir / "engine").put('x');
    std::ofstream(dir / "elsewhere" / "caw_plugin_host").put('x');
    fs::create_symlink(dir / "elsewhere" / "caw_plugin_host", dir / "caw_plugin_host", ec);
    CHECK(!ec);
    CHECK(caw::isolation::hostPathBeside((dir / "engine").string()).empty());  // a link out of the directory
    fs::remove(dir / "caw_plugin_host", ec);
    std::ofstream(dir / "caw_plugin_host").put('x');
    CHECK_EQ(caw::isolation::hostPathBeside((dir / "engine").string()), (fs::weakly_canonical(dir) / "caw_plugin_host").string());
    fs::remove_all(dir, ec);
#endif
}

// The host re-opens the library by its path: a file whose SHA-256 is not the one the engine scanned is refused.
TEST(isolated_module_host_refuses_a_file_that_is_not_the_scanned_one) {
    caw::isolation::IsolatedConfig c;
    c.hostPath = CAW_PLUGIN_HOST_PATH;
    c.libraryPath = caw::test::nativeComponentPath() ? caw::test::nativeComponentPath() : "";
    c.componentId = kGain;
    c.maxFrames = 64;
    c.librarySha256 = std::string(64, 'a');
    caw::isolation::IsolatedProcessor wrong;
    std::string error;
    CHECK(!wrong.start(c, &error));
    CHECK(error.find("SHA-256") != std::string::npos);
    // The scanned hash, in either case: loads.
    Engine e(48000);
    const ModuleLoadResult r = load(e, NativeModuleTrust::Isolated);
    CHECK(r.success);
    std::string upper = r.sha256;
    for (char& ch : upper) ch = static_cast<char>(std::toupper(static_cast<unsigned char>(ch)));
    c.librarySha256 = upper;
    caw::isolation::IsolatedProcessor right;
    CHECK(right.start(c, &error));
    right.stop();
}

// Live hosts are capped: past the cap an instance does not start (the project is refused) and nothing is left running.
TEST(isolated_module_live_hosts_are_capped) {
    Engine e(48000);
    CHECK(load(e, NativeModuleTrust::Isolated).success);
    caw::isolation::IsolatedLimits limits;
    limits.maxLiveHosts = 1;
    caw::isolation::setIsolatedLimitsForTest(limits);
    CHECK(!ok(e.setProject(twoInstances())));
    CHECK_EQ(caw::isolation::liveIsolatedHosts(), 0u);
    limits.maxLiveHosts = 2;
    caw::isolation::setIsolatedLimitsForTest(limits);
    CHECK(ok(e.setProject(twoInstances())));
    CHECK_EQ(caw::isolation::liveIsolatedHosts(), 2u);
    caw::isolation::setIsolatedLimitsForTest({});
}

// A library whose host start timed out fails its other instances at once, and a project build's starts share one
// time budget.
TEST(isolated_module_a_load_timeout_fails_the_library_fast) {
    using Clock = std::chrono::steady_clock;
    auto ms = [](Clock::time_point from) {
        return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - from).count();
    };
    caw::isolation::IsolatedLimits limits;
    limits.loadTimeoutMs = 300;
    {
        Engine e(48000);
        CHECK(load(e, NativeModuleTrust::Isolated).success);  // the probe: a normal host
        caw::isolation::setIsolatedLimitsForTest(limits);
        IsolatedModuleProcessor::allowTestFaultsForTest(true);
        caw::isolation::setIsolatedHostModeForTest("hang-load");
        auto t = Clock::now();
        CHECK(!ok(e.setProject(constantTrack({}))));  // waits out the load timeout once
        CHECK(ms(t) >= 250);
        t = Clock::now();
        CHECK(!ok(e.setProject(twoInstances())));  // the library timed out: no host is started
        CHECK(ms(t) < 200);
        IsolatedModuleProcessor::allowTestFaultsForTest(false);
        caw::isolation::setIsolatedHostModeForTest("");
    }
    {
        // A budget below the load timeout: the build gives up when the budget is spent.
        limits.loadTimeoutMs = 5000;
        limits.startBudgetMs = 400;
        Engine e(48000);
        caw::isolation::setIsolatedLimitsForTest({});
        CHECK(load(e, NativeModuleTrust::Isolated).success);
        caw::isolation::setIsolatedLimitsForTest(limits);
        IsolatedModuleProcessor::allowTestFaultsForTest(true);
        caw::isolation::setIsolatedHostModeForTest("hang-load");
        const auto t = Clock::now();
        CHECK(!ok(e.setProject(constantTrack({}))));
        CHECK(ms(t) < 2000);
        IsolatedModuleProcessor::allowTestFaultsForTest(false);
        caw::isolation::setIsolatedHostModeForTest("");
    }
    caw::isolation::setIsolatedLimitsForTest({});
    CHECK_EQ(caw::isolation::liveIsolatedHosts(), 0u);
}

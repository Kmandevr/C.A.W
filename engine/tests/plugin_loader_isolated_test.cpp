// The plug-in loader's Isolated path (CAW_ISOLATED_HOST): CLAP and VST3 plug-ins listed, described and played in caw_plugin_host.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "engine.h"
#include "isolation/isolated_module.h"
#include "json.h"
#include "plugin_loader.h"
#include "project.h"
#include "scan/sha256.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;
using caw::isolation::IsolatedModuleProcessor;
using caw::isolation::kIsolatedLatencyFrames;
namespace fs = std::filesystem;

namespace {

constexpr const char* kGain = "org.example.caw-loader.gain";  // CLAP: parameter "7" a gain 0..4, "9" a latency
constexpr const char* kInvert = "org.example.caw-loader.invert";
constexpr int kTestBlock = 64;
const double kCentre = std::cos(3.14159265358979323846 / 4.0);  // the pan law at centre

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

// Two free-running sines: "a" through `components`, "b" plain (the compensation delays it with "a").
ProjectSpec twoTracks(std::vector<ComponentSpec> components) {
    using cawtest::Shape;
    return cawtest::testSignalProject(
        {cawtest::testSignalLayer("a", Shape::Sine, {{"freq", 440.0}, {"level", 0.5}}, std::move(components)),
         cawtest::testSignalLayer("b", Shape::Sine, {{"freq", 220.0}, {"level", 0.25}})},
        120, 4);
}

// One track playing a constant 0.5 through `components`.
ProjectSpec constantTrack(std::vector<ComponentSpec> components) {
    return cawtest::testSignalProject(
        {cawtest::testSignalLayer("t", cawtest::Shape::Dc, {{"level", 0.5}}, std::move(components))}, 120, 4);
}

// Blocks as the device would call back; with `wait`, each once every isolated host has answered the block before it
// (the engine never waits; only this stand-in for the device does).
void run(Engine& e, int blocks, std::vector<float>& l, std::vector<float>& r, bool wait = true) {
    float bl[kTestBlock], br[kTestBlock];
    for (int b = 0; b < blocks; ++b) {
        e.process(bl, br, kTestBlock);
        l.insert(l.end(), bl, bl + kTestBlock);
        r.insert(r.end(), br, br + kTestBlock);
        if (wait) CHECK(IsolatedModuleProcessor::waitForHostsForTest(5000));
    }
}

// The worst difference between the isolated render and the in-process one `late` frames later.
double worstAgainst(const std::vector<float>& tl, const std::vector<float>& tr, const std::vector<float>& il,
                    const std::vector<float>& ir, std::size_t late) {
    double worst = 0.0;
    for (std::size_t i = 0; i + late < il.size() && i < tl.size(); ++i)
        worst = std::max({worst, static_cast<double>(std::fabs(il[i + late] - tl[i])),
                          static_cast<double>(std::fabs(ir[i + late] - tr[i]))});
    return worst;
}

std::string fileSha256(const char* path) {
    std::ifstream in(path, std::ios::binary);
    const std::vector<uint8_t> bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    return caw::scan::sha256Hex(bytes);
}

IsolatedModuleProcessor* lastLive() {
    const auto live = IsolatedModuleProcessor::liveForTest();
    return live.empty() ? nullptr : live.back();
}

uint64_t misses(IsolatedModuleProcessor* p) {
    return p && p->host() ? p->host()->exchange().stats().misses.load() : ~uint64_t{0};
}

std::vector<uint8_t> firstState(const std::string& statesJson) {
    Json j;
    std::string error;
    std::vector<uint8_t> out;
    if (!parseJson(statesJson, j, error)) return out;
    const Json* list = j.get("components");
    if (!list || list->arr.empty() || !list->arr[0].boolean("ok", false)) return out;
    base64Decode(list->arr[0].string("state"), out);
    return out;
}

fs::path scratch(const std::string& name) {
    const fs::path dir = fs::temp_directory_path() / "caw-plugin-loader-isolated-test";
    fs::create_directories(dir);
    return dir / name;
}

// The in-process (Trusted) and isolated renders of `project`, `blocks` engine blocks each (the isolated one longer
// by the extra latency, so its last blocks play the in-process render's last). `late` gets the isolated track's
// extra latency, as each engine reports it.
void renderBoth(const std::string& path, PluginFormat format, const ProjectSpec& project, int blocks,
                std::vector<float>& tl, std::vector<float>& tr, std::vector<float>& il, std::vector<float>& ir,
                int64_t& late) {
    Engine trusted(48000), isolated(48000);
    PluginLoader inProcess(trusted), host(isolated);
    CHECK(inProcess.load(path, format, NativeModuleTrust::Trusted).ok);
    const PluginLoadResult r = host.load(path, format, NativeModuleTrust::Isolated);
    if (!r.ok) std::fprintf(stderr, "isolated load: %s\n", r.message.c_str());
    CHECK(r.ok);
    for (Engine* e : {&trusted, &isolated}) {
        e->setMasterBypass(true);
        CHECK(ok(e->setProject(project)));
        e->play();
    }
    late = isolated.layerLatency("a") - trusted.layerLatency("a");
    run(trusted, blocks, tl, tr, false);
    run(isolated, blocks + static_cast<int>(late) / kTestBlock, il, ir);
    CHECK_EQ(misses(lastLive()), 0u);
}

}  // namespace

// Isolated loads a CLAP file: the host lists and describes each plug-in (nothing of the file runs here), every one is
// registered with the exchange's delay more latency than the plug-in reports, and no instance lives until a project
// plays one.
TEST(plugin_loader_isolated_loads_a_clap_file_in_the_host) {
    Engine e(48000);
    PluginLoader loader(e);
    const PluginLoadResult r = loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated);
    if (!r.ok) std::fprintf(stderr, "isolated load: %s\n", r.message.c_str());
    CHECK(r.ok);
    CHECK(r.error == PluginLoadError::None);
    CHECK_EQ(r.sha256.size(), size_t(64));
    CHECK(!r.scanVerdict.empty() && r.scanVerdict != "blocked");
    CHECK_EQ(r.plugins.size(), size_t(2));
    if (r.plugins.size() == 2) {
        CHECK_EQ(r.plugins[0].id, std::string(kGain));
        CHECK_EQ(r.plugins[0].name, std::string("Loader gain"));
        CHECK_EQ(r.plugins[0].role, std::string("effect"));
        CHECK_EQ(r.plugins[0].format, std::string("clap"));
        CHECK_EQ(r.plugins[0].latency, 0u);
        CHECK_EQ(r.plugins[1].id, std::string(kInvert));
    }
    auto gain = e.createNativeComponent(kGain);
    CHECK(gain != nullptr);
    if (gain) {
        CHECK_EQ(gain->descriptor().latencyFrames, kIsolatedLatencyFrames);
        CHECK_EQ(gain->descriptor().parameterCount, 2u);
        CHECK_EQ(std::string(gain->descriptor().parameters[0].id), std::string("7"));
        CHECK_EQ(gain->descriptor().portCount, 2u);  // a stereo input and a stereo output
    }
    CHECK_EQ(loader.liveInstances(), size_t(0));  // nothing of the file was opened in this process
    CHECK(loader.unload(CAW_LOADER_FIXTURE).error == PluginLoadError::InUse);  // an instance lives
    gain.reset();
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated).error ==
          PluginLoadError::AlreadyLoaded);
    CHECK(loader.unload(CAW_LOADER_FIXTURE).ok);
    CHECK(e.createNativeComponent(kGain) == nullptr);
}

// The isolated plug-in's mix is the in-process one, the exchange's delay later: bit for bit here (the host runs the
// same adapter on the same floats; the bound allows 1e-6, as for components), before and after a parameter change.
TEST(plugin_loader_isolated_clap_nulls_against_the_trusted_render) {
    Engine trusted(48000), isolated(48000);
    PluginLoader inProcess(trusted), host(isolated);
    CHECK(inProcess.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(host.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
    for (Engine* e : {&trusted, &isolated}) {
        e->setMasterBypass(true);
        CHECK(ok(e->setProject(twoTracks({{kGain, {{"7", 2.0}}}}))));
        e->play();
    }
    const int64_t late = isolated.layerLatency("a") - trusted.layerLatency("a");
    CHECK_EQ(late, static_cast<int64_t>(kIsolatedLatencyFrames));
    std::vector<float> tl, tr, il, ir;
    run(trusted, 40, tl, tr, false);
    run(isolated, 40, il, ir);
    for (Engine* e : {&trusted, &isolated}) CHECK(e->setComponentParam("a", 0, "7", 3.0));
    run(trusted, 40, tl, tr, false);
    run(isolated, 40 + static_cast<int>(late) / kTestBlock, il, ir);
    const double worst = worstAgainst(tl, tr, il, ir, static_cast<std::size_t>(late));
    if (worst > 1e-6) std::fprintf(stderr, "isolated clap null: worst %g\n", worst);
    CHECK(worst <= 1e-6);
    for (std::size_t i = 0; i < kIsolatedLatencyFrames; ++i) CHECK_EQ(il[i], 0.0f);
    // The change was heard: gain 3 after gain 2.
    float before = 0.0f, after = 0.0f;
    for (std::size_t i = 20 * kTestBlock; i < 40 * kTestBlock; ++i) before = std::max(before, std::fabs(tl[i]));
    for (std::size_t i = 60 * kTestBlock; i < 80 * kTestBlock; ++i) after = std::max(after, std::fabs(tl[i]));
    CHECK(after > before * 1.2f);
    CHECK_EQ(misses(lastLive()), 0u);
}

// A plug-in's state is saved from its host while it plays, kept through a host crash (the restarted host gets it
// and the parameters back) and carried by a saved project into a new engine, whose new host carries on from it.
TEST(plugin_loader_isolated_state_survives_a_host_restart_and_a_saved_project) {
    std::vector<uint8_t> saved;
    {
        IsolatedModuleProcessor::allowTestFaultsForTest(true);
        Engine e(48000);
        e.setMasterBypass(true);
        PluginLoader loader(e);
        CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
        CHECK(ok(e.setProject(constantTrack({{kGain, {}}}))));
        IsolatedModuleProcessor::allowTestFaultsForTest(false);
        e.play();
        CHECK(e.setComponentParam("t", 0, "7", 3.0));
        std::vector<float> l, r;
        run(e, 30, l, r);
        CHECK_NEAR(l.back(), 1.5 * kCentre, 1e-5);
        saved = firstState(e.componentStatesJson("t"));
        CHECK_EQ(saved.size(), size_t(16));  // the plug-in's own bytes: gain and latency, two doubles
        IsolatedModuleProcessor* p = lastLive();
        CHECK(p && p->host());
        if (!p || !p->host()) return;
        std::string error;
        CHECK(p->host()->sendTestFault(caw::isolation::ControlFault::Crash, 0, &error));
        const auto until = std::chrono::steady_clock::now() + std::chrono::seconds(10);
        while (std::chrono::steady_clock::now() < until &&
               !(p->host()->status().crashes >= 1 && p->host()->state() == caw::isolation::HostState::Running)) {
            run(e, 1, l, r, false);
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        CHECK(p->host()->status().crashes >= 1);
        CHECK(p->host()->state() == caw::isolation::HostState::Running);
        run(e, 20, l, r);
        CHECK_NEAR(l.back(), 1.5 * kCentre, 1e-5);
        CHECK(firstState(e.componentStatesJson("t")) == saved);  // asked of the restarted host
    }
    // Another session: the project carries the values and the plug-in's state to a new host.
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
    ComponentSpec gain{kGain, {{"7", 3.0}}};
    gain.hasState = true;
    gain.stateVersion = 1;
    gain.state = saved;
    CHECK(ok(e.setProject(constantTrack({gain}))));
    e.play();
    std::vector<float> l, r;
    run(e, 20, l, r);
    CHECK_NEAR(l.back(), 1.5 * kCentre, 1e-5);
    CHECK(firstState(e.componentStatesJson("t")) == saved);
}

// A crash in the host: the track plays dry while the host restarts, the engine keeps calling back and the other
// track is untouched; then the plug-in plays again. A host that keeps crashing leaves the track dry for good.
TEST(plugin_loader_isolated_host_crash_leaves_the_track_dry_not_the_engine_dead) {
    IsolatedModuleProcessor::allowTestFaultsForTest(true);
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
    CHECK(ok(e.setProject(constantTrack({{kGain, {{"7", 2.0}}}}))));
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
    CHECK(p->host()->state() == caw::isolation::HostState::Running);
    run(e, 20, l, r);
    CHECK_NEAR(l.back(), wet, 1e-5);
    for (float v : l) CHECK(std::isfinite(v));
}

// Refusals: a blocking scan before any host starts; reserved, malformed and duplicate ids before any plug-in is made
// (the reserved fixture aborts when one is made); a plug-in the host can't run (an instrument) refuses the whole file
// with an error naming it; a host that finds another file than the one scanned refuses it.
TEST(plugin_loader_isolated_refuses_a_file_whole_and_names_the_problem) {
    Engine e(48000);
    PluginLoader loader(e);
    const fs::path bogus = scratch("bogus.clap");
    {
        std::ofstream out(bogus, std::ios::binary);
        out << "not a shared library";
    }
    const PluginLoadResult blocked = loader.load(bogus.string(), PluginFormat::Clap, NativeModuleTrust::Isolated);
    CHECK(!blocked.ok && blocked.error == PluginLoadError::ScanBlocked);
    CHECK_EQ(blocked.scanVerdict, std::string("blocked"));
    CHECK(IsolatedModuleProcessor::liveForTest().empty());

    const PluginLoadResult reserved = loader.load(CAW_HOSTING_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated);
    CHECK(!reserved.ok && reserved.error == PluginLoadError::ReservedId);
    CHECK(reserved.message.find("org.caw.tests.hosting.") != std::string::npos);
#ifdef CAW_LOADER_RESERVED
    const PluginLoadResult upper = loader.load(CAW_LOADER_RESERVED, PluginFormat::Clap, NativeModuleTrust::Isolated);
    CHECK(!upper.ok && upper.error == PluginLoadError::ReservedId);
    CHECK(upper.message.find("ORG.CAW.loader.gain") != std::string::npos);
#endif
    // The same plug-ins registered by another loader (Trusted): every id is a duplicate, nothing more registered.
    PluginLoader trusted(e);
    CHECK(trusted.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    const PluginLoadResult dup = loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated);
    CHECK(!dup.ok && dup.error == PluginLoadError::DuplicateId);
    CHECK(trusted.unload(CAW_LOADER_FIXTURE).ok);

#if defined(CAW_VST3_BUNDLE) && CAW_PLUGIN_HOSTING_VST3
    // C.A.W's exported test bundle holds an effect, an instrument and a transport reader: the instrument refuses it all.
    const PluginLoadResult bundle = loader.load(CAW_VST3_BUNDLE, PluginFormat::Vst3, NativeModuleTrust::Isolated);
    CHECK(!bundle.ok && bundle.error == PluginLoadError::LoadFailed);
    CHECK(bundle.message.find("can't run Isolated") != std::string::npos);
    CHECK(bundle.message.find("notes or MIDI") != std::string::npos);
    CHECK(bundle.plugins.empty());
    CHECK(e.nativeComponentsJson().find("\"vst3.") == std::string::npos);
#endif

    // The host checks the file it opens against the engine's scan.
    caw::isolation::IsolatedConfig c;
    c.hostPath = caw::isolation::isolatedHostPath();
    c.libraryPath = CAW_LOADER_FIXTURE;
    c.componentId = kGain;
    c.format = caw::isolation::LoadFormat::Clap;
    c.maxFrames = 512;
    c.librarySha256 = std::string(64, 'a');
    caw::isolation::IsolatedProcessor wrong;
    std::string error;
    CHECK(!wrong.start(c, &error));
    CHECK(error.find("SHA-256") != std::string::npos);
    std::vector<caw::isolation::ListedPlugin> listed;
    std::vector<std::string> skipped;
    CHECK(!wrong.list(c, &listed, &skipped, &error));
    CHECK(error.find("SHA-256") != std::string::npos && listed.empty());
    // For a plug-in the host never opens a file without the check: an empty or malformed SHA-256 is refused.
    for (const std::string& bad : {std::string(), std::string(63, 'a'), std::string(64, 'g')}) {
        c.librarySha256 = bad;
        CHECK(!wrong.start(c, &error));
        CHECK(error.find("SHA-256") != std::string::npos);
        CHECK(!wrong.list(c, &listed, &skipped, &error));
        CHECK(error.find("SHA-256") != std::string::npos);
    }
    // Asked for a plug-in the file does not hold: refused by the host.
    c.librarySha256 = fileSha256(CAW_LOADER_FIXTURE);
    c.componentId = "org.example.caw-loader.missing";
    CHECK(!wrong.start(c, &error));
    CHECK(error.find("org.example.caw-loader.missing") != std::string::npos);
    CHECK(IsolatedModuleProcessor::liveForTest().empty());
}

#if defined(CAW_VST3_MINIMAL_BUNDLE) && CAW_PLUGIN_HOSTING_VST3
// A VST3 bundle (the minimal example: a stereo pass-through) loads Isolated with its vst3.<class id> and plays the
// in-process render, the exchange's delay later.
TEST(plugin_loader_isolated_vst3_nulls_against_the_trusted_render) {
    std::string id;
    {
        Engine e(48000);
        PluginLoader loader(e);
        const PluginLoadResult r = loader.load(CAW_VST3_MINIMAL_BUNDLE, PluginFormat::Vst3, NativeModuleTrust::Isolated);
        if (!r.ok) std::fprintf(stderr, "isolated vst3 load: %s\n", r.message.c_str());
        CHECK(r.ok);
        CHECK_EQ(r.plugins.size(), size_t(1));
        if (r.plugins.empty()) return;
        id = r.plugins[0].id;
        CHECK(id.rfind("vst3.", 0) == 0 && id.size() == 5 + 32);
        CHECK_EQ(r.plugins[0].format, std::string("vst3"));
        CHECK_EQ(r.plugins[0].role, std::string("effect"));
    }
    std::vector<float> tl, tr, il, ir;
    int64_t late = 0;
    renderBoth(CAW_VST3_MINIMAL_BUNDLE, PluginFormat::Vst3, twoTracks({{id, {}}}), 60, tl, tr, il, ir, late);
    CHECK_EQ(late, static_cast<int64_t>(kIsolatedLatencyFrames));
    const double worst = worstAgainst(tl, tr, il, ir, static_cast<std::size_t>(late));
    if (worst > 1e-6) std::fprintf(stderr, "isolated vst3 null: worst %g\n", worst);
    CHECK(worst <= 1e-6);
    float peak = 0.0f;
    for (float v : il) peak = std::max(peak, std::fabs(v));
    CHECK(peak > 0.1f);  // it played
}
#endif

#ifdef CAW_LOADER_DELAY
namespace {

constexpr const char* kDelay = "org.example.caw-loader.delay";  // state: its delay (and latency); "7" a gain 0..4

ComponentSpec delayWithState(uint32_t frames, std::vector<std::pair<std::string, double>> params = {}) {
    ComponentSpec c{kDelay, std::move(params)};
    c.hasState = true;
    c.stateVersion = 1;
    c.state = {static_cast<uint8_t>(frames), static_cast<uint8_t>(frames >> 8), static_cast<uint8_t>(frames >> 16),
               static_cast<uint8_t>(frames >> 24)};
    return c;
}

// Runs the loader's pump (as the app's timer would, off the audio thread) until the track's latency is `want`.
bool pumpUntil(Engine& e, PluginLoader& loader, int64_t want) {
    for (int tries = 0; tries < 200; ++tries) {
        loader.idle();
        if (e.layerLatency("a") == want) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    std::fprintf(stderr, "latency %lld, wanted %lld\n", static_cast<long long>(e.layerLatency("a")),
                 static_cast<long long>(want));
    return false;
}

}  // namespace

// A1: the latency a plug-in's state sets is compensated, Isolated as Trusted: the project's state when it is built,
// a state loaded while it plays (the loader's pump asks the host), and the same after a host restart.
TEST(plugin_loader_isolated_state_sets_the_latency_and_the_engine_compensates) {
    IsolatedModuleProcessor::allowTestFaultsForTest(true);
    Engine trusted(48000), isolated(48000);
    PluginLoader inProcess(trusted), host(isolated);
    CHECK(inProcess.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    const PluginLoadResult r = host.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Isolated);
    if (!r.ok) std::fprintf(stderr, "isolated load: %s\n", r.message.c_str());
    CHECK(r.ok);
    for (Engine* e : {&trusted, &isolated}) {
        e->setMasterBypass(true);
        CHECK(ok(e->setProject(twoTracks({delayWithState(300)}))));
    }
    // The isolated instance asked its host at build, after the state: compensated from the first block.
    CHECK_EQ(isolated.layerLatency("a"), int64_t(300 + kIsolatedLatencyFrames));
    CHECK(pumpUntil(trusted, inProcess, 300));
    CHECK_EQ(host.idle(), 0u);  // nothing new for the pump
    // Compensated alike, the two renders null the exchange's delay apart (the plain track "b" waits for "a" in both),
    // before and after a gain change.
    for (Engine* e : {&trusted, &isolated}) e->play();
    std::vector<float> tl, tr, il, ir;
    run(trusted, 40, tl, tr, false);
    run(isolated, 40, il, ir);
    for (Engine* e : {&trusted, &isolated}) CHECK(e->setComponentParam("a", 0, "7", 2.5));  // between blocks
    run(trusted, 40, tl, tr, false);
    run(isolated, 40 + static_cast<int>(kIsolatedLatencyFrames) / kTestBlock, il, ir);
    const double worst = worstAgainst(tl, tr, il, ir, kIsolatedLatencyFrames);
    if (worst > 1e-6) std::fprintf(stderr, "isolated delay null: worst %g\n", worst);
    CHECK(worst <= 1e-6);
    // A state loaded while it plays: the host loads it without stopping, the pump finds the new latency.
    const ComponentSpec shorter = delayWithState(100);
    for (Engine* e : {&trusted, &isolated})
        CHECK(e->setComponentState("a", 0, shorter.state.data(), shorter.state.size(), 1));
    CHECK(pumpUntil(trusted, inProcess, 100));
    CHECK(pumpUntil(isolated, host, 100 + kIsolatedLatencyFrames));
    CHECK_EQ(isolated.midiOutDelayFrames(), int64_t(100 + kIsolatedLatencyFrames));
    // A restarted host gets the state back: the same latency, nothing for the pump to change.
    IsolatedModuleProcessor* p = lastLive();
    CHECK(p && p->host());
    if (!p || !p->host()) return;
    std::string error;
    const bool faulted = p->host()->sendTestFault(caw::isolation::ControlFault::Crash, 0, &error);
    if (!faulted) std::fprintf(stderr, "fault: %s\n", error.c_str());
    CHECK(faulted);
    const auto until = std::chrono::steady_clock::now() + std::chrono::seconds(10);
    while (std::chrono::steady_clock::now() < until &&
           !(p->host()->status().crashes >= 1 && p->host()->state() == caw::isolation::HostState::Running)) {
        run(isolated, 1, il, ir, false);
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    IsolatedModuleProcessor::allowTestFaultsForTest(false);
    CHECK(p->host()->state() == caw::isolation::HostState::Running);
    CHECK_EQ(host.idle(), 0u);
    CHECK_EQ(isolated.layerLatency("a"), int64_t(100 + kIsolatedLatencyFrames));
}

// A4: a stateful plug-in (a delay and a low-pass carried across blocks) on a sine, its gain moved by a lane (a ramp),
// plays as in process, the exchange's delay later. The host runs the same block size
// as the engine's chain (kMaxBlock), so the plug-in sees the same blocks.
TEST(plugin_loader_isolated_stateful_plugin_follows_automation_as_trusted) {
    ProjectSpec p = twoTracks({delayWithState(37)});
    ProjectAutomationLaneSpec lane;
    lane.targetType = "component";
    lane.moduleId = "a";
    lane.component = 0;
    lane.target = "7";
    lane.points = {{0, 0.0}, {2, 4.0}};  // over two 16ths: 12000 frames at 120 bpm
    p.automation.push_back(lane);
    Engine trusted(48000), isolated(48000);
    PluginLoader inProcess(trusted), host(isolated);
    CHECK(inProcess.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(host.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
    for (Engine* e : {&trusted, &isolated}) {
        e->setMasterBypass(true);
        CHECK(ok(e->setProject(p)));
    }
    CHECK(pumpUntil(trusted, inProcess, 37));
    CHECK_EQ(isolated.layerLatency("a"), int64_t(37 + kIsolatedLatencyFrames));
    for (Engine* e : {&trusted, &isolated}) e->play();
    std::vector<float> tl, tr, il, ir;
    run(trusted, 250, tl, tr, false);
    run(isolated, 250, il, ir);
    const double worst = worstAgainst(tl, tr, il, ir, kIsolatedLatencyFrames);
    // The CLAP adapter hands a plug-in each parameter's value at the block's first frame, in process and in the host
    // alike (the host's events every 8 frames resolve to the same value there), so the ramp nulls exactly.
    if (worst > 1e-6) std::fprintf(stderr, "isolated stateful ramp: worst %g\n", worst);
    CHECK(worst <= 1e-6);
    float peak = 0.0f;
    for (std::size_t i = tl.size() - 4000; i < tl.size(); ++i) peak = std::max(peak, std::fabs(tl[i]));
    CHECK(peak > 0.5f);  // it ramped up: gain 4 on a 0.5 sine through the low-pass
    CHECK_EQ(misses(lastLive()), 0u);
}

// A latency the plug-in changes while it plays (the fixture's "9", reported from its main thread in the host): the
// loader's pump asks the host and the engine recompensates, as for Trusted.
TEST(plugin_loader_isolated_pump_recompensates_a_latency_change) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
    CHECK(ok(e.setProject(twoTracks({{kGain, {}}}))));
    e.play();
    std::vector<float> l, r;
    run(e, 8, l, r);
    CHECK_EQ(loader.idle(), 0u);
    CHECK_EQ(e.layerLatency("a"), int64_t(kIsolatedLatencyFrames));
    CHECK(e.setComponentParam("a", 0, "9", 256.0));
    bool changed = false;
    for (int tries = 0; tries < 200 && !changed; ++tries) {
        run(e, 1, l, r);
        changed = loader.idle() > 0;
        if (!changed) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    CHECK(changed);
    CHECK_EQ(e.layerLatency("a"), int64_t(256 + kIsolatedLatencyFrames));
    CHECK_EQ(loader.idle(), 0u);  // nothing new
    CHECK_EQ(misses(lastLive()), 0u);
}

// A5: an offline render (setProjectOffline on the offline mix pool, as an export's engine renders, 512-frame chunks as
// fast as they go) with an Isolated plug-in waits for each answer: no misses, the Trusted render's sound the exchange's
// delay later, and the same samples on a second pass. (caw_render's own engine has no plug-ins registered at all:
// docs/engine.md "Isolated plug-ins".)
TEST(plugin_loader_isolated_offline_render_waits_and_repeats_exactly) {
    auto render = [](Engine& e, int chunks, std::vector<float>& l, std::vector<float>& r) {
        constexpr int kChunk = 512;
        float bl[kChunk], br[kChunk];
        for (int c = 0; c < chunks; ++c) {
            e.process(bl, br, kChunk);
            l.insert(l.end(), bl, bl + kChunk);
            r.insert(r.end(), br, br + kChunk);
        }
    };
    const ProjectSpec p = twoTracks({delayWithState(37, {{"7", 2.0}})});
    Engine trusted(48000);
    PluginLoader inProcess(trusted);
    CHECK(inProcess.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    trusted.setMasterBypass(true);
    CHECK(ok(trusted.setProject(p)));
    CHECK(pumpUntil(trusted, inProcess, 37));
    trusted.play();
    std::vector<float> tl, tr;
    render(trusted, 60, tl, tr);
    std::vector<float> first;
    for (int pass = 0; pass < 2; ++pass) {
        Engine e(48000);
        PluginLoader host(e);
        CHECK(host.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
        e.useOfflineMixPool();
        e.setMasterBypass(true);
        CHECK(ok(e.setProjectOffline(p)));
        CHECK_EQ(e.layerLatency("a"), int64_t(37 + kIsolatedLatencyFrames));
        e.play();
        std::vector<float> il, ir;
        render(e, 61, il, ir);
        CHECK_EQ(misses(lastLive()), 0u);
        const double worst = worstAgainst(tl, tr, il, ir, kIsolatedLatencyFrames);
        if (worst > 1e-6) std::fprintf(stderr, "isolated offline: worst %g\n", worst);
        CHECK(worst <= 1e-6);
        float peak = 0.0f;
        for (float v : il) peak = std::max(peak, std::fabs(v));
        CHECK(peak > 0.1f);
        if (pass == 0) first = il;
        else CHECK(il == first);
    }
}
#endif

#if defined(CAW_LOADER_RESTART)
// A CLAP plug-in's request_restart in the isolated host: the host deactivates and activates it again on its main
// thread, its audio thread kept out meanwhile (those blocks silent, never missed); the state and parameter values
// stay and the pump compensates the latency the new activation reports.
TEST(plugin_loader_isolated_host_acts_on_a_clap_restart) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    const PluginLoadResult loaded = loader.load(CAW_LOADER_RESTART, PluginFormat::Clap, NativeModuleTrust::Isolated);
    if (!loaded.ok) std::fprintf(stderr, "isolated load: %s\n", loaded.message.c_str());
    CHECK(loaded.ok);
    if (!loaded.ok) return;
    ComponentSpec c{"org.example.caw-loader.restart", {{"7", 2.0}}};
    const double v[5] = {2.0, 0.0, 0.0, 42.0, 0.0};  // gain, next latency, no output, tag, activations (a load reads 5)
    c.hasState = true;
    c.stateVersion = 1;
    c.state.assign(reinterpret_cast<const uint8_t*>(v), reinterpret_cast<const uint8_t*>(v) + sizeof(v));
    CHECK(ok(e.setProject(twoTracks({c}))));
    e.play();
    std::vector<float> l, r;
    run(e, 8, l, r);
    CHECK_EQ(e.layerLatency("a"), int64_t(kIsolatedLatencyFrames));
    auto values = [&] {
        const std::vector<uint8_t> bytes = firstState(e.componentStatesJson("a"));
        std::vector<double> out(bytes.size() / sizeof(double));
        if (!out.empty()) std::memcpy(out.data(), bytes.data(), out.size() * sizeof(double));
        return out;
    };
    const std::vector<double> before = values();
    CHECK_EQ(before.size(), size_t(6));
    CHECK(e.setComponentParam("a", 0, "11", 256.0));
    bool compensated = false;
    for (int tries = 0; tries < 400 && !compensated; ++tries) {
        run(e, 1, l, r);
        loader.idle();
        compensated = e.layerLatency("a") == int64_t(256 + kIsolatedLatencyFrames);
        if (!compensated) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    CHECK(compensated);
    CHECK_EQ(misses(lastLive()), 0u);
    const std::vector<double> after = values();
    CHECK_EQ(after.size(), size_t(6));
    if (before.size() == 6 && after.size() == 6) {
        CHECK_EQ(after[0], 2.0);
        CHECK_EQ(after[1], 256.0);
        CHECK_EQ(after[3], 42.0);             // the same instance
        CHECK_EQ(after[4], before[4] + 1.0);  // activated once more
        CHECK_EQ(after[5], 0.0);              // no block while it was inactive
    }
    // It plays on: the sine through gain 2, every sample finite.
    l.clear();
    r.clear();
    run(e, 200, l, r);
    float peak = 0.0f;
    bool finite = true;
    for (float x : l) {
        finite = finite && std::isfinite(x);
        peak = std::max(peak, std::fabs(x));
    }
    CHECK(finite);
    CHECK(peak > 0.5f);
    CHECK_EQ(misses(lastLive()), 0u);
}
#endif


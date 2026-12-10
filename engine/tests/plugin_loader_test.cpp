// The plug-in loader (src/plugin_loader.h): trust and scan refusals, CLAP and VST3 plug-ins loaded Trusted and played, state, ids, unload, latency.
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#if defined(__linux__)
#include <link.h>
#endif
#if !defined(_WIN32)
#include <sys/stat.h>
#endif

#include "component_file.h"
#include "engine.h"
#include "json.h"
#include "plugin_loader.h"
#include "project.h"
#include "scan/plugin_scan.h"
#include "scan/sha256.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;
namespace fs = std::filesystem;

namespace {

constexpr const char* kGain = "org.example.caw-loader.gain";
constexpr const char* kInvert = "org.example.caw-loader.invert";
const double kCentre = std::cos(3.14159265358979323846 / 4.0);  // the pan law at centre

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

void runLast(Engine& e, int frames, float& left, float& right) {
    std::vector<float> l(64), r(64);
    for (int done = 0; done < frames; done += 64) e.process(l.data(), r.data(), 64);
    left = l.back();
    right = r.back();
}

// A held DC of 0.5 through `components`; the master bypassed, so the output is exact.
ProjectSpec dcProject(std::vector<ComponentSpec> components, bool second = false) {
    ProjectSpec p;
    p.bpm = 120;
    p.loopBars = 1;
    p.master = 1.0;
    p.modules.push_back({"hold", "---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"});
    p.layers.push_back(cawtest::testSignalNotesLayer("t", cawtest::Shape::Dc, "hold", {{"level", 0.5}}, std::move(components)));
    if (second) p.layers.push_back(cawtest::testSignalNotesLayer("u", cawtest::Shape::Dc, "hold", {{"level", 0.25}}));
    return p;
}

fs::path scratch(const std::string& name) {
    const fs::path dir = fs::temp_directory_path() / "caw-plugin-loader-test";
    fs::create_directories(dir);
    return dir / name;
}

std::vector<uint8_t> firstState(const std::string& statesJson) {
    const std::string key = "\"state\":\"";
    const size_t at = statesJson.find(key);
    std::vector<uint8_t> out;
    if (at == std::string::npos) return out;
    const size_t end = statesJson.find('"', at + key.size());
    base64Decode(std::string_view(statesJson).substr(at + key.size(), end - at - key.size()), out);
    return out;
}

}  // namespace

TEST(plugin_loader_refuses_blocked_and_isolated_before_reading_anything) {
    Engine e(48000);
    PluginLoader loader(e);
    // A path that does not exist: the refusal comes from the trust alone, never from reading the file.
    const PluginLoadResult blocked = loader.load("/no/such/plug-in.clap", PluginFormat::Clap, NativeModuleTrust::Blocked);
    CHECK(!blocked.ok && blocked.error == PluginLoadError::Blocked);
    CHECK(blocked.sha256.empty() && blocked.scanVerdict.empty());
    // Isolated, in a build without the isolated host (CAW_ISOLATED_HOST), is refused before the file is read
    // (plugin_loader_isolated_test.cpp covers the build with it).
    if (!PluginLoader::isolationAvailable()) {
        const PluginLoadResult isolated =
            loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated);
        CHECK(!isolated.ok && isolated.error == PluginLoadError::IsolationUnavailable);
        CHECK(isolated.sha256.empty());
    }
    CHECK(e.nativeComponentsJson().find(kGain) == std::string::npos);
    const PluginLoadResult unknown =
        loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, static_cast<NativeModuleTrust>(7));
    CHECK(unknown.error == PluginLoadError::InvalidArgument);
    CHECK(loader.load("", PluginFormat::Clap, NativeModuleTrust::Trusted).error == PluginLoadError::InvalidArgument);
    const std::string json = pluginLoadJson(blocked);
    CHECK(json.find("\"ok\":false") != std::string::npos && json.find("\"errorCode\":1") != std::string::npos);
}

TEST(plugin_loader_refuses_a_blocking_scan_before_opening_the_file) {
    Engine e(48000);
    PluginLoader loader(e);
    // Not a library the scan reads: blocked (malformed), so it is never handed to the system loader.
    const fs::path bogus = scratch("bogus.clap");
    {
        std::ofstream out(bogus, std::ios::binary);
        out << "this is not a shared library, and a loader that opened it would fail with a dlopen error";
    }
    const PluginLoadResult r = loader.load(bogus.string(), PluginFormat::Clap, NativeModuleTrust::Trusted);
    CHECK(!r.ok);
    CHECK(r.error == PluginLoadError::ScanBlocked);
    CHECK_EQ(r.scanVerdict, std::string("blocked"));
    CHECK(r.sha256.size() == 64);
    CHECK(r.message.find("dlopen") == std::string::npos);
    CHECK_EQ(loader.liveInstances(), size_t(0));
    // A missing file: the scan can't read it.
    const PluginLoadResult missing = loader.load(scratch("missing.clap").string(), PluginFormat::Clap,
                                                 NativeModuleTrust::Trusted);
    CHECK(missing.error == PluginLoadError::LoadFailed);
}

TEST(plugin_loader_loads_a_clap_file_trusted_and_lists_every_plugin) {
    Engine e(48000);
    PluginLoader loader(e);
    const PluginLoadResult r = loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted);
    CHECK(r.ok);
    CHECK(r.error == PluginLoadError::None);
    CHECK_EQ(r.sha256.size(), size_t(64));
    CHECK(r.scanVerdict != "blocked" && !r.scanVerdict.empty());
    CHECK_EQ(r.plugins.size(), size_t(2));
    if (r.plugins.size() == 2) {
        CHECK_EQ(r.plugins[0].id, std::string(kGain));
        CHECK_EQ(r.plugins[0].name, std::string("Loader gain"));
        CHECK_EQ(r.plugins[0].role, std::string("effect"));
        CHECK_EQ(r.plugins[0].format, std::string("clap"));
        CHECK_EQ(r.plugins[0].latency, 0u);
        CHECK_EQ(r.plugins[1].id, std::string(kInvert));
    }
    const std::string components = e.nativeComponentsJson();
    CHECK(components.find(kGain) != std::string::npos && components.find(kInvert) != std::string::npos);
    CHECK_EQ(loader.liveInstances(), size_t(0));  // the probes are gone
    const std::string json = pluginLoadJson(r);
    CHECK(json.find("\"plugins\":[{\"id\":\"org.example.caw-loader.gain\"") != std::string::npos);
    CHECK(json.find("\"format\":\"clap\"") != std::string::npos && json.find("\"latency\":0") != std::string::npos);
    // The same path again is refused; unload first.
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).error ==
          PluginLoadError::AlreadyLoaded);
}

// The SHA-256 the user's choice was made for (API 59): a file whose bytes hash otherwise is refused before it runs,
// Trusted or Isolated; the right one (any case) loads.
TEST(plugin_loader_refuses_a_file_that_is_not_the_one_the_choice_was_made_for) {
    Engine e(48000);
    PluginLoader loader(e);
    const std::string wrong(64, 'a');
    const PluginLoadResult t = loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted, wrong);
    CHECK(!t.ok);
    CHECK(t.error == PluginLoadError::LoadFailed);
    CHECK(t.message.find("SHA-256 differs") != std::string::npos);
    CHECK(t.plugins.empty());
    CHECK(e.nativeComponentsJson().find(kGain) == std::string::npos);
    if (PluginLoader::isolationAvailable()) {
        const PluginLoadResult i = loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated, wrong);
        CHECK(!i.ok);
        CHECK(i.message.find("SHA-256 differs") != std::string::npos);
        CHECK(e.nativeComponentsJson().find(kGain) == std::string::npos);
    }
    std::string upper = t.sha256;
    for (char& c : upper) c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
    CHECK_EQ(upper.size(), size_t(64));
    const PluginLoadResult r = loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted, upper);
    CHECK(r.ok);
    CHECK_EQ(r.sha256, t.sha256);
}

TEST(plugin_loader_plays_a_plugin_in_a_project_with_its_parameters) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(ok(e.setProject(dcProject({{kGain, {{"7", 2.0}}}}))));
    e.play();
    float l = 0, r = 0;
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.0 * kCentre, 1e-5);  // 0.5 times the plug-in's gain 2
    CHECK_NEAR(r, 1.0 * kCentre, 1e-5);
    CHECK_EQ(loader.liveInstances(), size_t(1));
    CHECK(e.setComponentParam("t", 0, "7", 3.0));
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.5 * kCentre, 1e-5);
    // Two plug-ins of the file in one chain.
    CHECK(ok(e.setProject(dcProject({{kGain, {{"7", 2.0}}}, {kInvert, {}}}))));
    runLast(e, 4096, l, r);
    CHECK_NEAR(l, -1.0 * kCentre, 1e-5);
}

TEST(plugin_loader_state_round_trips_through_a_saved_project) {
    std::vector<uint8_t> saved;
    {
        Engine e(48000);
        e.setMasterBypass(true);
        PluginLoader loader(e);
        CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
        CHECK(ok(e.setProject(dcProject({{kGain, {}}}))));
        e.play();
        float l = 0, r = 0;
        CHECK(e.setComponentParam("t", 0, "7", 3.0));
        runLast(e, 2048, l, r);
        CHECK_NEAR(l, 1.5 * kCentre, 1e-5);
        saved = firstState(e.componentStatesJson("t"));
        CHECK_EQ(saved.size(), size_t(16));  // the plug-in's own bytes: gain and latency, two doubles
    }
    // A new engine and loader (another session): the project carries the values and the plug-in's state.
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    ComponentSpec gain{kGain, {{"7", 3.0}}};
    gain.hasState = true;
    gain.stateVersion = 1;
    gain.state = saved;
    CHECK(ok(e.setProject(dcProject({gain}))));
    e.play();
    float l = 0, r = 0;
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.5 * kCentre, 1e-5);
    CHECK(firstState(e.componentStatesJson("t")) == saved);
}

TEST(plugin_loader_refuses_reserved_and_duplicate_ids_whole) {
    Engine e(48000);
    PluginLoader loader(e);
    // The hosting adapter's fixture names its plug-ins org.caw.tests.hosting.*: C.A.W's own namespace.
    const PluginLoadResult reserved = loader.load(CAW_HOSTING_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted);
    CHECK(!reserved.ok && reserved.error == PluginLoadError::ReservedId);
    CHECK(reserved.message.find("org.caw.tests.hosting.fpflip") != std::string::npos);
    CHECK(e.nativeComponentsJson().find("org.caw.tests.hosting") == std::string::npos);

    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    // A copy of the same file elsewhere lists the same ids: refused, and nothing of it stays registered.
    const fs::path copy = scratch("copy.clap");
    std::error_code ec;
    fs::copy_file(CAW_LOADER_FIXTURE, copy, fs::copy_options::overwrite_existing, ec);
    CHECK(!ec);
    const PluginLoadResult twice = loader.load(copy.string(), PluginFormat::Clap, NativeModuleTrust::Trusted);
    CHECK(!twice.ok && twice.error == PluginLoadError::DuplicateId);
    CHECK(twice.plugins.empty());
    CHECK(loader.unload(copy.string()).error == PluginLoadError::NotLoaded);
    // The first file's plug-ins are still there and play.
    CHECK(e.nativeComponentsJson().find(kInvert) != std::string::npos);
}

TEST(plugin_loader_unload_is_refused_while_a_project_plays_it_then_allowed) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    const PluginLoadResult loaded = loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted);
    CHECK(loaded.ok);
    ProjectSpec p = dcProject({{kInvert, {}}});
    CHECK(ok(e.setProject(p)));
    e.play();
    float l = 0, r = 0;
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, -0.5 * kCentre, 1e-5);

    const PluginUnloadResult busy = loader.unload(CAW_LOADER_FIXTURE);
    CHECK(!busy.ok && busy.error == PluginLoadError::InUse);
    // All or none: the gain, removed before the invert was found in use, is registered again.
    const std::string components = e.nativeComponentsJson();
    CHECK(components.find(kGain) != std::string::npos && components.find(kInvert) != std::string::npos);
    runLast(e, 512, l, r);
    CHECK_NEAR(l, -0.5 * kCentre, 1e-5);

    p.layers[0].components.clear();
    CHECK(ok(e.setProject(p)));
    runLast(e, 2048, l, r);
    e.setProject(p);  // drains what the audio thread retired
    CHECK(loader.unload("no-such-file").error == PluginLoadError::NotLoaded);
    std::string sha = loaded.sha256;
    for (char& c : sha) c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
    const PluginUnloadResult gone = loader.unload(sha);  // by its SHA-256, in either case
    CHECK(gone.ok);
    CHECK_EQ(gone.removed.size(), size_t(2));
    CHECK(e.nativeComponentsJson().find(kGain) == std::string::npos);
    CHECK_EQ(loader.liveInstances(), size_t(0));
    CHECK(pluginUnloadJson(gone).find("\"removed\":[\"org.example.caw-loader.gain\"") != std::string::npos);
    // Loaded again from the same path afterwards.
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
}

TEST(plugin_loader_recompensates_when_a_plugin_changes_its_latency) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(ok(e.setProject(dcProject({{kGain, {}}}, true))));
    e.play();
    float l = 0, r = 0;
    runLast(e, 512, l, r);
    CHECK_EQ(loader.idle(), 0u);
    CHECK_EQ(e.layerLatency("t"), int64_t(0));
    CHECK_EQ(e.midiOutDelayFrames(), int64_t(0));
    // The plug-in takes its latency parameter in a block and reports the change from the main thread.
    CHECK(e.setComponentParam("t", 0, "9", 256.0));
    runLast(e, 512, l, r);
    uint32_t changed = 0;
    for (int tries = 0; tries < 100 && !changed; ++tries) {
        changed = loader.idle();
        if (!changed) runLast(e, 64, l, r);
    }
    CHECK_EQ(changed, 1u);
    CHECK_EQ(e.layerLatency("t"), int64_t(256));
    CHECK_EQ(e.midiOutDelayFrames(), int64_t(256));  // the plain track "u" is now delayed to meet it
    CHECK_EQ(loader.idle(), 0u);  // nothing new
}

TEST(plugin_loader_instances_outlive_the_loader_and_the_file_closes_after_them) {
    Engine e(48000);
    e.setMasterBypass(true);
    {
        PluginLoader loader(e);
        CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
        CHECK(ok(e.setProject(dcProject({{kGain, {{"7", 2.0}}}}))));
    }
    e.play();
    float l = 0, r = 0;
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.0 * kCentre, 1e-5);  // the registry and the chain keep the file open
}

namespace {

// A scanned file for the dependency check: an ELF library with these needs, search paths and soname.
scan::FileScan elf(std::vector<std::string> needs, std::vector<std::string> paths = {}, std::string soname = {}) {
    auto r = std::make_shared<scan::Report>();
    r->format = scan::Format::Elf64;
    r->libraries = std::move(needs);
    r->searchPaths = std::move(paths);
    r->soname = std::move(soname);
    scan::FileScan f;
    f.ok = true;
    f.report = r;
    return f;
}

scan::PluginScan bundleScan(scan::FileScan binary, std::vector<scan::FileScan> siblings = {}) {
    scan::PluginScan s;
    s.resolved.ok = true;
    s.resolved.root = "/plugins/x.vst3";
    s.resolved.binary = "/plugins/x.vst3/Contents/x86_64-linux/x.so";
    s.resolved.name = "Contents/x86_64-linux/x.so";
    s.scan = std::move(binary);
    for (size_t i = 0; i < siblings.size(); ++i)
        s.siblings.push_back({"/plugins/x.vst3/Contents/x86_64-linux/lib" + std::to_string(i) + ".so",
                              "Contents/x86_64-linux/lib" + std::to_string(i) + ".so", std::move(siblings[i])});
    return s;
}

}  // namespace

TEST(plugin_loader_loads_only_dependencies_it_scanned_or_the_system_provides) {
    std::string why;
    std::vector<size_t> preload;
    // System libraries only: nothing to preload.
    CHECK(pluginDependenciesLoadable(bundleScan(elf({"libc.so.6", "libm.so.6"})), why, preload));
    CHECK(preload.empty());
    // A library of the bundle, by its soname, with an in-bundle $ORIGIN search path: preloaded.
    CHECK(pluginDependenciesLoadable(
        bundleScan(elf({"libc.so.6", "libdep.so.1"}, {"$ORIGIN:${ORIGIN}/lib"}), {elf({}, {}, "other.so"), elf({"libc.so.6"}, {}, "libdep.so.1")}),
        why, preload));
    CHECK_EQ(preload.size(), size_t(1));
    CHECK_EQ(preload.empty() ? size_t(9) : preload[0], size_t(1));
    // A library from nowhere scanned, one named by path, and search paths outside the bundle: refused, with a reason.
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({"libsomething-else.so.3"})), why, preload));
    CHECK(why.find("libsomething-else.so.3") != std::string::npos);
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({"/opt/x/libx.so"})), why, preload));
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({}, {"/opt/lib"})), why, preload));
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({}, {"$ORIGIN/../../../evil"})), why, preload));
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({}, {"lib"})), why, preload));
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({}, {"$ORIGIN:"})), why, preload));
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({}, {"$LIB"})), why, preload));
    // A sibling's own needs and search paths count too.
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({"libdep.so.1"}), {elf({"libz.so.1"}, {}, "libdep.so.1")}), why, preload));
    CHECK(!pluginDependenciesLoadable(bundleScan(elf({}), {elf({}, {"/usr/local/lib"}, "libdep.so.1")}), why, preload));
}

TEST(plugin_loader_refuses_a_reserved_id_in_any_case_before_making_an_instance) {
    Engine e(48000);
    PluginLoader loader(e);
    // The fixture aborts if any instance is made: the refusal must come from the listed ids alone.
    const PluginLoadResult r = loader.load(CAW_LOADER_RESERVED, PluginFormat::Clap, NativeModuleTrust::Trusted);
    CHECK(r.error == PluginLoadError::ReservedId);
    CHECK(r.plugins.empty());
    CHECK(!e.componentRegistered("org.example.caw-loader.invert"));
}

TEST(plugin_loader_defers_a_reset_to_the_next_block) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    // A rebuild that resets the plug-in (the same project set again) keeps it playing: the reset happens at the
    // start of a block on the audio thread, and the output stays exact.
    ProjectSpec p = dcProject({{kGain, {{"7", 2.0}}}});
    CHECK(ok(e.setProject(p)));
    e.play();
    float l = 0, r = 0;
    runLast(e, 2048, l, r);
    CHECK(ok(e.setProject(p)));
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.0 * kCentre, 1e-5);
    e.setProject(dcProject({}));
    runLast(e, 256, l, r);
    e.setProject(dcProject({}));
}

TEST(plugin_loader_vst3_without_its_half_is_unavailable) {
    Engine e(48000);
    PluginLoader loader(e);
    if (PluginLoader::vst3Available()) return;
    const PluginLoadResult r = loader.load("/no/such.vst3", PluginFormat::Vst3, NativeModuleTrust::Trusted);
    CHECK(!r.ok && r.error == PluginLoadError::Unavailable);
}

#if defined(CAW_VST3_BUNDLE) && CAW_PLUGIN_HOSTING_VST3
TEST(plugin_loader_loads_a_vst3_bundle_trusted_and_plays_it) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    const PluginLoadResult r = loader.load(CAW_VST3_BUNDLE, PluginFormat::Vst3, NativeModuleTrust::Trusted);
    CHECK(r.ok);
    CHECK_EQ(r.plugins.size(), size_t(3));
    std::string effect;
    for (const LoadedPlugin& p : r.plugins) {
        CHECK(p.id.rfind("vst3.", 0) == 0 && p.id.size() == 5 + 32);
        CHECK_EQ(p.format, std::string("vst3"));
        if (p.name == "Test drive") effect = p.id;
    }
    CHECK(!effect.empty());
    CHECK(ok(e.setProject(dcProject({{effect, {}}}))));
    e.play();
    float l = 0, r2 = 0;
    runLast(e, 4096, l, r2);
    CHECK(std::isfinite(l) && std::isfinite(r2));
    CHECK_EQ(loader.liveInstances(), size_t(1));
    CHECK(loader.unload(CAW_VST3_BUNDLE).error == PluginLoadError::InUse);
    ProjectSpec none = dcProject({});
    CHECK(ok(e.setProject(none)));
    runLast(e, 2048, l, r2);
    e.setProject(none);
    CHECK(loader.unload(CAW_VST3_BUNDLE).ok);
}
#endif

// Re-review S2: the Windows loader refuses a held file's final path that Win32 normalisation (LoadLibraryExW, without
// the \\?\ prefix) would turn into another path: a part ending in a dot or a space. The check is plain string logic,
// tested here on every platform; the Windows-only call to it is not run on Linux.
TEST(plugin_loader_refuses_a_final_path_that_win32_would_normalise) {
    CHECK(survivesWin32Normalisation(L"C:\\Plugins\\Gain\\gain.clap"));
    CHECK(survivesWin32Normalisation(L"\\\\server\\share\\a.b\\gain.dll"));
    CHECK(survivesWin32Normalisation(L"C:\\.hidden\\x.dll"));
    CHECK(!survivesWin32Normalisation(L"C:\\Plugins\\C.\\gain.clap"));
    CHECK(!survivesWin32Normalisation(L"C:\\Plugins\\C \\gain.clap"));
    CHECK(!survivesWin32Normalisation(L"C:\\Plugins\\gain.clap."));
    CHECK(!survivesWin32Normalisation(L"C:\\Plugins\\gain.clap "));
    CHECK(!survivesWin32Normalisation(L"\\\\server\\share.\\gain.dll"));
    CHECK(!survivesWin32Normalisation(L"C:/Plugins/x../gain.dll"));
}

#if !defined(_WIN32)
// Review S3: a bundle file is opened part by part relative to its folder, never through a symbolic link, so a folder
// swapped for a link after the scan's path checks (which checked the path, then opened it by path) leads nowhere.
TEST(plugin_loader_opens_bundle_files_part_by_part_never_through_a_link) {
    const fs::path dir = fs::temp_directory_path() / "caw-loader-open-inside";
    std::error_code ec;
    fs::remove_all(dir, ec);
    fs::create_directories(dir / "bundle" / "sub");
    fs::create_directories(dir / "outside");
    auto write = [](const fs::path& p) {
        std::ofstream out(p, std::ios::binary);
        out << "data";
    };
    write(dir / "bundle" / "sub" / "a.ttl");
    write(dir / "outside" / "a.ttl");
    const std::string root = (dir / "bundle").string();
    std::string error;
    {
        ComponentFile f;
        CHECK(f.openInside(root, "sub/a.ttl", error));
        std::vector<uint8_t> bytes;
        bool tooLarge = false;
        CHECK(f.read(100, bytes, tooLarge, error) && bytes.size() == 4);
    }
    // The folder swapped for a link out of the bundle; the file itself a link; the root a link; a FIFO.
    fs::rename(dir / "bundle" / "sub", dir / "bundle" / "real", ec);
    fs::create_directory_symlink(dir / "outside", dir / "bundle" / "sub", ec);
    CHECK(!ec);
    ComponentFile a;
    error.clear();
    CHECK(!a.openInside(root, "sub/a.ttl", error));
    CHECK(!error.empty());
    fs::create_symlink(dir / "outside" / "a.ttl", dir / "bundle" / "real" / "b.ttl", ec);
    ComponentFile b;
    CHECK(!b.openInside(root, "real/b.ttl", error));
    fs::create_directory_symlink(dir / "bundle", dir / "linked", ec);
    ComponentFile c;
    CHECK(!c.openInside((dir / "linked").string(), "real/a.ttl", error));
    CHECK(mkfifo((dir / "bundle" / "real" / "fifo").c_str(), 0600) == 0);
    ComponentFile d;
    CHECK(!d.openInside(root, "real/fifo", error));  // refused at once, not waited on
    for (const char* bad : {"", "real/../real/a.ttl", "./real/a.ttl", "real//a.ttl"}) {
        ComponentFile e;
        CHECK(!e.openInside(root, bad, error));
    }
    ComponentFile ok;
    CHECK(ok.openInside(root, "real/a.ttl", error));
    fs::remove_all(dir, ec);
}
#endif

#if defined(CAW_SIBLING_BUNDLE) && CAW_PLUGIN_HOSTING_VST3 && defined(__linux__)
namespace {
int loadedFromBundle(dl_phdr_info* info, size_t, void* data) {
    const std::string name = info->dlpi_name ? info->dlpi_name : "";
    if (name.rfind(CAW_SIBLING_BUNDLE, 0) == 0) ++*static_cast<int*>(data);
    return 0;
}
}  // namespace

TEST(plugin_loader_loads_a_bundles_own_library_from_the_file_it_scanned) {
    Engine e(48000);
    PluginLoader loader(e);
    // The binary's entry fails unless libcaw_loader_sibling.so is loaded; $ORIGIN in /proc/self/fd can't find it,
    // so it loads only from the held file the scan read. Nothing is loaded by its path in the bundle.
    const PluginLoadResult r = loader.load(CAW_SIBLING_BUNDLE, PluginFormat::Vst3, NativeModuleTrust::Trusted);
    CHECK(r.ok);
    CHECK(!r.plugins.empty());
    int byPath = 0;
    dl_iterate_phdr(&loadedFromBundle, &byPath);
    CHECK_EQ(byPath, 0);
    CHECK(loader.unload(CAW_SIBLING_BUNDLE).ok);
}

// Review S2 (identity v2): the library preloaded beside the binary is part of what the user trusts. Its bytes
// changed (here, appended to, so it still loads) make another identity, and a load with the old one is refused.
TEST(plugin_loader_identity_covers_a_bundles_libraries_and_refuses_a_swapped_one) {
    const fs::path dir = fs::temp_directory_path() / "caw-loader-identity-v2";
    std::error_code ec;
    fs::remove_all(dir, ec);
    fs::create_directories(dir);
    const fs::path bundle = dir / "caw-loader-sibling.vst3";
    fs::copy(CAW_SIBLING_BUNDLE, bundle, fs::copy_options::recursive);
    const scan::PluginScan before = scan::scanPlugin(bundle.string(), scan::Kind::Vst3);
    CHECK(before.ok() && before.siblings.size() == 1);
    if (!before.ok() || before.siblings.size() != 1) return;
    // The documented formula (scan/plugin_scan.h pluginIdentity).
    const std::string text = std::string(scan::kPluginIdentityTag) + "\nbinary " + before.scan.sha256 +
                             "\nlibraries 1\n" + before.siblings[0].name + "\n" + before.siblings[0].scan.sha256 +
                             "\ndata 0\n";
    CHECK_EQ(before.identity, scan::sha256Hex(std::span<const uint8_t>(
                                  reinterpret_cast<const uint8_t*>(text.data()), text.size())));
    CHECK(before.identity != before.scan.sha256);
    {
        std::ofstream more(before.siblings[0].path, std::ios::binary | std::ios::app);
        more << "swapped";
    }
    const scan::PluginScan after = scan::scanPlugin(bundle.string(), scan::Kind::Vst3);
    CHECK(after.ok() && after.scan.sha256 == before.scan.sha256);  // the binary itself is unchanged
    CHECK(after.identity != before.identity);
    Engine e(48000);
    PluginLoader loader(e);
    const PluginLoadResult old = loader.load(bundle.string(), PluginFormat::Vst3, NativeModuleTrust::Trusted,
                                             before.identity);
    CHECK(!old.ok);
    CHECK(old.message.find("SHA-256 differs") != std::string::npos);
    CHECK(loader.load(bundle.string(), PluginFormat::Vst3, NativeModuleTrust::Trusted, after.identity).ok);
    CHECK(loader.unload(bundle.string()).ok);
    fs::remove_all(dir, ec);
}
#endif

#if defined(CAW_LOADER_RESTART)
namespace {

constexpr const char* kRestart = "org.example.caw-loader.restart";  // "7" a gain 0..4, "11" its next latency, "12" no output

// The restart fixture's state: gain, next latency, no output, tag, activations, process calls while inactive.
std::vector<double> restartValues(const std::vector<uint8_t>& bytes) {
    std::vector<double> v(bytes.size() / sizeof(double));
    if (!v.empty()) std::memcpy(v.data(), bytes.data(), v.size() * sizeof(double));
    return v;
}

ComponentSpec restartWithTag(double gain, double tag) {
    ComponentSpec c{kRestart, {{"7", gain}}};
    const double v[5] = {gain, 0.0, 0.0, tag, 0.0};
    c.hasState = true;
    c.stateVersion = 1;
    c.state.assign(reinterpret_cast<const uint8_t*>(v), reinterpret_cast<const uint8_t*>(v) + sizeof(v));
    return c;
}

// Blocks on a thread of their own (the device's callback) until stopped: every sample finite and bounded.
struct AudioThread {
    Engine& e;
    const float dry;  // a block whose last sample is this played the plug-in dry
    std::atomic<bool> stop{false}, bad{false};
    std::atomic<uint64_t> blocks{0}, dryBlocks{0};
    std::atomic<float> last{0.0f};
    std::thread thread;
    AudioThread(Engine& engine, float dryValue) : e(engine), dry(dryValue), thread([this] {
        std::vector<float> l(64), r(64);
        while (!stop.load()) {
            e.process(l.data(), r.data(), 64);
            for (int i = 0; i < 64; ++i)
                if (!std::isfinite(l[i]) || !std::isfinite(r[i]) || std::fabs(l[i]) > 4.0f || std::fabs(r[i]) > 4.0f)
                    bad.store(true);
            last.store(l.back());
            if (std::fabs(l.back() - dry) < 1e-4f) dryBlocks.fetch_add(1);
            blocks.fetch_add(1);
            std::this_thread::sleep_for(std::chrono::microseconds(200));
        }
    }) {}
    ~AudioThread() {
        stop.store(true);
        thread.join();
    }
};

// Pumps the loader (as the app's timer does) while the audio thread plays, until the track's latency is `want`.
bool pumpWhilePlaying(Engine& e, PluginLoader& loader, int64_t want) {
    for (int tries = 0; tries < 400; ++tries) {
        loader.idle();
        if (e.layerLatency("t") == want) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    std::fprintf(stderr, "latency %lld, wanted %lld\n", static_cast<long long>(e.layerLatency("t")),
                 static_cast<long long>(want));
    return false;
}

}  // namespace

// A CLAP plug-in's request_restart while it plays in a project: the loader deactivates and activates it again on the
// plug-in thread, the audio thread kept out meanwhile (its blocks play dry), its state and parameter values stay, the
// latency it reports from the new activation is compensated, and the audio never stops or faults. Ports it can't run
// after a restart take it out of the chain (dry), reported, without a crash.
TEST(plugin_loader_acts_on_a_clap_restart_while_playing) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    const PluginLoadResult loaded = loader.load(CAW_LOADER_RESTART, PluginFormat::Clap, NativeModuleTrust::Trusted);
    CHECK(loaded.ok);
    if (!loaded.ok) return;
    CHECK(ok(e.setProject(dcProject({restartWithTag(2.0, 42.0)}, true))));
    e.play();
    float l = 0, r = 0;
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.25 * kCentre, 1e-5);  // 0.5 times 2, and the plain track's 0.25
    CHECK_EQ(e.layerLatency("t"), int64_t(0));
    const std::vector<double> before = restartValues(firstState(e.componentStatesJson("t")));
    CHECK_EQ(before.size(), size_t(6));
    if (before.size() != 6) return;
    const float dry = static_cast<float>(0.75 * kCentre);  // 0.5 dry and the plain track's 0.25
    {
        AudioThread audio(e, dry);
        while (audio.blocks.load() < 20) std::this_thread::sleep_for(std::chrono::milliseconds(1));
        // The next latency: the plug-in asks for a restart from its next block.
        CHECK(e.setComponentParam("t", 0, "11", 256.0));
        CHECK(pumpWhilePlaying(e, loader, 256));
        CHECK_EQ(e.midiOutDelayFrames(), int64_t(256));  // the plain track "u" is delayed to meet it
        const uint64_t at = audio.blocks.load();
        while (audio.blocks.load() < at + 200) std::this_thread::sleep_for(std::chrono::milliseconds(1));
        CHECK(!audio.bad.load());
        CHECK_NEAR(audio.last.load(), 1.25 * kCentre, 1e-5);  // the gain stayed
        // The gap: the blocks refused while the instance was deactivated and activated again, a handful at most.
        if (audio.dryBlocks.load() > 4) std::fprintf(stderr, "dry blocks %llu\n", (unsigned long long)audio.dryBlocks.load());
        CHECK(audio.dryBlocks.load() <= 4);
    }
    CHECK(loader.takeRestartProblems().empty());
    const std::vector<double> after = restartValues(firstState(e.componentStatesJson("t")));
    CHECK_EQ(after.size(), size_t(6));
    if (after.size() == 6) {
        CHECK_EQ(after[0], 2.0);              // its gain
        CHECK_EQ(after[1], 256.0);            // the latency it asked for
        CHECK_EQ(after[3], 42.0);             // the tag only its state holds: the same instance
        CHECK_EQ(after[4], before[4] + 1.0);  // activated once more
        CHECK_EQ(after[5], 0.0);              // no block while it was inactive
    }
    CHECK_EQ(loader.idle(), 0u);  // nothing new
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.25 * kCentre, 1e-5);

    // Its output port gone from the restart on: out of the chain (the track plays dry), the latency back to 0, and
    // the reason reported.
    {
        AudioThread audio(e, dry);
        while (audio.blocks.load() < 20) std::this_thread::sleep_for(std::chrono::milliseconds(1));
        CHECK(e.setComponentParam("t", 0, "12", 1.0));
        CHECK(pumpWhilePlaying(e, loader, 0));
        const uint64_t at = audio.blocks.load();
        while (audio.blocks.load() < at + 200) std::this_thread::sleep_for(std::chrono::milliseconds(1));
        CHECK(!audio.bad.load());
        CHECK_NEAR(audio.last.load(), 0.75 * kCentre, 1e-5);  // 0.5 dry and the plain track's 0.25
    }
    const std::vector<double> out = restartValues(firstState(e.componentStatesJson("t")));
    CHECK(out.size() == 6 && out[5] == 0.0);  // no block while it was inactive
    const std::vector<std::string> problems = loader.takeRestartProblems();
    CHECK_EQ(problems.size(), size_t(1));
    if (!problems.empty()) {
        CHECK(problems[0].rfind(std::string(kRestart) + ": ", 0) == 0);
        CHECK(problems[0].find("output") != std::string::npos);
    }
    CHECK(loader.takeRestartProblems().empty());
    // Taken out of the project and put back, it is a new instance, which plays. (A project update that keeps the
    // chain keeps the instance, out of the chain.)
    CHECK(ok(e.setProject(dcProject({}, true))));
    runLast(e, 256, l, r);
    CHECK(ok(e.setProject(dcProject({restartWithTag(2.0, 42.0)}, true))));
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.25 * kCentre, 1e-5);
}

namespace {

// An instance of the restart fixture made as the engine makes one (the loader's wrapper), driven here: one 64-frame
// block with the engine's values for "7", "11", "12", "13" and "14", and the state's six values.
struct Driven {
    std::unique_ptr<ModuleProcessor> p;
    double values[5] = {1.0, 0.0, 0.0, 0.0, 0.0};
    std::vector<float> inL = std::vector<float>(64, 0.5f), inR = std::vector<float>(64, 0.5f), outL = std::vector<float>(64),
                       outR = std::vector<float>(64);
    bool block() {
        ParameterValue pv[5];
        for (int k = 0; k < 5; ++k) pv[k].value = values[k];
        const float* in[2] = {inL.data(), inR.data()};
        float* out[2] = {outL.data(), outR.data()};
        AudioProcessBlock b;
        b.input = {in, 2, 64};
        b.output = {out, 2, 64};
        b.frames = 64;
        b.sampleRate = 48000.0;
        b.parameters = pv;
        b.parameterCount = 5;
        return p->process(b);
    }
    std::vector<double> state() {
        std::vector<uint8_t> bytes(256);
        uint32_t written = 0;
        if (!p->saveState(bytes.data(), static_cast<uint32_t>(bytes.size()), written)) return {};
        bytes.resize(written);
        return restartValues(bytes);
    }
};

// Blocks and the pump, one after the other, `rounds` times (the pump's restart done between two blocks).
void blocksAndPump(Driven& d, PluginLoader& loader, int rounds) {
    for (int k = 0; k < rounds; ++k) {
        d.block();
        loader.idle();
    }
}

}  // namespace

// A request a plug-in raises from its own activate is not a new restart: one restart for one change, not a loop.
TEST(plugin_loader_drops_a_restart_asked_for_during_its_own_activation) {
    Engine e(48000);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_RESTART, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    Driven d{e.createNativeComponent(kRestart)};
    CHECK(d.p != nullptr);
    if (!d.p) return;
    CHECK(d.p->activate(48000.0, 64));
    d.values[3] = 1.0;  // asks again from every activate
    blocksAndPump(d, loader, 5);
    const std::vector<double> before = d.state();
    CHECK_EQ(before.size(), size_t(6));
    d.values[1] = 128.0;  // one change: one restart
    blocksAndPump(d, loader, 40);
    const std::vector<double> after = d.state();
    CHECK(after.size() == 6 && before.size() == 6);
    if (after.size() == 6 && before.size() == 6) {
        CHECK_EQ(after[4], before[4] + 1.0);
        CHECK_EQ(after[5], 0.0);
    }
    CHECK(d.block());
    CHECK_EQ(d.p->descriptor().latencyFrames, 128u);  // the pump refreshed it
    CHECK(loader.takeRestartProblems().empty());
}

// A plug-in that asks for a restart from every block is restarted at most RestartBudget's count in its window, then
// left out of the chain (its blocks refused: the engine plays them dry) with the reason; the engine's next activate
// gives it another budget.
TEST(plugin_loader_bounds_a_plugin_that_restarts_forever) {
    Engine e(48000);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_RESTART, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    Driven d{e.createNativeComponent(kRestart)};
    CHECK(d.p != nullptr);
    if (!d.p) return;
    CHECK(d.p->activate(48000.0, 64));
    const std::vector<double> before = d.state();
    d.values[4] = 1.0;
    blocksAndPump(d, loader, 60);
    const std::vector<double> after = d.state();
    CHECK(after.size() == 6 && before.size() == 6);
    if (after.size() == 6 && before.size() == 6) {
        CHECK_EQ(after[4], before[4] + 8.0);  // RestartBudget::kMaxRestarts, then no more
        CHECK_EQ(after[5], 0.0);
    }
    CHECK(!d.block());
    const std::vector<std::string> problems = loader.takeRestartProblems();
    CHECK_EQ(problems.size(), size_t(1));
    if (!problems.empty()) CHECK(problems[0].find("restarts in") != std::string::npos);
    d.p->deactivate();
    CHECK(d.p->activate(48000.0, 64));
    CHECK(d.block());
}

// Ports a restart refused keep it out when the engine activates it again: its ports are read and checked there too,
// and the activation succeeds (the project plays it dry) with the reason.
TEST(plugin_loader_keeps_ports_it_cannot_run_out_after_the_next_activate) {
    Engine e(48000);
    PluginLoader loader(e);
    CHECK(loader.load(CAW_LOADER_RESTART, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    Driven d{e.createNativeComponent(kRestart)};
    CHECK(d.p != nullptr);
    if (!d.p) return;
    CHECK(d.p->activate(48000.0, 64));
    CHECK(d.block());
    d.values[2] = 1.0;  // no output from the next ports read
    blocksAndPump(d, loader, 5);
    CHECK(!d.block());
    std::vector<std::string> problems = loader.takeRestartProblems();
    CHECK_EQ(problems.size(), size_t(1));
    d.p->deactivate();
    CHECK(d.p->activate(48000.0, 64));
    CHECK(!d.block());
    CHECK_EQ(d.p->descriptor().latencyFrames, 0u);
    loader.idle();  // the activation's reason, collected with the restarts'
    problems = loader.takeRestartProblems();
    CHECK_EQ(problems.size(), size_t(1));
    if (!problems.empty()) CHECK(problems[0].find("out of the chain") != std::string::npos);
    const std::vector<double> v = d.state();
    CHECK(v.size() == 6 && v[5] == 0.0);
}
#endif

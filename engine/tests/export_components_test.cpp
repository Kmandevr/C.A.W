// Exports of a project that uses a native component the live engine loaded (the export gap, API 58).
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "caw.h"
#include "engine.h"
#include "native_component_test_path.h"
#include "project.h"
#include "render.h"
#include "test.h"

#if CAW_ISOLATED_HOST
#include "isolation/isolated_module.h"
#endif
#if CAW_PLUGIN_LOADER
#include "plugin_loader.h"
#endif

using namespace caw;

namespace {

constexpr const char* kGain = "org.caw.tests.native-loader.gain";  // left/right gains 0..4
constexpr const char* kEcho = "org.caw.tests.native-loader.echo";  // a feedback echo: state carried block to block

// One track holding a 0.5 sine through the gain component (left x2, right x0.5) for one bar.
const char* kProject = R"({"caw_project":1,"bpm":120,"loop_bars":1,
    "modules":[{"id":"hold","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"}],
    "layers":[{"id":"t","name":"T","pattern":"hold",
      "instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":0,"level":0.5}},
      "components":[{"id":"org.caw.tests.native-loader.gain","params":{"left":2,"right":0.5}}]}]})";

// The same, then the echo (A5: a stateful component, so the export must run it block for block as playback does), and
// a second gain on another layer (two instances, for the Isolated host caps).
const char* kStatefulProject = R"({"caw_project":1,"bpm":120,"loop_bars":1,
    "modules":[{"id":"hold","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 4 1\n8 E4 2 1\n"}],
    "layers":[{"id":"t","name":"T","pattern":"hold",
      "instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":0,"level":0.5}},
      "components":[{"id":"org.caw.tests.native-loader.gain","params":{"left":2,"right":0.5}},
                    {"id":"org.caw.tests.native-loader.echo"}]},
     {"id":"u","name":"U","pattern":"hold",
      "instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":1,"level":0.25}},
      "components":[{"id":"org.caw.tests.native-loader.gain","params":{"left":1,"right":1}}]}]})";

// The left and right peaks of interleaved stereo from `from` on.
std::pair<double, double> peaks(const std::vector<float>& lr, size_t from = 0) {
    double l = 0, r = 0;
    for (size_t i = from & ~size_t{1}; i + 1 < lr.size(); i += 2) {
        l = std::max(l, static_cast<double>(std::fabs(lr[i])));
        r = std::max(r, static_cast<double>(std::fabs(lr[i + 1])));
    }
    return {l, r};
}

// The gain component's sound: left x2 and right x0.5, so the left peak is 4 times the right (1 without it).
void checkGainPlays(std::pair<double, double> p) {
    CHECK(p.first > 0.1);
    CHECK_NEAR(p.first / std::max(p.second, 1e-9), 4.0, 0.01);
}

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

std::string tempDir(const char* tag) {
    static int n = 0;
    const auto dir = std::filesystem::temp_directory_path() /
        ("caw_export_components_" + std::string(tag) + "_" +
         std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "_" + std::to_string(++n));
    std::filesystem::create_directories(dir);
    return dir.generic_string();  // forward slashes: it goes into JSON requests unescaped
}

// A 32-bit float WAV's samples, interleaved.
std::vector<float> readFloatWav(const std::string& path) {
    std::ifstream in(path, std::ios::binary);
    const std::vector<uint8_t> b((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    auto u32 = [&](size_t at) {
        return static_cast<uint32_t>(b[at] | (b[at + 1] << 8) | (b[at + 2] << 16) | (uint32_t{b[at + 3]} << 24));
    };
    std::vector<float> out;
    for (size_t at = 12; at + 8 <= b.size();) {
        const uint32_t size = u32(at + 4);
        if (std::memcmp(&b[at], "data", 4) == 0)
            for (size_t i = at + 8; i + 4 <= at + 8 + size && i + 4 <= b.size(); i += 4) {
                float v;
                std::memcpy(&v, &b[i], 4);
                out.push_back(v);
            }
        at += 8 + size + (size & 1);
    }
    return out;
}

// The live engine as the app has it: the gain component (and, with `echo`, the echo) loaded under `trust`, the project
// playing it.
CawEngine* liveEngineWithGain(int32_t trust, const char* project = kProject, bool echo = false) {
    const char* path = caw::test::nativeComponentPath();
    CHECK(path != nullptr);
    if (!path) return nullptr;
    CawEngine* engine = caw_engine_create(48000);
    for (const char* id : {kGain, kEcho}) {
        if (id == kEcho && !echo) break;
        char* loaded = caw_engine_load_component(engine, path, id, trust);
        const std::string text = loaded ? loaded : "";
        caw_free(loaded);
        if (!ok(text)) std::fprintf(stderr, "load: %s\n", text.c_str());
        CHECK(ok(text));
    }
    char* set = caw_engine_set_project(engine, project);
    CHECK(set && ok(set));  // playback has it
    caw_free(set);
    return engine;
}

struct JobOutcome {
    int32_t state = -1;
    std::string result, error;
};

JobOutcome finish(CawJob* job) {
    JobOutcome o;
    CHECK(job != nullptr);
    if (!job) return o;
    CHECK_EQ(caw_job_wait(job, 0xffffffffu), 0);
    CawJobStatus st{};
    st.struct_size = sizeof st;
    caw_job_get_status(job, &st);
    o.state = st.state;
    if (char* r = caw_job_result(job)) {
        o.result = r;
        caw_free(r);
    }
    if (char* e = caw_job_error(job)) {
        o.error = e;
        caw_free(e);
    }
    caw_job_release(job);
    if (o.state != CAW_JOB_SUCCEEDED) std::fprintf(stderr, "job: %s\n", o.error.c_str());
    return o;
}

// `frames` of the live engine's playback from the start, interleaved, in device-like odd block sizes.
std::vector<float> playLive(CawEngine* engine, int64_t frames) {
    CHECK_EQ(caw_engine_play(engine), 1);
    std::vector<float> l(static_cast<size_t>(frames)), r(static_cast<size_t>(frames)), out;
    static const int sizes[] = {441, 64, 37, 512, 1, 192};
    for (int64_t i = 0, k = 0; i < frames; ++k) {
        const int n = static_cast<int>(std::min<int64_t>(sizes[k % 6], frames - i));
        caw_engine_process(engine, l.data() + i, r.data() + i, n);
        i += n;
    }
    for (int64_t i = 0; i < frames; ++i) {
        out.push_back(l[static_cast<size_t>(i)]);
        out.push_back(r[static_cast<size_t>(i)]);
    }
    return out;
}

// The song render's mix (32-bit float) through the worker pool, with or without the live engine and the ids the app
// allows it to lend (by default the gain and the echo: what the app counts as loaded and trusted).
JobOutcome songExport(CawEngine* lender, bool withEngine, const std::string& dir,
                      const std::vector<const char*>& allowed = {kGain, kEcho}, const char* project = kProject) {
    const std::string request = R"({"out_dir":")" + dir + R"(","project":"Gain","bit_depth":32})";
    CawWorkerPool* pool = caw_worker_pool_create(2);
    CawJob* job = withEngine
        ? caw_worker_pool_submit_song_with_engine(pool, lender, allowed.data(), static_cast<int32_t>(allowed.size()),
                                                  project, request.c_str(), CAW_JOB_OFFLINE)
        : caw_worker_pool_submit_song(pool, project, request.c_str(), CAW_JOB_OFFLINE);
    const JobOutcome o = finish(job);
    caw_worker_pool_destroy(pool);
    return o;
}

}  // namespace

// The gap: an export's engine is made from the project JSON alone, so without the live engine a loaded component is
// missing. This is what the app's Export sheet, freeze, bounce and the AI's renders did before API 58.
TEST(a_song_export_without_the_live_engine_cannot_play_its_loaded_component) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("gap");
    const JobOutcome o = songExport(live, false, dir);
    CHECK_EQ(o.state, int32_t{CAW_JOB_FAILED});
    CHECK(o.error.find("is not loaded") != std::string::npos);
    // A null engine is the plain call.
    const JobOutcome n = songExport(nullptr, true, dir);
    CHECK_EQ(n.state, int32_t{CAW_JOB_FAILED});
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

TEST(a_song_export_with_the_live_engine_plays_its_loaded_component_bit_for_bit_as_playback) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("song");
    const JobOutcome o = songExport(live, true, dir);
    CHECK_EQ(o.state, int32_t{CAW_JOB_SUCCEEDED});
    const std::vector<float> file = readFloatWav(dir + "/Gain.wav");
    const int64_t frames = 2 * 48000;  // one bar of 4/4 at 120 BPM
    CHECK_EQ(file.size(), static_cast<size_t>(frames) * 2);
    CHECK(file == playLive(live, frames));
    checkGainPlays(peaks(file, file.size() / 2));
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

TEST(a_loop_export_with_the_live_engine_plays_its_loaded_component) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("loop");
    const std::string out = dir + "/loop.wav";
    CawRenderOptions opts{};
    opts.kind = CAW_EXPORT_LOOP;
    opts.sample_rate = 48000;
    opts.float32 = 1;
    CawWorkerPool* pool = caw_worker_pool_create(2);
    const JobOutcome gap = finish(caw_worker_pool_submit_render(pool, kProject, &opts, out.c_str(), CAW_JOB_OFFLINE));
    CHECK_EQ(gap.state, int32_t{CAW_JOB_FAILED});
    CHECK(gap.error.find("is not loaded") != std::string::npos);
    const char* allowed[] = {kGain};
    const JobOutcome o = finish(caw_worker_pool_submit_render_with_engine(pool, live, allowed, 1, kProject, &opts,
                                                                          out.c_str(), CAW_JOB_OFFLINE));
    CHECK_EQ(o.state, int32_t{CAW_JOB_SUCCEEDED});
    const std::vector<float> file = readFloatWav(out);
    CHECK_EQ(file.size(), size_t{2 * 48000 * 2});
    checkGainPlays(peaks(file, file.size() / 2));
    caw_worker_pool_destroy(pool);
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// What is lent keeps its library loaded: the live engine can't unload it meanwhile, and a render made with it still
// plays after the live engine is gone. Nothing is reopened: the borrowing engine loads nothing itself.
TEST(lent_components_stay_loaded_until_the_borrowing_render_ends) {
    const char* path = caw::test::nativeComponentPath();
    CHECK(path != nullptr);
    if (!path) return;
    ProjectSpec p;
    std::string error;
    CHECK(parseProject(kProject, p, error));
    auto live = std::make_unique<Engine>(48000);
    CHECK(!live->lendLoadedComponents({kGain}));  // nothing loaded, nothing lent
    CHECK(live->loadNativeComponent(path, kGain, NativeModuleTrust::Trusted).success);
    CHECK(!live->lendLoadedComponents({}));  // nothing allowed, nothing lent
    LentComponents lent = live->lendLoadedComponents({kGain});
    CHECK(lent && lent->size() == 1);
    CHECK(!live->unloadNativeComponent(kGain));  // in use by what was lent
    {
        Engine offline(48000);
        CHECK(!ok(offline.setProjectOffline(p)));  // the gap, on its own
        offline.borrowComponents(lent);
        lent.reset();
        live.reset();  // the live engine goes first: the library stays loaded for the render
        CHECK(ok(offline.setProjectOffline(p)));
        offline.play();
        std::vector<float> l(512), r(512), lr;
        for (int i = 0; i < 40; ++i) {
            offline.process(l.data(), r.data(), 512);
            for (int k = 0; k < 512; ++k) lr.insert(lr.end(), {l[k], r[k]});
        }
        checkGainPlays(peaks(lr, lr.size() / 2));
    }
    // And once nothing holds it, the live engine may unload it again.
    Engine again(48000);
    CHECK(again.loadNativeComponent(path, kGain, NativeModuleTrust::Trusted).success);
    lent = again.lendLoadedComponents({kGain});
    CHECK(!again.unloadNativeComponent(kGain));
    lent.reset();
    CHECK(again.unloadNativeComponent(kGain));
}

// Destroying the live engine never waits for a render that borrows from it.
TEST(destroying_the_live_engine_does_not_wait_for_a_render_that_borrows_from_it) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("destroy");
    const std::string request = R"({"out_dir":")" + dir + R"(","project":"Gain","bit_depth":32})";
    CawWorkerPool* pool = caw_worker_pool_create(2);
    const char* allowed[] = {kGain};
    CawJob* job = caw_worker_pool_submit_song_with_engine(pool, live, allowed, 1, kProject, request.c_str(),
                                                          CAW_JOB_OFFLINE);
    caw_engine_destroy(live);  // either before the job lent (it then fails "not loaded") or after (it plays)
    const JobOutcome o = finish(job);
    CHECK(o.state == CAW_JOB_SUCCEEDED || o.error.find("is not loaded") != std::string::npos);
    caw_worker_pool_destroy(pool);
    std::filesystem::remove_all(dir);
}

// S1: the app lends only what it counts as loaded and trusted for this project. A component the user Blocked after it
// was loaded is still loaded in the live engine until playback lets it go, but the app leaves it off the allow-list:
// the export fails "not loaded", as before API 58, and never runs it.
TEST(an_export_lends_only_the_components_the_app_allows) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("allow");
    const JobOutcome none = songExport(live, true, dir, {});  // Blocked since it loaded: not allowed
    CHECK_EQ(none.state, int32_t{CAW_JOB_FAILED});
    CHECK(none.error.find("is not loaded") != std::string::npos);
    const JobOutcome other = songExport(live, true, dir, {kEcho});  // another id allowed: the gain still isn't lent
    CHECK_EQ(other.state, int32_t{CAW_JOB_FAILED});
    CHECK(other.error.find("is not loaded") != std::string::npos);
    CHECK_EQ(songExport(live, true, dir, {kGain}).state, int32_t{CAW_JOB_SUCCEEDED});
    // A malformed allow-list is refused at submit.
    CawWorkerPool* pool = caw_worker_pool_create(1);
    const std::string request = R"({"out_dir":")" + dir + R"(","project":"Gain","bit_depth":32})";
    const char* bad[] = {kGain, nullptr};
    const char* empty[] = {""};
    CHECK(!caw_worker_pool_submit_song_with_engine(pool, live, bad, 2, kProject, request.c_str(), CAW_JOB_OFFLINE));
    CHECK(!caw_worker_pool_submit_song_with_engine(pool, live, empty, 1, kProject, request.c_str(), CAW_JOB_OFFLINE));
    CHECK(!caw_worker_pool_submit_song_with_engine(pool, live, nullptr, 1, kProject, request.c_str(), CAW_JOB_OFFLINE));
    CHECK(!caw_worker_pool_submit_song_with_engine(pool, live, bad, -1, kProject, request.c_str(), CAW_JOB_OFFLINE));
    caw_worker_pool_destroy(pool);
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// S2: of what is allowed and loaded, a render gets only what its project names.
TEST(a_render_borrows_only_the_lent_components_its_project_names) {
    const char* path = caw::test::nativeComponentPath();
    CHECK(path != nullptr);
    if (!path) return;
    Engine live(48000);
    CHECK(live.loadNativeComponent(path, kGain, NativeModuleTrust::Trusted).success);
    CHECK(live.loadNativeComponent(path, kEcho, NativeModuleTrust::Trusted).success);
    CHECK(!live.lendLoadedComponents({"org.caw.tests.native-loader.unknown"}));
    const LentComponents both = live.lendLoadedComponents({kGain, kEcho});
    CHECK(both && both->size() == 2);
    ProjectSpec p;
    std::string error;
    CHECK(parseProject(kProject, p, error));  // names the gain only
    const LentComponents named = lentNamedBy(p, both);
    CHECK(named && named->size() == 1);
    if (named && !named->empty()) CHECK(named->front().descriptor->id == kGain);
    ProjectSpec stateful;
    CHECK(parseProject(kStatefulProject, stateful, error));
    CHECK(lentNamedBy(stateful, both) == both);  // names both: the same set
    CHECK(!lentNamedBy(ProjectSpec{}, both));
}

// A5: a stateful component (a feedback echo after the gain) exports bit for bit as the live engine plays it.
TEST(a_song_export_of_a_stateful_component_matches_playback_bit_for_bit) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED, kStatefulProject, true);
    if (!live) return;
    const std::string dir = tempDir("stateful");
    const JobOutcome o = songExport(live, true, dir, {kGain, kEcho}, kStatefulProject);
    CHECK_EQ(o.state, int32_t{CAW_JOB_SUCCEEDED});
    const std::vector<float> file = readFloatWav(dir + "/Gain.wav");
    const int64_t frames = 2 * 48000;
    CHECK_EQ(file.size(), static_cast<size_t>(frames) * 2);
    CHECK(file == playLive(live, frames));
    const auto p = peaks(file);
    CHECK(p.first > 0.1 && p.second > 0.05);
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// H1: the allow-list is copied at submit, but the job lends when it starts. A component the user Blocks in between is
// withheld (caw_engine_withhold_component), so the job fails "not loaded" though its list named it.
TEST(a_component_withheld_between_submit_and_start_is_not_lent) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("withhold");
    CawWorkerPool* pool = caw_worker_pool_create(1);  // one worker: the export waits behind the long render
    CawRenderOptions longOpts{};
    longOpts.kind = CAW_EXPORT_FREE;
    longOpts.sample_rate = 48000;
    longOpts.seconds = 600;
    const std::string longOut = dir + "/long.wav";
    CawJob* blocker = caw_worker_pool_submit_render(pool, R"({"caw_project":1,"bpm":120,"layers":[]})", &longOpts,
                                                    longOut.c_str(), CAW_JOB_OFFLINE);
    CHECK(blocker != nullptr);
    const char* allowed[] = {kGain};
    const std::string request = R"({"out_dir":")" + dir + R"(","project":"Gain","bit_depth":32})";
    CawJob* job =
        caw_worker_pool_submit_song_with_engine(pool, live, allowed, 1, kProject, request.c_str(), CAW_JOB_OFFLINE);
    CHECK_EQ(caw_engine_withhold_component(live, kGain), 1);  // Blocked while the export waits to start
    CHECK_EQ(caw_engine_withhold_component(live, "org.caw.tests.native-loader.none"), 0);
    caw_job_cancel(blocker);
    finish(blocker);
    const JobOutcome o = finish(job);
    CHECK_EQ(o.state, int32_t{CAW_JOB_FAILED});
    CHECK(o.error.find("is not loaded") != std::string::npos);
    // Playback keeps it until its project stops using it.
    CHECK(peaks(playLive(live, 48000), 48000).first > 0.1);
    // Loaded again (the user trusted it again), it is lent again.
    char* again = caw_engine_reload_component(live, caw::test::nativeComponentPath(), kGain, CAW_NATIVE_TRUST_TRUSTED);
    CHECK(again && ok(again));
    caw_free(again);
    caw_worker_pool_destroy(pool);
    CHECK_EQ(songExport(live, true, dir, {kGain}).state, int32_t{CAW_JOB_SUCCEEDED});
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// H1/H2: a render that borrowed a component before the user withheld it makes no new instance of it.
TEST(a_borrowed_component_withheld_since_reads_as_not_loaded) {
    const char* path = caw::test::nativeComponentPath();
    CHECK(path != nullptr);
    if (!path) return;
    ProjectSpec p;
    std::string error;
    CHECK(parseProject(kProject, p, error));
    Engine live(48000);
    CHECK(live.loadNativeComponent(path, kGain, NativeModuleTrust::Trusted).success);
    const LentComponents lent = live.lendLoadedComponents({kGain});
    CHECK(lent && lent->size() == 1);
    Engine offline(48000);
    offline.borrowComponents(lent);
    CHECK(ok(offline.setProjectOffline(p)));
    CHECK(live.withholdNativeComponent(kGain));
    CHECK(!live.lendLoadedComponents({kGain}));
    Engine later(48000);
    later.borrowComponents(lent);
    const std::string refused = later.setProjectOffline(p);
    CHECK(!ok(refused) && refused.find("is not loaded") != std::string::npos);
}

namespace {

// A long Free export of `project` with the live engine, lending `allowed`; once it has rendered a while, the user
// Blocks `withheld` (the app calls caw_engine_withhold_component). The job's outcome.
JobOutcome withholdMidRender(CawEngine* live, const std::vector<const char*>& allowed, const char* project,
                             const char* withheld, const std::string& dir) {
    CawWorkerPool* pool = caw_worker_pool_create(1);
    CawRenderOptions opts{};
    opts.kind = CAW_EXPORT_FREE;
    opts.sample_rate = 48000;
    opts.seconds = 300;
    const std::string out = dir + "/long.wav";
    CawJob* job = caw_worker_pool_submit_render_with_engine(pool, live, allowed.data(),
                                                            static_cast<int32_t>(allowed.size()), project, &opts,
                                                            out.c_str(), CAW_JOB_OFFLINE);
    CawJobStatus st{};
    st.struct_size = sizeof st;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(120);
    do {  // rendering (its progress moved): its instances are built and playing
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
        caw_job_get_status(job, &st);
    } while (st.state != CAW_JOB_SUCCEEDED && st.state != CAW_JOB_FAILED && st.progress == 0 &&
             std::chrono::steady_clock::now() < deadline);
    CHECK_EQ(st.state, int32_t{CAW_JOB_RUNNING});
    CHECK_EQ(caw_engine_withhold_component(live, withheld), 1);
    const JobOutcome o = finish(job);
    caw_worker_pool_destroy(pool);
    return o;
}

}  // namespace

// The user Blocks a component while an export that borrowed it renders: the render stops at its next chunk and fails
// "not loaded" (Trusted: its code would otherwise keep running in this process until the export ends).
TEST(a_component_withheld_mid_render_fails_the_render_not_loaded) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("withhold-mid");
    const JobOutcome o = withholdMidRender(live, {kGain}, kProject, kGain, dir);
    CHECK_EQ(o.state, int32_t{CAW_JOB_FAILED});
    CHECK(o.error.find("is not loaded") != std::string::npos);
    CHECK(o.error.find("during the render") != std::string::npos);
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

#if CAW_ISOLATED_HOST
// An Isolated component stays isolated in the export: each instance in a host of its own, which the offline render
// waits for block by block, so the file is the same every time and matches the Trusted render.
TEST(a_song_export_plays_an_isolated_component_in_its_own_host) {
    CawEngine* trusted = liveEngineWithGain(CAW_NATIVE_TRUST_TRUSTED);
    CawEngine* isolated = liveEngineWithGain(CAW_NATIVE_TRUST_ISOLATED);
    if (!trusted || !isolated) return;
    const std::string a = tempDir("trusted"), b = tempDir("isolated"), c = tempDir("isolated2");
    CHECK_EQ(songExport(trusted, true, a).state, int32_t{CAW_JOB_SUCCEEDED});
    CHECK_EQ(songExport(isolated, true, b).state, int32_t{CAW_JOB_SUCCEEDED});
    CHECK_EQ(songExport(isolated, true, c).state, int32_t{CAW_JOB_SUCCEEDED});
    const std::vector<float> t = readFloatWav(a + "/Gain.wav");
    const std::vector<float> i1 = readFloatWav(b + "/Gain.wav");
    const std::vector<float> i2 = readFloatWav(c + "/Gain.wav");
    CHECK(!i1.empty() && i1 == i2);  // the same each time
    CHECK_EQ(i1.size(), t.size());
    checkGainPlays(peaks(i1, i1.size() / 2));
    const auto tp = peaks(t, t.size() / 2), ip = peaks(i1, i1.size() / 2);
    CHECK_NEAR(ip.first, tp.first, 1e-4);
    CHECK_NEAR(ip.second, tp.second, 1e-4);
    caw_engine_destroy(trusted);
    caw_engine_destroy(isolated);
    for (const std::string& d : {a, b, c}) std::filesystem::remove_all(d);
}
// A1: an Isolated component is lent as a description of the render's own, so the render never holds (nor releases on
// its thread) the live entry's owner: the live engine can unload it while a render has it, and the render still plays.
TEST(an_isolated_component_is_lent_without_the_live_owner) {
    const char* path = caw::test::nativeComponentPath();
    CHECK(path != nullptr);
    if (!path) return;
    ProjectSpec p;
    std::string error;
    CHECK(parseProject(kProject, p, error));
    Engine live(48000);
    CHECK(live.loadNativeComponent(path, kGain, NativeModuleTrust::Isolated).success);
    LentComponents lent = live.lendLoadedComponents({kGain});
    CHECK(lent && lent->size() == 1);
    Engine offline(48000);
    offline.borrowComponents(lent);
    CHECK(ok(offline.setProjectOffline(p)));
    CHECK(live.unloadNativeComponent(kGain));  // the render's instance holds nothing of the live entry
    offline.play();
    std::vector<float> l(512), r(512), lr;
    for (int i = 0; i < 40; ++i) {
        offline.process(l.data(), r.data(), 512);
        for (int k = 0; k < 512; ++k) lr.insert(lr.end(), {l[k], r[k]});
    }
    checkGainPlays(peaks(lr, lr.size() / 2));  // the instance made before still plays
    // H2: unloaded since lending, the copy makes no new instance.
    Engine later(48000);
    later.borrowComponents(lent);
    const std::string refused = later.setProjectOffline(p);
    CHECK(!ok(refused) && refused.find("is not loaded") != std::string::npos);
}

// H2: a library whose host start timed out live is lent timed out: the export's instances fail at once, without
// waiting for a host again.
TEST(a_live_load_timeout_is_carried_into_the_lent_copy) {
    using Clock = std::chrono::steady_clock;
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_ISOLATED);
    if (!live) return;
    const std::string dir = tempDir("carry");
    caw::isolation::IsolatedLimits limits;
    limits.loadTimeoutMs = 300;
    caw::isolation::setIsolatedLimitsForTest(limits);
    caw::isolation::IsolatedModuleProcessor::allowTestFaultsForTest(true);
    caw::isolation::setIsolatedHostModeForTest("hang-load");
    for (const char* project : {R"({"caw_project":1,"bpm":120,"loop_bars":1,"layers":[]})", kProject}) {
        char* set = caw_engine_set_project(live, project);
        CHECK(set != nullptr);
        if (project == kProject) CHECK(set && !ok(set));  // the live start timed out
        caw_free(set);
    }
    caw::isolation::setIsolatedHostModeForTest("");  // hosts would start now: the copy must not try
    caw::isolation::IsolatedModuleProcessor::allowTestFaultsForTest(false);
    const auto t = Clock::now();
    const JobOutcome o = songExport(live, true, dir, {kGain});
    CHECK_EQ(o.state, int32_t{CAW_JOB_FAILED});
    CHECK(std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t).count() < 250);
    CHECK_EQ(caw::isolation::offlineIsolatedHosts(), 0u);
    caw::isolation::setIsolatedLimitsForTest({});
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// A2: a host start that timed out in an export poisons the export's description only: playback's instances still
// start (and the reverse: a later export gets a fresh description).
TEST(an_export_load_timeout_does_not_stop_the_live_engines_isolated_instances) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_ISOLATED);
    if (!live) return;
    const std::string dir = tempDir("timeout");
    caw::isolation::IsolatedLimits limits;
    limits.loadTimeoutMs = 300;
    caw::isolation::setIsolatedLimitsForTest(limits);
    caw::isolation::IsolatedModuleProcessor::allowTestFaultsForTest(true);
    caw::isolation::setIsolatedHostModeForTest("hang-load");
    const JobOutcome hung = songExport(live, true, dir, {kGain});
    CHECK_EQ(hung.state, int32_t{CAW_JOB_FAILED});
    caw::isolation::setIsolatedHostModeForTest("");
    caw::isolation::IsolatedModuleProcessor::allowTestFaultsForTest(false);
    caw::isolation::setIsolatedLimitsForTest({});
    // Playback starts a new host for the component (the old instance's retires later): it is not poisoned.
    for (const char* project : {R"({"caw_project":1,"bpm":120,"loop_bars":1,"layers":[]})", kProject}) {
        const uint32_t before = caw::isolation::liveIsolatedHosts();
        char* set = caw_engine_set_project(live, project);
        CHECK(set && ok(set));
        caw_free(set);
        if (project == kProject) CHECK_EQ(caw::isolation::liveIsolatedHosts(), before + 1);
    }
    CHECK_EQ(songExport(live, true, dir, {kGain}).state, int32_t{CAW_JOB_SUCCEEDED});
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
    CHECK_EQ(caw::isolation::offlineIsolatedHosts(), 0u);
}

// A3: exports' Isolated hosts have a cap of their own: over it the export fails saying so, and playback's hosts are
// neither taken nor counted.
TEST(exports_count_isolated_hosts_against_their_own_cap) {
    CawEngine* live = liveEngineWithGain(CAW_NATIVE_TRUST_ISOLATED, kStatefulProject, true);
    if (!live) return;
    const uint32_t liveHosts = caw::isolation::liveIsolatedHosts();
    CHECK(liveHosts >= 3u);  // gain and echo on one layer, gain on the other
    const std::string dir = tempDir("cap");
    caw::isolation::IsolatedLimits limits;
    limits.maxOfflineHosts = 1;
    limits.maxLiveHosts = liveHosts;  // playback's places are all taken: an export must not need one
    caw::isolation::setIsolatedLimitsForTest(limits);
    const JobOutcome over = songExport(live, true, dir, {kGain, kEcho}, kStatefulProject);
    CHECK_EQ(over.state, int32_t{CAW_JOB_FAILED});
    CHECK(over.error.find("exports' Isolated host limit") != std::string::npos);
    limits.maxOfflineHosts = 8;
    caw::isolation::setIsolatedLimitsForTest(limits);
    CHECK_EQ(songExport(live, true, dir, {kGain, kEcho}, kStatefulProject).state, int32_t{CAW_JOB_SUCCEEDED});
    CHECK_EQ(caw::isolation::liveIsolatedHosts(), liveHosts);
    CHECK_EQ(caw::isolation::offlineIsolatedHosts(), 0u);
    caw::isolation::setIsolatedLimitsForTest({});
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}
#endif

#if CAW_PLUGIN_LOADER && defined(CAW_LOADER_FIXTURE) && defined(CAW_LOADER_DELAY)
// API 60: exports play hosted plug-ins (caw_engine_load_plugin) as they play loaded components: Trusted ones in this
// process (on the loader's plug-in thread for their main-thread calls), Isolated ones each render instance in a host
// of its own.
namespace {

constexpr const char* kPluginDelay = "org.example.caw-loader.delay";  // state: its delay and latency; "7" a gain
constexpr const char* kPluginGain = "org.example.caw-loader.gain";    // "7" a gain 0..4

// Two tracks: "t" through the stateful delay plug-in (its state sets a delay and latency of 300 frames, a low-pass
// carried block to block, gain 1.5), "u" through the gain plug-in (x0.5), which the compensation delays with "t".
const char* kPluginProject = R"({"caw_project":1,"bpm":120,"loop_bars":1,
    "modules":[{"id":"hold","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 4 1\n8 E4 2 1\n"}],
    "layers":[{"id":"t","name":"T","pattern":"hold",
      "instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":0,"level":0.5}},
      "components":[{"id":"org.example.caw-loader.delay","params":{"7":1.5},"state":"LAEAAA==","state_version":1}]},
     {"id":"u","name":"U","pattern":"hold",
      "instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":1,"level":0.25}},
      "components":[{"id":"org.example.caw-loader.gain","params":{"7":0.5}}]}]})";

bool loadPluginFile(CawEngine* e, const char* path, int32_t trust) {
    char* r = caw_engine_load_plugin(e, path, trust, CAW_SCAN_CLAP);
    const std::string text = r ? r : "";
    caw_free(r);
    if (!ok(text)) std::fprintf(stderr, "plug-in load: %s\n", text.c_str());
    return ok(text);
}

// The live engine as the app has it: both fixture files loaded under `trust`, the project playing them, and (Trusted)
// the loader's pump run as the app's timer runs it, so playback compensates the latency the delay's state set.
CawEngine* liveEngineWithPlugins(int32_t trust) {
    CawEngine* e = caw_engine_create(48000);
    const bool loaded = loadPluginFile(e, CAW_LOADER_DELAY, trust) && loadPluginFile(e, CAW_LOADER_FIXTURE, trust);
    CHECK(loaded);
    if (!loaded) {
        caw_engine_destroy(e);
        return nullptr;
    }
    char* set = caw_engine_set_project(e, kPluginProject);
    const bool playing = set && ok(set);
    if (!playing) std::fprintf(stderr, "set: %s\n", set ? set : "");
    caw_free(set);
    CHECK(playing);
    if (trust == CAW_NATIVE_TRUST_TRUSTED) {
        int32_t changed = 0;
        for (int i = 0; i < 400 && changed == 0; ++i) {
            changed = caw_engine_plugin_idle(e);
            if (changed == 0) std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        CHECK(changed > 0);  // the delay's 300 frames, compensated from now on
    }
    return e;
}

// kPluginProject, the delay's state replaced by `state` (base64).
ProjectSpec pluginProject(const char* state = nullptr) {
    std::string json = kPluginProject;
    if (state) json.replace(json.find("LAEAAA=="), 8, state);
    ProjectSpec p;
    std::string error;
    CHECK(parseProject(json, p, error));
    return p;
}

// 40 blocks of 512 frames of an engine, interleaved.
std::vector<float> runOffline(Engine& e) {
    e.play();
    std::vector<float> l(512), r(512), lr;
    for (int i = 0; i < 40; ++i) {
        e.process(l.data(), r.data(), 512);
        for (int k = 0; k < 512; ++k) lr.insert(lr.end(), {l[k], r[k]});
    }
    return lr;
}

}  // namespace

// The owner's rule (2026-12-10): a plug-in the user loaded plays in exports too. The song render of a project with two
// Trusted plug-ins (one with state that sets its latency and a filter carried block to block) is bit for bit what the
// live engine plays; without the engine, or with an allow-list that leaves a plug-in out, it fails "not loaded".
TEST(a_song_export_plays_trusted_plugins_bit_for_bit_as_playback) {
    CawEngine* live = liveEngineWithPlugins(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("plugin");
    const JobOutcome gap = songExport(live, false, dir, {}, kPluginProject);
    CHECK_EQ(gap.state, int32_t{CAW_JOB_FAILED});
    CHECK(gap.error.find("is not loaded") != std::string::npos);
    const JobOutcome partial = songExport(live, true, dir, {kPluginGain}, kPluginProject);
    CHECK_EQ(partial.state, int32_t{CAW_JOB_FAILED});
    CHECK(partial.error.find("is not loaded") != std::string::npos);
    const JobOutcome o = songExport(live, true, dir, {kPluginDelay, kPluginGain}, kPluginProject);
    CHECK_EQ(o.state, int32_t{CAW_JOB_SUCCEEDED});
    const std::vector<float> file = readFloatWav(dir + "/Gain.wav");
    const int64_t frames = 2 * 48000;
    CHECK_EQ(file.size(), static_cast<size_t>(frames) * 2);
    const std::vector<float> played = playLive(live, frames);
    CHECK(file == played);
    const auto p = peaks(file);
    CHECK(p.first > 0.1 && p.second > 0.05);
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// The render reads each Trusted instance's latency itself (at activate and after its state), never from the live
// engine's pump: its compensation is right from its first build, whatever the live engine has pumped.
TEST(a_borrowed_trusted_plugin_compensates_the_latency_its_state_sets) {
    Engine live(48000);
    PluginLoader loader(live);
    CHECK(loader.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    LentComponents lent = live.lendLoadedComponents({kPluginDelay, kPluginGain, kGain});
    CHECK(lent && lent->size() == 2);
    Engine offline(48000);
    offline.borrowComponents(lent);
    CHECK(ok(offline.setProjectOffline(pluginProject())));
    CHECK_EQ(offline.layerLatency("t"), int64_t{300});
    CHECK_EQ(loader.idle(), 0u);  // the live pump leaves a render's instances alone
    CHECK_EQ(offline.layerLatency("t"), int64_t{300});
    CHECK_EQ(loader.liveInstances(), size_t{2});  // the render's instances, on the loader's plug-in thread
    const std::vector<float> a = runOffline(offline);
    CHECK(peaks(a).first > 0.1);
}

// A plug-in that reports the latency its state set only after several main-thread callbacks (the fixture's second
// state word: 8 rounds) is still compensated in the render: a lent instance's idle work runs after its state load
// until it asks nothing more (kSettleQuiet), not once. One that never stops asking is given up on at kSettleLimit (3 s):
// the render builds with the latency it has then.
TEST(a_borrowed_plugin_whose_latency_settles_over_several_callbacks_is_compensated) {
    Engine live(48000);
    PluginLoader loader(live);
    CHECK(loader.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    const LentComponents lent = live.lendLoadedComponents({kPluginDelay, kPluginGain});
    {
        Engine offline(48000);
        offline.borrowComponents(lent);
        CHECK(ok(offline.setProjectOffline(pluginProject("LAEAAAgAAAA="))));  // 300 frames, after 8 callbacks
        CHECK_EQ(offline.layerLatency("t"), int64_t{300});
    }
    Engine endless(48000);
    endless.borrowComponents(lent);
    const auto start = std::chrono::steady_clock::now();
    CHECK(ok(endless.setProjectOffline(pluginProject("LAEAAP////8="))));  // asks for callbacks for ever
    const auto took = std::chrono::steady_clock::now() - start;
    CHECK(took >= std::chrono::milliseconds(2900) && took < std::chrono::seconds(20));
    CHECK_EQ(endless.layerLatency("t"), int64_t{0});
}

// The live pump never holds the engine's control lock while it waits for the plug-in thread: with that thread slow
// (a render's plug-in call, here a stall before the pump's second task), a live control call still returns at once,
// and the latency is compensated once the thread gets to it.
TEST(a_slow_plugin_thread_never_blocks_the_live_engines_control_calls) {
    Engine live(48000);
    PluginLoader loader(live);
    CHECK(loader.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(ok(live.setProject(pluginProject())));
    CHECK_EQ(live.layerLatency("t"), int64_t{0});  // the delay's 300 frames are not pumped yet
    PluginLoader::stallPluginThreadForTest(1, 800);
    std::atomic<uint32_t> changed{0};
    std::thread pump([&] { changed = loader.idle(); });
    std::this_thread::sleep_for(std::chrono::milliseconds(200));  // the pump waits for its stalled second task
    const auto start = std::chrono::steady_clock::now();
    const int64_t during = live.layerLatency("t");
    const auto took = std::chrono::steady_clock::now() - start;
    pump.join();
    PluginLoader::stallPluginThreadForTest(-1, 0);
    CHECK(took < std::chrono::milliseconds(300));
    CHECK_EQ(during, int64_t{0});
    CHECK(changed.load() > 0);
    CHECK_EQ(live.layerLatency("t"), int64_t{300});
}

// The user Blocks a plug-in while an export that borrowed it renders: the render stops at its next chunk and fails
// "not loaded", as for a component.
TEST(a_plugin_withheld_mid_render_fails_the_render_not_loaded) {
    CawEngine* live = liveEngineWithPlugins(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("plugin-withhold-mid");
    const JobOutcome o = withholdMidRender(live, {kPluginDelay, kPluginGain}, kPluginProject, kPluginDelay, dir);
    CHECK_EQ(o.state, int32_t{CAW_JOB_FAILED});
    CHECK(o.error.find("is not loaded") != std::string::npos);
    CHECK(o.error.find("during the render") != std::string::npos);
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// An unload refused part way (one plug-in of the file still plays) puts back the ones it removed with their withdrawn
// flags: a plug-in the user Blocked stays withheld, never lent again.
TEST(an_unload_refused_part_way_keeps_a_withheld_plugin_withheld) {
    Engine live(48000);
    PluginLoader loader(live);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    ProjectSpec playing;
    std::string error;
    CHECK(parseProject(R"({"caw_project":1,"bpm":120,"loop_bars":1,
        "modules":[{"id":"hold","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 4 1\n"}],
        "layers":[{"id":"t","name":"T","pattern":"hold",
          "instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":0,"level":0.5}},
          "components":[{"id":"org.example.caw-loader.invert"}]}]})",
                       playing, error));
    CHECK(ok(live.setProject(playing)));  // the invert plays: the file's unload is refused at it
    CHECK(live.lendLoadedComponents({kPluginGain}));  // lendable until the user Blocks it
    CHECK(live.withholdNativeComponent(kPluginGain));
    const PluginUnloadResult refused = loader.unload(CAW_LOADER_FIXTURE);  // the gain goes, then the invert refuses
    CHECK(!refused.ok && refused.error == PluginLoadError::InUse);
    CHECK(live.componentRegistered(kPluginGain));  // put back
    CHECK(!live.lendLoadedComponents({kPluginGain}));  // still withheld
}

// Unloading a plug-in while a render holds it is refused (the file stays open for the render, as a Trusted
// component's library stays loaded); the render keeps playing after the loader and the live engine are gone, and once
// it lets go the file unloads.
TEST(a_trusted_plugin_lent_to_a_render_stays_open_until_the_render_ends) {
    const ProjectSpec p = pluginProject();
    std::vector<float> reference;
    {
        Engine live(48000);
        PluginLoader loader(live);
        CHECK(loader.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
        CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
        Engine offline(48000);
        offline.borrowComponents(live.lendLoadedComponents({kPluginDelay, kPluginGain}));
        CHECK(ok(offline.setProjectOffline(p)));
        reference = runOffline(offline);
    }
    auto live = std::make_unique<Engine>(48000);
    auto loader = std::make_unique<PluginLoader>(*live);
    CHECK(loader->load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    CHECK(loader->load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    LentComponents lent = live->lendLoadedComponents({kPluginDelay, kPluginGain});
    const PluginUnloadResult held = loader->unload(CAW_LOADER_DELAY);
    CHECK(!held.ok && held.error == PluginLoadError::InUse);  // lent, not yet built: the render holds it already
    {
        Engine offline(48000);
        offline.borrowComponents(lent);
        lent.reset();
        CHECK(ok(offline.setProjectOffline(p)));
        CHECK_EQ(loader->liveInstances(), size_t{2});  // a render's instances count as the file's
        CHECK(loader->unload(CAW_LOADER_DELAY).error == PluginLoadError::InUse);
        loader.reset();
        live.reset();  // the live engine and its loader go first: the files stay open for the render
        const std::vector<float> after = runOffline(offline);
        CHECK(after == reference);
    }
    // A lent copy holds the entry until it is released; then the file unloads.
    Engine again(48000);
    PluginLoader second(again);
    CHECK(second.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
    lent = again.lendLoadedComponents({kPluginDelay});
    CHECK(!second.unload(CAW_LOADER_DELAY).ok);
    lent.reset();
    CHECK(second.unload(CAW_LOADER_DELAY).ok);
}

// The user Blocks a plug-in file (the app calls caw_engine_withhold_component for each of its plug-ins): it is never
// lent again, and a render that borrowed it before fails "not loaded" at its next build; through the C API too, for a
// job submitted before the Block that starts after it. A plug-in id never loaded is not withheld.
TEST(a_withheld_plugin_is_not_lent_and_a_borrowed_one_reads_as_not_loaded) {
    const ProjectSpec p = pluginProject();
    {
        Engine live(48000);
        PluginLoader loader(live);
        CHECK(loader.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
        CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Trusted).ok);
        const LentComponents lent = live.lendLoadedComponents({kPluginDelay, kPluginGain});
        Engine offline(48000);
        offline.borrowComponents(lent);
        CHECK(ok(offline.setProjectOffline(p)));
        CHECK(live.withholdNativeComponent(kPluginDelay));
        CHECK(!live.withholdNativeComponent("org.example.never-loaded"));
        const LentComponents after = live.lendLoadedComponents({kPluginDelay, kPluginGain});
        CHECK(after && after->size() == 1);  // the gain only
        Engine later(48000);
        later.borrowComponents(lent);
        const std::string refused = later.setProjectOffline(p);
        CHECK(!ok(refused) && refused.find("is not loaded") != std::string::npos);
    }
    CawEngine* live = liveEngineWithPlugins(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("plugin-withhold");
    CawWorkerPool* pool = caw_worker_pool_create(1);  // one worker: the export waits behind the long render
    CawRenderOptions longOpts{};
    longOpts.kind = CAW_EXPORT_FREE;
    longOpts.sample_rate = 48000;
    longOpts.seconds = 600;
    const std::string longOut = dir + "/long.wav";
    CawJob* blocker = caw_worker_pool_submit_render(pool, R"({"caw_project":1,"bpm":120,"layers":[]})", &longOpts,
                                                    longOut.c_str(), CAW_JOB_OFFLINE);
    const char* allowed[] = {kPluginDelay, kPluginGain};
    const std::string request = R"({"out_dir":")" + dir + R"(","project":"Gain","bit_depth":32})";
    CawJob* job = caw_worker_pool_submit_song_with_engine(pool, live, allowed, 2, kPluginProject, request.c_str(),
                                                          CAW_JOB_OFFLINE);
    CHECK_EQ(caw_engine_withhold_component(live, kPluginDelay), 1);  // Blocked while the export waits to start
    caw_job_cancel(blocker);
    finish(blocker);
    const JobOutcome o = finish(job);
    CHECK_EQ(o.state, int32_t{CAW_JOB_FAILED});
    CHECK(o.error.find("is not loaded") != std::string::npos);
    CHECK(peaks(playLive(live, 48000), 24000).first > 0.1);  // playback keeps it until its project lets it go
    caw_worker_pool_destroy(pool);
    caw_engine_destroy(live);
    std::filesystem::remove_all(dir);
}

// Destroying the live engine (and its loader) never waits for a render that borrows its plug-ins: a job that started
// first plays them to the end, one that starts after fails "not loaded" (API 58's guarantee, kept for plug-ins).
TEST(destroying_the_live_engine_does_not_wait_for_a_render_that_borrows_its_plugins) {
    CawEngine* live = liveEngineWithPlugins(CAW_NATIVE_TRUST_TRUSTED);
    if (!live) return;
    const std::string dir = tempDir("plugin-destroy");
    const std::string request = R"({"out_dir":")" + dir + R"(","project":"Gain","bit_depth":32})";
    CawWorkerPool* pool = caw_worker_pool_create(2);
    const char* allowed[] = {kPluginDelay, kPluginGain};
    CawJob* job = caw_worker_pool_submit_song_with_engine(pool, live, allowed, 2, kPluginProject, request.c_str(),
                                                          CAW_JOB_OFFLINE);
    caw_engine_destroy(live);
    const JobOutcome o = finish(job);
    CHECK(o.state == CAW_JOB_SUCCEEDED || o.error.find("is not loaded") != std::string::npos);
    if (o.state == CAW_JOB_SUCCEEDED) CHECK(peaks(readFloatWav(dir + "/Gain.wav")).first > 0.1);
    caw_worker_pool_destroy(pool);
    std::filesystem::remove_all(dir);
}

#if CAW_ISOLATED_HOST
// Isolated plug-ins stay isolated in the export: each render instance in a host of its own (never the live entry's),
// which the render waits for block by block, so the file is the same every run, and it nulls against the Trusted
// export the exchange's 512 frames later (every track waits for the slowest, so the whole mix moves by them).
TEST(a_song_export_plays_isolated_plugins_deterministically_and_as_trusted) {
    CawEngine* trusted = liveEngineWithPlugins(CAW_NATIVE_TRUST_TRUSTED);
    CawEngine* isolated = liveEngineWithPlugins(CAW_NATIVE_TRUST_ISOLATED);
    if (!trusted || !isolated) {
        if (trusted) caw_engine_destroy(trusted);
        if (isolated) caw_engine_destroy(isolated);
        return;
    }
    const uint32_t liveHosts = caw::isolation::liveIsolatedHosts();
    const std::string a = tempDir("plugin-trusted"), b = tempDir("plugin-isolated"), c = tempDir("plugin-isolated2");
    CHECK_EQ(songExport(trusted, true, a, {kPluginDelay, kPluginGain}, kPluginProject).state, int32_t{CAW_JOB_SUCCEEDED});
    CHECK_EQ(songExport(isolated, true, b, {kPluginDelay, kPluginGain}, kPluginProject).state, int32_t{CAW_JOB_SUCCEEDED});
    CHECK_EQ(songExport(isolated, true, c, {kPluginDelay, kPluginGain}, kPluginProject).state, int32_t{CAW_JOB_SUCCEEDED});
    CHECK_EQ(caw::isolation::offlineIsolatedHosts(), 0u);  // the export's own hosts, stopped with it
    CHECK_EQ(caw::isolation::liveIsolatedHosts(), liveHosts);  // playback's untouched
    const std::vector<float> t = readFloatWav(a + "/Gain.wav");
    const std::vector<float> i1 = readFloatWav(b + "/Gain.wav");
    const std::vector<float> i2 = readFloatWav(c + "/Gain.wav");
    CHECK(!i1.empty() && i1 == i2);  // the same each time
    CHECK_EQ(i1.size(), t.size());
    const size_t late = 2 * caw::isolation::kIsolatedLatencyFrames;  // interleaved
    double worst = 0.0;
    for (size_t k = 0; k + late < i1.size() && k < t.size(); ++k)
        worst = std::max(worst, static_cast<double>(std::fabs(i1[k + late] - t[k])));
    if (worst > 1e-6) std::fprintf(stderr, "isolated plug-in export null: worst %g\n", worst);
    CHECK(worst <= 1e-6);
    CHECK(peaks(i1, late).first > 0.1);
    caw_engine_destroy(trusted);
    caw_engine_destroy(isolated);
    for (const std::string& d : {a, b, c}) std::filesystem::remove_all(d);
}

// An Isolated plug-in is lent as a description of the render's own: the live engine can unload the file while a
// render has it (the render's hosts hold nothing of the live entry) and the render still plays; a copy lent before the
// unload makes no new instance after it. A withheld one is not lent.
TEST(an_isolated_plugin_is_lent_without_the_live_entry) {
    const ProjectSpec p = pluginProject();
    Engine live(48000);
    PluginLoader loader(live);
    CHECK(loader.load(CAW_LOADER_DELAY, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
    CHECK(loader.load(CAW_LOADER_FIXTURE, PluginFormat::Clap, NativeModuleTrust::Isolated).ok);
    LentComponents lent = live.lendLoadedComponents({kPluginDelay, kPluginGain});
    CHECK(lent && lent->size() == 2);
    {
        Engine offline(48000);
        offline.borrowComponents(lent);
        CHECK(ok(offline.setProjectOffline(p)));
        CHECK_EQ(offline.layerLatency("t"), int64_t(300 + caw::isolation::kIsolatedLatencyFrames));
        CHECK(loader.unload(CAW_LOADER_DELAY).ok);  // the render's hosts hold nothing of the live entry
        CHECK(peaks(runOffline(offline), 2 * caw::isolation::kIsolatedLatencyFrames).first > 0.1);
    }
    Engine later(48000);
    later.borrowComponents(lent);
    const std::string refused = later.setProjectOffline(p);
    CHECK(!ok(refused) && refused.find("is not loaded") != std::string::npos);
    CHECK(live.withholdNativeComponent(kPluginGain));
    CHECK(!live.lendLoadedComponents({kPluginGain}));
    CHECK_EQ(caw::isolation::offlineIsolatedHosts(), 0u);
}
#endif  // CAW_ISOLATED_HOST
#endif  // CAW_PLUGIN_LOADER && CAW_LOADER_FIXTURE && CAW_LOADER_DELAY

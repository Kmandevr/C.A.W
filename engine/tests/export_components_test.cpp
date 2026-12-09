// Exports of a project that uses a native component the live engine loaded (the export gap, API 58).
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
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

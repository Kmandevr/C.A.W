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
#include "test.h"

using namespace caw;

namespace {

constexpr const char* kGain = "org.caw.tests.native-loader.gain";  // left/right gains 0..4

// One track holding a 0.5 sine through the gain component (left x2, right x0.5) for one bar.
const char* kProject = R"({"caw_project":1,"bpm":120,"loop_bars":1,
    "modules":[{"id":"hold","source":"---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"}],
    "layers":[{"id":"t","name":"T","pattern":"hold",
      "instrument":{"id":"org.caw.test.osc","params":{"mode":1,"shape":0,"level":0.5}},
      "components":[{"id":"org.caw.tests.native-loader.gain","params":{"left":2,"right":0.5}}]}]})";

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

// The live engine as the app has it: the gain component loaded under `trust`, the project playing it.
CawEngine* liveEngineWithGain(int32_t trust) {
    const char* path = caw::test::nativeComponentPath();
    CHECK(path != nullptr);
    if (!path) return nullptr;
    CawEngine* engine = caw_engine_create(48000);
    char* loaded = caw_engine_load_component(engine, path, kGain, trust);
    const std::string text = loaded ? loaded : "";
    caw_free(loaded);
    if (!ok(text)) std::fprintf(stderr, "load: %s\n", text.c_str());
    CHECK(ok(text));
    char* set = caw_engine_set_project(engine, kProject);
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

// The song render's mix (32-bit float) through the worker pool, with or without the live engine.
JobOutcome songExport(CawEngine* lender, bool withEngine, const std::string& dir) {
    const std::string request = R"({"out_dir":")" + dir + R"(","project":"Gain","bit_depth":32})";
    CawWorkerPool* pool = caw_worker_pool_create(2);
    CawJob* job = withEngine
        ? caw_worker_pool_submit_song_with_engine(pool, lender, kProject, request.c_str(), CAW_JOB_OFFLINE)
        : caw_worker_pool_submit_song(pool, kProject, request.c_str(), CAW_JOB_OFFLINE);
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
    const JobOutcome o = finish(
        caw_worker_pool_submit_render_with_engine(pool, live, kProject, &opts, out.c_str(), CAW_JOB_OFFLINE));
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
    CHECK(!live->lendLoadedComponents());  // nothing loaded, nothing lent
    CHECK(live->loadNativeComponent(path, kGain, NativeModuleTrust::Trusted).success);
    LentComponents lent = live->lendLoadedComponents();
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
    lent = again.lendLoadedComponents();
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
    CawJob* job = caw_worker_pool_submit_song_with_engine(pool, live, kProject, request.c_str(), CAW_JOB_OFFLINE);
    caw_engine_destroy(live);  // either before the job lent (it then fails "not loaded") or after (it plays)
    const JobOutcome o = finish(job);
    CHECK(o.state == CAW_JOB_SUCCEEDED || o.error.find("is not loaded") != std::string::npos);
    caw_worker_pool_destroy(pool);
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
#endif

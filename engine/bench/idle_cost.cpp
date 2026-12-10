// caw_bench SECONDS 604 [TRACKS] [PHASE]: what a project with many tracks costs while nothing sounds (stopped, playing empty clips, after every tail has died), per callback and under callgrind per phase, and its threads' wake-ups while idle.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "engine.h"
#include "play_ahead.h"
#include "project.h"
#include "stress_scenarios.h"

// Callgrind's client requests (no-ops outside valgrind): each phase's window is its own dump, so its instructions
// are only the measured callbacks' (`valgrind --tool=callgrind caw_bench S 604 ...`; docs/engine-performance.md).
#if defined(__has_include)
#if __has_include(<valgrind/callgrind.h>)
#include <valgrind/callgrind.h>
#define CAW_IDLE_CALLGRIND 1
#endif
#endif
#ifndef CAW_IDLE_CALLGRIND
#define CALLGRIND_ZERO_STATS
#define CALLGRIND_DUMP_STATS_AT(name) (void)(name)
#endif

using namespace caw;
using namespace caw::stress;
using Clock = std::chrono::steady_clock;

namespace {

constexpr int kRate = 48000;
constexpr int kFrames = 256;  // the suite's callback (caw_bench 500)

// The 16-track song's tracks (typical instruments and effects, sends, two buses, a keyed ducker, two LFOs on
// cutoffs, a master chain) repeated to `n`, playing nothing: every pattern empty. `tails`: each clip plays its
// pattern's first bar once, then 15 bars (about 29 s) of nothing, so the tails ring out and the project sleeps.
ProjectSpec idleSong(int n, bool tails) {
    ProjectSpec p = bigSong(n, false);
    p.name = std::to_string(n) + " idle tracks" + (tails ? ", after their tails" : "");
    if (tails) {
        p.loopBars = 16;
        for (LayerSpec& l : p.layers)
            for (ClipSpec& c : l.clips) {
                c.lengthSteps = 16;
                c.loop = false;
            }
    } else {
        for (ModuleSpec& m : p.modules) m.source = patternSource(m.id, "4 bars", "");
    }
    return p;
}

struct Window {
    double meanUs = 0, p99Us = 0, maxUs = 0;
    float peak = 0;
};

Window timed(Engine& e, double seconds, const char* dump) {
    const int calls = std::max(1, static_cast<int>(seconds * kRate / kFrames));
    std::vector<float> l(kFrames), r(kFrames);
    std::vector<double> us;
    us.reserve(static_cast<size_t>(calls));
    Window w;
    CALLGRIND_ZERO_STATS;
    for (int c = 0; c < calls; ++c) {
        const auto t0 = Clock::now();
        e.process(l.data(), r.data(), kFrames);
        us.push_back(std::chrono::duration<double, std::micro>(Clock::now() - t0).count());
        for (int i = 0; i < kFrames; ++i) w.peak = std::max({w.peak, std::fabs(l[i]), std::fabs(r[i])});
    }
    CALLGRIND_DUMP_STATS_AT(dump);
    for (double v : us) w.meanUs += v;
    w.meanUs /= static_cast<double>(us.size());
    std::sort(us.begin(), us.end());
    w.p99Us = us[us.size() * 99 / 100];
    w.maxUs = us.back();
    return w;
}

// Runs callbacks until the output has stayed under -100 dBFS for a second (at most `most` seconds); the seconds run,
// and the loudest sample on the way in `loudest`.
double untilQuiet(Engine& e, double most, float& loudest) {
    std::vector<float> l(kFrames), r(kFrames);
    const int calls = static_cast<int>(most * kRate / kFrames);
    int quiet = 0;
    for (int c = 0; c < calls; ++c) {
        e.process(l.data(), r.data(), kFrames);
        float peak = 0;
        for (int i = 0; i < kFrames; ++i) peak = std::max({peak, std::fabs(l[i]), std::fabs(r[i])});
        loudest = std::max(loudest, peak);
        quiet = peak < 1e-5f ? quiet + kFrames : 0;
        if (quiet >= kRate) return static_cast<double>(c + 1) * kFrames / kRate;
    }
    return most;
}

void run(Engine& e, int frames) {
    std::vector<float> l(kFrames), r(kFrames);
    for (int done = 0; done < frames; done += kFrames) e.process(l.data(), r.data(), kFrames);
}

void report(int n, const char* phase, const Window& w, const char* note = "") {
    std::printf("%3d tracks  %-16s mean %8.1f us  p99 %8.1f us  max %8.1f us  peak %.1e%s\n", n, phase, w.meanUs, w.p99Us,
                w.maxUs, static_cast<double>(w.peak), note);
}

// Context switches (voluntary and not) of every thread of this process but the calling one, from Linux's
// /proc/self/task/*/status: each is a thread waking. -1 where there is no /proc. `threads`: how many there were.
long long otherThreadSwitches(int& threads) {
    namespace fs = std::filesystem;
    threads = 0;
    std::error_code ec;
    const fs::path tasks = "/proc/self/task";
    if (!fs::exists(tasks, ec)) return -1;
    const std::string self = [] {
        std::ifstream f("/proc/thread-self/stat");
        std::string tid;
        f >> tid;
        return tid;
    }();
    long long sum = 0;
    for (const fs::directory_entry& d : fs::directory_iterator(tasks, ec)) {
        if (d.path().filename().string() == self) continue;
        ++threads;
        std::ifstream f(d.path() / "status");
        std::string line;
        while (std::getline(f, line))
            if (line.rfind("voluntary_ctxt_switches:", 0) == 0 || line.rfind("nonvoluntary_ctxt_switches:", 0) == 0)
                sum += std::atoll(line.c_str() + line.find(':') + 1);
    }
    return sum;
}

// The engine's own threads while nothing plays, play-ahead on and the live mix pool started as a device has them:
// with the device closed (no callbacks), and open and stopped (callbacks paced in real time, as a device calls):
// wake-ups a second of every thread but the callback's. `coldOff`: play-ahead's producers nap every 5 ms when idle,
// as before its cold sleep (PlayAhead::coldOffForTest).
void wakeups(int n, double seconds, bool coldOff) {
    PlayAhead::coldOffForTest.store(coldOff);
    {
        Engine e(kRate);
        e.setPlayAhead(true);
        e.setProject(idleSong(n, false));
        e.startLiveMixPool();
        run(e, kRate / 4);
        std::this_thread::sleep_for(std::chrono::milliseconds(1500));  // past play-ahead's idle second (kColdAfterMs)
        const char* label = coldOff ? "before (5 ms naps)" : "now";
        int threads = 0;
        const long long a = otherThreadSwitches(threads);
        std::this_thread::sleep_for(std::chrono::duration<double>(seconds));
        const long long b = otherThreadSwitches(threads);
        if (a < 0) {
            std::printf("%3d tracks  wake-ups: no /proc here\n", n);
        } else {
            std::printf("%3d tracks  %-19s device closed, stopped: %2d other threads, %7.1f wake-ups/s\n", n, label,
                        threads, static_cast<double>(b - a) / seconds);
            std::vector<float> l(kFrames), r(kFrames);
            const auto period = std::chrono::duration<double>(static_cast<double>(kFrames) / kRate);
            const long long c = otherThreadSwitches(threads);
            const auto start = Clock::now();
            int calls = 0;
            while (Clock::now() - start < std::chrono::duration<double>(seconds)) {
                e.process(l.data(), r.data(), kFrames);
                ++calls;
                std::this_thread::sleep_until(start + std::chrono::duration_cast<Clock::duration>(period * calls));
            }
            const long long d = otherThreadSwitches(threads);
            std::printf("%3d tracks  %-19s device open, stopped:   %2d other threads, %7.1f wake-ups/s (%.1f callbacks/s)\n",
                        n, label, threads, static_cast<double>(d - c) / seconds, calls / seconds);
        }
        e.stopLiveMixPool();
    }
    PlayAhead::coldOffForTest.store(false);
}

}  // namespace

int idleCost(double seconds, int argc, char** argv) {
    // `caw_bench S 604 [TRACKS] [PHASE]`: TRACKS 16 and 64 by default; PHASE stopped, empty or tails (all by default), or wakeups (threads, in real time).
    std::vector<int> counts = {16, 64};
    if (argc > 3) counts = {std::clamp(std::atoi(argv[3]), 1, 256)};
    const std::string only = argc > 4 ? argv[4] : "";
    std::printf("Idle projects: %d-frame callbacks at %d Hz (budget %.0f us), %.1f s a window\n", kFrames, kRate,
                1e6 * kFrames / kRate, seconds);
    for (const int n : counts) {
        char dump[64];
        if (only.empty() || only == "stopped" || only == "empty") {
            Engine e(kRate);
            e.setProject(idleSong(n, false));
            run(e, kRate / 4);  // the project applied (the suite's 0.25 s)
            if (only.empty() || only == "stopped") {
                std::snprintf(dump, sizeof dump, "idle_%d_stopped", n);
                report(n, "stopped", timed(e, seconds, dump));
            }
            if (only.empty() || only == "empty") {
                e.play();
                run(e, kRate / 2);  // past Play's first callbacks
                std::snprintf(dump, sizeof dump, "idle_%d_empty", n);
                report(n, "playing, empty", timed(e, seconds, dump));
            }
        }
        if (only == "wakeups") {
            wakeups(n, seconds, true);
            wakeups(n, seconds, false);
            continue;
        }
        if (only.empty() || only == "tails") {
            Engine e(kRate);
            e.setProject(idleSong(n, true));
            run(e, kRate / 4);
            e.play();
            float loudest = 0;
            const double rang = untilQuiet(e, 25.0, loudest);
            char note[96];
            std::snprintf(note, sizeof note, "  (quiet after %.1f s, peak %.2f before)", rang, static_cast<double>(loudest));
            std::snprintf(dump, sizeof dump, "idle_%d_tails", n);
            const Window w = timed(e, std::min(seconds, 28.0 - rang), dump);
            report(n, "after tails", w, note);
        }
    }
    return 0;
}

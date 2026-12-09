// caw_bench's reference workload (`caw_bench SECONDS 300`–`310`): a fixed DSP loop timed next to each device, so
// a cost ceiling means "cost relative to the reference" and a busy machine slows both alike (docs/performance.md).
#pragma once

#include <algorithm>
#include <string>
#include <cstring>
#include <cstdlib>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <ctime>

namespace caw::bench {

// The reference's µs per second of audio on the x86 box where the ceilings were set (2026-11-19, idle), timed in
// interleaved chunks as RelativeCost times it (a long run alone reads about 1640: chunks start with colder caches).
// A device's cost relative to the reference, times this, reads in that box's µs, so the ceilings keep their numbers.
inline constexpr double kReferenceUs = 1800.0;

// The calling thread's CPU time where the platform has it (POSIX CLOCK_THREAD_CPUTIME_ID), so time the scheduler
// gives other processes is not counted; elsewhere the steady wall clock. A std::chrono clock.
struct CpuClock {
    using duration = std::chrono::nanoseconds;
    using rep = duration::rep;
    using period = duration::period;
    using time_point = std::chrono::time_point<CpuClock>;
    static constexpr bool is_steady = true;
    static time_point now() noexcept {
#if defined(CLOCK_THREAD_CPUTIME_ID)
        timespec ts{};
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts);
        return time_point(duration(static_cast<rep>(ts.tv_sec) * 1000000000 + ts.tv_nsec));
#else
        return time_point(std::chrono::duration_cast<duration>(std::chrono::steady_clock::now().time_since_epoch()));
#endif
    }
};

// How many interleaved reference and device runs each case takes; the best of each is kept.
inline constexpr int kRuns = 9;

namespace detail {
// One 64-frame stereo block: noise through a biquad low-pass, a tanh and a 16,384-frame delay line (128 KB), so
// the loop has a device's mix of arithmetic, a transcendental and memory traffic. Not inlined, like a process().
[[gnu::noinline]] inline float referenceBlock(uint32_t& seed, double* z, float* delay, uint32_t& pos) {
    constexpr double b0 = 0.0039160, b1 = 0.0078320, b2 = 0.0039160, a1 = -1.8153396, a2 = 0.8310036;  // 1 kHz, Q 0.7
    float acc = 0;
    for (int i = 0; i < 64; ++i) {
        for (int c = 0; c < 2; ++c) {
            seed = seed * 1664525u + 1013904223u;
            const double x = static_cast<double>(seed >> 8) / 8388608.0 - 1.0;
            double* s = z + 4 * c;  // x1, x2, y1, y2
            const double y = b0 * x + b1 * s[0] + b2 * s[1] - a1 * s[2] - a2 * s[3];
            s[1] = s[0];
            s[0] = x;
            s[3] = s[2];
            s[2] = y;
            const float shaped = std::tanh(static_cast<float>(3.0 * y));
            float* line = delay + 16384 * c;
            const float echo = line[(pos + 16384 - 9973) & 16383];
            line[pos] = shaped + 0.5f * echo;
            acc += echo;
        }
        pos = (pos + 1) & 16383;
    }
    return acc;
}
}  // namespace detail

// The reference's state, kept between chunks (static: no allocation, so a bench counting bytes never sees it).
struct ReferenceState {
    double z[8] = {};
    float delay[2 * 16384] = {};
    uint32_t seed = 1, pos = 0;
};
inline ReferenceState& referenceState() {
    static ReferenceState s;
    return s;
}

// Seconds of thread CPU time the reference takes for `blocks` 64-frame stereo blocks.
inline double referenceSeconds(int64_t blocks) {
    static volatile float sink = 0;  // keeps the loop from being optimised away
    (void)sink;
    ReferenceState& s = referenceState();
    float acc = 0;
    const auto t0 = CpuClock::now();
    for (int64_t b = 0; b < blocks; ++b) acc += detail::referenceBlock(s.seed, s.z, s.delay, s.pos);
    const double t = std::chrono::duration<double>(CpuClock::now() - t0).count();
    sink = acc;
    return t;
}

// The reference's µs of CPU per second of 48 kHz stereo audio, one run of `seconds`.
inline double referenceUs(double seconds) {
    const int64_t blocks = static_cast<int64_t>(seconds * 48000.0 / 64);
    return referenceSeconds(blocks) * 1e6 / seconds;
}

// Times a device against the reference, interleaved finely: in each run, every kChunk device blocks the reference
// plays as many blocks, timed apart, so both share the same moments of load. A run's ratio is the device's total
// time over the reference's; the best of kRuns runs is kept, in kReferenceUs units (the calibration box's µs per
// second of audio). Use: begin() before a run's block loop, tick(b) first in each block, end() after the loop.
class RelativeCost {
public:
    static constexpr int kChunk = 32;  // 32 blocks of 64 frames: about 43 ms of audio between reference chunks

    void begin() {
        dev_ = ref_ = 0;
        t0_ = CpuClock::now();
    }
    void tick(int64_t block) {
        if (block % kChunk != 0) return;
        const auto t1 = CpuClock::now();
        dev_ += std::chrono::duration<double>(t1 - t0_).count();
        ref_ += referenceSeconds(kChunk);
        t0_ = CpuClock::now();
    }
    void end() {
        dev_ += std::chrono::duration<double>(CpuClock::now() - t0_).count();
        if (ref_ > 0) best_ = std::min(best_, dev_ / ref_);
    }
    double us() const { return best_ * kReferenceUs; }

private:
    CpuClock::time_point t0_{};
    double dev_ = 0, ref_ = 0, best_ = 1e30;
};

// CI's ceilings for one CPU model, set from that model's own readings (engine.yml exports CAW_RUNNER_CPU, lscpu's
// model name; #362). The costs are relative to the reference workload, but that ratio differs between cores, so a
// model whose rows read over the shared ceilings gets its own for them: about 1.15 times the most it read over four
// runs. Never below the shared ceiling, and unset off CI (a local run keeps the shared ones).
struct RunnerCeiling {
    const char* model;
    const char* row;
    double ceilingUs;
};
inline constexpr RunnerCeiling kRunnerCeilings[] = {
    // Neoverse-V3 (GitHub's Linux Arm64 runner, 4 CPUs), PR #361's runs of 2026-12-09.
    {"Neoverse-V3", "Duck: Carve, 16 bands, linked", 11300},
    {"Neoverse-V3", "Duck: Duck (1.0.8's class, for scale)", 2300},
    {"Neoverse-V3", "Talon: Down (the old class, for scale)", 2300},
    {"Neoverse-V3", "Mimic: built-in saw drone, 20 bands", 9900},
    {"Neoverse-V3", "Mimic: sidechain carrier, 20 bands", 9900},
    {"Neoverse-V3", "Sampler: 4 voices, stretched to the tempo", 104700},
    {"Neoverse-V3", "Sampler: 4 voices, stretched (Signalsmith)", 100700},
    {"Neoverse-V3", "Starling piano Normal: 16 voices", 48000},
    {"Neoverse-V3", "Starling piano Normal: 16 voices, pedal down", 51100},
    {"Neoverse-V3", "Starling piano Eco: 16 voices", 39700},
    {"Neoverse-V3", "Starling guitar Normal: 16 voices", 20200},
    {"Neoverse-V3", "Starling guitar High: 16 voices, let ring", 22100},
    {"Neoverse-V3", "Starling harp Normal: 16 voices", 20400},
    {"Neoverse-V3", "Starling harp Eco: 16 voices, Body 1", 20800},
    {"Neoverse-V3", "Woodpecker marimba: 16 voices", 16800},
    {"Neoverse-V3", "Woodpecker vibraphone: 16 voices, motor, pedal", 16500},
    {"Neoverse-V3", "Woodpecker tubular bells: 16 voices, High", 15800},
    {"Neoverse-V3", "Woodpecker timpani: 16 voices", 13800},
    {"Neoverse-V3", "Flock: 6 voices, a sample, +24 st (mips)", 9800},
    {"Neoverse-V3", "Flock: 16 voices, 128 grains (the cap, stress)", 45200},
    {"Neoverse-V3", "Acoustic kit: typical groove (Normal)", 14600},
    {"Neoverse-V3", "Acoustic kit: full kit ringing (Normal)", 34000},
    {"Neoverse-V3", "Acoustic kit: full kit ringing (Eco)", 20900},
    {"Neoverse-V3", "Acoustic kit: full kit ringing (High, exports)", 52600},
};
inline double runnerCeiling(const char* row, double shared) {
    static const std::string model = [] {
        const char* m = std::getenv("CAW_RUNNER_CPU");
        return std::string(m ? m : "");
    }();
    if (model.empty()) return shared;
    for (const auto& r : kRunnerCeilings)
        if (model == r.model && std::strcmp(row, r.row) == 0) return std::max(shared, r.ceilingUs);
    return shared;
}

}  // namespace caw::bench

// Float routing arithmetic shared by the mixer and graph summing inputs: saturating, never inf or NaN.
#pragma once

#include <atomic>
#include <bit>
#include <cfloat>
#include <cstdint>

namespace caw {

// Tests: the idle skips off (sleeping chains, silent nodes and routes, the chorus's and latency lines' silent runs;
// 2026-12-09), so a render can be compared with the full work's, bit for bit (engine_test.cpp).
inline std::atomic<bool> idleSkipsOffForTest{false};
inline bool idleSkips() noexcept { return !idleSkipsOffForTest.load(std::memory_order_relaxed); }
// Tests: how often each idle skip was taken, counted only while a test asks (idleSkipsCountingForTest). No
// thread-local storage (Android below API 29 emulates it, with a call on every access) and no shared write on the
// audio thread or the mix pool's workers otherwise: one relaxed load per skip.
struct IdleSkipCounts {
    std::atomic<uint64_t> chains{0};   // chains that slept through a block (ComponentChain::sleepsThrough)
    std::atomic<uint64_t> outputs{0};  // node outputs known +0 (GraphExecutor::markOutputSilent)
    std::atomic<uint64_t> chorus{0};   // chorus blocks that only stepped their sweep
    std::atomic<uint64_t> lines{0};    // latency lines' runs skipped (Engine::DelayLine::run)
    std::atomic<uint64_t> routes{0};   // latency-compensated routes skipped (Engine::runRoutes)
    uint64_t total() const noexcept {
        return chains.load() + outputs.load() + chorus.load() + lines.load() + routes.load();
    }
    void clear() noexcept {
        chains.store(0), outputs.store(0), chorus.store(0), lines.store(0), routes.store(0);
    }
};
inline std::atomic<bool> idleSkipsCountingForTest{false};
inline IdleSkipCounts idleSkipCountsForTest;
inline void countIdleSkip(std::atomic<uint64_t>& counter) noexcept {
    if (idleSkipsCountingForTest.load(std::memory_order_relaxed)) counter.fetch_add(1, std::memory_order_relaxed);
}

// One sample entering a float route: NaN becomes 0 and anything beyond float range saturates at
// +/-FLT_MAX, so a runaway source can't turn into inf (or NaN after a zero gain) and make the master
// drop the whole mix. In-range values convert exactly as a plain cast does.
// Written without branches (select, min, max), so loops over a block vectorize.
inline float routeSample(double x) noexcept {
    x = x == x ? x : 0.0;
    x = x < -static_cast<double>(FLT_MAX) ? -static_cast<double>(FLT_MAX) : x;
    x = x > static_cast<double>(FLT_MAX) ? static_cast<double>(FLT_MAX) : x;
    return static_cast<float>(x);
}

// routeSample for a float already: the same result, in float lanes (four to a vector, not two).
inline float routeSample(float x) noexcept {
    x = x == x ? x : 0.0f;
    x = x < -FLT_MAX ? -FLT_MAX : x;
    x = x > FLT_MAX ? FLT_MAX : x;
    return x;
}

// Accumulates one routed sample into a float sum with the same saturation.
inline float routeAdd(float sum, float sample) noexcept {
    float s = sum + sample;
    s = s == s ? s : 0.0f;
    s = s < -FLT_MAX ? -FLT_MAX : s;
    s = s > FLT_MAX ? FLT_MAX : s;
    return s;
}

// The largest |x[i]| of a block with no NaN in it (0 for none). Non-negative floats order as their bits do, so
// this is an integer max, which vectorizes (a float max reduction does not, for the sign of zero; and SSE2 has a
// signed 32-bit compare, not an unsigned one).
inline float peakAbs(const float* x, int n) noexcept {
    int32_t top = 0;
    for (int i = 0; i < n; ++i) {
        const int32_t bits = static_cast<int32_t>(std::bit_cast<uint32_t>(x[i]) & 0x7fffffffu);
        top = bits > top ? bits : top;
    }
    return std::bit_cast<float>(top);
}

// Every sample of x[0..n) is +0 (all bits clear): what a silent node's arithmetic gives exactly.
inline bool allPositiveZero(const float* x, int n) noexcept {
    uint32_t bits = 0;
    for (int i = 0; i < n; ++i) bits |= std::bit_cast<uint32_t>(x[i]);
    return bits == 0;
}

}  // namespace caw

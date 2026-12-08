// Saves and restores the floating-point control register around a call into a plug-in (x86 MXCSR, ARM64 FPCR).
#pragma once

// A plug-in may change the rounding mode or flush-to-zero and never put them back; the engine's own code after it
// would then compute different bits. The guard reads the control register before the call and writes it back after,
// with the compiler's intrinsics: user-mode register moves (stmxcsr/ldmxcsr, mrs/msr fpcr), no system call, lock or
// allocation, so the audio thread may use it. Other architectures have no guard (the engine builds for x86-64 and
// ARM64 only; docs/engine.md).

#include <cstdint>

#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || (defined(_M_IX86) && !defined(_M_ARM64EC))
#include <xmmintrin.h>
#define CAW_FP_CONTROL_X86 1
#elif defined(__aarch64__) || defined(_M_ARM64)
#if defined(_MSC_VER) && !defined(__clang__)
#include <intrin.h>
#endif
#define CAW_FP_CONTROL_ARM64 1
#endif

namespace caw::hosting {

inline constexpr bool kHasFpControlGuard =
#if defined(CAW_FP_CONTROL_X86) || defined(CAW_FP_CONTROL_ARM64)
    true;
#else
    false;
#endif

// The whole control register as one value (0 where there is none).
inline uint64_t readFpControl() noexcept {
#if defined(CAW_FP_CONTROL_X86)
    return _mm_getcsr();
#elif defined(CAW_FP_CONTROL_ARM64) && defined(_MSC_VER) && !defined(__clang__)
    return static_cast<uint64_t>(_ReadStatusReg(ARM64_FPCR));
#elif defined(CAW_FP_CONTROL_ARM64)
    uint64_t value;
    __asm__ __volatile__("mrs %0, fpcr" : "=r"(value));
    return value;
#else
    return 0;
#endif
}

inline void writeFpControl(uint64_t value) noexcept {
#if defined(CAW_FP_CONTROL_X86)
    _mm_setcsr(static_cast<unsigned int>(value));
#elif defined(CAW_FP_CONTROL_ARM64) && defined(_MSC_VER) && !defined(__clang__)
    _WriteStatusReg(ARM64_FPCR, static_cast<__int64>(value));
#elif defined(CAW_FP_CONTROL_ARM64)
    __asm__ __volatile__("msr fpcr, %0" : : "r"(value));
#else
    (void)value;
#endif
}

// Flush-to-zero (and, on x86, denormals-are-zero) bits, for tests.
inline constexpr uint64_t kFpFlushToZeroBits =
#if defined(CAW_FP_CONTROL_X86)
    0x8040u;  // MXCSR FTZ (bit 15) and DAZ (bit 6)
#elif defined(CAW_FP_CONTROL_ARM64)
    1u << 24;  // FPCR FZ
#else
    0u;
#endif

class FpControlGuard {
public:
    FpControlGuard() noexcept : saved_(readFpControl()) {}
    ~FpControlGuard() { writeFpControl(saved_); }
    FpControlGuard(const FpControlGuard&) = delete;
    FpControlGuard& operator=(const FpControlGuard&) = delete;

private:
    uint64_t saved_;
};

}  // namespace caw::hosting

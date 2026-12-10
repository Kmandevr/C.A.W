// Tiny test framework: TEST(name) registers a case, CHECK macros record failures with file and line.
#pragma once

#include <cmath>
#include <cstdio>
#include <functional>
#include <sstream>
#include <string>
#include <vector>

namespace cawtest {

struct Case {
    const char* name;
    std::function<void()> fn;
};

std::vector<Case>& cases();
void fail(const char* file, int line, const std::string& msg);
int failureCount();  // failures so far in this run
extern bool updateGolden;  // --update-references: re-record the reference renders (tolerance.h)
// --mix-threads N: every Engine the tests make runs its mix graph with a pool of N workers (0: on one thread).
// Set by the binary that links the engine (mix_pool_test.cpp); null in the others, which then refuse the flag.
extern void (*mixThreadsHook)(int workers);
extern void (*playAheadHook)(int extraFrames);  // --play-ahead N (play-ahead tests)
extern void (*mixOffloadHook)(int on);       // --mix-offload 1 (every pool offloads every other callback)

struct Reg {
    Reg(const char* n, std::function<void()> f) { cases().push_back({n, std::move(f)}); }
};

// Child entry points: `<test binary> --child NAME ARGS...` runs NAME's function with ARGS instead of the tests and
// exits with its return value (tests/child_process.h starts one).
struct Child {
    const char* name;
    int (*fn)(int argc, char** argv);
};
std::vector<Child>& children();
extern const char* argv0;  // this binary's argv[0]
struct ChildReg {
    ChildReg(const char* n, int (*f)(int, char**)) { children().push_back({n, f}); }
};

template <class A, class B>
std::string show(const A& a, const B& b) {
    std::ostringstream s;
    s.precision(17);
    s << a << " vs " << b;
    return s.str();
}

}  // namespace cawtest

#define CAW_CAT2(a, b) a##b
#define CAW_CAT(a, b) CAW_CAT2(a, b)
#define TEST(name)                                                        \
    static void CAW_CAT(test_, name)();                                   \
    static cawtest::Reg CAW_CAT(reg_, name)(#name, CAW_CAT(test_, name)); \
    static void CAW_CAT(test_, name)()

#define CAW_TEST_CHILD(name)                                                       \
    static int CAW_CAT(child_, name)(int argc, char** argv);                       \
    static cawtest::ChildReg CAW_CAT(childreg_, name)(#name, CAW_CAT(child_, name)); \
    static int CAW_CAT(child_, name)(int argc, char** argv)

#define CHECK(c) \
    do { if (!(c)) cawtest::fail(__FILE__, __LINE__, "CHECK(" #c ")"); } while (0)
#define CHECK_EQ(a, b)                                                                               \
    do {                                                                                             \
        const auto va_ = (a);                                                                        \
        const auto vb_ = (b);                                                                        \
        if (!(va_ == vb_)) cawtest::fail(__FILE__, __LINE__, #a " == " #b ": " + cawtest::show(va_, vb_)); \
    } while (0)
#define CHECK_NEAR(a, b, eps)                                                                        \
    do {                                                                                             \
        const double va_ = (a);                                                                      \
        const double vb_ = (b);                                                                      \
        if (!(std::fabs(va_ - vb_) <= (eps)))                                                        \
            cawtest::fail(__FILE__, __LINE__, #a " ~= " #b ": " + cawtest::show(va_, vb_));          \
    } while (0)

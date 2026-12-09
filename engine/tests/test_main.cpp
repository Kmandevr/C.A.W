// Runs every registered test; `caw_tests --update-references` (or --update-golden) re-records engine/tests/references/.
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "test.h"

namespace cawtest {

std::vector<Case>& cases() {
    static std::vector<Case> c;
    return c;
}

std::vector<Child>& children() {
    static std::vector<Child> c;
    return c;
}

const char* argv0 = nullptr;
bool updateGolden = false;
void (*mixThreadsHook)(int workers) = nullptr;
void (*playAheadHook)(int extraFrames) = nullptr;
void (*mixOffloadHook)(int on) = nullptr;
static int failures = 0;
static const char* current = "";

int failureCount() { return failures; }

void fail(const char* file, int line, const std::string& msg) {
    ++failures;
    std::printf("FAIL %s (%s:%d): %s\n", current, file, line, msg.c_str());
}

}  // namespace cawtest

namespace {

// Stable across processes and platforms; each test case belongs to exactly one shard.
unsigned int shardFor(const char* name, unsigned int count) {
    unsigned int hash = 2166136261u;
    for (const unsigned char* p = reinterpret_cast<const unsigned char*>(name); *p; ++p) {
        hash ^= *p;
        hash *= 16777619u;
    }
    return hash % count;
}

}  // namespace

int main(int argc, char** argv) {
    // Unbuffered, so a crash still shows the last test that finished (Windows buffers a piped stdout fully).
    std::setvbuf(stdout, nullptr, _IONBF, 0);
    std::setvbuf(stderr, nullptr, _IONBF, 0);
    cawtest::argv0 = argc > 0 ? argv[0] : nullptr;
    if (argc >= 3 && std::strcmp(argv[1], "--child") == 0) {
        for (const auto& c : cawtest::children())
            if (std::strcmp(c.name, argv[2]) == 0) return c.fn(argc - 3, argv + 3);
        std::fprintf(stderr, "--child: no child entry named %s\n", argv[2]);
        return 2;
    }
    const char* only = nullptr;
    unsigned int shardIndex = 0;
    unsigned int shardCount = 1;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--update-references") == 0 || std::strcmp(argv[i], "--update-golden") == 0) {
            cawtest::updateGolden = true;
        } else if (std::strcmp(argv[i], "--shard-index") == 0 && i + 1 < argc) {
            shardIndex = static_cast<unsigned int>(std::strtoul(argv[++i], nullptr, 10));
        } else if (std::strcmp(argv[i], "--shard-count") == 0 && i + 1 < argc) {
            shardCount = static_cast<unsigned int>(std::strtoul(argv[++i], nullptr, 10));
        } else if (std::strcmp(argv[i], "--play-ahead") == 0 && i + 1 < argc) {
            // Every Engine renders its untouched tracks ahead, its rings filled on the callback N frames past each
            // chunk (play_ahead.h); caw_play_ahead_identity compares the renders' bits with the plain run's.
            if (!cawtest::playAheadHook) {
                std::fprintf(stderr, "--play-ahead: this test binary has no engine\n");
                return 2;
            }
            cawtest::playAheadHook(static_cast<int>(std::strtol(argv[++i], nullptr, 10)));
        } else if (std::strcmp(argv[i], "--mix-threads") == 0 && i + 1 < argc) {
            if (!cawtest::mixThreadsHook) {
                std::fprintf(stderr, "--mix-threads: this test binary has no engine\n");
                return 2;
            }
            cawtest::mixThreadsHook(static_cast<int>(std::strtol(argv[++i], nullptr, 10)));
        } else if (std::strcmp(argv[i], "--mix-offload") == 0 && i + 1 < argc) {
            // Every Engine with a pool hands every other callback's levels to its workers, even single nodes (the
            // little-core offload, mix_pool.h); caw_parallel_identity then checks the offload's bits too.
            if (!cawtest::mixOffloadHook) {
                std::fprintf(stderr, "--mix-offload: this test binary has no engine\n");
                return 2;
            }
            cawtest::mixOffloadHook(static_cast<int>(std::strtol(argv[++i], nullptr, 10)));
        } else {
            only = argv[i];
        }
    }
    if (shardCount == 0 || shardIndex >= shardCount || (cawtest::updateGolden && shardCount != 1)) {
        std::fprintf(stderr, "invalid test shard configuration (reference updates must run unsharded)\n");
        return 2;
    }

    int run = 0;
    for (const auto& c : cawtest::cases()) {
        if (only && std::strstr(c.name, only) == nullptr) continue;
        if (shardCount > 1 && shardFor(c.name, shardCount) != shardIndex) continue;
        cawtest::current = c.name;
        const int before = cawtest::failures;
        c.fn();
        ++run;
        if (cawtest::failures == before) std::printf("ok   %s\n", c.name);
    }
    std::printf("%d tests, %d failures (shard %u/%u)\n", run, cawtest::failures, shardIndex + 1, shardCount);
    return cawtest::failures == 0 && run > 0 ? 0 : 1;
}

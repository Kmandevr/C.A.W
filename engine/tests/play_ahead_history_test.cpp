// Play-ahead's history behind the playhead (engine_ahead.cpp, aheadRewind): a jump back inside it plays the kept
// audio again with nothing rendered, the producers going on where they were; an edit forgets a track's history; the
// memory budget sizes it.
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "engine.h"
#include "engine_test_harness.h"
#include "play_ahead.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;
using namespace engine_test;

namespace {

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

struct AheadScope {
    int was;
    explicit AheadScope(int extra) : was(Engine::playAheadForTest()) { Engine::setPlayAheadForTest(extra); }
    ~AheadScope() { Engine::setPlayAheadForTest(was); }
};

struct BudgetScope {
    explicit BudgetScope(int64_t bytes) { Engine::setAheadMemoryBudgetForTest(bytes); }
    ~BudgetScope() { Engine::setAheadMemoryBudgetForTest(-1); }
};

ComponentSpec comp(const std::string& id, std::vector<std::pair<std::string, double>> params = {}) {
    ComponentSpec c;
    c.id = id;
    c.params = std::move(params);
    return c;
}

// Three tracks ahead alone (a Kestrel pad with effects, two test signals), quiet enough that the master's safety
// limiter never acts, a 4-bar loop (8 s at 120 bpm).
ProjectSpec song() {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 4);
    p.modules.push_back({"pad", "---\nkind: pattern\nlength: 12\n---\n0 C3 3.5 0.9\n0 G3 3.5 0.8\n4.3 D#3 2 0.7\n7.1 A#3 4.4 1\n"});
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    LayerSpec pad;
    pad.id = pad.name = "pad";
    pad.hasInstrument = true;
    pad.pattern = "pad";
    pad.volume = 0.3;
    pad.instrument = comp("org.caw.synth.flagship", {{"osc1_unison", 3}, {"env1_release", 0.6}});
    pad.components = {comp("org.caw.drive"), comp("org.caw.compressor"), comp("org.caw.delay.pingpong")};
    p.layers.push_back(pad);
    p.layers.push_back(cawtest::testSignalNotesLayer("sig", cawtest::Shape::Saw, "beat", {{"level", 0.1}}));
    p.layers.push_back(cawtest::testSignalNotesLayer("tri", cawtest::Shape::Square, "pad", {{"level", 0.05}}));
    return p;
}

// The same tracks in a folder whose bus compresses them: one group.
ProjectSpec folderSong() {
    ProjectSpec p = song();
    LayerSpec f;
    f.id = f.name = "f";
    f.folder = true;
    f.busEnabled = true;
    f.volume = 0.8;
    f.components = {comp("org.caw.compressor")};
    for (LayerSpec& l : p.layers) l.parentId = "f";
    p.layers.insert(p.layers.begin(), f);
    return p;
}

// Rendered in callbacks of `block`; `jumpAt` (a frame, at a callback boundary): a jump to step `toStep`, and `editAt`:
// an edit of the pad's compressor (-1: none).
std::vector<float> render(int64_t frames, int block, int64_t jumpAt, double toStep, int64_t editAt, Engine::AheadStats* st,
                          int64_t budget = int64_t{256} << 20, bool folder = false) {
    AheadScope scope(3000);
    BudgetScope b(budget);
    Engine e(48000);
    e.setMasterBypass(true);  // the master's own state (its DC filter, the limiter) starts afresh at any Play
    CHECK(ok(e.setProject(folder ? folderSong() : song())));
    e.play();
    std::vector<float> out, l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
    for (int64_t done = 0; done < frames; done += block) {
        if (done == editAt) CHECK(e.setComponentParam("pad", 1, "threshold", -30.0));
        if (done == jumpAt) CHECK(e.play(toStep));
        e.process(l.data(), r.data(), block);
        out.insert(out.end(), l.begin(), l.end());
    }
    if (st) *st = e.aheadStats();
    return out;
}

}  // namespace

// A jump back 2 s inside the history: every track plays on from it, and what is heard from the landing frame on is
// what was heard there the first time, then what the producers had rendered ahead and go on rendering: bit for bit the
// render with no jump from that frame on (after Play's 10 ms fade in, which the master applies to any jump).
TEST(play_ahead_jump_back_replays_the_history) {
    for (int run = 0; run < 3; ++run) {
        const int block = run == 1 ? 441 : 512;
        const bool folder = run == 2;  // a group: the folder and its three tracks
        const int64_t jumpAt = 48000 * 3 / block * block;
        Engine::AheadStats st;
        const std::vector<float> jumped = render(48000 * 6, block, jumpAt, 8.0, -1, &st, int64_t{256} << 20, folder);  // step 8: 0.94 s
        const std::vector<float> straight = render(48000 * 6, block, -1, 0, -1, nullptr, int64_t{256} << 20, folder);
        const int64_t land = 45000, fade = 480;  // step 8 at 128 bpm: 8 x 5625 frames
        size_t diff = SIZE_MAX, last = 0, count = 0;
        for (int64_t i = fade; jumpAt + i < static_cast<int64_t>(jumped.size()); ++i)
            if (std::memcmp(&jumped[static_cast<size_t>(jumpAt + i)], &straight[static_cast<size_t>(land + i)], sizeof(float)) != 0) {
                if (diff == SIZE_MAX) diff = static_cast<size_t>(i);
                last = static_cast<size_t>(i);
                ++count;
            }
        if (diff != SIZE_MAX)
            std::printf("     differing: %zu samples, the last at %zu; at the first %g vs %g\n", count, last,
                        jumped[static_cast<size_t>(jumpAt) + diff], straight[static_cast<size_t>(land) + diff]);
        std::printf("     block %d: %llu tracks played on through the jump, %llu frames of history; first difference %zd\n", block,
                    static_cast<unsigned long long>(st.rewinds), static_cast<unsigned long long>(st.rewoundFrames),
                    diff == SIZE_MAX ? -1 : static_cast<ptrdiff_t>(diff));
        CHECK_EQ(st.rewinds, uint64_t{folder ? 4u : 3u});
        CHECK(st.rewoundFrames >= (folder ? 1 : 3) * (2 * 48000 - block));
        CHECK_EQ(st.causes[Engine::kAheadSeek], uint64_t{0});  // nothing dropped
        CHECK(diff == SIZE_MAX);
    }
}

// An edit forgets the edited track's history: the jump drops that track (it comes back live and re-renders), the
// others play on from theirs.
TEST(play_ahead_edit_forgets_the_tracks_history) {
    Engine::AheadStats st;
    render(48000 * 4, 512, 48000 * 3 / 512 * 512, 8.0, 48000 * 2 / 512 * 512, &st);
    std::printf("     %llu played on, %llu dropped\n", static_cast<unsigned long long>(st.rewinds),
                static_cast<unsigned long long>(st.causes[Engine::kAheadSeek]));
    CHECK_EQ(st.rewinds, uint64_t{2});
    CHECK_EQ(st.causes[Engine::kAheadSeek], uint64_t{1});
}

// The memory budget sizes each ring's history (at most 20 s; none with no room) and every ring together stays within
// it; with none, a jump drops every ring as before.
TEST(play_ahead_history_fits_its_budget) {
    {
        BudgetScope b(int64_t{256} << 20);  // the default (an Engine with the thread has it unasked)
        AheadScope scope(3000);
        Engine e(48000);
        const uint64_t frames = e.aheadHistoryFrames();
        std::printf("     default budget: %.1f s of history a ring\n", static_cast<double>(frames) / 48000.0);
        CHECK(frames > 48000 * 15 && frames <= 48000 * 20);
    }
    for (int64_t budget : {int64_t{64} << 20, int64_t{8} << 20, int64_t{0}}) {
        BudgetScope b(budget);
        AheadScope scope(3000);
        Engine e(48000);
        const uint64_t frames = e.aheadHistoryFrames();
        // Per ring: 2 floats a frame for the depth (0.3 s) and the history, and the chunk records.
        const double depth = 0.3 * 48000;
        const double meta = sizeof(AheadTrack::Meta);
        const double bytes = 32.0 * ((depth + static_cast<double>(frames)) * 8.0 + (depth / 16 + 4) * meta + (static_cast<double>(frames) / 32 + 4) * meta);
        std::printf("     budget %lld MB: %.2f s a ring, about %.1f MB in all\n", static_cast<long long>(budget >> 20),
                    static_cast<double>(frames) / 48000.0, bytes / (1 << 20));
        if (budget > 0) CHECK(bytes <= static_cast<double>(budget) * 1.01 || frames == 0);
        else CHECK_EQ(frames, uint64_t{0});
    }
    Engine::AheadStats st;
    render(48000 * 4, 512, 48000 * 3 / 512 * 512, 8.0, -1, &st, 0);
    CHECK_EQ(st.rewinds, uint64_t{0});
    CHECK_EQ(st.causes[Engine::kAheadSeek], uint64_t{3});
}

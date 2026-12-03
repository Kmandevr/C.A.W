// Play-ahead's history behind the playhead (engine_ahead.cpp, aheadRewind): a jump back inside it plays the kept
// audio again with nothing rendered, the producers going on where they were; an edit forgets a track's history; the
// memory budget sizes it.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <cmath>
#include <string>
#include <thread>
#include <type_traits>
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
// `muteAt`: every track's instrument turned to silence (its test signal's level; -1: never). `p`: the song (none: song() or folderSong()).
std::vector<float> render(int64_t frames, int block, int64_t jumpAt, double toStep, int64_t editAt, Engine::AheadStats* st,
                          int64_t budget = int64_t{256} << 20, bool folder = false, int64_t muteAt = -1,
                          const ProjectSpec* p = nullptr) {
    AheadScope scope(3000);
    BudgetScope b(budget);
    Engine e(48000);
    e.setMasterBypass(true);  // the master's own state (its DC filter, the limiter) starts afresh at any Play
    const ProjectSpec spec = p ? *p : folder ? folderSong() : song();
    CHECK(ok(e.setProject(spec)));
    e.play();
    std::vector<float> out, l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
    for (int64_t done = 0; done < frames; done += block) {
        if (done == editAt) CHECK(e.setComponentParam("pad", 1, "threshold", -30.0));
        if (done == muteAt)
            for (const LayerSpec& x : spec.layers) e.setComponentParam(x.id, Engine::kInstrumentIndex, "level", 0.0);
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
// render with no jump from that frame on, its first 10 ms under the master's fade in, with nothing of the old position.
TEST(play_ahead_jump_back_replays_the_history) {
    // Run 3: the tracks alone with no latency (the pad without its compressor), so no delay line carries anything of the
    // old position: exact from the landing frame, where an old ring's 5 ms crossfade would show.
    ProjectSpec noLatency = song();
    noLatency.layers[0].components = {comp("org.caw.drive"), comp("org.caw.delay.pingpong")};
    for (int run = 0; run < 4; ++run) {
        const int block = run == 1 ? 441 : 512;
        const bool folder = run == 2;  // a group: the folder and its three tracks
        const ProjectSpec* spec = run == 3 ? &noLatency : nullptr;
        const int64_t jumpAt = 48000 * 3 / block * block;
        Engine::AheadStats st;
        const std::vector<float> jumped = render(48000 * 6, block, jumpAt, 8.0, -1, &st, int64_t{256} << 20, folder, -1, spec);  // step 8: 0.94 s
        const std::vector<float> straight = render(48000 * 6, block, -1, 0, -1, nullptr, int64_t{256} << 20, folder, -1, spec);
        const int64_t land = 45000, fade = 480;  // step 8 at 128 bpm: 8 x 5625 frames
        size_t diff = SIZE_MAX, last = 0, count = 0;
        const int64_t lands = jumpAt + kJumpFadeFrames;  // after the old position's 5 ms fade out (#317)
        // From the landing frame: under the master's 10 ms fade in (the bypassed master's only stage), nothing of the
        // old position (the master faded it out already: no ring crossfade from it), then the straight render's bits.
        // Alone with the compressor, the two test signals' latency-compensation delays (its 5 ms) play the old
        // position's last 240 frames on into the new pass, as a live jump's do (tails ring on); in the folder the group
        // renders them with the pad, and run 3 has no latency, so those are exact from the landing frame.
        const int64_t exactFrom = run < 2 ? 240 : 0;
        for (int64_t i = exactFrom; lands + i < static_cast<int64_t>(jumped.size()); ++i) {
            float want = straight[static_cast<size_t>(land + i)];
            if (i < fade) want = static_cast<float>(static_cast<double>(want) * (1.0 - static_cast<double>(fade - i) / static_cast<double>(fade)));
            if (std::memcmp(&jumped[static_cast<size_t>(lands + i)], &want, sizeof(float)) != 0) {
                if (diff == SIZE_MAX) diff = static_cast<size_t>(i);
                last = static_cast<size_t>(i);
                ++count;
            }
        }
        if (diff != SIZE_MAX)
            std::printf("     differing: %zu samples, the last at %zu; at the first %g vs %g\n", count, last,
                        jumped[static_cast<size_t>(lands) + diff], straight[static_cast<size_t>(land) + diff]);
        std::printf("     block %d: %llu tracks played on through the jump, %llu frames of history; first difference %zd\n", block,
                    static_cast<unsigned long long>(st.rewinds), static_cast<unsigned long long>(st.rewoundFrames),
                    diff == SIZE_MAX ? -1 : static_cast<ptrdiff_t>(diff));
        CHECK_EQ(st.rewinds, uint64_t{folder ? 4u : 3u});
        CHECK(st.rewoundFrames >= static_cast<uint64_t>((folder ? 1 : 3) * (2 * 48000 - block)));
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

// The jump's search (AheadTrack::historyAt) reads few of a full history's chunk records (about 13,000 at 17.6 s), however
// many loop passes it holds, and finds what reading them all newest first would: a jump costs the callback next to
// nothing with every ring's history full.
TEST(play_ahead_history_search_reads_few_records) {
    const int64_t size = 14400, history = 845000;
    for (int64_t loop : {int64_t{48000 * 30}, int64_t{48000 + 32}, int64_t{4800 + 16}}) {
        AheadTrack t;
        t.allocate(size, history);
        t.clear();
        std::vector<float> buf(AheadTrack::kBlock, 0.0f);
        int64_t g = 0;
        while (t.written.load() < history + 3 * size) {
            while (!t.room()) {  // the playhead moves on a chunk
                const int64_t rd = t.read.load() + AheadTrack::kBlock;
                int64_t n0 = 0;
                double len = 1;
                t.metaRead.store(t.peekMeta(rd - 1, n0, len));
                t.read.store(rd);
                t.keepUpTo(rd);
            }
            const int m = static_cast<int>(std::min<int64_t>(AheadTrack::kBlock, loop - g));
            t.push(buf.data(), buf.data(), m, 0, 1, g);
            g = (g + m) % loop;
        }
        const int64_t rd = t.read.load(), keep = t.keepFrom.load(), mk = t.metaKeep.load(), mw = t.metaWritten.load();
        // Every record from the playhead back, newest first (the search before it).
        auto scan = [&](int64_t want, int64_t& at) {
            for (int64_t idx = t.metaRead.load(); idx >= mk; --idx) {
                const AheadTrack::Meta& e = t.meta[idx % t.metaCap];
                const int64_t end = idx + 1 < mw ? t.meta[(idx + 1) % t.metaCap].at : t.head.load();
                if (want < e.g || want >= e.g + (end - e.at)) continue;
                const int64_t f = e.at + (want - e.g);
                if (f > rd) continue;
                if (f < keep) return int64_t{-1};
                at = idx;
                return f;
            }
            return int64_t{-1};
        };
        int most = 0, found = 0, missed = 0;
        for (int64_t want = 0; want < std::min<int64_t>(loop, 48000 * 30); want += 997) {
            int64_t i1 = -1, i2 = -1;
            int probes = 0;
            const int64_t a = t.historyAt(want, rd, i1, &probes), b = scan(want, i2);
            most = std::max(most, probes);
            if (a >= 0) {
                ++found;
                CHECK_EQ(a, b);
                CHECK_EQ(i1, i2);
            } else if (b >= 0) {
                ++missed;
            }
        }
        std::printf("     loop %.2f s: %lld records kept, %d found, %d past the runs searched, at most %d read\n", static_cast<double>(loop) / 48000,
                    static_cast<long long>(t.metaRead.load() - mk), found, missed, most);
        CHECK(found > 0);
        CHECK(most <= 8 * 40);
        if (loop > 48000) CHECK_EQ(missed, 0);  // a few passes: every jump is found
    }
}

// A jump back 5 s into the history, then every track's level turned to 0: the edit is heard within the ring's usual
// latency, not 5 s later (a ring that played on from its history is deeper than its depth: its drains are fast).
TEST(play_ahead_edit_after_a_jump_back_lands_at_once) {
    ProjectSpec p = song();
    p.layers.erase(p.layers.begin());  // the two test signals
    for (bool stages : {true, false}) {  // the edit read at the device's frontier, or a drain
        Engine::setPlayAheadStagesForTest(stages);
        const int block = 512;
        const int64_t jumpAt = 48000 * 6 / block * block, muteAt = 48000 * 13 / 2 / block * block;
        Engine::AheadStats st;
        const std::vector<float> out = render(48000 * 8, block, jumpAt, 16.0, -1, &st, int64_t{256} << 20, false, muteAt, &p);
        const std::vector<float> on = render(48000 * 8, block, jumpAt, 16.0, -1, nullptr, int64_t{256} << 20, false, -1, &p);
        Engine::setPlayAheadStagesForTest(true);
        float loud = 0, unedited = 0;
        for (int64_t i = muteAt + 48000 * 4 / 10; i < static_cast<int64_t>(out.size()); ++i) {
            loud = std::max(loud, std::fabs(out[static_cast<size_t>(i)]));
            unedited = std::max(unedited, std::fabs(on[static_cast<size_t>(i)]));
        }
        std::printf("     stages %s: %llu tracks played on through the jump; loudest from 0.4 s after the edit: %g (unedited %g)\n",
                    stages ? "on" : "off", static_cast<unsigned long long>(st.rewinds), static_cast<double>(loud),
                    static_cast<double>(unedited));
        CHECK(st.rewinds >= 2);
        CHECK(unedited > 0.01f);
        CHECK(loud < 1e-4f);
    }
}

// A held sine, the jump back to the start while it plays: the history's first frames fade in over what played on
// (5 ms), with no step in the wave larger than a few of its own.
TEST(play_ahead_jump_into_history_crossfades) {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 4);
    p.modules.push_back({"hold", "---\nkind: pattern\nlength: 64\n---\n0 C3 64 1\n"});
    p.layers.push_back(cawtest::testSignalNotesLayer("sine", cawtest::Shape::Sine, "hold", {{"level", 0.5}}));
    {
        // A second after the loop's wrap (7.5 s): the pass's start is in the history. (A jump anywhere else starts
        // with the master's fade in from silence, which covers any track's step.)
        const int block = 512;
        const double toStep = 0;
        const int64_t jumpAt = 48000 * 17 / 2 / block * block;
        Engine::AheadStats st;
        const std::vector<float> out = render(48000 * 9, block, jumpAt, toStep, -1, &st, int64_t{256} << 20, false, -1, &p);
        float most = 0, before = 0;
        for (int64_t i = jumpAt - 2000; i < jumpAt; ++i)
            before = std::max(before, std::fabs(out[static_cast<size_t>(i)] - out[static_cast<size_t>(i - 1)]));
        int64_t where = -1;
        for (int64_t i = jumpAt; i < jumpAt + 2000; ++i)
            if (const float d = std::fabs(out[static_cast<size_t>(i)] - out[static_cast<size_t>(i - 1)]); d > most) {
                most = d;
                where = i - jumpAt;
            }
        std::printf("     to step %g: %llu played on; largest step %g, %lld frames in (the wave's own %g)\n", toStep,
                    static_cast<unsigned long long>(st.rewinds), static_cast<double>(most), static_cast<long long>(where),
                    static_cast<double>(before));
        CHECK_EQ(st.rewinds, uint64_t{1});
        CHECK(most < 3 * before);
    }
}

// An edit forgets the edited track's history up to where the producer has surely read it: a jump back to a frame
// rendered (with the old setting) before the edit landed is not played from the history.
TEST(play_ahead_edit_forgets_what_was_rendered_before_it_landed) {
    Engine::AheadStats st;
    // The edit 905 frames before step 17 (95,625), heard there already rendered with the old threshold.
    render(48000 * 4, 512, 48000 * 3 / 512 * 512, 17.0, 185 * 512, &st);
    std::printf("     %llu played on, %llu dropped\n", static_cast<unsigned long long>(st.rewinds),
                static_cast<unsigned long long>(st.causes[Engine::kAheadSeek]));
    CHECK_EQ(st.rewinds, uint64_t{2});
    CHECK_EQ(st.causes[Engine::kAheadSeek], uint64_t{1});
}

// A group's fit reads what a track cost the thread when last ahead while that is recent, never less than its live
// cost once a few seconds old, and its live cost alone once old: a quiet part's low cost does not let a busy part's
// group fit, and a slow spell's high cost does not keep a bus live for good.
TEST(play_ahead_fit_share_ages) {
    CHECK_EQ(Engine::aheadFitShare(-1, 0, 0.3), 0.3);   // never measured: its live cost
    CHECK_EQ(Engine::aheadFitShare(0.2, 1, 2.0), 0.2);  // fresh: the thread's own (a slow callback's live cost is not)
    CHECK_EQ(Engine::aheadFitShare(0.05, 8, 0.5), 0.5); // a quiet intro's cost, older: the busier live cost wins
    CHECK_EQ(Engine::aheadFitShare(0.9, 8, 0.1), 0.9);  // a slow spell's, older: still kept a while ...
    CHECK_EQ(Engine::aheadFitShare(0.9, 30, 0.1), 0.1); // ... and no longer once old
}

// The records are plain data (allocated untouched), and the ring's pages are written before the ring reaches them:
// none at allocate, 2 x depth by the thread before any track goes ahead, then 2 x depth past the head as the producer
// goes, never over what is written.
TEST(play_ahead_rings_are_touched_ahead_of_their_head) {
    static_assert(std::is_trivially_default_constructible_v<AheadTrack::Meta>, "records allocated untouched");
    AheadTrack t;
    t.allocate(14400, 48000 * 5);
    CHECK_EQ(t.touched.load(), int64_t{0});
    t.clear();
    t.prefault(2 * t.size, 2 * t.metaSize, 0);  // PlayAhead::prefaultAll
    CHECK_EQ(t.touched.load(), 2 * t.size);
    CHECK_EQ(t.metaTouched.load(), 2 * t.metaSize);
    std::vector<float> buf(AheadTrack::kBlock, 0.25f);
    for (int k = 0; k < 2000; ++k) {
        while (!t.room()) {
            const int64_t rd = t.read.load() + AheadTrack::kBlock;
            int64_t n0 = 0;
            double len = 1;
            t.metaRead.store(t.peekMeta(rd - 1, n0, len));
            t.read.store(rd);
            t.keepUpTo(rd);
        }
        t.push(buf.data(), buf.data(), AheadTrack::kBlock, 0, 1, k * AheadTrack::kBlock);
        t.prefaultAhead();
        CHECK(t.touched.load() >= std::min(t.cap, t.head.load() + 2 * t.size));
        CHECK(t.metaTouched.load() >= std::min(t.metaCap, t.metaWritten.load() + 2 * t.metaSize));
    }
    // What was written is never zeroed.
    for (int64_t i = std::max<int64_t>(0, t.head.load() - t.cap); i < t.head.load(); i += 101) CHECK_EQ(t.l[i % t.cap], 0.25f);
}

// A chunk record not written yet (its page zeroed ahead) never reads as a loop of length 0 (the progress meter's
// division): peekMeta and pop read it as 1.
TEST(play_ahead_unwritten_record_reads_a_loop_of_one) {
    AheadTrack t;
    t.allocate(14400, 0);
    t.clear();
    t.prefault(2 * t.size, 2 * t.metaSize, 0);
    int64_t n0 = 0;
    double len = -1;
    t.peekMeta(0, n0, len);
    CHECK_EQ(len, 1.0);
}

// The memory budget on a running engine (caw_engine_set_play_ahead_memory): the history follows it (seconds scale with
// it, at most 20 s), each ring takes its new arrays at a callback while no track plays from it (rings in use keep
// theirs until their track lets go), what the rings hold stays within the budget, and the bits are those of a render
// whose budget never changed.
TEST(play_ahead_memory_budget_resizes_the_rings_live) {
    AheadScope scope(3000);
    BudgetScope b(int64_t{32} << 20);
    {
        Engine e(48000);
        double last = 0;
        for (uint64_t mib : {32u, 64u, 128u, 256u, 1024u}) {
            e.setAheadMemoryBudget(mib << 20);
            const double s = static_cast<double>(e.aheadHistoryFrames()) / 48000.0;
            std::printf("     %llu MiB: %.2f s of history a ring\n", static_cast<unsigned long long>(mib), s);
            if (mib == 64) CHECK(s > 1.9 * last && s < 2.2 * last);  // twice the budget, about twice the history
            if (mib == 128) CHECK(s > 2.0 * last && s < 2.2 * last);  // (the depth's share stays: a little more)
            if (mib == 1024) CHECK(std::abs(s - 20.0) < 1e-9);   // at most 20 s
            last = s;
            float l[256], r[256];
            e.process(l, r, 256);  // stopped: every ring takes its new arrays at once
            CHECK(e.aheadRingsSettledForTest());
            const Engine::AheadMemory m = e.aheadMemory();
            CHECK_EQ(m.budget, static_cast<uint64_t>(mib) << 20);
            if (mib < 1024) CHECK(static_cast<double>(m.ringBytes) <= static_cast<double>(mib << 20) * 1.01);
            CHECK(m.usedBytes <= m.ringBytes);
        }
        e.setAheadMemoryBudget(0);  // none: the depth alone
        CHECK_EQ(e.aheadHistoryFrames(), uint64_t{0});
    }
    // While playing: shrinking and growing it mid-song changes nothing heard; the rings of tracks ahead keep theirs
    // until a restart lets them go, then every ring has the new size.
    const ProjectSpec spec = song();
    auto render = [&](bool change) {
        Engine e(48000);
        e.setMasterBypass(true);
        CHECK(ok(e.setProject(spec)));
        e.play();
        std::vector<float> out, l(512), r(512);
        bool settledWhileAhead = false;
        for (int i = 0; i < 48000 * 6 / 512; ++i) {
            if (change && i == 150) e.setAheadMemoryBudget(uint64_t{8} << 20);
            if (change && i == 200) e.setAheadMemoryBudget(uint64_t{512} << 20);
            if (change && i == 210) settledWhileAhead = e.aheadRingsSettledForTest();
            if (i == 300) e.stop();
            if (i == 330) e.play();
            if (change && i == 340) e.meters();  // (frees the arrays replaced)
            e.process(l.data(), r.data(), 512);
            out.insert(out.end(), l.begin(), l.end());
        }
        if (change) {
            CHECK(e.aheadStats().tracks >= 2);
            CHECK(!settledWhileAhead);  // the tracks ahead kept their rings ...
            CHECK(e.aheadRingsSettledForTest());  // ... until the Stop let them go
            CHECK_EQ(e.aheadHistoryFrames(), uint64_t{48000 * 20});
        }
        return out;
    };
    const std::vector<float> same = render(false), changed = render(true);
    CHECK_EQ(same.size(), changed.size());
    CHECK(std::memcmp(same.data(), changed.data(), same.size() * sizeof(float)) == 0);
}

// The same with the ahead thread, the budget changed every few ms from another thread while the song plays, stops and
// plays again: nothing crashes or races (the sanitizer builds), and with no underrun the bits up to the Stop are the
// live render's.
TEST(play_ahead_memory_budget_changes_beside_the_thread) {
    AheadScope off(-1);
    const ProjectSpec spec = song();
    const int block = 512, calls = 48000 * 6 / block;
    auto render = [&](bool ahead) {
        Engine e(48000);
        e.setMasterBypass(true);
        if (ahead) e.setPlayAhead(true);
        CHECK(ok(e.setProject(spec)));
        e.play();
        std::atomic<bool> done{false};
        std::thread changer;
        if (ahead)
            changer = std::thread([&] {
                static const uint64_t mib[] = {0, 16, 256, 64, 1024, 8};
                for (int k = 0; !done.load(); ++k) {
                    e.setAheadMemoryBudget(mib[k % 6] << 20);
                    if (k % 3 == 0) e.aheadCollect();
                    (void)e.aheadMemory();
                    std::this_thread::sleep_for(std::chrono::milliseconds(3));
                }
            });
        std::vector<float> out, l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
        for (int i = 0; i < calls; ++i) {
            if (i == calls / 2) e.stop();
            if (i == calls / 2 + 20) e.play();
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            if (ahead) paceAhead(std::chrono::milliseconds(3));
        }
        done.store(true);
        if (changer.joinable()) changer.join();
        const Engine::AheadStats st = e.aheadStats();
        if (ahead) {
            std::printf("     %d ahead at the end, %llu underruns, %llu MiB budget\n", st.tracks,
                        static_cast<unsigned long long>(st.underruns),
                        static_cast<unsigned long long>(e.aheadMemory().budget >> 20));
            CHECK(st.workFrames > 0);
            // A last budget, then a Stop: every ring lets go, so the callback swaps the arrays in (beside the thread).
            e.setAheadMemoryBudget(uint64_t{64} << 20);
            e.stop();
            for (int i = 0; i < 400 && !e.aheadRingsSettledForTest(); ++i) {
                e.process(l.data(), r.data(), block);
                paceAhead(std::chrono::milliseconds(3));
            }
            CHECK(e.aheadRingsSettledForTest());
        }
        return std::make_pair(out, st.underruns);
    };
    const auto live = render(false), ahead = render(true);
    // Up to the Stop (whose fade plays the rings out, not the live bits: play_ahead_stop_plays_the_rings_under_the_fade).
    const size_t upToStop = static_cast<size_t>(calls / 2) * block;
    if (ahead.second == 0) CHECK(std::memcmp(live.first.data(), ahead.first.data(), upToStop * sizeof(float)) == 0);
    else std::printf("     %llu underruns on this machine: bits not compared\n", static_cast<unsigned long long>(ahead.second));
}

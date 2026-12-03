// Play-ahead and note edits (engine_ahead.cpp, "Edits past the frontier"): a pattern or length edit wholly past what an
// ahead track's ring holds keeps the track ahead (nothing drains, the producer renders the new notes when it gets
// there) with the bits of a live render that had the edit at the same moment; one inside the ring, or with the ring
// past a loop wrap, drains as before, with the bits of a live render that had the edit at the ring's end.
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "engine.h"
#include "engine_test_harness.h"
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

ComponentSpec comp(const std::string& id, std::vector<std::pair<std::string, double>> params = {}) {
    ComponentSpec c;
    c.id = id;
    c.params = std::move(params);
    return c;
}

size_t firstDiff(const std::vector<float>& a, const std::vector<float>& b) {
    for (size_t i = 0; i < std::min(a.size(), b.size()); ++i)
        if (std::memcmp(&a[i], &b[i], sizeof(float)) != 0) return i;
    return a.size() == b.size() ? SIZE_MAX : std::min(a.size(), b.size());
}

uint64_t backs(const Engine::AheadStats& st) {
    uint64_t n = 0;
    for (int k = 0; k < Engine::kAheadCauses; ++k) n += st.causes[k];
    return n;
}

// 4 bars at 128 bpm (64 steps of 5,625 frames: 360,000 frames, 7.5 s). A Flagship pad with inserts (stages) on a
// 64-step pattern (`pad`, a chord every 8 steps), and a test-signal saw on a 12-step loop (`riff`, k > 0 from step 12).
std::string padPattern(int length, double changeAt) {
    std::string s = "---\nkind: pattern\nlength: " + std::to_string(length) + "\n---\n";
    const char* pitches[] = {"C3", "E3", "G3", "A3", "F3", "D3", "B2", "C3"};
    for (int k = 0; k < 8; ++k) {
        const double at = k * 8.0;
        if (at >= length) break;
        // The edit: the chord at changeAt moves up a fifth and a note is added after it.
        const bool edited = changeAt >= 0 && at == changeAt;
        s += std::to_string(at) + " " + (edited ? std::string("G4") : std::string(pitches[k])) + " 6 0.8\n";
    }
    if (changeAt >= 0 && changeAt + 4 < length) s += std::to_string(changeAt + 4) + " D5 2 0.9\n";
    return s;
}

std::string riffPattern(double changeAt) {
    std::string s = "---\nkind: pattern\nlength: 12\n---\n0 C2 1 1\n3 D#2 1 0.8\n6 G2 1 1\n";
    s += changeAt >= 0 ? std::to_string(changeAt) + " C3 1 0.9\n" : "9 A#2 1 0.8\n";
    return s;
}

ProjectSpec song(const std::string& pad, const std::string& riff) {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 4);
    p.modules.push_back({"pad", pad});
    p.modules.push_back({"riff", riff});
    LayerSpec l;
    l.id = l.name = "pad";
    l.hasInstrument = true;
    l.pattern = "pad";
    l.volume = 0.8;
    l.instrument = comp("org.caw.synth.flagship", {{"osc1_unison", 2}, {"env1_release", 0.3}});
    l.components = {comp("org.caw.drive"), comp("org.caw.compressor")};
    p.layers.push_back(l);
    p.layers.push_back(cawtest::testSignalNotesLayer("riff", cawtest::Shape::Saw, "riff", {{"level", 0.3}}));
    return p;
}

constexpr int64_t kStep = 5625;  // frames a step at 128 bpm, 48 kHz

struct Run {
    std::vector<float> out;
    Engine::AheadStats before, after;  // just before the edit, and at the end
};

// Unthreaded (the ring filled `extra` frames past each chunk on the callback): p, then q at callback `at` (none: -1),
// 1000-frame callbacks.
Run render(const ProjectSpec& p, const ProjectSpec& q, int extra, int at, int calls) {
    AheadScope scope(extra);
    Engine e(48000);
    Run r;
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(1000), rr(1000);
    for (int i = 0; i < calls; ++i) {
        if (i == at) {
            r.before = e.aheadStats();
            CHECK(ok(e.setProject(q)));
        }
        e.process(l.data(), rr.data(), 1000);
        r.out.insert(r.out.end(), l.begin(), l.end());
    }
    r.after = e.aheadStats();
    return r;
}

}  // namespace

// Notes edited well past the frontier (the pad's chord at step 48, the riff's last note later in its current turn, song step 33-34): both
// tracks stay ahead, nothing drains, and the render has the bits of a live one with the edit at the same callback.
TEST(play_ahead_edit_past_the_frontier_keeps_the_track_ahead) {
    const ProjectSpec p = song(padPattern(64, -1), riffPattern(-1));
    // At callback 160 the playhead is at step 28.4 (the riff's third turn, at its step 4.4), the rings 3000 frames on.
    const ProjectSpec q = song(padPattern(64, 48), riffPattern(10));
    const int at = 160, calls = 340;
    const Run live = render(p, q, -1, at, calls), unedited = render(p, p, -1, -1, calls);
    const size_t heard = firstDiff(unedited.out, live.out);
    std::printf("     the edit is first heard at frame %zu (step %.2f)\n", heard, static_cast<double>(heard) / kStep);
    CHECK(heard != SIZE_MAX && heard > static_cast<size_t>(at * 1000 + 3000));  // it changed the sound, past the ring
    for (bool stages : {true, false}) {  // a track ahead with per-device stages, and one without
        Engine::setPlayAheadStagesForTest(stages);
        const Run ahead = render(p, q, 3000, at, calls);
        Engine::setPlayAheadStagesForTest(true);
        const size_t d = firstDiff(live.out, ahead.out);
        if (d != SIZE_MAX) std::printf("     stages %d: first differing frame %zu\n", stages ? 1 : 0, d);
        CHECK(d == SIZE_MAX);
        CHECK_EQ(ahead.before.tracks, 2);
        CHECK_EQ(ahead.after.tracks, 2);
        CHECK_EQ(backs(ahead.after), uint64_t{0});
        CHECK_EQ(ahead.after.handBacks, uint64_t{0});
        CHECK_EQ(ahead.after.laterEdits, uint64_t{2});  // each track's producer took its new pattern
    }
}

// A track made longer (the pad's pattern from 32 to 64 steps) while the playhead is in its first turn, before both
// ends: it stays ahead and plays on past step 32 as live does.
TEST(play_ahead_longer_track_stays_ahead) {
    const ProjectSpec p = song(padPattern(32, -1), riffPattern(-1)), q = song(padPattern(64, -1), riffPattern(-1));
    const int at = 160, calls = 260;  // step 28.4, then past step 32 (180,000)
    const Run live = render(p, q, -1, at, calls), unedited = render(p, p, -1, -1, calls);
    CHECK(firstDiff(unedited.out, live.out) != SIZE_MAX);
    for (bool stages : {true, false}) {
        Engine::setPlayAheadStagesForTest(stages);
        const Run ahead = render(p, q, 3000, at, calls);
        Engine::setPlayAheadStagesForTest(true);
        CHECK(firstDiff(live.out, ahead.out) == SIZE_MAX);
        CHECK_EQ(ahead.after.tracks, 2);
        CHECK_EQ(backs(ahead.after), uint64_t{0});
        CHECK_EQ(ahead.after.laterEdits, uint64_t{1});
    }
}

// An edit inside what the ring holds (the pad's chord at step 28.6, 1,100 frames past the playhead) drains as before:
// the render equals a live one with the edit at the ring's end (3000 frames on). A length change in a later turn of
// the riff's loop (k > 0) likewise.
TEST(play_ahead_edit_inside_the_ring_drains) {
    const ProjectSpec p = song(padPattern(64, -1), riffPattern(-1));
    ProjectSpec q = song(padPattern(64, -1), riffPattern(-1));
    q.modules[0].source += "28.6 B4 2 0.9\n";
    const int at = 160, calls = 260;
    const Run ahead = render(p, q, 3000, at, calls), live = render(p, q, -1, at + 3, calls);
    const size_t d = firstDiff(live.out, ahead.out);
    if (d != SIZE_MAX) std::printf("     first differing frame %zu\n", d);
    CHECK(d == SIZE_MAX);
    CHECK_EQ(ahead.after.causes[Engine::kAheadProject], uint64_t{1});
    CHECK_EQ(ahead.after.laterEdits, uint64_t{0});

    ProjectSpec r = song(padPattern(64, -1), riffPattern(-1));
    r.modules[1].source = "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n3 D#2 1 0.8\n6 G2 1 1\n9 A#2 1 0.8\n";
    const Run aheadLen = render(p, r, 3000, at, calls), liveLen = render(p, r, -1, at + 3, calls);
    CHECK(firstDiff(liveLen.out, aheadLen.out) == SIZE_MAX);
    CHECK_EQ(aheadLen.after.causes[Engine::kAheadProject], uint64_t{1});
    CHECK_EQ(aheadLen.after.laterEdits, uint64_t{0});
}

// The ring past the loop's wrap (the playhead 3,000 frames from the end of the 4 bars, the ring 3,000 frames on): an
// edit is taken as inside the ring, whatever its time, and drains (the bits of a live render with it at the ring's
// end). The early note (step 0.5) is one the ring already holds past the wrap; the late one (step 40) is not, but the
// producer does not reason across a wrap.
TEST(play_ahead_edit_near_a_loop_wrap_drains) {
    const ProjectSpec p = song(padPattern(64, -1), riffPattern(-1));
    for (const char* added : {"0.5 B4 2 0.9\n", "40 B4 2 0.9\n"}) {
        ProjectSpec q = p;
        q.modules[0].source += added;
        const int at = 358, calls = 420;  // the wrap at 360,000
        const Run ahead = render(p, q, 3000, at, calls), live = render(p, q, -1, at + 3, calls);
        CHECK_EQ(ahead.before.tracks, 2);
        const size_t d = firstDiff(live.out, ahead.out);
        if (d != SIZE_MAX) std::printf("     %s: first differing frame %zu\n", added, d);
        CHECK(d == SIZE_MAX);
        CHECK_EQ(ahead.after.causes[Engine::kAheadProject], uint64_t{1});
        CHECK_EQ(ahead.after.laterEdits, uint64_t{0});
    }
}

// With the real thread (the rings up to 300 ms deep): notes edited 2.5 s past the playhead keep both tracks ahead,
// with the live render's bits (the edit at the same callback).
TEST(play_ahead_thread_edit_past_the_frontier_keeps_the_track_ahead) {
    const ProjectSpec p = song(padPattern(64, -1), riffPattern(-1));
    const ProjectSpec q = song(padPattern(64, 48), riffPattern(10));
    const int block = 1024, at = 165, calls = 330;  // the edit at step 30, the new chord at step 48
    std::vector<float> live;
    {
        AheadScope off(-1);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(block), r(block);
        for (int i = 0; i < calls; ++i) {
            if (i == at) CHECK(ok(e.setProject(q)));
            e.process(l.data(), r.data(), block);
            live.insert(live.end(), l.begin(), l.end());
        }
    }
    for (int attempt = 1; attempt <= 2; ++attempt) {
        AheadScope off(-1);
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(block), r(block);
        Engine::AheadStats before;
        for (int i = 0; i < calls; ++i) {
            if (i == at) {
                before = e.aheadStats();
                CHECK(ok(e.setProject(q)));
            }
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            paceAhead(std::chrono::microseconds(block * 1000000LL / 48000 / 2));
        }
        const Engine::AheadStats st = e.aheadStats();
        if ((st.underruns > 0 || before.tracks != 2) && attempt < 2) {
            std::printf("     %llu underruns, %d ahead at the edit: again\n", static_cast<unsigned long long>(st.underruns), before.tracks);
            continue;
        }
        CHECK_EQ(st.underruns, uint64_t{0});
        CHECK_EQ(before.tracks, 2);
        CHECK_EQ(st.handBacks, uint64_t{0});
        CHECK_EQ(st.laterEdits, uint64_t{2});
        CHECK(firstDiff(live, out) == SIZE_MAX);
        break;
    }
}

// With the real thread, an edit inside the ring (just past the playhead) still drains the track.
TEST(play_ahead_thread_edit_inside_the_ring_drains) {
    const ProjectSpec p = song(padPattern(64, -1), riffPattern(-1));
    ProjectSpec q = p;
    const int block = 1024, at = 165, calls = 200;
    q.modules[0].source += std::to_string(static_cast<double>(at * block) / kStep + 0.3) + " B4 2 0.9\n";
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(block), r(block);
    int aheadAt = 0;
    for (int i = 0; i < calls; ++i) {
        if (i == at) {
            aheadAt = e.aheadStats().tracks;
            CHECK(ok(e.setProject(q)));
        }
        e.process(l.data(), r.data(), block);
        paceAhead(std::chrono::microseconds(block * 1000000LL / 48000 / 2));
    }
    const Engine::AheadStats st = e.aheadStats();
    if (aheadAt == 2 && st.underruns == 0) {
        CHECK_EQ(st.causes[Engine::kAheadProject], uint64_t{1});
        CHECK_EQ(st.laterEdits, uint64_t{0});
    } else {
        std::printf("     %d ahead at the edit, %llu underruns: not checked\n", aheadAt, static_cast<unsigned long long>(st.underruns));
    }
}

// A change the riff plays only in its later turns, at a step its current turn has passed (its step 2, the playhead at
// its step 4.4): the producer cannot tell from this turn alone, so it refuses and the track drains, with the live bits
// of the edit at the ring's end.
TEST(play_ahead_edit_behind_the_head_in_this_turn_drains) {
    const ProjectSpec p = song(padPattern(64, -1), riffPattern(-1));
    ProjectSpec q = p;
    q.modules[1].source = "---\nkind: pattern\nlength: 12\n---\n0 C2 1 1\n2 F2 1 0.7\n3 D#2 1 0.8\n6 G2 1 1\n9 A#2 1 0.8\n";
    const int at = 160, calls = 260;
    const Run ahead = render(p, q, 3000, at, calls), live = render(p, q, -1, at + 3, calls);
    const size_t d = firstDiff(live.out, ahead.out);
    if (d != SIZE_MAX) std::printf("     first differing frame %zu\n", d);
    CHECK(d == SIZE_MAX);
    CHECK_EQ(ahead.before.tracks, 2);
    CHECK_EQ(ahead.after.causes[Engine::kAheadProject], uint64_t{1});
    CHECK_EQ(ahead.after.laterEdits, uint64_t{0});
}

// An edit to a note still sounding at the playhead (the pad's note from step 24, held to step 30, moved up a tone at step
// 28.4): refused (a held note the edit changed), drained, the live bits of the edit at the ring's end.
// (The producer's held-note check can only come second: a changed note that sounds has started, so the first change is
// behind its head too.)
TEST(play_ahead_edit_of_a_held_note_drains) {
    const ProjectSpec p = song(padPattern(64, -1), riffPattern(-1));
    ProjectSpec q = p;
    const std::string from = "24.000000 A3 6 0.8\n", to = "24.000000 B3 6 0.8\n";
    const size_t at24 = q.modules[0].source.find(from);
    CHECK(at24 != std::string::npos);
    if (at24 == std::string::npos) return;
    q.modules[0].source.replace(at24, from.size(), to);
    const int at = 160, calls = 260;
    const Run ahead = render(p, q, 3000, at, calls);
    const Run live = render(p, q, -1, at + 3, calls);
    CHECK(firstDiff(live.out, ahead.out) == SIZE_MAX);
    CHECK_EQ(ahead.after.causes[Engine::kAheadProject], uint64_t{1});
    CHECK_EQ(ahead.after.laterEdits, uint64_t{0});
    const Run unedited = render(p, p, -1, -1, calls);
    CHECK(firstDiff(unedited.out, live.out) != SIZE_MAX);  // the edit is heard
}

// A jump back (Play while playing) on the callback an edit past the frontier is offered: the track does not play on
// from its history (that holds the old notes). The edit is offered as the jump's fade out begins and refused within it,
// so the track is live when the jump lands, as in the live render. One test-signal track, no effects, the master
// bypassed: after Play's 10 ms fade the bits are the live render's.
TEST(play_ahead_jump_back_with_an_offered_edit_matches_live) {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 4);
    p.modules.push_back({"riff", riffPattern(-1)});
    p.layers.push_back(cawtest::testSignalNotesLayer("riff", cawtest::Shape::Saw, "riff", {{"level", 0.3}}));
    ProjectSpec q = p;
    q.modules[0].source = riffPattern(10);
    const int at = 190;  // step 33.8: the edit is offered on the callback the jump begins
    auto renderWith = [&](int extra, bool edit, Engine::AheadStats* st) {
        AheadScope scope(extra);
        Engine::setAheadMemoryBudgetForTest(int64_t{64} << 20);
        Engine e(48000);
        Engine::setAheadMemoryBudgetForTest(-1);
        e.setMasterBypass(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 300; ++i) {
            if (i == at) {
                if (edit) CHECK(ok(e.setProject(q)));
                CHECK(e.play(28.0));  // 0.7 s back, inside the history (it went ahead at about 3 s, step 25.6)
            }
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        if (st) *st = e.aheadStats();
        return out;
    };
    Engine::AheadStats plain, edited;
    renderWith(3000, false, &plain);
    CHECK_EQ(plain.rewinds, uint64_t{1});  // with no edit it plays on from its history
    const std::vector<float> ahead = renderWith(3000, true, &edited), live = renderWith(-1, true, nullptr);
    CHECK_EQ(edited.rewinds, uint64_t{0});
    // Back live once, for the edit: the jump is held through its 5 ms fade out (#317), and the producer refuses the edit
    // in the first chunk of it (it lies inside the ring), so the track comes back for it (project) and the jump lands on
    // a live track, dropping nothing.
    CHECK_EQ(edited.causes[Engine::kAheadProject], uint64_t{1});
    CHECK_EQ(edited.causes[Engine::kAheadSeek], uint64_t{0});
    const size_t from = static_cast<size_t>(at * 1000 + 480);
    const size_t d = firstDiff(std::vector<float>(live.begin() + static_cast<long>(from), live.end()),
                               std::vector<float>(ahead.begin() + static_cast<long>(from), ahead.end()));
    if (d != SIZE_MAX) std::printf("     first differing frame %zu after the jump's fade\n", d);
    CHECK(d == SIZE_MAX);
    CHECK(firstDiff(live, ahead) >= static_cast<size_t>(at * 1000));  // the same up to the jump too
}

// With the real thread: the pad made longer (48 to 64 steps) in its first turn, the ring (300 ms) short of both ends:
// it stays ahead, with the live bits.
TEST(play_ahead_thread_longer_track_stays_ahead) {
    const ProjectSpec p = song(padPattern(48, -1), riffPattern(-1)), q = song(padPattern(64, -1), riffPattern(-1));
    const int block = 1024, at = 165, calls = 330;  // step 30; the old end at step 48 (270,000), past at 330
    std::vector<float> live;
    {
        AheadScope off(-1);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(block), r(block);
        for (int i = 0; i < calls; ++i) {
            if (i == at) CHECK(ok(e.setProject(q)));
            e.process(l.data(), r.data(), block);
            live.insert(live.end(), l.begin(), l.end());
        }
    }
    for (int attempt = 1; attempt <= 2; ++attempt) {
        AheadScope off(-1);
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(block), r(block);
        int aheadAt = 0;
        for (int i = 0; i < calls; ++i) {
            if (i == at) {
                aheadAt = e.aheadStats().tracks;
                CHECK(ok(e.setProject(q)));
            }
            e.process(l.data(), r.data(), block);
            out.insert(out.end(), l.begin(), l.end());
            paceAhead(std::chrono::microseconds(block * 1000000LL / 48000 / 2));
        }
        const Engine::AheadStats st = e.aheadStats();
        if ((st.underruns > 0 || aheadAt != 2) && attempt < 2) {
            std::printf("     %llu underruns, %d ahead at the edit: again\n", static_cast<unsigned long long>(st.underruns), aheadAt);
            continue;
        }
        CHECK_EQ(st.underruns, uint64_t{0});
        CHECK_EQ(aheadAt, 2);
        CHECK_EQ(st.handBacks, uint64_t{0});
        CHECK_EQ(st.laterEdits, uint64_t{1});
        CHECK(firstDiff(live, out) == SIZE_MAX);
        break;
    }
}

// A longer layer offered just as the producer's next chunk starts at the old end (the pad from 32 to 64 steps, its
// note from step 28 held across step 32; at callback 177 the ring ends exactly at 180,000, step 32): that chunk would
// start a new turn with the old length, so the producer refuses before planning it (no notes released, no chase),
// the track drains, and the edit lands at the ring's end, where only the new length plays: the note sounds on, the
// bits of the live render with the edit at the same callback.
TEST(play_ahead_longer_track_offered_at_the_old_end_matches_live) {
    const std::string notes = "---\n0 C3 6 0.8\n8 E3 6 0.8\n16 G3 6 0.8\n28 C4 8 0.9\n";
    const ProjectSpec p = song("---\nkind: pattern\nlength: 32\n" + notes, riffPattern(-1));
    const ProjectSpec q = song("---\nkind: pattern\nlength: 64\n" + notes, riffPattern(-1));
    const int at = 177, calls = 230;
    const Run live = render(p, q, -1, at, calls), ahead = render(p, q, 3000, at, calls);
    const Run unedited = render(p, p, -1, -1, calls);
    CHECK_EQ(ahead.before.tracks, 2);
    const size_t d = firstDiff(live.out, ahead.out);
    if (d != SIZE_MAX) std::printf("     first differing frame %zu\n", d);
    CHECK(d == SIZE_MAX);
    CHECK(firstDiff(unedited.out, live.out) != SIZE_MAX);  // the note held on past step 32 is heard
    CHECK_EQ(ahead.after.causes[Engine::kAheadProject], uint64_t{1});
    CHECK_EQ(ahead.after.laterEdits, uint64_t{0});
}

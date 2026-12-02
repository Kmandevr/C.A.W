// Play-ahead per track (engine_ahead.cpp): the counters say why each track went back live, and an edit, a project
// update or a mix move re-renders only the tracks it changes; every kept ring still has the live render's bits.
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "asset_store.h"
#include "audio_clips.h"
#include "builtin_components.h"
#include "component_chain.h"
#include "engine.h"
#include "module_registry.h"
#include "sample_preview.h"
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

// Three tracks that all go ahead: a Flagship pad with inserts, drums and a test signal.
ProjectSpec threeTracks() {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 2);
    p.modules.push_back({"pad", "---\nkind: pattern\nlength: 12\n---\n0 C3 3.5 0.9\n0 G3 3.5 0.8\n4.3 D#3 2 0.7\n7.1 A#3 4.4 1\n"});
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    LayerSpec pad;
    pad.id = pad.name = "pad";
    pad.hasInstrument = true;
    pad.pattern = "pad";
    pad.volume = 0.8;
    pad.instrument = comp("org.caw.synth.flagship", {{"osc1_unison", 3}, {"env1_release", 0.6}});
    pad.components = {comp("org.caw.drive"), comp("org.caw.compressor"), comp("org.caw.delay.pingpong")};
    p.layers.push_back(pad);
    LayerSpec drums;
    drums.id = drums.name = "drums";
    drums.hasInstrument = true;
    drums.pattern = "beat";
    drums.instrument = comp("org.caw.drums");
    p.layers.push_back(drums);
    p.layers.push_back(cawtest::testSignalNotesLayer("sig", cawtest::Shape::Saw, "beat", {{"level", 0.3}}));
    return p;
}

size_t firstDiff(const std::vector<float>& a, const std::vector<float>& b) {
    for (size_t i = 0; i < std::min(a.size(), b.size()); ++i)
        if (std::memcmp(&a[i], &b[i], sizeof(float)) != 0) return i;
    return a.size() == b.size() ? SIZE_MAX : std::min(a.size(), b.size());
}

uint64_t cause(const Engine::AheadStats& st, int k) { return st.causes[k]; }

void printCauses(const Engine::AheadStats& st) {
    std::printf("     causes:");
    for (int k = 0; k < Engine::kAheadCauses; ++k)
        if (st.causes[k]) std::printf(" %s %llu", Engine::aheadCauseName(k), static_cast<unsigned long long>(st.causes[k]));
    std::printf("; leads %llu, discarded %llu, hand-backs %llu\n", static_cast<unsigned long long>(st.leads),
                static_cast<unsigned long long>(st.discardedFrames), static_cast<unsigned long long>(st.handBacks));
}

}  // namespace

// Each way back live is counted by its cause: an edit, a mute, a seek (a drop: its ring's frames never heard).
TEST(play_ahead_counts_why_tracks_go_back_live) {
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(threeTracks())));
    e.play();
    std::vector<float> l(1000), r(1000);
    Engine::AheadStats st;
    for (int i = 0; i < 100; ++i) {
        if (i == 10) {
            st = e.aheadStats();
            CHECK_EQ(st.tracks, 3);
            for (int k = 0; k < Engine::kAheadCauses; ++k) CHECK_EQ(cause(st, k), uint64_t{0});
        }
        // A device edit alone keeps the track ahead (its stages, play_ahead_stages_test.cpp): no cause. The layer's
        // one-shot touch (the app's whole-track Edit) brings it back: one.
        if (i == 20) CHECK(e.setComponentParam("pad", 1, "threshold", -20.0));
        if (i == 30) CHECK_EQ(e.aheadStats().handBacks, uint64_t{0});
        if (i == 30) CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Edit));
        if (i == 40) e.setLayerMix("drums", 1.0, 0.0, true, false);
        if (i == 70) CHECK(e.play(4));
        e.process(l.data(), r.data(), 1000);
    }
    st = e.aheadStats();
    printCauses(st);
    CHECK_EQ(cause(st, Engine::kAheadEdit), uint64_t{1});
    CHECK_EQ(cause(st, Engine::kAheadMute), uint64_t{1});
    CHECK(cause(st, Engine::kAheadSeek) >= 2);  // the pad and the signal (ahead again after the edit)
    CHECK_EQ(cause(st, Engine::kAheadProject), uint64_t{0});
    CHECK(st.discardedFrames >= 2 * 3000);  // the seek dropped what both rings held
    CHECK(st.handBacks >= 4);
}

namespace {

// threeTracks after a run of the edits that change no ahead track's sound (a rename, a mixer move, a new track).
ProjectSpec renamedMovedAdded() {
    ProjectSpec q = threeTracks();
    q.layers[2].name = "Signal 2";  // a rename
    q.layers[1].volume = 0.5;       // a mixer move
    q.layers[1].pan = -0.3;
    q.layers.push_back(cawtest::testSignalNotesLayer("new", cawtest::Shape::Square, "beat", {{"level", 0.2}}));  // a new track
    return q;
}

}  // namespace

// A project update re-renders only the tracks it changes: a rename, a mixer move and a new track keep every ring
// (bits equal the live render's), a new value re-runs only its device and those after it (the track stays ahead), a send A -> B B (and A, ahead alone, comes
// back once to go ahead with B as a group), a deletion only the deleted track.
TEST(play_ahead_project_update_keeps_the_other_rings) {
    const ProjectSpec p = threeTracks(), q = renamedMovedAdded();
    ProjectSpec edited = q;
    edited.layers[0].components[1].params = {{"threshold", -24.0}};  // the pad's compressor, by a project update
    ProjectSpec sent = edited;
    sent.layers[2].sends.push_back(SendSpec{"drums", 0.5});  // sig -> drums
    ProjectSpec deleted = sent;
    deleted.layers.pop_back();  // "new"
    Engine::AheadStats at[5];
    auto renderWith = [&](int extra) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 150; ++i) {
            if (i == 30) CHECK(ok(e.setProject(q)));
            if (i == 60) at[0] = e.aheadStats();
            if (i == 60) CHECK(ok(e.setProject(edited)));
            if (i == 80) at[1] = e.aheadStats();
            if (i == 80) CHECK(ok(e.setProject(sent)));
            if (i == 100) at[2] = e.aheadStats();
            if (i == 100) CHECK(ok(e.setProject(deleted)));
            if (i == 120) at[3] = e.aheadStats();
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        at[4] = e.aheadStats();
        return out;
    };
    const std::vector<float> live = renderWith(-1), ahead = renderWith(3000);
    // The same bits up to the first edit that changes a sound (a project update's values reach the ring's producer
    // at once, as before; the edit's own timing is play-ahead's parked-edit rule, not this test's).
    const size_t d = firstDiff(live, ahead);
    if (d < 60 * 1000) std::printf("     first differing frame %zu\n", d);
    CHECK(d >= 60 * 1000);
    for (const Engine::AheadStats& st : at) printCauses(st);
    CHECK_EQ(at[0].tracks, 4);  // pad, drums, sig and the new track
    CHECK_EQ(at[0].handBacks, uint64_t{0});
    for (int k = 0; k < Engine::kAheadCauses; ++k) CHECK_EQ(cause(at[0], k), uint64_t{0});
    // The pad's new value: only its compressor and what follows re-run, from where they had got to (its stages); the
    // pad stays ahead, nothing comes back.
    CHECK_EQ(cause(at[1], Engine::kAheadProject), uint64_t{0});
    CHECK_EQ(at[1].handBacks, uint64_t{0});
    CHECK_EQ(at[1].tracks, 4);
    // The send re-renders drums (the receiver); sig, ahead alone, comes back once (staggered, with its bits) so the
    // two go ahead again as a group (routed tracks ahead, 2026-12-01): counted as a regroup.
    CHECK_EQ(cause(at[2], Engine::kAheadProject), uint64_t{1});
    CHECK_EQ(cause(at[2], Engine::kAheadRegroup), uint64_t{1});
    CHECK_EQ(at[2].tracks, 4);  // pad, the new track, and sig with drums as a group
    CHECK_EQ(cause(at[3], Engine::kAheadProject), uint64_t{2});  // the deleted track
    CHECK_EQ(at[3].tracks, 3);  // pad, and sig with drums
    CHECK_EQ(at[4].causes[Engine::kAheadSeek] + at[4].causes[Engine::kAheadLoop] + at[4].causes[Engine::kAheadTempo], uint64_t{0});
}

// The loop or song getting longer while the playhead is far from its end keeps every ring (the live bits); a loop
// end moved inside a ring's span drops that track only from there (cause loop); a tempo change drops every ring.
TEST(play_ahead_loop_length_keeps_rings_that_still_play) {
    const ProjectSpec p = threeTracks();  // 2 bars at 128 bpm: 3.75 s, 180,000 frames
    ProjectSpec longer = p;
    longer.loopBars = 4;
    auto renderWith = [&](int extra, Engine::AheadStats* st) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 260; ++i) {
            if (i == 40) CHECK(ok(e.setProject(longer)));  // 40,000 of 180,000: far from the end
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        if (st) *st = e.aheadStats();
        return out;
    };
    Engine::AheadStats st;
    const std::vector<float> live = renderWith(-1, nullptr), ahead = renderWith(3000, &st);
    printCauses(st);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     first differing frame %zu\n", d);
    CHECK(d == SIZE_MAX);
    for (int k = 0; k < Engine::kAheadCauses; ++k) CHECK_EQ(cause(st, k), uint64_t{0});
    CHECK_EQ(st.handBacks, uint64_t{0});

    // Shorter, with the new end inside the rings (2 bars -> 1 bar while 1,500 frames before 1 bar's end... and past
    // it): every ahead track drops from the change on, and only for the loop.
    ProjectSpec shorter = p;
    shorter.loopBars = 1;  // 90,000 frames
    for (int when : {88, 91}) {  // the end ahead of the playhead inside the 3000-frame rings, then behind it
        AheadScope scope(3000);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(1000), r(1000);
        for (int i = 0; i < 100; ++i) {
            if (i == when) CHECK(ok(e.setProject(shorter)));
            e.process(l.data(), r.data(), 1000);
            if (i == when) CHECK_EQ(cause(e.aheadStats(), Engine::kAheadLoop), uint64_t{3});  // at the change itself
        }
        const Engine::AheadStats s = e.aheadStats();
        printCauses(s);
        CHECK_EQ(cause(s, Engine::kAheadLoop), uint64_t{3});
        CHECK_EQ(cause(s, Engine::kAheadTempo) + cause(s, Engine::kAheadProject) + cause(s, Engine::kAheadSeek), uint64_t{0});
    }
    // Longer, with the old end inside the rings: they wrapped there, so every ahead track drops at the change.
    {
        AheadScope scope(3000);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(1000), r(1000);
        for (int i = 0; i < 179; ++i) e.process(l.data(), r.data(), 1000);  // 179,000: the end is 1,000 frames on
        CHECK(ok(e.setProject(longer)));
        e.process(l.data(), r.data(), 1000);
        CHECK_EQ(cause(e.aheadStats(), Engine::kAheadLoop), uint64_t{3});
    }
    // A tempo change drops every ring.
    {
        ProjectSpec faster = p;
        faster.bpm = 140;
        AheadScope scope(3000);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> l(1000), r(1000);
        for (int i = 0; i < 60; ++i) {
            if (i == 30) CHECK(ok(e.setProject(faster)));
            e.process(l.data(), r.data(), 1000);
        }
        CHECK_EQ(cause(e.aheadStats(), Engine::kAheadTempo), uint64_t{3});
    }
}

// Every restart (Play, a jump, after an edit) goes ahead within a callback or two, with a lead of 20..50 ms the
// callback builds a little at a time, which the thread then grows to the ring's depth: no 3 s live first.
TEST(play_ahead_thread_restarts_go_ahead_at_once) {
    // A busy machine (the CI's shards side by side) can starve the ahead thread past its busy gate or into an
    // underrun no device would see: the scenario runs again on a fresh engine, twice at most (one retry); the second must pass whole.
    for (int attempt = 1; attempt <= 2; ++attempt) {
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    ProjectSpec p = cawtest::testSignalProject({}, 120, 4);
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    for (const char* id : {"a", "b", "c"})
        p.layers.push_back(cawtest::testSignalNotesLayer(id, cawtest::Shape::Saw, "beat", {{"level", 0.2}}));
    CHECK(ok(e.setProject(p)));
    std::vector<float> l(256), r(256);
    auto call = [&] {
        e.process(l.data(), r.data(), 256);
        paceAhead(std::chrono::microseconds(2667));  // twice real time
    };
    bool clean = true;
    // Callbacks until the first track is ahead, then until all three are.
    int firsts[2] = {-1, -1}, alls[2] = {-1, -1}, zeros[2] = {0, 0};
    auto restart = [&](int which, const char* what) {
        int first = -1, all = -1;
        // A jump first takes every ahead track back (a callback or two): count from when none is ahead.
        for (int i = 0; i < 10 && e.aheadStats().tracks > 0; ++i) call();
        zeros[which] = e.aheadStats().tracks;
        for (int i = 0; i < 400 && all < 0; ++i) {
            call();
            const int n = e.aheadStats().tracks;
            if (n > 0 && first < 0) first = i + 1;
            if (n == 3) all = i + 1;
        }
        std::printf("     %s: first ahead after %d callbacks, all three after %d (attempt %d)\n", what, first, all, attempt);
        firsts[which] = first;
        alls[which] = all;
        clean = clean && zeros[which] == 0 && first >= 1 && first <= 3 && all > 0 && all <= 3 * 24;
    };
    e.play();
    restart(0, "Play");
    for (int i = 0; i < 40; ++i) call();
    CHECK(e.play(8));  // a jump
    restart(1, "jump");
    for (int i = 0; i < 40; ++i) call();
    CHECK(e.playAheadIntent("b", Engine::AheadIntent::Edit));  // the layer's touch (a device edit keeps it ahead)
    CHECK(e.setComponentParam("b", Engine::kInstrumentIndex, "level", 0.25));
    int back = -1;
    bool wentLive = false;
    for (int i = 0; i < 200 && back < 0; ++i) {
        call();
        if (e.aheadStats().tracks < 3) wentLive = true;
        if (wentLive && e.aheadStats().tracks == 3) back = i + 1;
    }
    std::printf("     edit: ahead again %d callbacks after it (the ring plays out first: 300 ms)\n", back);
    const Engine::AheadStats st = e.aheadStats();
    printCauses(st);
    clean = clean && wentLive && back > 0 && st.underruns == 0 && st.leads >= 7;
    if (!clean && attempt < 2) continue;
    for (int k = 0; k < 2; ++k) {
        CHECK_EQ(zeros[k], 0);
        CHECK(firsts[k] >= 1 && firsts[k] <= 3);
        CHECK(alls[k] > 0 && alls[k] <= 3 * 24);  // a lead each, one at a time (about 40 ms each at 256 frames)
    }
    CHECK(wentLive && back > 0);
    CHECK_EQ(st.underruns, uint64_t{0});
    CHECK(st.leads >= 7);
    break;
    }
}

// Tracks drained together (held at once) come back live a callback apart, never two on one callback: each later one
// renders a callback more first. The bits are the live render's (a hold drains: the ring plays out, then live).
TEST(play_ahead_hand_backs_are_staggered) {
    const ProjectSpec p = threeTracks();
    int most = 0;
    std::vector<int> landed;
    auto renderWith = [&](int extra) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        uint64_t backs = 0;
        for (int i = 0; i < 120; ++i) {
            if (i == 30)
                for (const char* id : {"pad", "drums", "sig"}) e.playAheadIntent(id, Engine::AheadIntent::Hold);
            if (i == 60)
                for (const char* id : {"pad", "drums", "sig"}) e.playAheadIntent(id, Engine::AheadIntent::Release);
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
            const uint64_t now = e.aheadStats().handBacks;
            if (extra >= 0 && i >= 30 && i < 60) {
                most = std::max(most, static_cast<int>(now - backs));
                if (now > backs) landed.push_back(i);
            }
            backs = now;
        }
        if (extra >= 0) printCauses(e.aheadStats());
        return out;
    };
    const std::vector<float> live = renderWith(-1), ahead = renderWith(3000);
    std::printf("     hand-backs at callbacks:");
    for (int i : landed) std::printf(" %d", i);
    std::printf("\n");
    CHECK_EQ(most, 1);
    CHECK_EQ(landed.size(), size_t{3});
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
}

// An audio track's clips compare by content, not by the object a parse made: the same clips are no change (its track
// stays ahead across a project update), another clip is one.
TEST(play_ahead_audio_track_values_compare_by_content) {
    ModuleRegistry reg;
    registerBuiltinComponents(reg);
    auto spec = [](double start) {
        ComponentSpec cs;
        cs.id = kAudioTrackId;
        auto t = std::make_shared<AudioTrackSpec>();
        AudioClipSpec c;
        c.id = "c1";
        c.path = "/nonexistent/take.wav";
        c.startSteps = start;
        t->clips.push_back(c);
        cs.audioTrack = t;
        return cs;
    };
    std::string error;
    auto chain = ComponentChain::buildInstrument(reg, spec(0), 48000, error);
    CHECK(chain != nullptr);
    if (!chain) return;
    CHECK(!chain->valuesChange({spec(0)}));  // a new object with the same clips
    CHECK(chain->valuesChange({spec(4)}));
}

// The browser's sample preview through an ahead track's effects while playing: the track comes back fast (5 ms), and
// the preview plays through it within a callback or two, not after the ring's 300 ms.
TEST(play_ahead_sample_preview_through_an_ahead_track_brings_it_back) {
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(threeTracks())));
    e.play();
    auto a = std::make_shared<AudioAsset>();
    a->rate = a->sourceRate = 48000;
    a->channels = a->sourceChannels = 2;
    a->frames = a->sourceFrames = 24000;
    for (int c = 0; c < 2; ++c) a->data[c].assign(24000, 0.2f);
    std::vector<float> l(1000), r(1000);
    for (int i = 0; i < 20; ++i) e.process(l.data(), r.data(), 1000);
    CHECK_EQ(e.aheadStats().tracks, 3);
    PreviewOptions through;
    through.slot = e.previewSlot("drums");
    CHECK(through.slot >= 0);
    std::string error;
    CHECK(e.samplePreview().start(a, through, error));
    int heard = -1;
    for (int i = 0; i < 20 && heard < 0; ++i) {
        e.process(l.data(), r.data(), 1000);
        if (e.samplePreview().state().through) heard = i + 1;
    }
    std::printf("     through the track's effects %d callbacks after the start\n", heard);
    CHECK(heard > 0 && heard <= 2);
    CHECK_EQ(cause(e.aheadStats(), Engine::kAheadPreview), uint64_t{1});
    CHECK_EQ(e.aheadStats().tracks, 2);
}

// A player on keys over a playing track: after a phrase the track stays live a long quiet time (3 s), so the next
// phrase finds it live (no fast drain, no dip); only then does it go ahead again. After Play it goes at once.
TEST(play_ahead_thread_keys_keep_the_track_live_between_phrases) {
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    ProjectSpec p = cawtest::testSignalProject({}, 120, 4);
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    for (const char* id : {"a", "b"})
        p.layers.push_back(cawtest::testSignalNotesLayer(id, cawtest::Shape::Saw, "beat", {{"level", 0.2}}));
    CHECK(ok(e.setProject(p)));
    std::vector<float> l(256), r(256);
    auto calls = [&](int n) {
        for (int i = 0; i < n; ++i) {
            e.process(l.data(), r.data(), 256);
            paceAhead(std::chrono::microseconds(2667));
        }
    };
    e.play();
    for (int i = 0; i < 200 && e.aheadStats().tracks < 2; ++i) calls(1);
    CHECK_EQ(e.aheadStats().tracks, 2);
    // Three phrases a second apart, each a key held for 0.3 s.
    for (int phrase = 0; phrase < 3; ++phrase) {
        CHECK_EQ(e.noteOn("a", 10 + phrase, 60, 0.8), 1);
        calls(56);
        CHECK_EQ(e.noteOff(10 + phrase), 1);
        calls(131);
        CHECK_EQ(e.aheadStats().tracks, 1);  // "a" stays live between phrases
    }
    CHECK_EQ(cause(e.aheadStats(), Engine::kAheadPreview), uint64_t{1});  // only the first phrase met it ahead
    calls(48000 * 3 / 256);
    CHECK_EQ(e.aheadStats().tracks, 2);  // ahead again 3 s after the last phrase
}

// An underrun before a ring first grows to a quarter of its depth (a short start on a slow core) is no strike: the
// track is live for a second, then goes ahead again, instead of 30 s.
TEST(play_ahead_underrun_while_starting_is_no_strike) {
    AheadScope scope(0);  // the ring holds only each chunk: it never grows
    Engine e(48000);
    CHECK(ok(e.setProject(threeTracks())));
    e.play();
    std::vector<float> l(1000), r(1000);
    for (int i = 0; i < 5; ++i) e.process(l.data(), r.data(), 1000);
    CHECK_EQ(e.aheadStats().tracks, 3);
    e.stallPlayAheadForTest(true);
    e.process(l.data(), r.data(), 1000);
    e.stallPlayAheadForTest(false);
    CHECK(e.aheadStats().underruns >= 1);
    int back = -1;
    for (int i = 0; i < 200 && back < 0; ++i) {
        e.process(l.data(), r.data(), 1000);
        if (i > 2 && e.aheadStats().tracks == 3) back = i + 1;
    }
    std::printf("     ahead again %d callbacks (1000 frames) after the underrun\n", back);
    CHECK(back > 0 && back <= 60);
}

// The same with the real thread: tracks held at once come back on separate callbacks, each ring rendered up to its
// later end first (draining tracks are served before the others), with no underrun.
TEST(play_ahead_thread_staggered_hand_backs_never_run_dry) {
    // A busy machine (the CI's shards side by side) can starve the ahead thread into an underrun no device would see:
    // the scenario runs again on a fresh engine, twice at most (one retry); the second must pass whole.
    for (int attempt = 1; attempt <= 2; ++attempt) {
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    ProjectSpec p = cawtest::testSignalProject({}, 120, 4);
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    for (const char* id : {"a", "b", "c", "d"})
        p.layers.push_back(cawtest::testSignalNotesLayer(id, cawtest::Shape::Saw, "beat", {{"level", 0.2}}));
    CHECK(ok(e.setProject(p)));
    std::vector<float> l(192), r(192);
    auto call = [&] {
        e.process(l.data(), r.data(), 192);
        paceAhead(std::chrono::microseconds(2000));
    };
    e.play();
    for (int i = 0; i < 1000 && e.aheadStats().tracks < 4; ++i) call();
    const int ahead = e.aheadStats().tracks;
    for (int i = 0; i < 200; ++i) call();  // the rings full
    for (const char* id : {"a", "b", "c", "d"}) e.playAheadIntent(id, Engine::AheadIntent::Hold);
    uint64_t backs = e.aheadStats().handBacks;
    int most = 0, landed = 0;
    for (int i = 0; i < 400 && landed < 4; ++i) {
        call();
        const uint64_t now = e.aheadStats().handBacks;
        most = std::max(most, static_cast<int>(now - backs));
        landed += static_cast<int>(now - backs);
        backs = now;
    }
    const bool clean = ahead == 4 && landed == 4 && most == 1 && e.aheadStats().underruns == 0;
    std::printf("     attempt %d: %d ahead, %d landed, %d at most a callback, %llu underruns\n", attempt, ahead, landed, most,
                static_cast<unsigned long long>(e.aheadStats().underruns));
    if (!clean && attempt < 2) continue;
    CHECK_EQ(ahead, 4);
    CHECK_EQ(landed, 4);
    CHECK_EQ(most, 1);
    CHECK_EQ(e.aheadStats().underruns, uint64_t{0});
    break;
    }
}

// A core that misses every start: the first start-up underrun is no strike, but a second within 10 s is, and so on, so
// the track ends up held live (30 s, 60 s, then for good) and the underruns stop instead of a dropout every second.
TEST(play_ahead_repeated_startup_underruns_hold_the_track_live) {
    AheadScope scope(0);  // the ring never grows past a chunk: every underrun is a start-up one
    Engine e(48000);
    ProjectSpec p = cawtest::testSignalProject({}, 120, 64);
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    p.layers.push_back(cawtest::testSignalNotesLayer("a", cawtest::Shape::Saw, "beat", {{"level", 0.2}}));
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> l(1000), r(1000);
    // Every time it is ahead, the producer stalls for a callback: an underrun before its ring ever grew.
    uint64_t at60 = 0;
    for (int i = 0; i < 48 * 120; ++i) {  // two minutes
        const bool stall = e.aheadStats().tracks > 0;
        if (stall) e.stallPlayAheadForTest(true);
        e.process(l.data(), r.data(), 1000);
        if (stall) e.stallPlayAheadForTest(false);
        if (i == 48 * 60) at60 = e.aheadStats().underruns;
    }
    const uint64_t total = e.aheadStats().underruns;
    std::printf("     start-up underruns: %llu in the first minute, %llu in all\n", static_cast<unsigned long long>(at60),
                static_cast<unsigned long long>(total));
    CHECK(total <= 6);         // first (no strike), then a strike each: 30 s, 60 s, for good
    CHECK(total - at60 <= 2);  // and they stop
    CHECK_EQ(e.aheadStats().tracks, 0);
}

// Play-ahead per track (engine_ahead.cpp): the counters say why each track went back live, and an edit, a project
// update or a mix move re-renders only the tracks it changes; every kept ring still has the live render's bits.
#include <algorithm>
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
        if (i == 20) CHECK(e.setComponentParam("pad", 1, "threshold", -20.0));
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

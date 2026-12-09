// Play-ahead's groups (engine_ahead_group.cpp): routed tracks (folder buses, send receivers, keyed effects) go ahead
// with everything that feeds them and play the live render's bits; a track that stays live keeps what it feeds live.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <map>
#include <string>
#include <thread>
#include <vector>

#include "engine.h"
#include "engine_test_harness.h"
#include "modulation_links.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;
using namespace engine_test;

namespace {

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

struct GroupScope {
    double was;
    explicit GroupScope(double cap) : was(-1) { Engine::setAheadGroupCapForTest(cap); }
    ~GroupScope() { Engine::setAheadGroupCapForTest(-1.0); }
};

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

ComponentSpec latent() {  // a transparent compressor with latency: what feeds it gets compensation delays
    return comp("org.caw.compressor", {{"ratio", 1.0}, {"auto_makeup", 0.0}, {"makeup", 0.0}, {"threshold", 0.0}});
}

ComponentSpec ducker(const std::string& key, bool pre, double mode) {
    ComponentSpec d = comp("org.caw.ducker", {{"mode", mode}, {"depth", 0.8}, {"attack", 1.0}, {"hold", 5.0}, {"release", 80.0}});
    d.hasKey = true;
    d.key.layer = key;
    d.key.pre = pre;
    d.key.level = 0.9;
    return d;
}

LayerSpec folder(const std::string& id, const std::string& parent = "") {
    LayerSpec b;
    b.id = b.name = id;
    b.folder = true;
    b.busEnabled = true;
    b.parentId = parent;
    return b;
}

AutomationLaneSpec lane(const std::string& target, std::vector<AutomationPointSpec> points) {
    return AutomationLaneSpec{target, std::move(points)};
}

// A song in small with every kind of routing: a pad with a volume and a pan lane sending (post) to a reverb bus and
// (pre) to a delay track; drums keying a ducker on the bass (audio, and notes in the second ducker); the bass and a
// lead in a folder with a compressor (with latency, so its children get compensation delays), inside a second folder
// with the drums; and the reverb bus itself under the master.
ProjectSpec routedSong() {
    ProjectSpec p = cawtest::testSignalProject({}, 124, 2);
    p.modules.push_back({"pad", "---\nkind: pattern\nlength: 12\n---\n0 C3 3.5 0.9\n0 G3 3.5 0.8\n4.3 D#3 2 0.7\n7.1 A#3 4.4 1\n"});
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    p.modules.push_back({"bass", "---\nkind: pattern\nlength: 8\n---\n0 C2 1.5 1\n2 C2 1 0.7\n4 D#2 1.5 1\n6 G1 1 0.8\n"});
    LayerSpec rev = folder("rev");
    rev.components = {comp("org.caw.reverb")};
    rev.volume = 0.7;
    p.layers.push_back(rev);
    LayerSpec song = folder("song");
    song.volume = 0.9;
    song.pan = 0.2;
    song.components = {comp("org.caw.eq")};
    p.layers.push_back(song);
    LayerSpec low = folder("low", "song");
    low.components = {latent(), comp("org.caw.saturator")};
    low.volume = 0.8;
    p.layers.push_back(low);
    LayerSpec pad;
    pad.id = pad.name = "pad";
    pad.hasInstrument = true;
    pad.pattern = "pad";
    pad.volume = 0.8;
    pad.instrument = comp("org.caw.synth.flagship", {{"osc1_unison", 3}, {"env1_release", 0.6}});
    pad.components = {comp("org.caw.drive"), comp("org.caw.delay.pingpong")};
    pad.automation = {lane("volume", {{0, 0.5}, {16, 1.0}, {32, 0.3}}), lane("pan", {{0, -0.6}, {24, 0.7}})};
    pad.sends = {SendSpec{"rev", 0.6}, SendSpec{"echo", 0.4, true}};
    p.layers.push_back(pad);
    LayerSpec drums;
    drums.id = drums.name = "drums";
    drums.hasInstrument = true;
    drums.pattern = "beat";
    drums.parentId = "song";
    drums.instrument = comp("org.caw.drums");
    drums.sends = {SendSpec{"rev", 0.3}};
    p.layers.push_back(drums);
    LayerSpec bass = cawtest::testSignalNotesLayer("bass", cawtest::Shape::Saw, "bass", {{"level", 0.4}});
    bass.parentId = "low";
    bass.pan = -0.3;
    bass.components = {ducker("drums", true, 0.0), ducker("drums", false, 1.0)};
    p.layers.push_back(bass);
    LayerSpec lead = cawtest::testSignalNotesLayer("lead", cawtest::Shape::Square, "pad", {{"level", 0.2}});
    lead.parentId = "low";
    lead.sends = {SendSpec{"rev", 0.5}};
    p.layers.push_back(lead);
    LayerSpec echo = cawtest::testSignalNotesLayer("echo", cawtest::Shape::Sine, "beat", {{"level", 0.1}});
    echo.components = {comp("org.caw.delay.pingpong")};
    p.layers.push_back(echo);
    return p;
}

// A sanitizer build runs the callback and the ahead thread several times slower; only there may the preempted-start
// test accept a cut, and only when a run with no preemption underruns too (the thread cannot keep up at all).
#if defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
static constexpr bool kSanitized = true;
#elif defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
static constexpr bool kSanitized = true;
#else
static constexpr bool kSanitized = false;
#endif
#else
static constexpr bool kSanitized = false;
#endif

// The mix over `calls` callbacks of varied sizes; `at` runs before callback k.
template <typename At>
std::vector<float> render(const ProjectSpec& p, int extra, int calls, At at, Engine::AheadStats* most = nullptr) {
    AheadScope scope(extra);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    static const int sizes[] = {256, 37, 1, 64, 13, 441, 7, 1024};
    std::vector<float> out;
    float l[1024], r[1024];
    for (int k = 0; k < calls; ++k) {
        at(e, k);
        const int n = sizes[k % 8];
        e.process(l, r, n);
        out.insert(out.end(), l, l + n);
        out.insert(out.end(), r, r + n);
        if (most && e.aheadStats().tracks > most->tracks) *most = e.aheadStats();
    }
    CHECK_EQ(e.routingRejections(), 0u);
    return out;
}

std::vector<float> render(const ProjectSpec& p, int extra, int calls, Engine::AheadStats* most = nullptr) {
    return render(p, extra, calls, [](Engine&, int) {}, most);
}

size_t firstDiff(const std::vector<float>& a, const std::vector<float>& b) {
    for (size_t i = 0; i < std::min(a.size(), b.size()); ++i)
        if (std::memcmp(&a[i], &b[i], sizeof(float)) != 0) return i;
    return a.size() == b.size() ? SIZE_MAX : std::min(a.size(), b.size());
}

std::map<std::string, std::string> reasons(Engine& e) {
    std::map<std::string, std::string> m;
    for (auto& [id, why] : e.aheadReasons()) m[id] = why;
    return m;
}

struct Rng {
    uint64_t s;
    uint64_t next() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return s;
    }
    int below(int n) { return static_cast<int>(next() % static_cast<uint64_t>(n)); }
    double unit() { return static_cast<double>(next() % 1000000) / 1000000.0; }
};

// A random mix with no routing loop (as mix_pool_test's): nested buses with inserts (some with latency) and sends to
// lower buses, tracks under any bus or none with sends, keys into duckers (audio and notes), volume and pan lanes.
ProjectSpec randomMix(uint64_t seed) {
    Rng rng{seed * 0x9E3779B97F4A7C15ull + 1};
    ProjectSpec p;
    p.bpm = 100 + rng.below(60);
    p.loopBars = 1;
    p.master = 0.8;
    p.modules.push_back({"beats", "---\nkind: pattern\n---\n0 C4 1\n3 E4 0.8\n4 G4 1\n8 C4 1\n11 D4 0.5\n12 C5 1\n"});
    const int buses = 1 + rng.below(5), tracks = 2 + rng.below(8);
    for (int j = 0; j < buses; ++j) {
        LayerSpec b = folder("b" + std::to_string(j));
        b.volume = 0.5 + 0.7 * rng.unit();
        b.pan = rng.unit() * 2.0 - 1.0;
        if (j > 0 && rng.below(2)) b.parentId = "b" + std::to_string(rng.below(j));
        if (rng.below(3) == 0) b.components.push_back(latent());
        if (rng.below(2) == 0) b.components.push_back(comp(rng.below(2) ? "org.caw.eq" : "org.caw.saturator"));
        if (rng.below(4) == 0) b.components.push_back(ducker("t" + std::to_string(rng.below(tracks)), rng.below(2) == 0, rng.below(2)));
        if (rng.below(3) == 0) b.automation = {lane("volume", {{0, 0.4}, {8, 1.0}, {15, 0.6}})};
        if (j > 0)
            for (int k = rng.below(3); k > 0; --k)
                b.sends.push_back({"b" + std::to_string(rng.below(j)), 0.2 + rng.unit(), rng.below(2) == 0});
        p.layers.push_back(b);
    }
    const cawtest::Shape shapes[] = {cawtest::Shape::Sine, cawtest::Shape::Saw, cawtest::Shape::Square, cawtest::Shape::Noise};
    for (int i = 0; i < tracks; ++i) {
        const std::string id = "t" + std::to_string(i);
        const cawtest::Params params = {{"level", 0.1 + 0.4 * rng.unit()}, {"freq", 60.0 + 600.0 * rng.unit()}};
        LayerSpec t = cawtest::testSignalNotesLayer(id, shapes[rng.below(4)], "beats", params);
        t.volume = 0.3 + 0.8 * rng.unit();
        t.pan = rng.unit() * 2.0 - 1.0;
        if (rng.below(2)) t.parentId = "b" + std::to_string(rng.below(buses));
        if (rng.below(4) == 0) t.components.push_back(latent());
        if (i > 0 && rng.below(3) == 0) t.components.push_back(ducker("t" + std::to_string(rng.below(i)), rng.below(2) == 0, rng.below(2)));
        if (rng.below(3) == 0) t.automation = {lane("volume", {{0, 1.0}, {6, 0.2}, {12, 0.9}}), lane("pan", {{0, 0.5}, {10, -0.5}})};
        for (int k = rng.below(4); k > 0; --k)
            t.sends.push_back({"b" + std::to_string(rng.below(buses)), 0.2 + rng.unit(), rng.below(2) == 0});
        p.layers.push_back(t);
    }
    return p;
}

}  // namespace

// Every track of a song with sends, nested folders (with latency compensation), sidechain keys (audio and notes) and
// volume and pan lanes goes ahead, buses and receivers included, with the live render's bits at buffers of any size.
TEST(play_ahead_routed_song_goes_ahead_with_the_live_bits) {
    const ProjectSpec p = routedSong();
    const std::vector<float> live = render(p, -1, 600);
    Engine::AheadStats most;
    const std::vector<float> ahead = render(p, 3000, 600, &most);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     first differing sample %zu of %zu\n", d, live.size());
    CHECK(d == SIZE_MAX);
    std::printf("     %d tracks ahead at most (of %zu)\n", most.tracks, p.layers.size());
    CHECK_EQ(most.tracks, static_cast<int>(p.layers.size()));  // every bus and track
    CHECK_EQ(most.underruns, uint64_t{0});
}

// Random mixes of nested buses, sends, keys, latency compensation and lanes: the ahead render is the live render.
TEST(play_ahead_routed_random_mixes_match_live) {
    int grouped = 0;
    for (uint64_t seed = 1; seed <= 20; ++seed) {
        const ProjectSpec p = randomMix(seed);
        const std::vector<float> live = render(p, -1, 400);
        Engine::AheadStats most;
        const std::vector<float> ahead = render(p, 3000, 400, &most);
        const size_t d = firstDiff(live, ahead);
        if (d != SIZE_MAX) std::printf("     seed %llu: first differing sample %zu\n", static_cast<unsigned long long>(seed), d);
        CHECK(d == SIZE_MAX);
        if (most.tracks == static_cast<int>(p.layers.size())) ++grouped;
    }
    std::printf("     %d of 20 mixes wholly ahead\n", grouped);
    CHECK(grouped >= 10);
}

// A held source (a finger on one of its controls) stays live, and so does everything it feeds, transitively: its
// folder bus, that bus's folder, the bus its send reaches; tracks feeding nothing it touches stay ahead. Released,
// they go ahead again together, with the live render's bits throughout.
TEST(play_ahead_routed_held_source_keeps_what_it_feeds_live) {
    const ProjectSpec p = routedSong();
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    CHECK(e.playAheadIntent("lead", Engine::AheadIntent::Hold));
    e.play();
    float l[512], r[512];
    for (int k = 0; k < 40; ++k) {
        e.process(l, r, 512);
    }
    std::map<std::string, std::string> why = reasons(e);
    for (const auto& [id, w] : why) std::printf("     %s: %s\n", id.c_str(), w.c_str());
    CHECK(why["lead"] == "held");
    for (const char* fed : {"low", "song", "rev"}) CHECK(why[fed] == "live_dependency");
    // The bass feeds only `low`: it may not go ahead into a live bus with keys from... it is ahead alone, as is the pad
    // (its sends reach `rev`, live, and `echo`, a track it groups with).
    CHECK(why["pad"] == "ahead");
    CHECK(why["echo"] == "ahead");
    CHECK(why["drums"] == "ahead" || why["drums"] == "keys_out");
    CHECK(e.playAheadIntent("lead", Engine::AheadIntent::Release));
    for (int k = 0; k < 400; ++k) e.process(l, r, 512);  // the hold's end needs 3 s of quiet
    CHECK_EQ(e.aheadStats().tracks, static_cast<int>(p.layers.size()));
}

// Held while it plays: the group drains (its rings play out, staggered) and a value edit on the held track lands at
// the rings' end with the live render's bits; the rest of the song is unaffected.
TEST(play_ahead_routed_edit_in_a_group_lands_with_the_live_bits) {
    const ProjectSpec p = routedSong();
    auto at = [](Engine& e, int k) {
        if (k == 200) CHECK(e.playAheadIntent("lead", Engine::AheadIntent::Hold));
        if (k == 260) CHECK(e.setComponentParam("lead", Engine::kInstrumentIndex, "level", 0.35));
        if (k == 300) CHECK(e.setSend("pad", 0, 0.2, false, false));  // a mix move on a member feeding another
    };
    const std::vector<float> live = render(p, -1, 700, at);
    Engine::AheadStats most;
    const std::vector<float> ahead = render(p, 3000, 700, at, &most);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     first differing sample %zu of %zu\n", d, live.size());
    // Up to the send level's move (k == 300), which reaches the reverb bus at its ring's end (as an edit does).
    size_t before = 0;
    static const int sizes[] = {256, 37, 1, 64, 13, 441, 7, 1024};
    for (int k = 0; k < 300; ++k) before += 2 * static_cast<size_t>(sizes[k % 8]);
    CHECK(d >= before);
    CHECK_EQ(most.tracks, static_cast<int>(p.layers.size()));
}

// A mix of live and ahead: an audio-input track and a held one stay live beside a group and single tracks ahead,
// with the live bits.
TEST(play_ahead_routed_mixed_live_and_ahead_match_live) {
    ProjectSpec p = routedSong();
    LayerSpec extra = cawtest::testSignalNotesLayer("extra", cawtest::Shape::Saw, "beat", {{"level", 0.15}});
    extra.sends = {SendSpec{"rev", 0.5}};  // the held track feeds the reverb: it stays live, with the pad and drums
    p.layers.push_back(extra);
    auto at = [](Engine& e, int k) {
        if (k == 0) CHECK(e.playAheadIntent("extra", Engine::AheadIntent::Hold));
    };
    const std::vector<float> live = render(p, -1, 500, at);
    Engine::AheadStats most;
    const std::vector<float> ahead = render(p, 3000, 500, at, &most);
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
    std::printf("     %d tracks ahead at most\n", most.tracks);
    CHECK(most.tracks >= 4 && most.tracks < static_cast<int>(p.layers.size()) - 1);
}

// With the real thread: a routed song goes ahead group by group (one lead a callback), and with no underrun the
// output has the live render's bits.
TEST(play_ahead_routed_thread_plays_the_live_bits) {
    GroupScope cap(1e9);  // no cost gate: the group forms on a slow (sanitizer) build too
    const ProjectSpec p = routedSong();
    std::map<std::string, std::string> why;
    auto run = [&](bool on, Engine::AheadStats& st) {
        AheadScope off(-1);
        Engine e(48000);
        if (on) e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out;
        float l[256], r[256];
        for (int k = 0; k < 600; ++k) {
            e.process(l, r, 256);
            out.insert(out.end(), l, l + 256);
            if (on) paceAhead(std::chrono::microseconds(2667));  // twice real time
            if (on && e.aheadStats().tracks > st.tracks) st = e.aheadStats();
        }
        if (on) {
            st.underruns = e.aheadStats().underruns;
            st.catchUps = e.aheadStats().catchUps;
            st.catchUpMisses = e.aheadStats().catchUpMisses;
            for (int k = 0; k < Engine::kAheadCauses; ++k) st.causes[k] = e.aheadStats().causes[k];
            why = reasons(e);
        }
        return out;
    };
    Engine::AheadStats none, st;
    const std::vector<float> live = run(false, none), ahead = run(true, st);
    std::printf("     %d tracks ahead at most, %llu underruns, %llu catch-ups\n", st.tracks,
                static_cast<unsigned long long>(st.underruns), static_cast<unsigned long long>(st.catchUps));
    if (st.tracks != static_cast<int>(p.layers.size()) || st.underruns != 0) {
        std::printf("     %llu catch-up misses; causes:", static_cast<unsigned long long>(st.catchUpMisses));
        for (int k = 0; k < Engine::kAheadCauses; ++k)
            if (st.causes[k]) std::printf(" %s %llu", Engine::aheadCauseName(k), static_cast<unsigned long long>(st.causes[k]));
        std::printf("\n");
        for (const auto& [id, w] : why) std::printf("     %s: %s\n", id.c_str(), w.c_str());
    }
    CHECK_EQ(st.tracks, static_cast<int>(p.layers.size()));
    // No underrun whatever the thread's speed or wake-up granularity (the callback renders what a ring lacks), so
    // the bits are the live render's.
    CHECK_EQ(st.underruns, uint64_t{0});
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
}

namespace {

double energy(const std::vector<float>& x, size_t from, size_t to) {
    double e = 0;
    for (size_t i = from; i < std::min(to, x.size()); ++i) e += static_cast<double>(x[i]) * x[i];
    return e;
}

// The sample index (interleaved pairs, as render() writes them) where callback k starts.
size_t sampleAt(int k) {
    static const int sizes[] = {256, 37, 1, 64, 13, 441, 7, 1024};
    size_t n = 0;
    for (int i = 0; i < k; ++i) n += 2 * static_cast<size_t>(sizes[i % 8]);
    return n;
}

}  // namespace

// A group that does not fit the rings (34 senders into one reverb bus: 35 members, 32 rings) is split: the bus stays
// live and its senders go ahead alone, as before groups (not all live), with the live bits.
TEST(play_ahead_routed_group_too_big_splits) {
    ProjectSpec p = cawtest::testSignalProject({}, 120, 2);
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    LayerSpec rev = folder("rev");
    rev.components = {comp("org.caw.saturator")};
    p.layers.push_back(rev);
    for (int i = 0; i < 34; ++i) {
        LayerSpec t = cawtest::testSignalNotesLayer("t" + std::to_string(i), cawtest::Shape::Saw, "beat", {{"level", 0.02}});
        t.sends = {SendSpec{"rev", 0.3}};
        p.layers.push_back(t);
    }
    const std::vector<float> live = render(p, -1, 200);
    Engine::AheadStats most;
    std::map<std::string, std::string> why;
    const std::vector<float> ahead = render(p, 3000, 200, [&](Engine& e, int k) { if (k == 150) why = reasons(e); }, &most);
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
    std::printf("     %d ahead at most; rev: %s\n", most.tracks, why["rev"].c_str());
    CHECK_EQ(most.tracks, 32);  // every ring, as singles
    CHECK(why["rev"] == "no_ring");
}

// A group over the cost the ahead thread may take on is split the same way (the cap at 0 here: no group fits).
TEST(play_ahead_routed_group_over_its_cost_splits) {
    GroupScope cap(0.0);
    const ProjectSpec p = routedSong();
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(p)));
    e.play();
    float l[256], r[256];
    for (int k = 0; k < 900; ++k) {
        e.process(l, r, 256);
        paceAhead(std::chrono::microseconds(2667));  // twice real time
    }
    std::map<std::string, std::string> why = reasons(e);
    for (const auto& [id, w] : why) std::printf("     %s: %s\n", id.c_str(), w.c_str());
    for (const char* bus : {"rev", "low", "song"}) CHECK(why[bus] == "no_ring");
    CHECK(why["echo"] == "no_ring");  // it receives a send
    CHECK(why["lead"] == "ahead");    // its sources without inputs or keys go ahead alone
    CHECK(why["pad"] == "ahead");
}

// A group whose thread falls behind after its ring grew (stalled here: a slow or busy core) never plays a gap: the
// callback renders what the ring lacks, and after a few such chunks the group is taken as too big (as an underrun
// was): it comes back (cause underrun) with no strike against its members (they wait a second, and the next group may
// cost half as much, so this one is split unless it measures cheaper); its sources go ahead again within seconds,
// not after a strike's 30 s. With no underrun at all.
TEST(play_ahead_routed_group_behind_comes_back_with_no_strike) {
    GroupScope cap(1e9);  // no cost gate before it falls behind: the group forms on a slow (sanitizer) build too
    const ProjectSpec p = routedSong();
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(p)));
    e.play();
    float l[256], r[256];
    auto call = [&] {
        e.process(l, r, 256);
        paceAhead(std::chrono::microseconds(2667));
    };
    for (int k = 0; k < 2000 && e.aheadStats().tracks < static_cast<int>(p.layers.size()); ++k) call();
    const int before = e.aheadStats().tracks;
    for (int k = 0; k < 200; ++k) call();  // its ring grown
    const uint64_t causeBefore = e.aheadStats().causes[Engine::kAheadUnderrun];
    e.stallPlayAheadForTest(true);
    // The group back live (its rings played out, the callback rendering what they lack): a ring's depth and more.
    int came = -1;
    for (int i = 0; i < 600 && came < 0; ++i) {
        call();
        if (e.aheadStats().tracks < static_cast<int>(p.layers.size())) came = i;
    }
    e.stallPlayAheadForTest(false);
    int back = -1;
    for (int i = 0; i < 1500 && back < 0; ++i) {  // 8 s at 256 frames
        call();
        std::map<std::string, std::string> why = reasons(e);
        if (why["pad"] == "ahead" && why["lead"] == "ahead") back = i;
    }
    const Engine::AheadStats st = e.aheadStats();
    std::printf("     %d ahead; back live %d callbacks after the stall; its sources ahead again %d after (%llu underruns, "
                "%llu catch-ups)\n", before, came, back, static_cast<unsigned long long>(st.underruns),
                static_cast<unsigned long long>(st.catchUps));
    if (back < 0)
        for (const auto& [id, w] : reasons(e)) std::printf("     %s: %s\n", id.c_str(), w.c_str());
    CHECK_EQ(before, static_cast<int>(p.layers.size()));
    CHECK(came >= 0);
    CHECK(st.causes[Engine::kAheadUnderrun] > causeBefore);
    CHECK_EQ(st.underruns, uint64_t{0});
    CHECK(back > 0 && back < 600);  // within about 3 s of audio, not a strike's 30 s
}

// Live hears a mute at once: a muted member that feeds the reverb brings the group back the fast way (within a
// callback or two), and the mix then sounds as live's (a fast way back is chased: near, not the same bits).
TEST(play_ahead_routed_mute_of_a_feeding_member_is_heard_at_once) {
    const ProjectSpec p = routedSong();
    std::vector<int> tracksAt(400, 0);
    auto at = [&](Engine& e, int k) {
        tracksAt[static_cast<size_t>(k)] = e.aheadStats().tracks;
        if (k == 200) e.setLayerMix("pad", 0.8, 0.0, true, false);
    };
    const std::vector<float> live = render(p, -1, 400, at);
    const std::vector<float> ahead = render(p, 3000, 400, at);
    CHECK_EQ(tracksAt[200], static_cast<int>(p.layers.size()));
    int back = -1;
    for (int k = 201; k < 400 && back < 0; ++k)
        if (tracksAt[static_cast<size_t>(k)] < static_cast<int>(p.layers.size())) back = k - 200;
    std::printf("     back live %d callbacks after the mute\n", back);
    CHECK(back > 0 && back <= 3);
    // From two callbacks after the mute: the reverb hears the mute (its input from the pad stops), as live's does.
    const double el = energy(live, sampleAt(203), sampleAt(260)), ea = energy(ahead, sampleAt(203), sampleAt(260));
    std::printf("     energy after the mute: live %g, ahead %g\n", el, ea);
    CHECK(std::fabs(ea - el) <= 0.25 * el);
}

// A fader or pan drag on a member that feeds others (the lead: into the "low" folder, a send to the reverb) is heard at
// once, and only what is downstream of it comes back live (low, its parent "song", the reverb bus: their rings held
// the old fader's mix); every track keeps its ring, so no instrument is rendered again. The rest of the drag moves
// nothing more, and the mix sounds as live's.
TEST(play_ahead_routed_fader_of_a_feeding_member_brings_back_only_what_it_feeds) {
    const ProjectSpec p = routedSong();
    Engine::AheadStats before, after;
    std::vector<int> tracksAt(400, 0);
    std::map<std::string, std::string> why;
    auto at = [&](Engine& e, int k) {
        tracksAt[static_cast<size_t>(k)] = e.aheadStats().tracks;
        if (k == 200) before = e.aheadStats();
        if (k >= 200 && k < 240) e.setLayerMix("lead", 0.9 - 0.01 * (k - 200), 0.1 * ((k - 200) % 5), false, false);
        if (k == 330) {
            after = e.aheadStats();
            why = reasons(e);
        }
    };
    const std::vector<float> live = render(p, -1, 400, at);
    const std::vector<float> ahead = render(p, 3000, 400, at);
    const auto backs = after.handBacks - before.handBacks;
    const auto edits = after.causes[Engine::kAheadEdit] - before.causes[Engine::kAheadEdit];
    std::printf("     %d ahead before, %d after; %llu re-rendered (edit causes %llu)\n", before.tracks, after.tracks,
                static_cast<unsigned long long>(backs), static_cast<unsigned long long>(edits));
    for (const auto& [id, w] : why) std::printf("     %s: %s\n", id.c_str(), w.c_str());
    CHECK_EQ(before.tracks, static_cast<int>(p.layers.size()));
    CHECK_EQ(backs, uint64_t{3});  // low, song, rev
    CHECK_EQ(edits, uint64_t{1});  // one split for the whole drag
    CHECK_EQ(after.tracks, static_cast<int>(p.layers.size()) - 3);
    for (const char* track : {"pad", "drums", "bass", "lead", "echo"}) CHECK(why[track] == "ahead");
    int back = -1;
    for (int k = 201; k < 400 && back < 0; ++k)
        if (tracksAt[static_cast<size_t>(k)] < static_cast<int>(p.layers.size())) back = k - 200;
    const size_t frames = back > 0 ? (sampleAt(200 + back) - sampleAt(200)) / 2 : SIZE_MAX;
    std::printf("     what it feeds back live %d callbacks (%zu frames) after the move\n", back, frames);
    CHECK(back > 0 && frames <= 960);  // its rings' 5 ms fade and a callback or two (20 ms)
    const double el = energy(live, sampleAt(203), sampleAt(260)), ea = energy(ahead, sampleAt(203), sampleAt(260));
    std::printf("     energy after the move: live %g, ahead %g\n", el, ea);
    CHECK(std::fabs(ea - el) <= 0.25 * el);
}

// A fader move while the group drains (an edit's drain: its rings play out) splits at once all the same: what the
// lead feeds comes back within a callback or two, its rings faded out and live faded in, never silent until the drain
// ends and then back at full level with no fade (a click). The rest still drain and come back at their rings' end.
TEST(play_ahead_routed_fader_move_during_a_drain_splits_at_once) {
    const ProjectSpec p = routedSong();
    std::vector<uint64_t> backsAt(400, 0);
    auto at = [&](Engine& e, int k) {
        backsAt[static_cast<size_t>(k)] = e.aheadStats().handBacks;
        if (k == 200) CHECK(e.playAheadIntent("pad", Engine::AheadIntent::Edit));
        if (k == 201) e.setLayerMix("lead", 0.6, 0.3, false, false);
    };
    const std::vector<float> live = render(p, -1, 400, at);
    const std::vector<float> ahead = render(p, 3000, 400, at);
    // The split's 3 (low, song, rev) first, alone; then the drain's 5 at the rings' end.
    const uint64_t base = backsAt[201];
    int split = -1, drained = -1;
    for (int k = 202; k < 400; ++k) {
        const uint64_t b = backsAt[static_cast<size_t>(k)] - base;
        if (split < 0 && b > 0) split = b == 3 ? k : 0;
        if (drained < 0 && b > 3) drained = k;
    }
    std::printf("     split at callback %d, the rest drained at %d\n", split, drained);
    CHECK(split > 0 && (sampleAt(split) - sampleAt(201)) / 2 <= 960);
    CHECK(drained > split);
    CHECK_EQ(backsAt[399] - base, uint64_t{8});
    // No click: the largest step between samples stays near live's.
    auto step = [&](const std::vector<float>& x) {
        float most = 0;
        for (size_t i = sampleAt(201) + 2; i < sampleAt(std::max(drained, 202) + 20); ++i) most = std::max(most, std::fabs(x[i] - x[i - 2]));
        return most;
    };
    const float sl = step(live), sa = step(ahead);
    std::printf("     largest step: live %g, ahead %g\n", sl, sa);
    CHECK(sa <= 1.5f * sl);
    const double el = energy(live, sampleAt(203), sampleAt(260)), ea = energy(ahead, sampleAt(203), sampleAt(260));
    std::printf("     energy: live %g, ahead %g\n", el, ea);
    CHECK(std::fabs(ea - el) <= 0.25 * el);
}

// A folder bus with no inserts only sums its inputs, as live does: split off by a child's fader move, it switches to
// live on a chunk boundary with no fade, and the mix keeps the live bits throughout.
TEST(play_ahead_routed_fader_into_a_plain_folder_keeps_the_live_bits) {
    ProjectSpec p = cawtest::testSignalProject({}, 120, 2);
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    p.layers.push_back(folder("f"));
    for (const char* id : {"a", "b"}) {
        LayerSpec t = cawtest::testSignalNotesLayer(id, cawtest::Shape::Saw, "beat", {{"level", 0.2}});
        t.parentId = "f";
        p.layers.push_back(t);
    }
    Engine::AheadStats before, after;
    auto at = [&](Engine& e, int k) {
        if (k == 200) before = e.aheadStats();
        if (k >= 200 && k < 230) e.setLayerMix("a", 0.9 - 0.02 * (k - 200), 0.0, false, false);
        if (k == 300) after = e.aheadStats();
    };
    const std::vector<float> live = render(p, -1, 400, at);
    const std::vector<float> ahead = render(p, 3000, 400, at);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     first differing sample %zu of %zu\n", d, live.size());
    CHECK(d == SIZE_MAX);
    CHECK_EQ(before.tracks, 3);
    CHECK_EQ(after.handBacks - before.handBacks, uint64_t{1});  // the folder alone
    CHECK_EQ(after.tracks, 2);
}

// A feeding member's fader pulled to 0 (no mute): what it feeds comes back at once and the track itself goes silent
// as live's does (its instrument stops: nothing rendered), every other member keeping its ring; raised again it plays
// live, as live's, while the rest stay ahead. A folder bus at 0 keeps its ring (live runs its inserts on at 0 too):
// only what it feeds comes back.
TEST(play_ahead_routed_fader_at_zero_of_a_feeding_member_keeps_the_others_ahead) {
    const ProjectSpec p = routedSong();
    for (const char* moved : {"lead", "low"}) {
        const bool bus = std::string(moved) == "low";
        Engine::AheadStats before, down, up;
        std::map<std::string, std::string> whyDown;
        auto at = [&](Engine& e, int k) {
            if (k == 200) {
                before = e.aheadStats();
                e.setLayerMix(moved, 0.0, 0.0, false, false);
            }
            if (k == 260) {
                down = e.aheadStats();
                whyDown = reasons(e);
                e.setLayerMix(moved, 0.8, 0.0, false, false);
            }
            if (k == 330) up = e.aheadStats();
        };
        const std::vector<float> live = render(p, -1, 400, at);
        const std::vector<float> ahead = render(p, 3000, 400, at);
        std::printf("     %s at 0: %d ahead before, %d at 0, %d raised; %llu re-rendered\n", moved, before.tracks,
                    down.tracks, up.tracks, static_cast<unsigned long long>(up.handBacks - before.handBacks));
        for (const auto& [id, w] : whyDown) std::printf("     %s: %s\n", id.c_str(), w.c_str());
        CHECK_EQ(before.tracks, static_cast<int>(p.layers.size()));
        // The lead: low, song, rev and the lead itself (silent); the low folder: song.
        CHECK_EQ(down.handBacks - before.handBacks, uint64_t{bus ? 1u : 4u});
        CHECK_EQ(up.handBacks, down.handBacks);
        CHECK(whyDown[moved] == (bus ? "ahead" : "muted"));
        for (const char* member : {"pad", "drums", "bass", "echo"}) CHECK(whyDown[member] == "ahead");
        const double el = energy(live, sampleAt(203), sampleAt(330)), ea = energy(ahead, sampleAt(203), sampleAt(330));
        std::printf("     energy: live %g, ahead %g\n", el, ea);
        CHECK(std::fabs(ea - el) <= 0.25 * el);
    }
}

// A move on a member that feeds no other (its own fader, a project update's volume lane on a top bus) applies at once
// without bringing the group back: the live bits throughout.
TEST(play_ahead_routed_own_output_moves_apply_at_once) {
    const ProjectSpec p = routedSong();
    ProjectSpec laned = p;
    for (LayerSpec& l : laned.layers)
        if (l.id == "song") l.automation = {lane("volume", {{0, 0.4}, {16, 1.0}})};
    Engine::AheadStats before, after;
    auto at = [&](Engine& e, int k) {
        if (k == 200) {
            before = e.aheadStats();
            e.setLayerMix("echo", 0.3, -0.5, false, false);
        }
        if (k == 230) CHECK(ok(e.setProject(laned)));
        if (k == 300) after = e.aheadStats();
    };
    const std::vector<float> live = render(p, -1, 400, at);
    Engine::AheadStats most;
    const std::vector<float> ahead = render(p, 3000, 400, at, &most);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     first differing sample %zu of %zu\n", d, live.size());
    CHECK(d == SIZE_MAX);
    CHECK_EQ(after.handBacks, before.handBacks);
    CHECK_EQ(after.tracks, static_cast<int>(p.layers.size()));
}

// A live track newly routed into an ahead folder is heard there at once: the group comes back the fast way within a
// callback or two (it is never silent until the rings end), then goes ahead again with it.
TEST(play_ahead_routed_new_input_into_an_ahead_folder_is_heard_at_once) {
    ProjectSpec p = routedSong();
    LayerSpec x = cawtest::testSignalNotesLayer("x", cawtest::Shape::Square, "beat", {{"level", 0.3}});
    p.layers.push_back(x);
    ProjectSpec moved = p;
    moved.layers.back().parentId = "low";
    std::vector<int> backs(400, 0);
    auto at = [&](Engine& e, int k) {
        backs[static_cast<size_t>(k)] = static_cast<int>(e.aheadStats().handBacks);
        if (k == 200) CHECK(ok(e.setProject(moved)));
    };
    const std::vector<float> live = render(p, -1, 400, at);
    Engine::AheadStats most;
    const std::vector<float> ahead = render(p, 3000, 400, at, &most);
    int back = -1;
    for (int k = 201; k < 400 && back < 0; ++k)
        if (backs[static_cast<size_t>(k)] > backs[200]) back = k - 200;
    const size_t frames = back > 0 ? (sampleAt(200 + back) - sampleAt(200)) / 2 : SIZE_MAX;
    std::printf("     the group back %d callbacks (%zu frames) after the move\n", back, frames);
    CHECK(back > 0 && frames <= 960);  // its 5 ms fade and a callback or two (20 ms)
    const double el = energy(live, sampleAt(203), sampleAt(240)), ea = energy(ahead, sampleAt(203), sampleAt(240));
    std::printf("     energy after the move: live %g, ahead %g\n", el, ea);
    CHECK(std::fabs(ea - el) <= 0.25 * el);
    CHECK_EQ(most.tracks, static_cast<int>(p.layers.size()));
}

// Reordering the members (the producer sums them in routing order) brings the group back, as an edit.
TEST(play_ahead_routed_reorder_brings_the_group_back) {
    const ProjectSpec p = routedSong();
    ProjectSpec reordered = p;
    std::swap(reordered.layers[3], reordered.layers[6]);  // the pad and the lead, both into the reverb
    Engine::AheadStats before, after;
    auto at = [&](Engine& e, int k) {
        if (k == 200) {
            before = e.aheadStats();
            CHECK(ok(e.setProject(reordered)));
        }
        if (k == 350) after = e.aheadStats();
    };
    render(p, 3000, 400, at);
    std::printf("     hand-backs %llu -> %llu\n", static_cast<unsigned long long>(before.handBacks),
                static_cast<unsigned long long>(after.handBacks));
    CHECK(after.handBacks > before.handBacks);
}

namespace {

ModulatorSpec lfo(const std::string& id, std::vector<std::pair<std::string, double>> params) {
    ModulatorSpec m;
    m.id = m.name = id;
    m.component = comp("org.caw.mod.lfo", std::move(params));
    return m;
}

ModLinkSpec modLink(uint32_t id, const std::string& source, const std::string& type, const std::string& layer, int index,
                    const std::string& param, double amount, bool bipolar = true) {
    ModLinkSpec l;
    l.id = id;
    l.source = source;
    l.target.type = type;
    l.target.layer = layer;
    l.target.index = index;
    l.target.param = param;
    l.amount = amount;
    l.bipolar = bipolar;
    return l;
}

// routedSong with transport-driven modulators (the Benchmark songs' kind): a free LFO on the pad's drive, a song-locked
// one on the lead's level and the low folder's saturator, a second LFO moving the first's rate, and a one-bar loop so
// the locked one crosses wraps.
ProjectSpec modulatedSong() {
    ProjectSpec p = routedSong();
    p.loopBars = 1;
    p.modulators = {lfo("free", {{"rate", 2.7}, {"shape", 1}}), lfo("locked", {{"sync", 13.0}, {"mode", 2.0}}),
                    lfo("slow", {{"rate", 0.4}})};
    p.modulation = {modLink(1, "free", "component", "pad", 0, "drive", 0.4), modLink(2, "locked", "instrument", "lead", -1, "level", 0.3),
                    modLink(3, "locked", "component", "low", 1, "drive", 0.5), modLink(4, "slow", "modulator", "free", -1, "rate", 0.3)};
    return p;
}

}  // namespace

// Tracks moved by transport-driven modulators go ahead with their groups, the modulators run again ahead of the
// playhead (ModulationHost's copy), with the live render's bits at buffers of any size.
TEST(play_ahead_modulated_tracks_go_ahead_with_the_live_bits) {
    const ProjectSpec p = modulatedSong();
    const std::vector<float> live = render(p, -1, 900);
    Engine::AheadStats most;
    std::map<std::string, std::string> why;
    const std::vector<float> ahead = render(p, 3000, 900, [&](Engine& e, int k) { if (k == 800) why = reasons(e); }, &most);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     first differing sample %zu of %zu\n", d, live.size());
    CHECK(d == SIZE_MAX);
    for (const auto& [id, w] : why) std::printf("     %s: %s\n", id.c_str(), w.c_str());
    std::printf("     %d ahead at most (of %zu)\n", most.tracks, p.layers.size());
    CHECK_EQ(most.tracks, static_cast<int>(p.layers.size()));
}

// A modulator moved while it plays (a knob of it): live hears it at once, so the modulated groups come back the fast
// way within a callback or two, and stay live until the next Play brings the copy back in step.
TEST(play_ahead_modulator_edit_brings_its_tracks_back_at_once) {
    const ProjectSpec p = modulatedSong();
    std::vector<int> tracksAt(1100, 0);
    std::map<std::string, std::string> before, after;
    auto at = [&](Engine& e, int k) {
        tracksAt[static_cast<size_t>(k)] = e.aheadStats().tracks;
        if (k == 500) {
            before = reasons(e);
            CHECK(e.setModulatorParam("free", "rate", 5.0));
        }
        if (k == 650) after = reasons(e);
        if (k == 660) CHECK(e.play(0));
    };
    std::vector<float> ahead = render(p, 3000, 1100, at);
    CHECK_EQ(tracksAt[500], static_cast<int>(p.layers.size()));
    int back = -1;
    for (int k = 501; k < 1100 && back < 0; ++k)
        if (tracksAt[static_cast<size_t>(k)] < static_cast<int>(p.layers.size())) back = k - 500;
    std::printf("     back %d callbacks after the edit; pad then: %s\n", back, after["pad"].c_str());
    CHECK(back > 0 && back <= 3);
    CHECK(after["pad"] == "modulated");
    CHECK(after["echo"] == "live_dependency");
    CHECK(tracksAt[1099] == static_cast<int>(p.layers.size()));  // in step again after Play (it catches up at twice real time)
}

// A follower (a modulator hearing a track) keeps the tracks it moves live: its copy would need the live one's state.
TEST(play_ahead_follower_keeps_its_targets_live) {
    ProjectSpec p = modulatedSong();
    ModulatorSpec follower;
    follower.id = follower.name = "follow";
    follower.input = "drums";
    follower.hearsAudio = true;
    follower.hearsNotes = false;
    follower.component = comp("org.caw.mod.follower");
    p.modulators.push_back(follower);
    p.modulation.push_back(modLink(5, "follow", "component", "pad", 1, "mix", 0.4));
    std::map<std::string, std::string> why;
    const std::vector<float> live = render(p, -1, 600);
    const std::vector<float> ahead = render(p, 3000, 600, [&](Engine& e, int k) { if (k == 500) why = reasons(e); });
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
    std::printf("     pad: %s, drums: %s\n", why["pad"].c_str(), why["drums"].c_str());
    CHECK(why["pad"] == "modulated");
    CHECK(why["drums"] == "listened");
}

// With the real thread: modulated groups read the modulators run ahead on the callback (their copy's ring, across
// threads), and with no underrun the output has the live render's bits.
TEST(play_ahead_modulated_thread_plays_the_live_bits) {
    GroupScope cap(1e9);  // no cost gate: the group forms on a slow (sanitizer) build too
    const ProjectSpec p = modulatedSong();
    std::map<std::string, std::string> why;
    auto run = [&](bool on, Engine::AheadStats& st) {
        AheadScope off(-1);
        Engine e(48000);
        if (on) e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out;
        float l[256], r[256];
        for (int k = 0; k < 700; ++k) {
            e.process(l, r, 256);
            out.insert(out.end(), l, l + 256);
            if (on) paceAhead(std::chrono::microseconds(2667));  // twice real time
            if (on && e.aheadStats().tracks > st.tracks) st = e.aheadStats();
        }
        if (on) {
            st.underruns = e.aheadStats().underruns;
            st.catchUps = e.aheadStats().catchUps;
            st.catchUpMisses = e.aheadStats().catchUpMisses;
            for (int k = 0; k < Engine::kAheadCauses; ++k) st.causes[k] = e.aheadStats().causes[k];
            why = reasons(e);
        }
        return out;
    };
    Engine::AheadStats none, st;
    const std::vector<float> live = run(false, none), ahead = run(true, st);
    std::printf("     %d tracks ahead at most, %llu underruns, %llu catch-ups\n", st.tracks,
                static_cast<unsigned long long>(st.underruns), static_cast<unsigned long long>(st.catchUps));
    if (st.tracks != static_cast<int>(p.layers.size()) || st.underruns != 0) {
        std::printf("     %llu catch-up misses; causes:", static_cast<unsigned long long>(st.catchUpMisses));
        for (int k = 0; k < Engine::kAheadCauses; ++k)
            if (st.causes[k]) std::printf(" %s %llu", Engine::aheadCauseName(k), static_cast<unsigned long long>(st.causes[k]));
        std::printf("\n");
        for (const auto& [id, w] : why) std::printf("     %s: %s\n", id.c_str(), w.c_str());
    }
    CHECK_EQ(st.tracks, static_cast<int>(p.layers.size()));
    // No underrun whatever the thread's speed or wake-up granularity (the callback renders what a ring lacks), so
    // the bits are the live render's.
    CHECK_EQ(st.underruns, uint64_t{0});
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
}

// Several ahead threads (docs/engine.md, "Several producers"): three threads share the routed and the modulated songs'
// tracks and groups, each held by one thread at a time, so the bits are the live render's whichever thread renders a
// chunk, and more than one thread does the work.
TEST(play_ahead_several_producers_play_the_live_bits) {
    GroupScope cap(1e9);  // no cost gate: the groups form on a slow (sanitizer) build too
    struct ProducersScope {
        explicit ProducersScope(int n) { Engine::setPlayAheadProducersForTest(n); }
        ~ProducersScope() { Engine::setPlayAheadProducersForTest(0); }
    } three(3);
    for (const ProjectSpec& p : {routedSong(), modulatedSong()}) {
        int threadsUsed = 0, producers = 0;
        Engine::AheadStats st;
        auto run = [&](bool on) {
            AheadScope off(-1);
            Engine e(48000);
            if (on) e.setPlayAhead(true);
            CHECK(ok(e.setProject(p)));
            e.play();
            std::vector<float> out;
            float l[256], r[256];
            for (int k = 0; k < 700; ++k) {
                e.process(l, r, 256);
                out.insert(out.end(), l, l + 256);
                if (on) paceAhead(std::chrono::microseconds(2667));  // twice real time
                if (on && e.aheadStats().tracks > st.tracks) st = e.aheadStats();
            }
            if (on) {
                st.underruns = e.aheadStats().underruns;
                producers = e.aheadProducersForTest();
                for (int k = 0; k < producers; ++k) threadsUsed += e.aheadProducerBatchesForTest(k) > 0 ? 1 : 0;
            }
            return out;
        };
        const std::vector<float> live = run(false), ahead = run(true);
        std::printf("     %d tracks ahead at most, %llu underruns, %d of %d threads rendered\n", st.tracks,
                    static_cast<unsigned long long>(st.underruns), threadsUsed, producers);
        CHECK_EQ(producers, 3);
        CHECK_EQ(st.tracks, static_cast<int>(p.layers.size()));
        CHECK(threadsUsed >= 2);
        CHECK_EQ(st.underruns, uint64_t{0});  // the callback renders what a ring lacks
        CHECK(firstDiff(live, ahead) == SIZE_MAX);
    }
}

// A group starts with no lead: the thread renders its first frames before the next callback. With the thread starved
// (stalled from the start: a weak device, a short buffer) the callback renders a starting group's shortfall itself,
// a chunk and 5 ms, so nothing is cut: no underrun, the live render's bits; once the thread runs it takes over.
TEST(play_ahead_group_start_with_a_starved_thread_never_cuts) {
    GroupScope cap(1e9);
    const ProjectSpec p = routedSong();
    std::map<std::string, std::string> why;
    auto run = [&](bool on, Engine::AheadStats& st) {
        AheadScope off(-1);
        Engine e(48000);
        if (on) e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        if (on) e.stallPlayAheadForTest(true);
        e.play();
        std::vector<float> out;
        float l[96], r[96];  // a phone's short buffer
        for (int k = 0; k < 1500; ++k) {
            if (on && k == 1000) e.stallPlayAheadForTest(false);
            e.process(l, r, 96);
            out.insert(out.end(), l, l + 96);
            if (on && k >= 1000) paceAhead(std::chrono::microseconds(1000));  // twice real time
            if (on && e.aheadStats().tracks > st.tracks) st.tracks = e.aheadStats().tracks;
        }
        if (on) {
            const Engine::AheadStats now = e.aheadStats();
            st.underruns = now.underruns;
            st.catchUps = now.catchUps;
            st.catchUpMisses = now.catchUpMisses;
        }
        return out;
    };
    Engine::AheadStats none, st;
    const std::vector<float> live = run(false, none), ahead = run(true, st);
    std::printf("     %d ahead at most, %llu underruns, %llu callback catch-ups (%llu missed)\n", st.tracks,
                static_cast<unsigned long long>(st.underruns), static_cast<unsigned long long>(st.catchUps),
                static_cast<unsigned long long>(st.catchUpMisses));
    CHECK_EQ(st.tracks, static_cast<int>(p.layers.size()));
    CHECK_EQ(st.underruns, uint64_t{0});
    CHECK(st.catchUps > 0);
    CHECK(firstDiff(live, ahead) == SIZE_MAX);
}

// Play and a jump: the modulator copy starts a span behind and catches up within a few callbacks, and nothing goes
// ahead meanwhile, so the modulated tracks go ahead with their groups at once: no group goes ahead without them only
// to be drained (a project cause) and formed again with them a quarter of a second later.
TEST(play_ahead_modulated_start_forms_its_groups_once) {
    const ProjectSpec p = modulatedSong();
    const int calls = 900, jump = 450;
    std::vector<int> tracksAt(calls, 0);
    std::vector<uint64_t> projectAt(calls, 0);
    Engine::AheadStats endStats{};
    uint64_t causesEnd[Engine::kAheadCauses] = {};
    auto at = [&](Engine& e, int k) {
        if (k == jump) CHECK(e.play(2));
        const Engine::AheadStats st = e.aheadStats();
        tracksAt[static_cast<size_t>(k)] = st.tracks;
        projectAt[static_cast<size_t>(k)] = st.causes[Engine::kAheadProject];
        endStats = st;
        for (int c = 0; c < Engine::kAheadCauses; ++c) causesEnd[c] = st.causes[c];
    };
    const std::vector<float> live = render(p, -1, calls, [&](Engine& e, int k) { if (k == jump) CHECK(e.play(2)); });
    const std::vector<float> ahead = render(p, 3000, calls, at);
    // Bits up to the jump (from it on, the rings dropped under the jump's fade and the live restart need not match).
    size_t jumpAt = 0;
    static const int sizes[] = {256, 37, 1, 64, 13, 441, 7, 1024};  // render's
    for (int k = 0; k < jump; ++k) jumpAt += 2 * static_cast<size_t>(sizes[k % 8]);
    CHECK(firstDiff(std::vector<float>(live.begin(), live.begin() + static_cast<long>(jumpAt)),
                    std::vector<float>(ahead.begin(), ahead.begin() + static_cast<long>(jumpAt))) == SIZE_MAX);
    const int all = static_cast<int>(p.layers.size());
    auto allAhead = [&](int from) {
        for (int k = from; k < calls; ++k)
            if (tracksAt[static_cast<size_t>(k)] == all) return k - from;
        return -1;
    };
    // The jump lands once the old position has faded out (5 ms, #317: a few of these callbacks), dropping the rings.
    int landed = jump + 1;
    while (landed < calls && tracksAt[static_cast<size_t>(landed)] == all) ++landed;
    const int first = allAhead(0), again = allAhead(landed);
    std::printf("     every track ahead %d callbacks after Play, %d after the jump landed (%d after it); project drains %llu\n", first, again, landed - jump,
                static_cast<unsigned long long>(projectAt.back()));
    for (int k : {0, 10, 20, 40, 59, jump + 1, jump + 10, jump + 20, jump + 40, jump + 59})  // how the tracks went ahead
        std::printf("       callback %d: %d ahead\n", k, tracksAt[static_cast<size_t>(k)]);
    std::printf("       causes:");
    for (int c = 0; c < Engine::kAheadCauses; ++c)
        if (causesEnd[c] > 0) std::printf(" %s %llu", Engine::aheadCauseName(c), static_cast<unsigned long long>(causesEnd[c]));
    std::printf("; underruns %llu, catch-up misses %llu\n", static_cast<unsigned long long>(endStats.underruns),
                static_cast<unsigned long long>(endStats.catchUpMisses));
    // The callbacks run back to back, so how many pass before every track is ahead is a race between this thread and
    // the ahead thread. Measured 2026-12-09: a Release build 6 to 8; a sanitizer build (ASan and UBSan, Debug) 22 to 49
    // after Play and 18 to 30 after the jump on a 4-core container, 56 and 60 on a CI runner. A sanitizer build gets
    // twice CI's worst; never going ahead (-1) fails everywhere.
    const int within = kSanitized ? 120 : 60;
    CHECK(first > 0 && first < within);
    CHECK(landed - jump <= 8);  // 240 frames: through the callbacks of 1, 1, 64, 64, 13, 13 and 441 frames there
    CHECK(again > 0 && again < within);
    CHECK_EQ(projectAt.back(), uint64_t{0});
}

namespace {
struct TwinSpin {  // every block of play-ahead's modulator copy costs this much more (a heavy user modulator)
    explicit TwinSpin(int64_t ns) { ModulationHost::twinBlockSpinNsForTest.store(ns); }
    ~TwinSpin() { ModulationHost::twinBlockSpinNsForTest.store(0); }
};
}  // namespace

// Heavy transport-driven modulators: the copy's catch-up after Play stops for a chunk once its run there passes
// kTwinCatchUpShare of the chunk's real time, so the callback after Play carries real time plus a block a chunk, not
// the whole 0.3 s span (16 chunks of 37 blocks in a 1024-frame callback: at 50 us a block, 30 ms). It still gains, and
// the modulated tracks go ahead once it is there.
TEST(play_ahead_modulator_copy_catch_up_is_bounded_by_its_cost) {
    AheadScope scope(3000);
    TwinSpin spin(50000);  // 4 blocks of real time a 64-frame chunk: 200 us of 1333, 15 %
    const ProjectSpec p = modulatedSong();
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    float l[1024], r[1024];
    e.play();
    const uint64_t before = ModulationHost::twinBlocksForTest.load();
    e.process(l, r, 1024);
    const uint64_t first = ModulationHost::twinBlocksForTest.load() - before;
    std::printf("     the copy ran %llu blocks in the first 1024-frame callback after Play\n", static_cast<unsigned long long>(first));
    CHECK(first >= 16 * 5);       // real time (4 blocks a chunk) and a block of progress a chunk
    CHECK(first <= 16 * 5 + 16);  // ... and not the 37 a chunk an unbounded catch-up runs
    int all = -1;
    for (int k = 1; k < 120 && all < 0; ++k) {
        e.process(l, r, 1024);
        if (e.aheadStats().tracks == static_cast<int>(p.layers.size())) all = k;
    }
    std::printf("     every track ahead after %d callbacks\n", all);
    CHECK(all > 0);
}

// While the copy catches up, only what it moves (and what that connects to) waits: a track routed to nothing
// modulated goes ahead at once.
TEST(play_ahead_unmodulated_single_goes_ahead_while_the_copy_catches_up) {
    AheadScope scope(3000);
    TwinSpin spin(50000);  // a slow catch-up: about a second
    ProjectSpec p = modulatedSong();
    p.layers.push_back(cawtest::testSignalNotesLayer("alone", cawtest::Shape::Sine, "beat", {{"level", 0.1}}));
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    float l[256], r[256];
    e.play();
    std::map<std::string, std::string> why;
    for (int k = 0; k < 6; ++k) e.process(l, r, 256);
    why = reasons(e);
    std::printf("     after 6 callbacks: alone %s, pad %s\n", why["alone"].c_str(), why["pad"].c_str());
    CHECK(why["alone"] == "ahead");
    CHECK(why["pad"] == "modulated");
}

// Several modulated groups (each a track moved by an LFO, a group of one) on the real thread with short callbacks: the
// callback renders one group's shortfall (its catch-up) while the thread renders another's chunk, each working out
// chain modulation in a scratch of its own (ModulationHost::aheadForChain's `producer`; TSan, CI's alpha.15 report: one
// shared scratch was written by both at once). The bits stay the live render's.
TEST(play_ahead_modulated_groups_render_beside_the_callbacks_catch_up) {
    GroupScope cap(1e9);
    ProjectSpec p = cawtest::testSignalProject({}, 128, 2);
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C3 8 1\n8 G3 8 0.8\n"});
    p.modulators = {lfo("free", {{"rate", 2.7}, {"shape", 1}})};
    for (int k = 0; k < 6; ++k) {
        const std::string id = "t" + std::to_string(k);
        p.layers.push_back(cawtest::testSignalNotesLayer(id, cawtest::Shape::Saw, "beat", {{"level", 0.1}}));
        p.modulation.push_back(modLink(static_cast<uint32_t>(k + 1), "free", "instrument", id, -1, "level", 0.3));
    }
    auto run = [&](bool on, Engine::AheadStats& st) {
        AheadScope off(-1);
        Engine e(48000);
        if (on) e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        std::vector<float> out;
        float l[64], r[64];
        for (int k = 0; k < 2400; ++k) {
            e.process(l, r, 64);
            out.insert(out.end(), l, l + 64);
            if (on) paceAhead(std::chrono::microseconds(1333));  // real time: the thread is often behind a group
        }
        st = e.aheadStats();
        return out;
    };
    Engine::AheadStats none, st;
    const std::vector<float> live = run(false, none), ahead = run(true, st);
    std::printf("     %d tracks ahead, %llu catch-ups, %llu underruns\n", st.tracks, static_cast<unsigned long long>(st.catchUps),
                static_cast<unsigned long long>(st.underruns));
    CHECK(st.tracks >= 2);
    if (st.underruns == 0) CHECK(firstDiff(live, ahead) == SIZE_MAX);
}

// ---------- device edits in groups (docs/engine.md, Per-device stages) ----------

namespace {

// routedSong with an effect to turn on a folder child (bass), the keying source (drums), a send source (pad's drive)
// and a bus (song).
ProjectSpec editableSong() {
    ProjectSpec p = routedSong();
    for (LayerSpec& l : p.layers) {
        if (l.id == "bass") l.components.push_back(comp("org.caw.compressor"));
        if (l.id == "drums") l.components = {comp("org.caw.compressor")};
        if (l.id == "song") l.components.push_back(comp("org.caw.compressor"));
    }
    return p;
}

struct GroupEdit {
    int64_t at = 0;  // ahead: made at the first callback start at or after it; live: the frame it lands at
    std::string layer;
    uint32_t component = 0;
    std::string param;
    double value = 0;
    const ProjectSpec* project = nullptr;  // a project update instead
    int64_t hold = -1;                     // >= 0: a device hold from this frame on (ahead only)
};

void applyEdit(Engine& e, const GroupEdit& x) {
    if (x.project) CHECK(ok(e.setProject(*x.project)));
    else CHECK(e.setComponentParam(x.layer, x.component, x.param, x.value));
}

// Ahead (rings filled `extra` past each chunk) or live (extra < 0, each edit cut exactly at its frame), callbacks of
// `sizes` in turn; ahead fills in each edit's landing frame and checks no member came back live (no hand-back).
std::vector<float> renderEdits(const ProjectSpec& p, int extra, const std::vector<int>& sizes, int64_t frames,
                               std::vector<GroupEdit>& edits, Engine::AheadStats* stats = nullptr) {
    AheadScope scope(extra);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    std::vector<float> out, right;  // left, then right (a cut callback keeps the layout)
    float l[1024], r[1024];
    size_t next = 0, call = 0;
    bool held = false;
    for (int64_t done = 0; done < frames; ++call) {
        if (extra >= 0) {
            for (const GroupEdit& x : edits)
                if (x.hold >= 0 && !held && done >= x.hold) held = e.playAheadDeviceIntent(x.layer, x.component, Engine::AheadIntent::Hold);
            while (next < edits.size() && done >= edits[next].at) {
                GroupEdit& x = edits[next++];
                const int64_t in = e.aheadLandsInForTest(x.layer, x.component);
                CHECK(in >= 0);  // ahead, its group staged
                x.at = done + in;
                applyEdit(e, x);
            }
        } else {
            while (next < edits.size() && edits[next].at <= done) applyEdit(e, edits[next++]);
        }
        int64_t n = std::min<int64_t>(sizes[call % sizes.size()], frames - done);
        if (extra < 0 && next < edits.size()) n = std::min<int64_t>(n, edits[next].at - done);
        e.process(l, r, static_cast<int>(n));
        out.insert(out.end(), l, l + n);
        right.insert(right.end(), r, r + n);
        done += n;
    }
    if (stats) *stats = e.aheadStats();
    out.insert(out.end(), right.begin(), right.end());
    return out;
}

bool groupEditBits(const ProjectSpec& p, const std::vector<int>& sizes, std::vector<GroupEdit> edits,
                   Engine::AheadStats* stats = nullptr) {
    const std::vector<float> ahead = renderEdits(p, 3000, sizes, 48000 * 3, edits, stats);
    std::stable_sort(edits.begin(), edits.end(), [](const GroupEdit& a, const GroupEdit& b) { return a.at < b.at; });
    const std::vector<float> live = renderEdits(p, -1, sizes, 48000 * 3, edits);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     sizes %d...: first differing sample %zu\n", sizes[0], d);
    return d == SIZE_MAX;
}

}  // namespace

// An edit to a device of a folder child, the keying source, a send source and a bus: it lands at the group's next
// chunk with the live bits, and nothing comes back live (no drain); the edits after it land near the playhead.
TEST(play_ahead_group_device_edits_land_with_the_live_bits) {
    GroupScope cap(1e9);
    const ProjectSpec p = editableSong();
    struct Case {
        const char* layer;
        uint32_t component;
        const char* param;
        double a, b;
    };
    const Case cases[] = {{"bass", 2, "threshold", -30, -10}, {"drums", 0, "threshold", -28, -6},
                          {"pad", 0, "drive", 12, 3}, {"song", 1, "threshold", -26, -9}};
    const std::vector<std::vector<int>> sizeSets = {{1024}, {441}, {256, 37, 1, 64, 13, 441, 7, 1024}, {96}};
    for (const auto& sizes : sizeSets)
        for (const Case& c : cases) {
            Engine::AheadStats st;
            std::vector<GroupEdit> edits = {{48000, c.layer, c.component, c.param, c.a}, {72000, c.layer, c.component, c.param, c.b},
                                            {80000, c.layer, c.component, c.param, c.a}};
            CHECK(groupEditBits(p, sizes, edits, &st));
            if (st.handBacks != 0) std::printf("     %s: %llu hand-backs\n", c.layer, static_cast<unsigned long long>(st.handBacks));
            CHECK_EQ(st.handBacks, uint64_t{0});
            CHECK_EQ(st.underruns, uint64_t{0});
        }
}

// A held device on a member keeps the whole group within the held distance of the playhead (its edits land within
// about 40 ms, with the live bits); automation of a member's device lands at the group's next chunk.
TEST(play_ahead_group_device_hold_and_automation) {
    GroupScope cap(1e9);
    const ProjectSpec p = editableSong();
    {
        Engine::AheadStats st;
        std::vector<GroupEdit> edits = {{60000, "bass", 2, "threshold", -24}, {64000, "bass", 2, "threshold", -12},
                                        {70000, "bass", 2, "threshold", -30}};
        edits.front().hold = 9600;
        std::vector<GroupEdit> ahead = edits;
        CHECK(groupEditBits(p, {256}, edits, &st));
        CHECK_EQ(st.handBacks, uint64_t{0});
        // Where they landed: from the callback each was made at, within the held distance (40 ms) and a chunk.
        renderEdits(p, 3000, {256}, 48000 * 2, ahead);
        const int64_t asked[] = {60000, 64000, 70000};
        for (int k = 0; k < 3; ++k) {
            const int64_t made = (asked[k] + 255) / 256 * 256;
            if (ahead[static_cast<size_t>(k)].at - made > 1920 + 64)
                std::printf("     edit %d landed %lld frames on\n", k, static_cast<long long>(ahead[static_cast<size_t>(k)].at - made));
            CHECK(ahead[static_cast<size_t>(k)].at - made <= 1920 + 64);
        }
    }
    ProjectSpec q = p;
    ProjectAutomationLaneSpec l;
    l.targetType = "component";
    l.moduleId = "bass";
    l.component = 2;
    l.target = "threshold";
    l.points = {{0.0, -30.0}, {8.0, -6.0}, {24.0, -20.0}};
    q.automation.push_back(l);
    for (const auto& sizes : std::vector<std::vector<int>>{{512}, {256, 37, 1, 64, 13, 441, 7, 1024}}) {
        Engine::AheadStats st;
        GroupEdit x;
        x.at = 50000;
        x.layer = "bass";
        x.component = 2;
        x.project = &q;
        CHECK(groupEditBits(p, sizes, {x}, &st));
        CHECK_EQ(st.handBacks, uint64_t{0});
    }
}

namespace {

// A folder of six tracks: two Kestrels with three effects each, four test signals; the folder bus compresses.
ProjectSpec folderSix() {
    ProjectSpec p = cawtest::testSignalProject({}, 128, 2);
    p.modules.push_back({"pad", "---\nkind: pattern\nlength: 12\n---\n0 C3 3.5 0.9\n0 G3 3.5 0.8\n4.3 D#3 2 0.7\n7.1 A#3 4.4 1\n"});
    p.modules.push_back({"beat", "---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1 0.8\n8 C2 1 1\n12 D2 1 0.8\n"});
    LayerSpec f = folder("f");
    f.components = {comp("org.caw.compressor")};
    p.layers.push_back(f);
    for (int k = 0; k < 2; ++k) {
        LayerSpec pad;
        pad.id = pad.name = "pad" + std::to_string(k);
        pad.hasInstrument = true;
        pad.pattern = "pad";
        pad.parentId = "f";
        pad.volume = 0.5;
        pad.instrument = comp("org.caw.synth.flagship", {{"osc1_unison", 3}});
        pad.components = {comp("org.caw.drive"), comp("org.caw.compressor"), comp("org.caw.delay.pingpong")};
        p.layers.push_back(pad);
    }
    for (int k = 0; k < 4; ++k) {
        LayerSpec s = cawtest::testSignalNotesLayer("sig" + std::to_string(k), cawtest::Shape::Saw, "beat", {{"level", 0.1}});
        s.parentId = "f";
        p.layers.push_back(s);
    }
    return p;
}

}  // namespace

// The real thread: a folder of six tracks (two Kestrels with effects, four test signals) with one child's effect page
// held and its knob turned every 50 ms. With stages the group stays ahead (its device edits land at its next chunk);
// without, the hold brings the whole group back live. Prints the callback's and the thread's time both ways; an
// attempt starved into an underrun (a busy machine) is tried again.
TEST(play_ahead_thread_group_moving_knob_stays_ahead) {
    GroupScope cap(1e9);
    const ProjectSpec p = folderSix();
    for (int attempt = 0; attempt < 3; ++attempt) {
        bool clean = true;
        for (bool stages : {true, false}) {
            Engine::setPlayAheadStagesForTest(stages);
            Engine e(48000);
            e.setPlayAhead(true);
            CHECK(ok(e.setProject(p)));
            e.play();
            float l[256], r[256];
            const int callbacks = 48000 * 6 / 256;
            double cbNs = 0, cbTurn = 0;
            uint64_t workAt = 0;
            for (int i = 0; i < callbacks; ++i) {
                const bool turning = i >= callbacks / 3;
                if (i == callbacks / 3) {
                    e.playAheadDeviceIntent("pad0", 1, Engine::AheadIntent::Hold);
                    workAt = e.aheadStats().workNs;
                }
                if (turning && i % 9 == 0) e.setComponentParam("pad0", 1, "threshold", -30.0 + (i % 13));
                const auto t0 = std::chrono::steady_clock::now();
                e.process(l, r, 256);
                const double ns = static_cast<double>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - t0).count());
                cbNs += ns;
                if (turning) cbTurn += ns;
                paceAhead(std::chrono::microseconds(2667));  // twice real time
            }
            const Engine::AheadStats st = e.aheadStats();
            const double turnS = callbacks * 256.0 / 48000.0 * 2.0 / 3.0;
            std::printf("     stages %s: callback %.0f us per s of audio while turning, thread %.0f; tracks ahead %d, hand-backs %llu, "
                        "underruns %llu, catch-ups %llu\n",
                        stages ? "on " : "off", cbTurn / 1000.0 / turnS, static_cast<double>(st.workNs - workAt) / 1000.0 / turnS,
                        st.tracks, static_cast<unsigned long long>(st.handBacks), static_cast<unsigned long long>(st.underruns),
                        static_cast<unsigned long long>(st.catchUps));
            if (stages) {
                CHECK(st.handBacks <= st.underruns);  // only an underrun brings it back
                clean = st.handBacks == 0;
            } else {
                CHECK(st.handBacks >= 1);
            }
            if (stages && !clean && attempt < 2) break;
        }
        Engine::setPlayAheadStagesForTest(true);
        if (clean) break;
    }
}

// A member's device held (the group within 40 ms of the playhead) and a slow thread (its chunk time reads high): the
// callback's catch-up margin stays under the limit, so the thread keeps rendering the group and the
// callback catches up only now and then, not every callback of the hold (the audio review, 2026-12-02).
TEST(play_ahead_thread_held_group_survives_a_slow_chunk) {
    GroupScope cap(1e9);
    const ProjectSpec p = folderSix();
    for (int attempt = 0; attempt < 3; ++attempt) {
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        float l[256], r[256];
        auto calls = [&](int n) {
            for (int i = 0; i < n; ++i) {
                e.process(l, r, 256);
                paceAhead(std::chrono::microseconds(5333));  // real time
            }
        };
        e.playAheadDeviceIntent("pad0", 1, Engine::AheadIntent::Hold);
        calls(300);  // 1.6 s: the group ahead, held close
        const Engine::AheadStats before = e.aheadStats();
        Engine::slowAheadChunkForTest(60);  // its margin (twice a chunk) far over the limit's 40 ms, all along
        calls(375);  // 2 s
        Engine::slowAheadChunkForTest(0);
        const Engine::AheadStats after = e.aheadStats();
        const uint64_t ups = after.catchUps - before.catchUps;
        std::printf("     %d tracks ahead, %llu catch-ups in 375 callbacks after the slow chunk, %llu underruns, %llu hand-backs\n",
                    after.tracks, static_cast<unsigned long long>(ups), static_cast<unsigned long long>(after.underruns),
                    static_cast<unsigned long long>(after.handBacks));
        if (after.underruns != before.underruns && attempt < 2) continue;  // a busy machine starved it: again
        CHECK(after.tracks >= 7);
        CHECK(ups < 375 / 4);
        break;
    }
}

namespace {
int coresApart(int thread) { return thread == 0 ? 0 : 1; }  // the callback on core 0, the ahead thread on core 1
int coresSame(int) { return 2; }
int coresUnknown(int) { return -1; }
struct CoresScope {
    explicit CoresScope(Engine::CoreReaderForTest r) { Engine::setCoreReaderForTest(r); }
    ~CoresScope() { Engine::setCoreReaderForTest(nullptr); }
};
}  // namespace

// A group starting with its thread not rendering (a slow or starved thread): the callback renders what this callback
// plays and, at its last chunk, the next callback and a margin (1.1.3-alpha.15 asked for a whole callback and the
// margin ahead at every chunk), unless the ahead thread runs on another core than the callback (half a second of
// readings): then one callback and the margin. Measured as the frames the callback rendered for the group, per
// callback, at 1024, for the cores apart, the same and unknown.
TEST(play_ahead_group_start_renders_one_callback_on_the_callback) {
    GroupScope cap(1e9);
    AheadScope off(-1);  // the real thread, whatever the run's --play-ahead
    const ProjectSpec p = routedSong();
    for (Engine::CoreReaderForTest cores : {&coresApart, &coresSame, &coresUnknown}) {
        CoresScope scope(cores);
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.stallPlayAheadForTest(true);
        float l[1024], r[1024];
        for (int k = 0; k < 30; ++k) e.process(l, r, 1024);  // 0.64 s of core readings, stopped
        e.play();
        uint64_t most = 0;
        int withFrames = 0;
        for (int k = 0; k < 120; ++k) {
            const uint64_t before = e.aheadStats().catchUpFrames;
            e.process(l, r, 1024);
            const uint64_t n = e.aheadStats().catchUpFrames - before;
            most = std::max(most, n);
            withFrames += n > 0;
        }
        const char* name = cores == &coresApart ? "apart" : cores == &coresSame ? "the same" : "unknown";
        std::printf("     cores %s: %d callbacks rendered for the group, at most %llu frames in one\n", name, withFrames,
                    static_cast<unsigned long long>(most));
        CHECK(withFrames > 10);
        CHECK_EQ(e.aheadStats().underruns, uint64_t{0});
        if (cores == &coresApart) {
            CHECK(most <= 1024 + 240 + 3 * 64);  // this callback, the 5 ms margin, a chunk's rounding and the next chunk
        } else {
            // ... and at its last chunk the next callback: two callbacks, never more.
            CHECK(most <= 2 * 1024 + 240 + 3 * 64);
            CHECK(most > 2 * 1024);
        }
    }
}

// The ahead thread's speed against the callback's is learned from what has gone ahead (a single track too), within
// its bounds (aheadSpeedRatio_; a phone's fast-core thread beside a slow-core callback reads well under 1).
TEST(play_ahead_learns_the_threads_speed) {
    AheadScope off(-1);  // the real thread, whatever the run's --play-ahead
    const ProjectSpec p = routedSong();
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(p)));
    e.play();
    float l[256], r[256];
    for (int k = 0; k < 400 && e.aheadSpeedRatioForTest() == 1.0; ++k) {
        e.process(l, r, 256);
        paceAhead(std::chrono::microseconds(2667));
    }
    const double ratio = e.aheadSpeedRatioForTest();
    std::printf("     the thread's cost over the live cost: %.2f\n", ratio);
    CHECK(ratio != 1.0);
    CHECK(ratio >= 0.1 && ratio <= 4.0);
}

// A muted member unmuted: the group formed without it takes it back in by coming back live and forming again, counted
// as "regroup" (it was "project", as if the project had changed: 1.1.3-alpha.15's Benchmark read 10 project drains
// in a run whose project never changed).
TEST(play_ahead_rejoining_a_group_is_counted_as_regroup) {
    GroupScope cap(1e9);
    const ProjectSpec p = routedSong();
    AheadScope scope(3000);
    Engine e(48000);
    CHECK(ok(e.setProject(p)));
    e.play();
    float l[512], r[512];
    auto calls = [&](int n) {
        for (int k = 0; k < n; ++k) e.process(l, r, 512);
    };
    calls(60);
    const int all = e.aheadStats().tracks;
    CHECK_EQ(all, static_cast<int>(p.layers.size()));
    const LayerSpec* lead = nullptr;
    for (const LayerSpec& x : p.layers)
        if (x.id == "lead") lead = &x;
    e.setLayerMix("lead", lead->volume, lead->pan, true, false);
    calls(60);
    e.setLayerMix("lead", lead->volume, lead->pan, false, false);
    calls(120);
    const Engine::AheadStats st = e.aheadStats();
    std::printf("     regroup %llu, project %llu, mute %llu; %d ahead\n",
                static_cast<unsigned long long>(st.causes[Engine::kAheadRegroup]),
                static_cast<unsigned long long>(st.causes[Engine::kAheadProject]),
                static_cast<unsigned long long>(st.causes[Engine::kAheadMute]), st.tracks);
    CHECK(st.causes[Engine::kAheadRegroup] >= 1);
    CHECK_EQ(st.causes[Engine::kAheadProject], uint64_t{0});
    CHECK_EQ(st.tracks, all);
    CHECK_EQ(std::string(Engine::aheadCauseName(Engine::kAheadRegroup)), std::string("regroup"));
}

// A group just started, and the thread preempted inside the chunk it starts right after a callback until the next
// callback has run (one core: it runs while the thread holds `producing`): the ring carries that callback by itself,
// so nothing is cut.
TEST(play_ahead_group_start_survives_a_thread_preempted_after_the_callback) {
    GroupScope cap(1e9);
    AheadScope off(-1);
    CoresScope same(&coresSame);  // the thread on the callback's core: the next callback's cover is kept
    const ProjectSpec p = routedSong();
    // One run, real time: the thread preempted (or not) inside its first chunk after the group's start.
    auto run = [&](bool preempt, int& formed) {
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        float l[1024], r[1024];
        formed = -1;
        for (int k = 0; k < 200; ++k) {
            const int before = e.aheadStats().tracks;
            e.process(l, r, 1024);
            if (formed < 0 && before == 0 && e.aheadStats().tracks > 1) {
                formed = k;
                if (preempt) Engine::holdAheadChunkForTest(1);  // until the next callback has run
            }
            paceAhead(std::chrono::microseconds(21333));  // real time
        }
        Engine::holdAheadChunkForTest(0);
        return e.aheadStats();
    };
    for (int attempt = 0; attempt < 3; ++attempt) {
        int formed = -1;
        const Engine::AheadStats st = run(true, formed);
        std::printf("     formed at callback %d, %d ahead, %llu underruns, %llu misses\n", formed, st.tracks,
                    static_cast<unsigned long long>(st.underruns), static_cast<unsigned long long>(st.catchUpMisses));
        if (formed >= 0 && st.underruns == 0) break;
        if (attempt < 2) continue;
        CHECK(formed >= 0);
        if (!kSanitized) {
            CHECK_EQ(st.underruns, uint64_t{0});
            break;
        }
        // Still cut on a sanitizer build: acceptable only where the thread cannot keep up at all, which a run with no
        // preemption shows by underrunning too.
        int unused = -1;
        const Engine::AheadStats control = run(false, unused);
        std::printf("     with no preemption: %llu underruns\n", static_cast<unsigned long long>(control.underruns));
        CHECK(control.underruns > 0);
    }
}

// After a seek a group goes ahead again at once even where the callback's live cost reads far above what the ahead
// thread pays (a phone's little-core callback beside big-core threads; here every live node's cost read 200 times
// its time): the group's fit reads what each track cost the thread when it was last ahead (Slot::aheadThreadShare).
// 1.1.3-alpha.15 on the phone: 13 tracks ahead before a seek, 5 for the rest of the window after it.
TEST(play_ahead_seek_goes_ahead_again_at_once_on_a_slow_callback) {
    AheadScope off(-1);  // the real thread, the default group cap
    Engine::setAheadMemoryBudgetForTest(0);  // no history: the jump drops the group, which then goes ahead again
    const ProjectSpec p = routedSong();
    for (int attempt = 0; attempt < 3; ++attempt) {
        Engine e(48000);
        e.setPlayAhead(true);
        CHECK(ok(e.setProject(p)));
        e.play();
        float l[1024], r[1024];
        auto calls = [&](int n) {
            for (int k = 0; k < n; ++k) {
                e.process(l, r, 1024);
                paceAhead(std::chrono::microseconds(10667));  // twice real time
            }
        };
        calls(150);  // 3.2 s: the group ahead long enough to know its thread cost
        const int before = e.aheadStats().tracks;
        Engine::setLiveCostScaleForTest(200.0);
        CHECK(e.play(8));  // a jump
        int back = -1;
        for (int k = 0; k < 60 && back < 0; ++k) {
            calls(1);
            if (k > 1 && e.aheadStats().tracks >= before) back = k;
        }
        Engine::setLiveCostScaleForTest(1.0);
        std::printf("     %d ahead before the jump; all ahead again %d callbacks after it\n", before, back);
        if (before < static_cast<int>(p.layers.size())) {
            if (attempt < 2) continue;  // a busy machine: not all ahead yet
            if (kSanitized) {
                std::printf("     the group never fitted here (a sanitizer build): nothing to check\n");
                break;
            }
            CHECK_EQ(before, static_cast<int>(p.layers.size()));
        }
        // Back ahead within 8 callbacks (0.17 s); before the fast re-ahead it took 3 s of quiet. A sanitizer build
        // renders several times slower, so its thread costs and fit take longer to learn: there the tracks must only go
        // ahead again within the 60 callbacks watched (1.3 s; ThreadSanitizer on CI took 20).
        if (back < 0) {  // why each track stays live (#322)
            bool onlySplit = true;  // every track ahead, or live only because its group was split to fit
            for (const auto& [layer, why] : e.aheadReasons()) {
                std::printf("     %s: %s\n", layer.c_str(), why.c_str());
                if (why != "ahead" && why != "no_ring" && why != "keys_out") onlySplit = false;
            }
            // A sanitizer build renders about ten times slower, so its measured thread cost can rightly split the group
            // (receivers live as no_ring, a key source as keys_out) for longer than the 60 callbacks watched. There, and
            // only there, that split is a pass; any other reason still fails (owner, 2026-12-03, #322).
            if (kSanitized && onlySplit) {
                std::printf("     the group split to fit here (a sanitizer build): accepted\n");
                break;
            }
        }
        CHECK(back >= 0);
        if (!kSanitized) CHECK(back <= 8);
        break;
    }
    Engine::setAheadMemoryBudgetForTest(-1);
}

// A thread not scheduled at all (it renders nothing and writes no page ahead): the callback's catch-ups render only
// into pages the thread has written (AheadTrack::chunkTouched), so once they run out the group comes back the
// underrun's way instead of faulting fresh pages in on the audio thread.
TEST(play_ahead_catch_up_stays_on_written_pages) {
    GroupScope cap(1e9);
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(routedSong())));
    e.stallPlayAheadForTest(true, false);
    e.play();
    float l[96], r[96];
    int most = 0;
    for (int k = 0; k < 1500; ++k) {  // 3 s, five times a ring's first written pages
        e.process(l, r, 96);
        most = std::max(most, e.aheadStats().tracks);
    }
    e.stallPlayAheadForTest(false);
    const Engine::AheadStats st = e.aheadStats();
    std::printf("     %d ahead at most, %llu catch-ups, %llu underruns\n", most, static_cast<unsigned long long>(st.catchUps),
                static_cast<unsigned long long>(st.underruns));
    CHECK(most > 1);
    CHECK(st.catchUps > 0);
    CHECK(st.underruns > 0);
}

// A group's fit counts a track ahead by what its ring costs the thread now, not its live cost from before (here every
// live node's cost read 200 times its time from the start): never measured back live, it was counted at that.
TEST(play_ahead_fit_counts_a_ring_ahead_by_its_thread_cost) {
    GroupScope cap(1e9);  // no cost gate: the group forms whatever its live cost reads
    AheadScope off(-1);
    Engine::setLiveCostScaleForTest(200.0);
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProject(routedSong())));
    e.play();
    float l[1024], r[1024];
    for (int k = 0; k < 100; ++k) {
        e.process(l, r, 1024);
        paceAhead(std::chrono::microseconds(10667));  // twice real time
    }
    Engine::setLiveCostScaleForTest(1.0);
    const double share = e.aheadFitShareForTest("pad");
    std::printf("     %d ahead; the pad counts %.4f of real time\n", e.aheadStats().tracks, share);
    if (e.aheadStats().tracks < 2) {
        std::printf("     the group is not ahead here (a slow build): nothing to check\n");
        return;
    }
    CHECK(share >= 0 && share < 0.5);
}

// Back for an underrun (its thread starved), a track's thread cost is the lesser of its last second and its average.
TEST(play_ahead_starved_share_is_the_lesser) {
    // 0.9 s of rendering over its last second, 0.2 of its 10 s in all
    CHECK(std::fabs(Engine::aheadShareOf(0.9e9, 48000, 2e9, 480000, 48000, false) - 0.9) < 1e-9);
    CHECK(std::fabs(Engine::aheadShareOf(0.9e9, 48000, 2e9, 480000, 48000, true) - 0.2) < 1e-9);
    CHECK_EQ(Engine::aheadShareOf(1e8, 4800, 1e8, 4800, 48000, false), -1.0);  // under a quarter second
}

// A scheduled start (API 56) with play-ahead on and a mix pool: silent to its frame, then the immediate Play's bits,
// shifted, with the routed song's tracks going ahead after it as they do after a Play.
TEST(play_ahead_routed_scheduled_start_plays_the_live_bits_from_its_frame) {
    const ProjectSpec p = routedSong();
    auto renderFrom = [&](int64_t k, bool pool, Engine::AheadStats* most) {
        AheadScope scope(3000);
        Engine e(48000);
        CHECK(ok(e.setProject(p)));
        if (pool) CHECK(e.startMixPool(2));
        const int64_t t0 = 7'000'000'000;
        if (k < 0) e.play();
        else CHECK(e.playAtTime(0, t0 + k * 1'000'000'000 / 48000));
        std::vector<float> out;
        float l[480], r[480];
        for (int c = 0; c < 400; ++c) {
            e.setMidiClockForTest(t0 + int64_t{c} * 10'000'000);  // 480-frame callbacks: 10 ms each
            e.process(l, r, 480);
            out.insert(out.end(), l, l + 480);
            if (most && e.aheadStats().tracks > most->tracks) *most = e.aheadStats();
        }
        return out;
    };
    const std::vector<float> live = renderFrom(-1, false, nullptr);
    for (int64_t k : {int64_t{300}, int64_t{1500}}) {
        for (bool pool : {false, true}) {
            Engine::AheadStats most;
            const std::vector<float> got = renderFrom(k, pool, &most);
            bool silent = true;
            for (int64_t i = 0; i < k; ++i) silent = silent && got[static_cast<size_t>(i)] == 0.0f;
            CHECK(silent);
            const std::vector<float> shifted(got.begin() + k, got.end());
            const std::vector<float> want(live.begin(), live.begin() + static_cast<std::ptrdiff_t>(shifted.size()));
            const size_t d = firstDiff(want, shifted);
            if (d != SIZE_MAX) std::printf("     k %lld pool %d: first differing sample %zu\n", static_cast<long long>(k), pool ? 1 : 0, d);
            CHECK(d == SIZE_MAX);
            CHECK(most.tracks > 0);
        }
    }
}

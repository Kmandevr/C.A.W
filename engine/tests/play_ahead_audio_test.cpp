// Play-ahead of audio tracks (audio_clips.cpp's player): a track of WAV clips goes ahead with the live bits (fades,
// offsets, loops, reverse, varispeed, WSOLA and Signalsmith voices, a tempo map, loop wraps); one that may play the
// device input stays live (live_input), and monitoring or arming one that is ahead brings it back at once.
#include <algorithm>
#include <chrono>
#include <thread>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

#include "engine.h"
#include "engine_test_harness.h"
#include "json.h"
#include "test.h"
#include "wav.h"

using namespace caw;
using namespace engine_test;

namespace {

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

struct AheadScope {
    int was;
    explicit AheadScope(int extra) : was(Engine::playAheadForTest()) { Engine::setPlayAheadForTest(extra); }
    ~AheadScope() { Engine::setPlayAheadForTest(was); }
};

struct DepthScope {
    explicit DepthScope(double seconds) { Engine::setPlayAheadDepthForTest(seconds); }
    ~DepthScope() { Engine::setPlayAheadDepthForTest(0.0); }
};

// This process's own folder, removed when the tests end: CI runs a shard's three variants side by side, and a file
// another process rewrote under the same name is a changed asset to the AssetStore (a new decode, or a short one
// while half written), heard from the next project update on (#363).
const std::filesystem::path& tempRoot() {
    static const struct Root {
        std::filesystem::path path = std::filesystem::temp_directory_path() /
            ("caw_ahead_audio_" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
        Root() { std::filesystem::create_directories(path); }
        ~Root() { std::error_code ec; std::filesystem::remove_all(path, ec); }
    } root;
    return root.path;
}

// Two seconds of stereo noise, written once (a WAV file, as a take or an imported sample is).
const std::string& noiseWav() {
    static const std::string path = [] {
        const auto& dir = tempRoot();
        const int64_t frames = 96000;
        std::vector<float> x(static_cast<size_t>(frames * 2));
        uint32_t s = 7;
        for (float& v : x) {
            s ^= s << 13;
            s ^= s >> 17;
            s ^= s << 5;
            v = static_cast<float>((s >> 8) / 8388608.0 - 1.0) * 0.3f;
        }
        WavSpec w;
        w.channels = 2;
        w.float32 = true;
        std::string error;
        const std::string p = (dir / "noise.wav").generic_string();
        writeFile(p, encodeWav(w, x.data(), frames), error);
        return p;
    }();
    return path;
}

struct Song {
    std::string input;      // the track's "input" object, or empty
    std::string clips;      // its "audio_clips" (empty: every kind below)
    std::string head;       // more of the project's top level (a tempo map, a loop range)
    int loopBars = 2;
    double gain2 = 0.8;     // clip 2's gain and clip 3's offset (an edit changes them)
    double offset3 = 0.1;
};

// Every kind of clip: direct with an offset, gain and both fades; musical (WSOLA) looped; varispeed reversed;
// Signalsmith at the loop's start (pre-rolled across the wrap) and one following the tempo, reversed and looped;
// a muted one.
std::string allClips(const Song& s) {
    char c2[64], c3[64];
    std::snprintf(c2, sizeof c2, "%.17g", s.gain2);
    std::snprintf(c3, sizeof c3, "%.17g", s.offset3);
    return "{\"id\":\"1\",\"asset\":\"a\",\"start_steps\":0,\"length_steps\":6,\"offset_seconds\":0.05,\"gain\":0.7,"
           "\"fade_in_seconds\":0.01,\"fade_out_seconds\":0.02,\"fade_out_curve\":\"equal_power\"},"
           "{\"id\":\"2\",\"asset\":\"a\",\"start_steps\":3.3,\"length_steps\":6,\"mode\":\"musical\",\"pitch\":2,\"loop\":true,"
           "\"gain\":" + std::string(c2) + "},"
           "{\"id\":\"3\",\"asset\":\"a\",\"start_steps\":7,\"length_steps\":9,\"stretch\":\"varispeed\",\"pitch\":-7,"
           "\"reverse\":true,\"offset_seconds\":" + std::string(c3) + "},"
           "{\"id\":\"4\",\"asset\":\"a\",\"start_steps\":0,\"length_steps\":4,\"stretch\":\"signalsmith\",\"stretch_ratio\":1.3,"
           "\"pitch_cents\":300,\"fade_in_seconds\":0.01},"
           "{\"id\":\"5\",\"asset\":\"a\",\"start_steps\":12,\"length_steps\":16,\"stretch\":\"signalsmith\",\"follows_tempo\":true,"
           "\"pitch\":-2,\"reverse\":true,\"loop\":true,\"loop_start_frames\":1000,\"loop_end_frames\":20000},"
           "{\"id\":\"6\",\"asset\":\"a\",\"start_steps\":20,\"length_steps\":4,\"mute\":true}";
}

std::string projectJson(const Song& s) {
    return "{\"caw_project\":1,\"bpm\":120,\"loop_bars\":" + std::to_string(s.loopBars) + ",\"master\":0.5," + s.head +
           "\"assets\":[{\"id\":\"a\",\"path\":\"" + jsonEscape(noiseWav()) + "\",\"bpm\":100}],"
           "\"layers\":[{\"id\":\"d\",\"name\":\"D\"," + (s.input.empty() ? "" : "\"input\":" + s.input + ",") +
           "\"audio_clips\":[" + (s.clips.empty() ? allClips(s) : s.clips) + "]}]}";
}

std::string reasonOf(Engine& e, const std::string& layer) {
    for (const auto& [id, why] : e.aheadReasons())
        if (id == layer) return why;
    return "";
}

size_t firstDiff(const std::vector<float>& a, const std::vector<float>& b) {
    for (size_t i = 0; i < std::min(a.size(), b.size()); ++i)
        if (std::memcmp(&a[i], &b[i], sizeof(float)) != 0) return i;
    return a.size() == b.size() ? SIZE_MAX : std::min(a.size(), b.size());
}

struct Run {
    std::vector<float> l, r;
    Engine::AheadStats stats;
    std::string reason;  // the track's, a second in
};

// `extra` < 0: live (no play-ahead); else the sync ring, that many frames past each chunk.
Run render(const std::string& json, int extra, int64_t frames, int block, double fromStep = 0) {
    AheadScope scope(extra);
    Run out;
    Engine e(48000);
    if (!ok(e.setProjectJson(json))) {
        cawtest::fail(__FILE__, __LINE__, "setProjectJson failed");
        return out;
    }
    e.play(fromStep);
    std::vector<float> l(static_cast<size_t>(block)), r(static_cast<size_t>(block));
    for (int64_t done = 0; done < frames; done += block) {
        e.process(l.data(), r.data(), block);
        out.l.insert(out.l.end(), l.begin(), l.end());
        out.r.insert(out.r.end(), r.begin(), r.end());
        if (out.reason.empty() && done >= 48000) out.reason = reasonOf(e, "d");
    }
    out.stats = e.aheadStats();
    return out;
}

float peakOf(const std::vector<float>& v) {
    float p = 0;
    for (float x : v) p = std::max(p, std::fabs(x));
    return p;
}

}  // namespace

// An audio track with no input (or one it neither monitors nor may monitor) goes ahead, and its ring has the live
// render's bits: every kind of clip, a loop wrap with Signalsmith voices pre-rolled for the loop's start, with one
// tempo and under a ramped tempo map, at 1024- and 441-frame buffers, the ring 0 or 3000 frames past each chunk.
TEST(play_ahead_audio_track_renders_the_live_bits) {
    const int64_t frames = 48000 * 6;  // through the 4 s loop's wrap
    Song plain, mapped;
    mapped.head = "\"tempo_map\":[{\"beat\":0,\"bpm\":120},{\"beat\":6,\"bpm\":90,\"ramp\":true}],";
    for (const Song* song : {&plain, &mapped}) {
        const std::string json = projectJson(*song);
        for (int block : {1024, 441}) {
            const Run live = render(json, -1, frames, block);
            CHECK(peakOf(live.l) > 0.01f);
            CHECK_EQ(live.stats.tracks, 0);
            for (int extra : {0, 3000}) {
                const Run ahead = render(json, extra, frames, block);
                const size_t d = firstDiff(live.l, ahead.l), dr = firstDiff(live.r, ahead.r);
                if (d != SIZE_MAX || dr != SIZE_MAX || ahead.reason != "ahead")
                    std::printf("     %s, block %d extra %d: reason %s, first differing frame %zu (left) %zu (right)\n",
                                song == &plain ? "one tempo" : "tempo map", block, extra, ahead.reason.c_str(), d, dr);
                CHECK_EQ(ahead.reason, std::string("ahead"));
                CHECK_EQ(ahead.stats.tracks, 1);
                CHECK_EQ(ahead.stats.underruns, uint64_t{0});
                CHECK(d == SIZE_MAX && dr == SIZE_MAX);
            }
        }
    }
}

// A loop range the playhead starts past: the song's end goes back to the range's start, and the range's end wraps from
// then on. The ring runs far enough past the playhead that its producer reaches the range's end while the playhead is
// still before the song's: the Signalsmith voice is pre-rolled for that wrap by the track's own clock (the live chunk's
// wrap, the song's end, would be the wrong one), so the ring has the live bits.
TEST(play_ahead_audio_track_loop_range_wraps_with_the_live_bits) {
    DepthScope depth(1.0);  // a ring of 48,000 frames
    Song s;
    s.loopBars = 1;  // 16 steps of 6,000 frames
    s.head = "\"loop_range\":true,\"loop_start_steps\":4,\"loop_end_steps\":8,";
    s.clips = "{\"id\":\"h\",\"asset\":\"a\",\"start_steps\":0,\"length_steps\":16,\"stretch\":\"signalsmith\",\"stretch_ratio\":1.2,"
              "\"loop\":true}";
    const std::string json = projectJson(s);
    const int64_t frames = 48000 * 3;
    const Run live = render(json, -1, frames, 1024, 10);
    CHECK(peakOf(live.l) > 0.01f);
    const Run ahead = render(json, 26000, frames, 1024, 10);
    const size_t d = firstDiff(live.l, ahead.l), dr = firstDiff(live.r, ahead.r);
    if (d != SIZE_MAX || dr != SIZE_MAX) std::printf("     first differing frame %zu (left) %zu (right)\n", d, dr);
    CHECK_EQ(ahead.stats.tracks, 1);
    CHECK_EQ(ahead.stats.underruns, uint64_t{0});
    CHECK(d == SIZE_MAX && dr == SIZE_MAX);
}

// The ahead thread for real: callbacks paced near real time, the audio track goes ahead after its quiet time and
// lead, and with no underrun the render is the live one's.
TEST(play_ahead_thread_audio_track_renders_the_live_bits) {
    const std::string json = projectJson(Song{});
    const int block = 1024, calls = 48000 * 7 / block;
    const Run live = render(json, -1, static_cast<int64_t>(calls) * block, block);
    AheadScope off(-1);
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProjectJson(json)));
    e.play();
    std::vector<float> out, l(block), r(block);
    int aheadSeen = 0;
    for (int i = 0; i < calls; ++i) {
        e.process(l.data(), r.data(), block);
        out.insert(out.end(), l.begin(), l.end());
        aheadSeen = std::max(aheadSeen, e.aheadStats().tracks);
        paceAhead(std::chrono::milliseconds(4));
    }
    const Engine::AheadStats st = e.aheadStats();
    CHECK_EQ(aheadSeen, 1);
    CHECK(st.workFrames > 0);
    if (st.underruns == 0) CHECK(firstDiff(live.l, out) == SIZE_MAX);
    else std::printf("     %llu underruns on this machine: bits not compared\n", static_cast<unsigned long long>(st.underruns));
}

// Only a track that may play the device input stays live: monitoring on, or auto and armed (a recording may start at
// any moment). An input it does not monitor, or auto and not armed, or armed with monitoring off, goes ahead.
TEST(play_ahead_audio_track_stays_live_only_while_it_may_hear_its_input) {
    const std::map<std::string, std::string> want = {
        {"", "ahead"},
        {"{\"channel\":0,\"channels\":2,\"monitor\":\"off\"}", "ahead"},
        {"{\"channel\":0,\"channels\":2,\"monitor\":\"auto\"}", "ahead"},
        {"{\"channel\":0,\"channels\":2,\"monitor\":\"off\",\"armed\":true}", "ahead"},
        {"{\"channel\":0,\"channels\":2,\"monitor\":\"auto\",\"armed\":true}", "live_input"},
        {"{\"channel\":0,\"channels\":2,\"monitor\":\"on\"}", "live_input"},
    };
    for (const auto& [input, reason] : want) {
        Song s;
        s.input = input;
        const Run run = render(projectJson(s), 3000, 48000 * 2, 1000);
        if (run.reason != reason) std::printf("     input %s: %s\n", input.c_str(), run.reason.c_str());
        CHECK_EQ(run.reason, reason);
        CHECK_EQ(run.stats.tracks, reason == "ahead" ? 1 : 0);
    }
}

// Monitoring switched on (a project update) for an audio track that is ahead: it comes back the fast way and the input
// is heard within a callback or two, not after the ring's 250 ms; monitoring off again, it goes ahead again. Arming
// it with auto monitoring brings it back too (cause: project).
TEST(play_ahead_monitoring_an_ahead_audio_track_brings_it_back_at_once) {
    AheadScope scope(12000);
    Song s;
    s.clips = "{\"id\":\"1\",\"asset\":\"a\",\"start_steps\":28,\"length_steps\":4}";  // silent until 3.5 s
    s.input = "{\"channel\":0,\"channels\":2,\"monitor\":\"auto\"}";
    for (const std::string& heard : {std::string("{\"channel\":0,\"channels\":2,\"monitor\":\"on\"}"),
                                     std::string("{\"channel\":0,\"channels\":2,\"monitor\":\"auto\",\"armed\":true}")}) {
        Engine e(48000);
        CHECK(ok(e.setProjectJson(projectJson(s))));
        e.play();
        std::vector<float> in(1000 * 2, 0.25f), l(1000), r(1000);
        auto callback = [&] {
            e.liveAudio().beginCallback(in.data(), 2, 1000);
            e.process(l.data(), r.data(), 1000);
            e.liveAudio().afterCallback(l.data(), r.data(), 1000);
        };
        for (int i = 0; i < 20; ++i) callback();
        CHECK_EQ(e.aheadStats().tracks, 1);
        CHECK(peakOf(l) == 0.0f);
        Song on = s;
        on.input = heard;
        CHECK(ok(e.setProjectJson(projectJson(on))));
        const bool armed = heard.find("armed") != std::string::npos;
        if (armed) {  // auto monitoring hears an armed track's input once a recording starts
            const auto dir = tempRoot() / "takes";
            std::filesystem::create_directories(dir);
            e.liveAudio().setDeviceChannels(2);
            CHECK(ok(e.liveAudio().startRecording("{\"dir\":\"" + jsonEscape(dir.generic_string()) +
                                                  "\",\"bpm\":120,\"tracks\":[{\"layer\":\"d\",\"channel\":0,\"channels\":2}]}")));
        }
        int at = -1;
        for (int i = 0; i < 20 && at < 0; ++i) {
            callback();
            if (std::fabs(l.back()) > 0.01f) at = i + 1;
        }
        if (armed) e.liveAudio().stopRecording();
        std::printf("     %s: the input heard %d callbacks after the update\n", armed ? "armed" : "monitoring on", at);
        CHECK(at > 0 && at <= 2);
        CHECK_EQ(e.aheadStats().tracks, 0);
        CHECK_EQ(reasonOf(e, "d"), std::string("live_input"));
        CHECK(e.aheadStats().causes[Engine::kAheadProject] >= 1);
        CHECK_EQ(e.aheadStats().underruns, uint64_t{0});
        // Monitoring off again: ahead again.
        CHECK(ok(e.setProjectJson(projectJson(s))));
        for (int i = 0; i < 10; ++i) callback();
        CHECK_EQ(e.aheadStats().tracks, 1);
        CHECK_EQ(reasonOf(e, "d"), std::string("ahead"));
    }
}

// A clip edit (a gain, an offset: the track's host data, a project update) for an audio track that is ahead lands at
// the ring's end, as a parked edit does: the render equals a live one with the edit made there (3000 frames after the
// callback it was made in), and differs from one with the edit at once.
TEST(play_ahead_audio_clip_edit_lands_at_the_rings_end) {
    Song edited;
    edited.gain2 = 0.3;
    edited.offset3 = 0.4;
    auto renderWith = [&](int extra, int at) {
        AheadScope scope(extra);
        Engine e(48000);
        CHECK(ok(e.setProjectJson(projectJson(Song{}))));
        e.play();
        std::vector<float> out, l(1000), r(1000);
        for (int i = 0; i < 120; ++i) {
            if (i == at) {
                if (extra >= 0) CHECK_EQ(e.aheadStats().tracks, 1);
                CHECK(ok(e.setProjectJson(projectJson(edited))));
            }
            e.process(l.data(), r.data(), 1000);
            out.insert(out.end(), l.begin(), l.end());
        }
        return out;
    };
    const std::vector<float> ahead = renderWith(3000, 40), live = renderWith(-1, 43), early = renderWith(-1, 40);
    const size_t d = firstDiff(live, ahead);
    if (d != SIZE_MAX) std::printf("     first differing frame %zu\n", d);
    CHECK(d == SIZE_MAX);
    CHECK(firstDiff(early, ahead) != SIZE_MAX);  // the edit made a difference
}

// A Signalsmith clip following a ramped tempo map starts by the map at its own first frame, not at the first frame of
// the block it starts in (its stretcher was seeked at the tempo there): live renders at 1024, 441 and 64 frames have
// the same bits, so play-ahead's chunks, which fall elsewhere, can have them too. A WSOLA and a varispeed clip
// following the ramp, starting inside blocks too, have the same bits at every buffer.
TEST(audio_track_following_a_tempo_map_renders_the_same_at_any_buffer) {
    Song s;
    s.head = "\"tempo_map\":[{\"beat\":0,\"bpm\":120},{\"beat\":6,\"bpm\":90,\"ramp\":true}],";
    s.clips = "{\"id\":\"5\",\"asset\":\"a\",\"start_steps\":12,\"length_steps\":16,\"stretch\":\"signalsmith\",\"follows_tempo\":true},"
              "{\"id\":\"7\",\"asset\":\"a\",\"start_steps\":13.3,\"length_steps\":12,\"stretch\":\"wsola\",\"follows_tempo\":true,\"gain\":0.5},"
              "{\"id\":\"8\",\"asset\":\"a\",\"start_steps\":14.6,\"length_steps\":12,\"stretch\":\"varispeed\",\"follows_tempo\":true,"
              "\"gain\":0.5}";
    const std::string json = projectJson(s);
    const Run a = render(json, -1, 48000 * 3, 1024), b = render(json, -1, 48000 * 3, 441), c = render(json, -1, 48000 * 3, 64);
    CHECK(peakOf(a.l) > 0.01f);
    const size_t n = static_cast<size_t>(48000 * 3);  // the renders' common length
    CHECK(a.l.size() >= n && b.l.size() >= n && c.l.size() >= n);
    if (a.l.size() < n || b.l.size() < n || c.l.size() < n) return;
    const std::vector<float> x(a.l.begin(), a.l.begin() + n), y(b.l.begin(), b.l.begin() + n), z(c.l.begin(), c.l.begin() + n);
    if (firstDiff(x, y) != SIZE_MAX || firstDiff(x, z) != SIZE_MAX)
        std::printf("     1024 against 441: frame %zu; against 64: frame %zu\n", firstDiff(x, y), firstDiff(x, z));
    CHECK(firstDiff(x, y) == SIZE_MAX);
    CHECK(firstDiff(x, z) == SIZE_MAX);
}

// More overlapping Signalsmith clips than a track's eight voices: the ninth and tenth start on WSOLA and take a
// stretcher at the start of the first block after one frees (ClipReader::upgrade), so where blocks fall moves that
// crossfade: a known limit (docs/engine.md), as a live render at another buffer has too. Ahead and live are compared
// at 1024 and 441 frames: the bits agree until the first clip ends (where an upgrade may start), and after it every
// 4,800 frames above -60 dBFS keep their loudness within 0.5 dB (the last clip's tail, below that, may differ more).
TEST(play_ahead_audio_track_with_more_signalsmith_clips_than_voices) {
    Song s;
    s.clips.clear();
    for (int k = 0; k < 10; ++k) {
        char c[256];
        std::snprintf(c, sizeof c,
                      "%s{\"id\":\"h%d\",\"asset\":\"a\",\"start_steps\":%.17g,\"length_steps\":%.17g,"
                      "\"stretch\":\"signalsmith\",\"stretch_ratio\":%.17g,\"gain\":0.3}",
                      k ? "," : "", k, 0.5 * k, 7.0 + 1.3 * k, 1.1 + 0.03 * k);
        s.clips += c;
    }
    const std::string json = projectJson(s);
    const int64_t frames = 48000 * 3;
    const size_t firstEnd = 7 * 6000;  // clip h0 ends at step 7 (6,000 frames a step at 120 BPM)
    auto loudness = [](const std::vector<float>& x, const std::vector<float>& y) {
        double worst = 0;
        for (size_t i = 0; i + 4800 <= std::min(x.size(), y.size()); i += 4800) {
            double a = 0, b = 0;
            for (size_t j = i; j < i + 4800; ++j) {
                a += static_cast<double>(x[j]) * x[j];
                b += static_cast<double>(y[j]) * y[j];
            }
            if (a > 4800 * 1e-6 && b > 1e-12) worst = std::max(worst, std::fabs(10.0 * std::log10(b / a)));
        }
        return worst;
    };
    int differing = 0;
    std::vector<float> live1024;
    for (int block : {1024, 441}) {
        const Run live = render(json, -1, frames, block);
        CHECK(peakOf(live.l) > 0.01f);
        if (block == 1024) {
            live1024 = live.l;
        } else {
            const size_t d = firstDiff(live1024, live.l);
            if (d != SIZE_MAX) std::printf("     live at 441 against 1024: first differing frame %zu\n", d);
        }
        for (int extra : {0, 3000}) {
            const Run ahead = render(json, extra, frames, block);
            CHECK_EQ(ahead.reason, std::string("ahead"));
            CHECK_EQ(ahead.stats.tracks, 1);
            CHECK_EQ(ahead.stats.underruns, uint64_t{0});
            const size_t d = std::min(firstDiff(live.l, ahead.l), firstDiff(live.r, ahead.r));
            if (d != SIZE_MAX) {
                ++differing;
                std::printf("     block %d extra %d: first differing frame %zu\n", block, extra, d);
            }
            CHECK(d >= firstEnd);
            const double worst = std::max(loudness(live.l, ahead.l), loudness(live.r, ahead.r));
            if (worst > 0.0) std::printf("     block %d extra %d: loudness within %.3f dB\n", block, extra, worst);
            CHECK(worst < 0.5);
        }
    }
    std::printf("     %d of 4 ahead renders differ from live after an upgrade\n", differing);
}

// A group (two audio tracks sending to a bus) draining for a slow reason (`x` newly heard by a follower: "listened";
// its rings play out), and then an update monitors the audio track `d`. The member that may hear its input is found
// whichever member is checked first, so the group comes back the fast way and the input is heard within a callback
// or two, not when the rings run out; with `x` before `d` in the members' order and after it. (The input flag is set
// as the update compiles, before its commands reach the callback, so one update's own slow reason is not seen first.)
TEST(play_ahead_monitoring_a_group_member_brings_the_group_back_at_once) {
    AheadScope scope(12000);
    const std::string silent = "[{\"id\":\"1\",\"asset\":\"a\",\"start_steps\":28,\"length_steps\":4}]";  // until 3.5 s
    auto layer = [&](const std::string& id, const std::string& input) {
        return "{\"id\":\"" + id + "\",\"name\":\"" + id + "\"," + (input.empty() ? "" : "\"input\":" + input + ",") +
               "\"sends\":[{\"to\":\"bus\",\"level\":0.8}],\"audio_clips\":" + silent + "}";
    };
    auto project = [&](bool xFirst, bool monitor, bool follower) {
        const std::string d = layer("d", std::string("{\"channel\":0,\"channels\":2,\"monitor\":\"") + (monitor ? "on" : "auto") + "\"}");
        const std::string x = layer("x", "");
        return "{\"caw_project\":1,\"bpm\":120,\"loop_bars\":2,\"master\":0.5,\"assets\":[{\"id\":\"a\",\"path\":\"" +
               jsonEscape(noiseWav()) + "\",\"bpm\":100}]," +
               (follower ? "\"modulators\":[{\"id\":\"f\",\"input\":\"x\",\"hears\":\"audio\",\"component\":\"org.caw.mod.follower\"}]," : "") +
               "\"layers\":[{\"id\":\"bus\",\"name\":\"Bus\",\"folder\":true,\"bus\":true}," + (xFirst ? x + "," + d : d + "," + x) + "]}";
    };
    for (bool xFirst : {true, false}) {
        Engine e(48000);
        CHECK(ok(e.setProjectJson(project(xFirst, false, false))));
        e.play();
        std::vector<float> in(1000 * 2, 0.25f), l(1000), r(1000);
        auto callback = [&] {
            e.liveAudio().beginCallback(in.data(), 2, 1000);
            e.process(l.data(), r.data(), 1000);
            e.liveAudio().afterCallback(l.data(), r.data(), 1000);
        };
        for (int i = 0; i < 20; ++i) callback();
        CHECK(e.aheadStats().tracks >= 2);
        CHECK_EQ(reasonOf(e, "d"), std::string("ahead"));
        CHECK(peakOf(l) == 0.0f);
        CHECK(ok(e.setProjectJson(project(xFirst, false, true))));
        for (int i = 0; i < 3; ++i) callback();
        CHECK(e.aheadStats().tracks >= 2);  // the follower: it drains (the rings play out)
        CHECK(peakOf(l) == 0.0f);
        CHECK(ok(e.setProjectJson(project(xFirst, true, true))));
        int at = -1;
        for (int i = 0; i < 40 && at < 0; ++i) {
            callback();
            if (std::fabs(l.back()) > 0.01f) at = i + 1;
        }
        std::printf("     %s: the input heard %d callbacks after the update\n", xFirst ? "x first" : "d first", at);
        CHECK(at > 0 && at <= 2);
        CHECK_EQ(e.aheadStats().tracks, 0);
        CHECK_EQ(e.aheadStats().underruns, uint64_t{0});
        CHECK_EQ(reasonOf(e, "x"), std::string("listened"));
    }
}

// Idle producers (review A1, 2026-12-09): a count-in longer than the producers' idle second starts the transport
// inside a callback, with no command from the control thread to wake them. The count-in keeps them out of their cold
// sleep (PlayAhead::soon), so at the downbeat they are awake and the track goes ahead as after a plain Play.
TEST(play_ahead_count_in_keeps_the_producers_awake_for_the_downbeat) {
    AheadScope threads(-1);  // the producer threads themselves, also in the run that fills rings on the callback
    Engine e(48000);
    e.setPlayAhead(true);
    CHECK(ok(e.setProjectJson(projectJson(Song{}))));
    const int block = 1024;
    std::vector<float> l(block), r(block);
    const auto pace = std::chrono::microseconds(1000000LL * block / 48000);
    auto callback = [&] {
        const auto t0 = std::chrono::steady_clock::now();
        e.process(l.data(), r.data(), block);
        std::this_thread::sleep_until(t0 + pace);
    };
    for (int i = 0; i < 48000 * 2 / block; ++i) callback();  // stopped for 2 s: the producers fall asleep
    CHECK(e.aheadColdForTest() > 0);
    CHECK(e.playCountIn(0, 4));  // four beats at 120 bpm: 2 s (its command wakes them; the count-in keeps them up)
    int asleepLate = 0, calls = 0;
    while (!e.position().playing && calls < 48000 * 3 / block) {
        callback();
        ++calls;
        if (calls > 48000 * 3 / 2 / block) asleepLate += e.aheadColdForTest();  // the count-in's last half second
    }
    CHECK(e.position().playing);
    CHECK_EQ(asleepLate, 0);
    CHECK_EQ(e.aheadColdForTest(), 0);  // awake at the downbeat
    int ahead = 0;
    for (int i = 0; i < 48000 * 7 / block && !ahead; ++i) {
        callback();
        ahead = e.aheadStats().tracks;
    }
    CHECK_EQ(ahead, 1);
}


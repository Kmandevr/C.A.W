// caw_bench SECONDS 603: what applying a whole project costs (caw_engine_set_project's parse, build and publish on the control thread, and the callback that swaps it in), cold and for remote edits at 20 a second while playing.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "engine.h"
#include "json.h"
#include "project.h"
#include "stress_scenarios.h"

using namespace caw;
using Clock = std::chrono::steady_clock;

namespace {

constexpr int kRate = 48000;

// ---------- ProjectSpec to the project JSON the app sends (the fields the bench's projects use) ----------
// The engine has no writer (the app writes the JSON); this one covers what these projects hold, and run() checks it by
// playing the JSON and the spec it came from side by side (the same output, sample for sample).

void num(std::string& o, double v) {
    char b[40];
    std::snprintf(b, sizeof b, "%.17g", v);
    o += b;
}
void str(std::string& o, const std::string& s) {
    o += '"';
    o += jsonEscape(s);
    o += '"';
}
void key(std::string& o, const char* k) {
    if (o.back() != '{' && o.back() != '[') o += ',';
    o += '"';
    o += k;
    o += "\":";
}

void writeComponent(std::string& o, const ComponentSpec& c) {
    o += '{';
    key(o, "id");
    str(o, c.id);
    key(o, "params");
    o += '{';
    for (size_t i = 0; i < c.params.size(); ++i) {
        if (i) o += ',';
        str(o, c.params[i].first);
        o += ':';
        num(o, c.params[i].second);
    }
    o += '}';
    if (c.bypass) { key(o, "bypass"); o += "true"; }
    if (c.autoGain) { key(o, "auto_gain"); o += "true"; }
    if (c.hasState) {
        key(o, "state");
        str(o, base64Encode(c.state.data(), c.state.size()));
        key(o, "state_version");
        num(o, c.stateVersion);
    }
    if (c.hasKey) {
        key(o, "key");
        o += '{';
        key(o, "layer");
        str(o, c.key.layer);
        key(o, "tap");
        str(o, c.key.pre ? "pre" : "post");
        key(o, "level");
        num(o, c.key.level);
        o += '}';
    }
    o += '}';
}

void writeComponents(std::string& o, const char* name, const std::vector<ComponentSpec>& list) {
    key(o, name);
    o += '[';
    for (size_t i = 0; i < list.size(); ++i) {
        if (i) o += ',';
        writeComponent(o, list[i]);
    }
    o += ']';
}

void writePoints(std::string& o, const std::vector<AutomationPointSpec>& points) {
    static const char* const curves[] = {"linear", "slow", "fast", "s", "step"};
    key(o, "points");
    o += '[';
    for (size_t i = 0; i < points.size(); ++i) {
        if (i) o += ',';
        o += '{';
        key(o, "step");
        num(o, points[i].step);
        key(o, "value");
        num(o, points[i].value);
        if (points[i].curve) {
            key(o, "curve");
            str(o, curves[points[i].curve < 5 ? points[i].curve : 0]);
            key(o, "tension");
            num(o, points[i].tension);
        }
        o += '}';
    }
    o += ']';
}

void writeLayer(std::string& o, const LayerSpec& l) {
    o += '{';
    key(o, "id");
    str(o, l.id);
    key(o, "name");
    str(o, l.name);
    if (l.folder) { key(o, "folder"); o += "true"; }
    if (!l.busEnabled) { key(o, "bus"); o += "false"; }
    if (!l.parentId.empty()) { key(o, "parent"); str(o, l.parentId); }
    if (!l.outputId.empty()) { key(o, "output"); str(o, l.outputId); }
    if (l.lengthSteps) { key(o, "length_steps"); num(o, l.lengthSteps); }
    if (!l.pattern.empty()) { key(o, "pattern"); str(o, l.pattern); }
    key(o, "volume");
    num(o, l.volume);
    key(o, "pan");
    num(o, l.pan);
    if (l.mute) { key(o, "mute"); o += "true"; }
    if (l.solo) { key(o, "solo"); o += "true"; }
    if (l.hasInstrument) {
        key(o, "instrument");
        writeComponent(o, l.instrument);
    }
    writeComponents(o, "components", l.components);
    if (!l.noteComponents.empty()) {
        writeComponents(o, "noteComponents", l.noteComponents);
        key(o, "noteVoices");
        num(o, l.noteVoices);
    }
    if (!l.midiComponents.empty()) writeComponents(o, "midiComponents", l.midiComponents);
    key(o, "sends");
    o += '[';
    for (size_t i = 0; i < l.sends.size(); ++i) {
        const SendSpec& s = l.sends[i];
        if (i) o += ',';
        o += '{';
        key(o, "to");
        str(o, s.to);
        key(o, "level");
        num(o, s.level);
        key(o, "pre");
        o += s.pre ? "true" : "false";
        key(o, "mute");
        o += s.mute ? "true" : "false";
        key(o, "feedback");
        o += s.feedback ? "true" : "false";
        key(o, "limiter");
        o += s.limiter ? "true" : "false";
        o += '}';
    }
    o += ']';
    key(o, "clips");
    o += '[';
    for (size_t i = 0; i < l.clips.size(); ++i) {
        const ClipSpec& c = l.clips[i];
        if (i) o += ',';
        o += '{';
        key(o, "id");
        str(o, c.id);
        key(o, "pattern");
        str(o, c.pattern);
        key(o, "start_steps");
        num(o, c.startSteps);
        key(o, "length_steps");
        num(o, c.lengthSteps);
        key(o, "source_offset_steps");
        num(o, c.sourceOffsetSteps);
        key(o, "loop");
        o += c.loop ? "true" : "false";
        key(o, "mute");
        o += c.mute ? "true" : "false";
        key(o, "loop_steps");
        num(o, c.loopSteps);
        o += '}';
    }
    o += ']';
    key(o, "automation");
    o += '[';
    for (size_t i = 0; i < l.automation.size(); ++i) {
        if (i) o += ',';
        o += '{';
        key(o, "target");
        str(o, l.automation[i].target);
        writePoints(o, l.automation[i].points);
        o += '}';
    }
    o += ']';
    o += '}';
}

// False when the project holds something this writer leaves out (the run then stops rather than time another project).
bool writable(const ProjectSpec& p) {
    if (!p.tempoMap.empty() || !p.timeSigs.empty() || p.loopRange || !p.dependencies.empty() || !p.vcaGroups.empty() ||
        p.hasAuditionInstrument || !p.auditionComponents.empty())
        return false;
    for (const LayerSpec& l : p.layers)
        if (l.hasMidiOut || l.instrument.audioTrack || !l.instrument.samples.empty()) return false;
    return true;
}

std::string projectJson(const ProjectSpec& p) {
    std::string o = "{\"caw_project\":1";
    key(o, "name");
    str(o, p.name);
    key(o, "bpm");
    num(o, p.bpm);
    key(o, "beats_per_bar");
    num(o, p.beatsPerBar);
    key(o, "loop_bars");
    num(o, p.loopBars);
    key(o, "seed");
    num(o, p.seed);
    key(o, "master");
    num(o, p.master);
    key(o, "modules");
    o += '[';
    for (size_t i = 0; i < p.modules.size(); ++i) {
        if (i) o += ',';
        o += '{';
        key(o, "id");
        str(o, p.modules[i].id);
        key(o, "source");
        str(o, p.modules[i].source);
        o += '}';
    }
    o += ']';
    writeComponents(o, "master_components", p.masterComponents);
    key(o, "layers");
    o += '[';
    for (size_t i = 0; i < p.layers.size(); ++i) {
        if (i) o += ',';
        writeLayer(o, p.layers[i]);
    }
    o += ']';
    key(o, "automation");
    o += '[';
    for (size_t i = 0; i < p.automation.size(); ++i) {
        const ProjectAutomationLaneSpec& a = p.automation[i];
        if (i) o += ',';
        o += '{';
        key(o, "target_type");
        str(o, a.targetType);
        if (a.targetType == "component" || a.targetType == "instrument") {
            key(o, "layer");
            str(o, a.moduleId);
        } else {
            key(o, "module");
            str(o, a.moduleId);
        }
        if (a.targetType == "component") {
            key(o, "component");
            num(o, a.component);
        }
        key(o, "target");
        str(o, a.target);
        writePoints(o, a.points);
        o += '}';
    }
    o += ']';
    key(o, "modulators");
    o += '[';
    for (size_t i = 0; i < p.modulators.size(); ++i) {
        const ModulatorSpec& m = p.modulators[i];
        if (i) o += ',';
        o += '{';
        key(o, "id");
        str(o, m.id);
        key(o, "name");
        str(o, m.name);
        key(o, "layer");
        str(o, m.layer);
        key(o, "input");
        str(o, m.input);
        key(o, "hears");
        str(o, m.hearsNotes && m.hearsAudio ? "both" : m.hearsAudio ? "audio" : "notes");
        key(o, "tap");
        str(o, m.inputPost ? "post" : "pre");
        key(o, "component");
        writeComponent(o, m.component);
        o += '}';
    }
    o += ']';
    key(o, "modulation");
    o += '[';
    for (size_t i = 0; i < p.modulation.size(); ++i) {
        const ModLinkSpec& l = p.modulation[i];
        if (i) o += ',';
        o += '{';
        key(o, "id");
        num(o, l.id);
        key(o, "source");
        str(o, l.source);
        key(o, "output");
        num(o, l.output);
        key(o, "target");
        o += '{';
        key(o, "type");
        str(o, l.target.type);
        key(o, "layer");
        str(o, l.target.layer);
        key(o, "param");
        str(o, l.target.param);
        key(o, "index");
        num(o, l.target.index);
        o += '}';
        key(o, "amount");
        num(o, l.amount);
        key(o, "bipolar");
        o += l.bipolar ? "true" : "false";
        key(o, "curve");
        num(o, l.curve);
        o += '}';
    }
    o += ']';
    o += '}';
    return o;
}

// ---------- The three projects ----------

// A parameter an edit or a lane may move smoothly (not a mode, variant or switch).
bool continuous(const std::string& name) {
    return name != "mode" && name != "variant" && name != "oversample" && name != "voice_mode" && name.find("_type") == std::string::npos &&
           name.find("_table") == std::string::npos && name.find("_unison") == std::string::npos;
}

// Automation as a song has it: a volume lane on each of the first `volumeLanes` tracks and a lane on the first
// continuous parameter of the first effect of `componentLanes` tracks, four points over the 4-bar loop.
void addLanes(ProjectSpec& p, int volumeLanes, int componentLanes) {
    for (LayerSpec& l : p.layers) {
        if (l.folder || volumeLanes <= 0) continue;
        l.automation.push_back({"volume", {{0, l.volume}, {16, l.volume * 0.8}, {32, l.volume}, {48, l.volume * 0.9}}});
        --volumeLanes;
    }
    for (const LayerSpec& l : p.layers) {
        if (l.folder || componentLanes <= 0 || l.components.empty()) continue;
        for (const auto& [name, v] : l.components.front().params) {
            if (!continuous(name)) continue;
            ProjectAutomationLaneSpec a;
            a.targetType = "component";
            a.moduleId = l.id;
            a.component = 0;
            a.target = name;
            a.points = {{0, v}, {16, v * 0.8}, {32, v * 1.1}, {48, v}};
            p.automation.push_back(std::move(a));
            --componentLanes;
            break;
        }
    }
}

int componentCount(const ProjectSpec& p) {
    size_t n = p.masterComponents.size();
    for (const LayerSpec& l : p.layers) n += l.components.size() + (l.hasInstrument ? 1 : 0) + l.midiComponents.size();
    return static_cast<int>(n);
}

struct Size {
    const char* id;
    const char* name;
    ProjectSpec project;
};

std::vector<Size> sizes() {
    std::vector<Size> out;
    {
        // Small: the owner's three-track project (drums, bass, Flagship) with two lanes.
        ProjectSpec p = stress::threeTracks();
        addLanes(p, 2, 1);
        out.push_back({"small", "small (3 tracks)", p});
    }
    {
        // Typical: the suite's song16 (the typical song's eight tracks twice: 2-3 effects each, sends to two buses,
        // a ducker, two LFOs) with a volume lane on every track and eight effect lanes.
        ProjectSpec p = stress::bigSong(16, false);
        addLanes(p, 16, 8);
        out.push_back({"typical", "typical (16 tracks)", p});
    }
    {
        // Large: the same song at 64 tracks, an EQ more on every fourth track (255 components: the engine runs at
        // most 256, so this is as heavy as 64 tracks of instruments get), a volume lane on each and 32 effect lanes.
        ProjectSpec p = stress::bigSong(64, false);
        int i = 0;
        for (LayerSpec& l : p.layers)
            if (!l.folder && i++ % 4 == 0 && componentCount(p) < 255)
                l.components.push_back(stress::component("org.caw.eq", {{"b4_gain", 1}}));
        addLanes(p, 64, 32);
        out.push_back({"large", "large (64 tracks)", p});
    }
    return out;
}

// ---------- Edits ----------

enum class Edit { None, Same, Knob, Note, Device };
const char* editName(Edit k) {
    return k == Edit::None ? "no edits" : k == Edit::Same ? "unchanged" : k == Edit::Knob ? "knob" : k == Edit::Note ? "note" : "device";
}

// Edit number i, applied to `cur` (the project as the last edit left it), so each send differs from the one before by
// one change, as a remote edit does: a knob nudged on one track's first effect (tracks in turn, up then back down a
// round later), a note added to or removed from one pattern (patterns in turn), or an EQ added to one track then taken
// off again (tracks in turn). Unchanged sends the same project again.
void applyEdit(ProjectSpec& cur, Edit kind, int i) {
    std::vector<LayerSpec*> tracks;
    for (LayerSpec& l : cur.layers)
        if (!l.folder && l.hasInstrument) tracks.push_back(&l);
    const int n = static_cast<int>(tracks.size());
    if (kind == Edit::Knob) {
        std::vector<std::pair<std::string, double>*> knobs;
        for (LayerSpec* l : tracks)
            for (ComponentSpec& c : l->components) {
                auto it = std::find_if(c.params.begin(), c.params.end(), [](const auto& pv) { return continuous(pv.first); });
                if (it != c.params.end()) {
                    knobs.push_back(&*it);
                    break;
                }
            }
        if (knobs.empty()) return;
        const int k = static_cast<int>(knobs.size());
        knobs[static_cast<size_t>(i % k)]->second += (i / k) % 2 ? -0.05 : 0.05;
    } else if (kind == Edit::Note) {
        const int m = static_cast<int>(cur.modules.size());
        std::string& src = cur.modules[static_cast<size_t>(i % m)].source;
        const std::string note = "15 C5 1/2 0.5\n";
        if ((i / m) % 2 == 0) src += note;
        else if (src.size() >= note.size()) src.resize(src.size() - note.size());
    } else if (kind == Edit::Device) {
        LayerSpec* l = tracks[static_cast<size_t>((i / 2) % n)];
        if (i % 2 == 0) l->components.push_back(stress::component("org.caw.eq", {{"b5_gain", 1.5}}));
        else l->components.pop_back();
    }
}

// ---------- Statistics ----------

double pct(std::vector<double> v, double q) {
    if (v.empty()) return 0;
    std::sort(v.begin(), v.end());
    const size_t at = std::min(v.size() - 1, static_cast<size_t>(q * static_cast<double>(v.size() - 1) + 0.5));
    return v[at];
}
double maxOf(const std::vector<double>& v) { return v.empty() ? 0 : *std::max_element(v.begin(), v.end()); }
double usSince(Clock::time_point t0) { return std::chrono::duration<double, std::micro>(Clock::now() - t0).count(); }

struct Row {
    std::string size, kind;
    std::vector<double> controlUs;  // each set_project (the edit kinds) or each cold load
    std::vector<double> swapUs;     // the callback after each one
    std::vector<double> callbackUs; // every timed callback of the run (playback rows)
};

bool ok(const std::string& result, const char* what) {
    if (result.find("\"ok\":true") != std::string::npos) return true;
    std::fprintf(stderr, "%s: set_project: %s\n", what, result.substr(0, 400).c_str());
    return false;
}

// Plays the spec and its JSON side by side for one second: the writer left nothing out if they match sample for sample.
bool sameOutput(const ProjectSpec& p, const std::string& json, int frames) {
    Engine a(kRate), b(kRate);
    a.setMixParallel(Engine::MixParallel::Never);
    b.setMixParallel(Engine::MixParallel::Never);
    if (!ok(a.setProject(p), "spec") || !ok(b.setProjectJson(json), "json")) return false;
    std::vector<float> al(static_cast<size_t>(frames)), ar(al), bl(al), br(al);
    for (int c = 0; c < kRate / 4 / frames; ++c) {
        a.process(al.data(), ar.data(), frames);
        b.process(bl.data(), br.data(), frames);
    }
    a.play();
    b.play();
    for (int c = 0; c < kRate / frames; ++c) {
        a.process(al.data(), ar.data(), frames);
        b.process(bl.data(), br.data(), frames);
        if (std::memcmp(al.data(), bl.data(), al.size() * sizeof(float)) != 0 ||
            std::memcmp(ar.data(), br.data(), ar.size() * sizeof(float)) != 0)
            return false;
    }
    return true;
}

// The control thread: set_project runs here, as the app runs it on a native worker (NativeEngineWorkPool), while the
// audio loop spins until it is done, so its core stays busy and the two never share one (a set_project run on the
// audio loop's own core empties that core's caches before the swap callback, which a device's audio thread does not pay).
class ControlThread {
public:
    ControlThread() : thread_([this] { loop(); }) {}
    ~ControlThread() {
        {
            std::lock_guard<std::mutex> lock(m_);
            quit_ = true;
        }
        cv_.notify_one();
        thread_.join();
    }
    void run(std::function<void()> job) {
        {
            std::lock_guard<std::mutex> lock(m_);
            job_ = std::move(job);
            done_.store(false, std::memory_order_relaxed);
        }
        cv_.notify_one();
        while (!done_.load(std::memory_order_acquire)) {}
    }

private:
    void loop() {
        std::unique_lock<std::mutex> lock(m_);
        for (;;) {
            cv_.wait(lock, [this] { return quit_ || job_; });
            if (quit_) return;
            std::function<void()> job = std::move(job_);
            job_ = nullptr;
            lock.unlock();
            job();
            done_.store(true, std::memory_order_release);
            lock.lock();
        }
    }
    std::mutex m_;
    std::condition_variable cv_;
    std::function<void()> job_;
    bool quit_ = false;
    std::atomic<bool> done_{true};
    std::thread thread_;
};

}  // namespace

// `caw_bench SECONDS 603 [--frames N] [--runs N] [--rate EDITS_PER_SECOND] [--same-thread on|off] [--hash on|off]
// [--label TEXT] [--md PATH]`.
int setProjectCost(double secs, int argc, char** argv) {
    int frames = 256, runs = 3;
    double rate = 20;
    bool sameThread = false;
    bool hash = false;  // --hash on: one FNV-1a hash of every output sample per row (a change that must not move a sample)  // --same-thread on: set_project on the audio loop's thread (a cold-cache swap callback)
    std::string label = "this machine", mdPath;
    for (int a = 3; a < argc; ++a) {
        const std::string k = argv[a];
        const char* v = a + 1 < argc ? argv[a + 1] : nullptr;
        if (!v) { std::fprintf(stderr, "%s needs a value\n", k.c_str()); return 2; }
        if (k == "--frames") frames = std::atoi(v);
        else if (k == "--runs") runs = std::atoi(v);
        else if (k == "--rate") rate = std::atof(v);
        else if (k == "--label") label = v;
        else if (k == "--md") mdPath = v;
        else if (k == "--same-thread") sameThread = std::string(v) == "on";
        else if (k == "--hash") hash = std::string(v) == "on";
        else { std::fprintf(stderr, "unknown option %s\n", k.c_str()); return 2; }
        ++a;
    }
    if (frames < 16 || frames > 8192 || runs < 1 || runs > 50 || secs <= 0 || !(rate > 0 && rate <= 1000)) {
        std::fprintf(stderr, "bad --frames, --runs, --rate or SECONDS\n");
        return 2;
    }
    const double budgetUs = 1e6 * frames / kRate;
    const int64_t editEvery = static_cast<int64_t>(std::llround(kRate / rate));  // frames between edits
    std::printf("caw_bench set_project: %s, callback %d frames at %d Hz (budget %.0f us), %.1f s per run, %d runs, "
                "edits %.0f a second, set_project on %s\n", label.c_str(), frames, kRate, budgetUs, secs, runs, rate,
                sameThread ? "the audio loop's thread" : "its own thread");
    std::vector<float> l(static_cast<size_t>(frames)), r(static_cast<size_t>(frames));
    ControlThread control;
    std::string md = "## set_project: " + label + "\n\n" + std::to_string(frames) + "-frame callbacks at 48 kHz (budget " +
                     std::to_string(static_cast<int>(budgetUs)) + " us); edits " + std::to_string(static_cast<int>(rate)) +
                     " a second while playing; " + std::to_string(runs) + " runs of " + std::to_string(secs).substr(0, 4) +
                     " s. Control: each caw_engine_set_project (parse, build, publish). Swap: the callback after it. "
                     "Times in us: median / max (callbacks: median / p99 / max).\n\n"
                     "| Project | JSON | Parse | Cold load | Cold swap | Edit | Control | Swap | Callbacks |\n"
                     "|---|---:|---:|---:|---:|---|---:|---:|---:|\n";
    for (const Size& sz : sizes()) {
        if (!writable(sz.project)) {
            std::fprintf(stderr, "%s: the project holds something the bench's JSON writer leaves out\n", sz.id);
            return 3;
        }
        const std::string json = projectJson(sz.project);
        if (!sameOutput(sz.project, json, frames)) {
            std::fprintf(stderr, "%s: the project's JSON plays differently from its spec (the bench's writer lost something)\n", sz.id);
            return 3;
        }
        int tracks = 0;
        for (const LayerSpec& x : sz.project.layers) tracks += !x.folder;
        std::printf("\n%s: %d tracks, %zu layers, %d components, %zu lanes, JSON %zu bytes (same output as its spec)\n", sz.name,
                    tracks, sz.project.layers.size(), componentCount(sz.project),
                    sz.project.automation.size() + static_cast<size_t>(std::count_if(sz.project.layers.begin(), sz.project.layers.end(),
                        [](const LayerSpec& x) { return !x.automation.empty(); })),
                    json.size());
        // Parse alone, and cold loads: a fresh engine's first set_project (joining a session, opening a project) and the
        // callback that installs it (stopped).
        std::vector<double> parseUs, coldUs, coldSwapUs;
        for (int run = 0; run < runs; ++run)
            for (int rep = 0; rep < 3; ++rep) {
                ProjectSpec parsed;
                std::string error;
                auto t0 = Clock::now();
                const bool parsedOk = parseProject(json, parsed, error);
                parseUs.push_back(usSince(t0));
                if (!parsedOk) { std::fprintf(stderr, "%s: %s\n", sz.id, error.c_str()); return 3; }
                Engine e(kRate);
                e.setMixParallel(Engine::MixParallel::Never);
                t0 = Clock::now();
                const std::string res = e.setProjectJson(json);
                coldUs.push_back(usSince(t0));
                if (!ok(res, sz.id)) return 3;
                t0 = Clock::now();
                e.process(l.data(), r.data(), frames);
                coldSwapUs.push_back(usSince(t0));
            }
        char head[512];
        std::snprintf(head, sizeof head, "| %s | %.0f KB | %.0f | %.0f / %.0f | %.0f / %.0f |", sz.name, json.size() / 1024.0,
                      pct(parseUs, 0.5), pct(coldUs, 0.5), maxOf(coldUs), pct(coldSwapUs, 0.5), maxOf(coldSwapUs));
        std::printf("  parse %.0f us (median), cold set_project %.0f us (median) / %.0f (max), its first callback %.0f / %.0f us\n",
                    pct(parseUs, 0.5), pct(coldUs, 0.5), maxOf(coldUs), pct(coldSwapUs, 0.5), maxOf(coldSwapUs));
        bool first = true;
        for (Edit kind : {Edit::None, Edit::Same, Edit::Knob, Edit::Note, Edit::Device}) {
            Row row{sz.id, editName(kind), {}, {}, {}};
            uint64_t h = 1469598103934665603ull;
            for (int run = 0; run < runs; ++run) {
                Engine e(kRate);
                e.setMixParallel(Engine::MixParallel::Never);
                if (!ok(e.setProjectJson(json), sz.id)) return 3;
                for (int c = 0; c < kRate / 4 / frames; ++c) e.process(l.data(), r.data(), frames);  // apply it, stopped
                e.play();
                for (int c = 0; c < kRate / 2 / frames; ++c) e.process(l.data(), r.data(), frames);  // 0.5 s untimed
                ProjectSpec cur = sz.project;
                const int calls = static_cast<int>(secs * kRate / frames);
                int64_t played = 0, nextEdit = editEvery;
                int edits = 0;
                bool swap = false;
                for (int c = 0; c < calls; ++c) {
                    if (kind != Edit::None && played >= nextEdit) {
                        applyEdit(cur, kind, edits++);
                        const std::string next = projectJson(cur);  // the app's encode, not timed
                        std::string res;
                        double us = 0;
                        auto job = [&] {
                            const auto t0 = Clock::now();
                            res = e.setProjectJson(next);
                            us = usSince(t0);
                        };
                        if (sameThread) job();
                        else control.run(job);
                        row.controlUs.push_back(us);
                        if (!ok(res, sz.id)) return 3;
                        swap = true;
                        nextEdit += editEvery;
                    }
                    const auto t0 = Clock::now();
                    e.process(l.data(), r.data(), frames);
                    const double us = usSince(t0);
                    if (hash)
                        for (const std::vector<float>* ch : {&l, &r}) {
                            const auto* b = reinterpret_cast<const unsigned char*>(ch->data());
                            for (size_t i = 0; i < ch->size() * sizeof(float); ++i) h = (h ^ b[i]) * 1099511628211ull;
                        }
                    row.callbackUs.push_back(us);
                    if (swap) row.swapUs.push_back(us);
                    swap = false;
                    played += frames;
                }
            }
            if (hash) std::printf("  %-10s hash %016llx\n", row.kind.c_str(), static_cast<unsigned long long>(h));
            char line[512];
            if (kind == Edit::None) {
                std::printf("  %-10s callbacks %.0f / %.0f / %.0f us (median / p99 / max)\n", row.kind.c_str(), pct(row.callbackUs, 0.5),
                            pct(row.callbackUs, 0.99), maxOf(row.callbackUs));
                std::snprintf(line, sizeof line, " %s | - | - | %.0f / %.0f / %.0f |\n", row.kind.c_str(), pct(row.callbackUs, 0.5),
                              pct(row.callbackUs, 0.99), maxOf(row.callbackUs));
            } else {
                std::printf("  %-10s control %.0f / %.0f us (median / max, %zu sends), swap callback %.0f / %.0f us, callbacks "
                            "%.0f / %.0f / %.0f us\n",
                            row.kind.c_str(), pct(row.controlUs, 0.5), maxOf(row.controlUs), row.controlUs.size(), pct(row.swapUs, 0.5),
                            maxOf(row.swapUs), pct(row.callbackUs, 0.5), pct(row.callbackUs, 0.99), maxOf(row.callbackUs));
                std::snprintf(line, sizeof line, " %s | %.0f / %.0f | %.0f / %.0f | %.0f / %.0f / %.0f |\n", row.kind.c_str(),
                              pct(row.controlUs, 0.5), maxOf(row.controlUs), pct(row.swapUs, 0.5), maxOf(row.swapUs),
                              pct(row.callbackUs, 0.5), pct(row.callbackUs, 0.99), maxOf(row.callbackUs));
            }
            md += (first ? std::string(head) : std::string("| | | | | |")) + line;
            first = false;
        }
    }
    if (!mdPath.empty()) {
        std::ofstream f(mdPath);
        f << md << "\n";
    }
    return 0;
}

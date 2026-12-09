// The Benchmark's C API (API 27, 30): its scenarios, its jobs' runs (DSP on the worker, live through a muted device).
#include "capi_stress.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <thread>

#include "capi_internal.h"
#include "engine.h"
#include "json.h"
#include "thread_tuning.h"

namespace caw::stress {

namespace {

// Play-ahead's counters over the timed span (additive keys): "ahead_causes" {seek, loop, ...}, "ahead_leads",
// "ahead_discarded_frames", "ahead_hand_backs".
// Each track not ahead at the end and why (Engine::AheadWhy names; layer ids are the scenario's own, made by the
// engine's stress builders, never user text).
std::string aheadLiveJson(const caw::stress::RunResult& r) {
    std::string out = ",\"ahead_live\":{";
    for (size_t k = 0; k < r.aheadLive.size(); ++k) {
        std::string id;
        for (char c : r.aheadLive[k].first)
            if (c != '"' && c != '\\' && static_cast<unsigned char>(c) >= 0x20) id += c;
        out += std::string(k ? "," : "") + "\"" + id + "\":\"" + r.aheadLive[k].second + "\"";
    }
    return out + "}";
}

// The Play-ahead check's scripted events (API 53, RunRequest::aheadScript): "ahead_events" [{"event", "at_s", "track",
// "muted", "track_ahead", "re_rendered", "staged" (edits a track ahead with stages took at the device), "causes" {only those seen}, "leads", "hand_backs", "underruns", "discarded_frames",
// "tracks_before", "tracks_after", "worst_us", "worst_pct", "worst_after_ms"}]; absent without the script.
std::string aheadEventsJson(const caw::stress::RunResult& r, double budgetUs) {
    if (r.aheadEvents.empty()) return std::string();
    auto n = [](double v) { return std::isfinite(v) ? std::to_string(v) : std::string("0"); };
    auto u = [](uint64_t v) { return std::to_string(v); };
    std::string out = ",\"ahead_events\":[";
    for (size_t k = 0; k < r.aheadEvents.size(); ++k) {
        const caw::stress::AheadEvent& ev = r.aheadEvents[k];
        out += std::string(k ? "," : "") + "{\"event\":\"" + ev.name + "\",\"at_s\":" + n(ev.atS) + ",\"track\":\"" +
               caw::jsonEscape(ev.track) + "\",\"muted\":\"" + caw::jsonEscape(ev.muted) + "\",\"track_ahead\":" + (ev.trackAhead ? "true" : "false") +
               ",\"track_why\":\"" + ev.trackWhy + "\",\"track_why_end\":\"" + ev.trackWhyEnd + "\"" +
               ",\"re_rendered\":" + u(ev.reRendered) + ",\"staged\":" + u(ev.staged) +
               ",\"causes\":{";
        bool first = true;
        for (int c = 0; c < caw::stress::kAheadCauseCount; ++c)
            if (ev.causes[c]) {
                out += std::string(first ? "" : ",") + "\"" + caw::Engine::aheadCauseName(c) + "\":" + u(ev.causes[c]);
                first = false;
            }
        out += "},\"leads\":" + u(ev.leads) + ",\"hand_backs\":" + u(ev.handBacks) + ",\"underruns\":" + u(ev.underruns) +
               ",\"discarded_frames\":" + u(ev.discarded) + ",\"tracks_before\":" + std::to_string(ev.tracksBefore) +
               ",\"tracks_after\":" + std::to_string(ev.tracksAfter) + ",\"worst_us\":" + n(ev.worstUs) +
               ",\"worst_pct\":" + n(budgetUs > 0 ? 100 * ev.worstUs / budgetUs : 0) + ",\"worst_after_ms\":" + n(ev.worstAfterMs) +
               ",\"live_after\":{";
        for (size_t j = 0; j < ev.liveAfter.size(); ++j)
            out += std::string(j ? "," : "") + "\"" + caw::jsonEscape(ev.liveAfter[j].first) + "\":" + std::to_string(ev.liveAfter[j].second);
        out += "}}";
    }
    return out + "]";
}

std::string aheadCausesJson(const caw::stress::RunResult& r) {
    std::string out = ",\"ahead_causes\":{";
    for (int k = 0; k < caw::Engine::kAheadCauses; ++k)
        out += std::string(k ? "," : "") + "\"" + caw::Engine::aheadCauseName(k) + "\":" + std::to_string(r.aheadCauses[k]);
    return out + "},\"ahead_leads\":" + std::to_string(r.aheadLeads) + ",\"ahead_discarded_frames\":" +
           std::to_string(r.aheadDiscarded) + ",\"ahead_hand_backs\":" + std::to_string(r.aheadHandBacks) + aheadLiveJson(r);
}


char* duplicate(const std::string& value) {
    auto* result = static_cast<char*>(std::malloc(value.size() + 1));
    if (result) std::memcpy(result, value.c_str(), value.size() + 1);
    return result;
}

const char* kindName(Kind k) {
    switch (k) {
        case Kind::Plain: return "plain";
        case Kind::RampTracks: return "ramp_tracks";
        case Kind::RampVoices: return "ramp_voices";
        case Kind::RampEffects: return "ramp_effects";
        case Kind::Sustained: return "sustained";
        case Kind::Profile: return "profile";
    }
    return "plain";
}

std::string num(double v) { return std::isfinite(v) ? std::to_string(v) : "0"; }
std::string str(const std::string& v) { return "\"" + jsonEscape(v) + "\""; }

std::string resultJson(const Job& j) {
    const RunResult& r = j.result;
    const bool live = j.mode == CAW_STRESS_LIVE;
    const int frames = live ? j.deviceFrames : j.request.frames;
    const int rate = live ? j.deviceRate : j.request.rate;
    const int64_t dropouts = live && j.xruns >= 0 ? j.xruns : r.overBudget;
    const double b = r.budgetUs > 0 ? r.budgetUs : 1.0;
    std::string o = "{\"ok\":" + std::string(r.ok || r.stopReason == "over_budget" ? "true" : "false") +
                    ",\"mode\":" + str(live ? "live" : "dsp") + ",\"kind\":" + str(kindName(j.request.kind)) +
                    ",\"scenario\":" + str(j.scenarioId) + ",\"frames\":" + std::to_string(frames) +
                    ",\"sample_rate\":" + std::to_string(rate) + ",\"budget_us\":" + num(r.budgetUs) +
                    ",\"mean_us\":" + num(r.meanUs) + ",\"p99_us\":" + num(r.p99Us) + ",\"worst_us\":" + num(r.worstUs) +
                    ",\"worst_at_s\":" + num(r.worstAtS) + ",\"mean_first_us\":" + num(r.meanFirstUs) +
                    ",\"mean_last_us\":" + num(r.meanLastUs) + ",\"mean_pct\":" + num(100 * r.meanUs / b) +
                    ",\"p99_pct\":" + num(100 * r.p99Us / b) + ",\"worst_pct\":" + num(100 * r.worstUs / b) +
                    ",\"callbacks\":" + std::to_string(r.callbacks) + ",\"over_budget\":" + std::to_string(r.overBudget) +
                    // Callbacks over twice the p99 (stalls apart from the steady load; local only).
                    ",\"spikes\":" + std::to_string(r.spikes) +
                    ",\"dropouts\":" + std::to_string(dropouts) + ",\"xruns\":" + std::to_string(j.xruns) +
                    ",\"limit\":" + std::to_string(r.limit) + ",\"first_failed\":" + std::to_string(r.firstFailed) +
                    ",\"steps\":" + std::to_string(r.steps) + ",\"seconds\":" + num(r.seconds) +
                    ",\"stop_reason\":" + str(r.stopReason) + ",\"error\":" + str(r.error) +
                    ",\"capped_by\":" + str(r.cappedBy) +
                    ",\"callback_core\":" + std::to_string(j.callbackCore) +
                    // Local only (not in H2): the warm-up, the first callback after Play, the trend, the core's
                    // clock at the timed span's start and end, the mix pool, what was asked, and what the budget is.
                    ",\"requested_frames\":" + std::to_string(j.request.frames) + ",\"warmup_s\":" + num(r.warmupS) +
                    ",\"first_callback_us\":" + num(r.firstCallbackUs) + ",\"slope_pct_per_min\":" + num(r.slopePctPerMin) +
                    ",\"core_start\":" + std::to_string(r.coreStart) + ",\"core_end\":" + std::to_string(r.coreEnd) +
                    ",\"core_khz_start\":" + std::to_string(r.khzStart) + ",\"core_khz_end\":" + std::to_string(r.khzEnd) +
                    ",\"core_max_khz\":" + std::to_string(r.maxKHz) + ",\"mix_workers\":" + std::to_string(r.mixWorkers) +
                    ",\"mix_active_workers\":" + std::to_string(r.mixActive) +
                    // The timed callbacks that ran a level on the pool (Auto on, and a level with two busy nodes).
                    ",\"mix_pooled_pct\":" + num(r.mixPooledPct) +
                    // ... of them, those the little-core offload handed to the workers (2026-12-09, additive).
                    ",\"offload_pct\":" + num(r.offloadPct) +
                    // Play-ahead (API 49): tracks ahead at the end, underruns, the ahead thread's µs per second played.
                    ",\"ahead_tracks\":" + std::to_string(r.aheadTracks) +
                    ",\"ahead_underruns\":" + std::to_string(r.aheadUnderruns) + ",\"ahead_load\":" + num(r.aheadLoadUs) +
                    // ... and why tracks went back live, leads started, frames rendered and never heard, hand-backs.
                    aheadCausesJson(r) + aheadEventsJson(r, r.budgetUs) +
                    ",\"warmup_xruns\":" + std::to_string(live ? j.warmupXruns : -1) +
                    // Live: the device called back with its own sizes, not the size asked (AAudio given none, or
                    // Android 11 and older, where a size never reaches the stream): a 1024 run is then not 1024.
                    ",\"device_sizes\":" + (live && j.deviceSizes ? "true" : "false") +
                    // Live (1.1.2): what the stream was granted (the fast path needs the device's own rate and
                    // the low-latency mode; callback_policy in audio_threads says whether it ran real-time).
                    (live ? ",\"stream\":{\"sample_rate\":" + std::to_string(j.streamRate) +
                                ",\"engine_sample_rate\":" + std::to_string(j.engineRate) +
                                ",\"low_latency\":" + (j.lowLatencyGranted ? "true" : "false") +
                                ",\"exclusive\":" + (j.exclusiveGranted ? "true" : "false") +
                                ",\"read_back\":" + (j.modesReadBack ? "true" : "false") +
                                // A1: which path it got ("mmap", "fast", "normal": the normal mixer, no real-time
                                // callback; "" off AAudio), MMAP (-1 unknown) and its buffer, burst and capacity.
                                ",\"path\":" + str(j.streamPath) + ",\"mmap\":" + std::to_string(j.streamMmap) +
                                ",\"buffer_frames\":" + std::to_string(j.streamBuffer) +
                                ",\"burst_frames\":" + std::to_string(j.streamBurst) +
                                ",\"capacity_frames\":" + std::to_string(j.streamCapacity) + "}"
                          : std::string()) +
                    // Live: each callback's budget is its own length, not its real deadline (the frames the device
                    // has queued), so over_budget overstates; the platform's xruns are the dropouts heard.
                    ",\"budget_basis\":" + str(live ? "callback_length" : "callback") +
                    ",\"feature\":" + str(j.feature) +
                    // Live runs aren't profiled (a profile would run the mix on one thread): their parts are the
                    // device's I/O and the rest, Engine::process whole, as "other".
                    ",\"parts_basis\":" + str(live ? "unprofiled" : r.parts.empty() ? "none" : "profile") +
                    (live && !r.audioThreads.empty() ? ",\"audio_threads\":" + r.audioThreads : std::string()) +
                    ",\"costs\":[";
    for (size_t k = 0; k < r.costs.size(); ++k) {
        const CostRow& c = r.costs[k];
        o += std::string(k ? "," : "") + "{\"id\":" + str(c.id) + ",\"ns\":" + std::to_string(c.ns) + ",\"pct\":" + num(c.pct) +
             ",\"ran_pct\":" + num(c.ranPct) + ",\"instances\":" + std::to_string(c.instances) +
             ",\"modulator\":" + (c.modulator ? "true" : "false") + "}";
    }
    o += "]";
    // The engine parts (engine_parts.h): a profile's, or a live run's device I/O and the rest; none otherwise.
    if (!r.parts.empty()) {
        o += ",\"parts\":[";
        for (size_t k = 0; k < r.parts.size(); ++k) {
            const PartRow& p = r.parts[k];
            o += std::string(k ? "," : "") + "{\"id\":" + str(partName(p.part)) + ",\"pct\":" + num(p.pct) +
                 ",\"mean_us\":" + num(p.meanUs) + ",\"p99_us\":" + num(p.p99Us) + "}";
        }
        o += "]";
    }
    return o + "}";
}

// Live: the scenario through the default output device, muted, its real callbacks timed. The device's callback
// stores each callback's time, load and size into preallocated stats; this thread reads them every 100 ms.
RunResult runLive(Job& j) {
    const RunRequest& r = j.request;
    RunResult out;
    auto failed = [&](const std::string& why) {
        out.ok = false;
        out.stopReason = "error";
        out.error = why;
        return out;
    };
    ProjectSpec p;
    {
        const std::vector<SuiteScenario> all = benchmarkScenarios();
        const SuiteScenario* s = findScenario(all, r.scenario);
        if (!s) return failed("no scenario '" + r.scenario + "'");
        std::string error;
        if (!makeScenario(*s, r.workDir, p, error)) return failed(error);
    }
    // Room for every callback of the run at 16 frames or more; past that only the counts go on. Made before the
    // engine, so it outlives it: the guard below stops the device and unhooks it first, whatever happens.
    const size_t capacity = static_cast<size_t>(std::min(4.0e6, r.seconds * r.rate / 16.0 + 64));
    auto meter = std::make_unique<CawStressStats>(capacity);
    CawEngine* e = caw_engine_create(r.rate);
    if (!e) return failed("could not make the engine");
    struct Guard {
        CawEngine* e;
        ~Guard() {
            caw_audio_stop(e);  // the callback has stopped once this returns
            e->stress.store(nullptr, std::memory_order_release);
            caw_engine_destroy(e);
        }
    } guard{e};
    e->engine->setQuality(r.quality);
    e->engine->setShedding(false);
    if (r.playAhead) e->engine->setPlayAhead(true);
    const std::string warn = e->engine->setProject(p);
    if (warn.find("\"ok\":true") == std::string::npos) return failed("the project did not load: " + warn.substr(0, 300));
    // The low-latency profile at the size asked: 1024 frames is Auto while not recording (the app's playing buffer,
    // audio_miniaudio.cpp's kLargeBufferFrames), 0 Low latency (AAudio's own burst-sized callbacks).
    e->bufferMode = CAW_BUFFER_LOW_LATENCY;
    e->periodFrames = r.frames;
    e->muteOutput.store(true, std::memory_order_relaxed);
    e->stress.store(meter.get(), std::memory_order_release);
    char error[256] = {};
    if (caw_audio_start(e, error, sizeof error) != 0) return failed(std::string("the audio device did not start: ") + error);
    using Clock = std::chrono::steady_clock;
    auto cancelled = [&] { return j.cancel.load(std::memory_order_relaxed) != 0; };
    std::this_thread::sleep_for(std::chrono::milliseconds(250));  // the project applied, as the DSP runs give it
    const int32_t xrunsPlay = cawAudioXruns(e);
    const int64_t atPlay = meter->written.load(std::memory_order_acquire);
    e->engine->play();
    // The warm-up, untimed: as the DSP runs', with Auto's decision and settle (the device's mix pool is on Auto).
    const auto played = Clock::now();
    // Play-ahead: tracks go ahead after 3 s untouched and a lead; the timed span starts once they have (as the DSP runs').
    const double warmup = r.playAhead ? std::max(warmupSeconds(true), 4.0) : warmupSeconds(true);
    while (!cancelled() && std::chrono::duration<double>(Clock::now() - played).count() < warmup)
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
    const int32_t xrunsFrom = cawAudioXruns(e);
    const int64_t from = meter->written.load(std::memory_order_acquire);
    const uint64_t pooledFrom = e->engine->mixPooledCallbacks(), offloadFrom = e->engine->mixOffloadCallbacks();
    const uint64_t callsFrom = e->engine->processCalls();
    // Play-ahead over the timed span (the live job never read it before 1.1.3-alpha.11: every live step reported 0).
    const AheadMark aheadFrom = aheadMark(*e->engine);
    int64_t usedFrom = meter->usedNs.load(std::memory_order_relaxed), budgetFrom = meter->budgetNs.load(std::memory_order_relaxed);
    const int64_t overFrom = meter->overBudget.load(std::memory_order_relaxed);
    const int64_t budgetStart = budgetFrom, framesStart = meter->framesSum.load(std::memory_order_relaxed);
    int64_t framesWarm = 0;  // the frames played after Play before the timed span
    for (int64_t c = atPlay; c < std::min<int64_t>(from, static_cast<int64_t>(capacity)); ++c) framesWarm += meter->frames[static_cast<size_t>(c)];
    out.warmupS = static_cast<double>(framesWarm) / r.rate;
    if (atPlay < from && atPlay < static_cast<int64_t>(capacity)) out.firstCallbackUs = meter->times[static_cast<size_t>(atPlay)];
    {
        const int32_t core = meter->core.load(std::memory_order_relaxed);
        const tuning::CoreClock c = tuning::coreClock(core);
        out.coreStart = core;
        out.khzStart = c.currentKHz;
        out.maxKHz = c.maxKHz;
    }
    // The Play-ahead check's script (API 53): its actions from this thread, at most 100 ms late, timed by the frames played.
    std::unique_ptr<AheadScript> script;
    if (r.aheadScript && r.playAhead && r.kind == Kind::Plain) script = std::make_unique<AheadScript>(p, r.seconds, r.rate);
    const auto t0 = Clock::now();
    auto lastCallback = t0;
    int64_t seen = from;
    bool stopped = false, stalled = false;
    for (;;) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        const auto now = Clock::now();
        const double elapsed = std::chrono::duration<double>(now - t0).count();
        const int64_t written = meter->written.load(std::memory_order_relaxed);
        if (written != seen) {
            seen = written;
            lastCallback = now;
        } else if (std::chrono::duration<double>(now - lastCallback).count() > 1.0) {
            stalled = true;  // no callback for a second: the device stopped or was taken away
            break;
        }
        const int64_t used = meter->usedNs.load(std::memory_order_relaxed), budget = meter->budgetNs.load(std::memory_order_relaxed);
        const float load = budget > budgetFrom ? static_cast<float>(static_cast<double>(used - usedFrom) / static_cast<double>(budget - budgetFrom)) : 0.0f;
        usedFrom = used;
        budgetFrom = budget;
        j.history.push(load);
        j.progress.load.store(load, std::memory_order_relaxed);
        j.progress.callbacks.store(written - from, std::memory_order_relaxed);
        j.progress.overBudget.store(meter->overBudget.load(std::memory_order_relaxed) - overFrom, std::memory_order_relaxed);
        j.progress.permille.store(static_cast<int32_t>(std::min(999.0, 1000.0 * elapsed / r.seconds)), std::memory_order_relaxed);
        if (cancelled()) {
            stopped = true;
            break;
        }
        if (elapsed >= r.seconds) break;
        if (script) {
            const double played = static_cast<double>(meter->framesSum.load(std::memory_order_relaxed) - framesStart) / r.rate;
            if (played >= script->nextAt()) script->apply(*e->engine, played, written - from);
        }
    }
    const int32_t xrunsTo = cawAudioXruns(e);
    const int32_t deviceFrames = caw_audio_buffer_frames(e);
    bool deviceSizes = false, lowLatencyGranted = false, exclusiveGranted = false, readBack = false;
    int32_t streamRate = 0, engineRate = 0, streamBuffer = 0, streamBurst = 0, streamCapacity = 0, streamMmap = -1;
    std::string streamPath;
    if (char* status = caw_audio_status(e)) {
        deviceSizes = std::strstr(status, "\"device_sizes\":true") != nullptr;
        lowLatencyGranted = std::strstr(status, "\"low_latency\":true") != nullptr;
        exclusiveGranted = std::strstr(status, "\"exclusive\":true") != nullptr;
        readBack = std::strstr(status, "\"modes_read_back\":true") != nullptr;
        auto number = [status](const char* key) {
            const char* at = std::strstr(status, key);
            return at ? static_cast<int32_t>(std::strtol(at + std::strlen(key), nullptr, 10)) : 0;
        };
        streamRate = number("\"sample_rate\":");
        engineRate = number("\"engine_sample_rate\":");
        streamBuffer = number("\"buffer_frames\":");
        streamBurst = number("\"burst_frames\":");
        streamCapacity = number("\"capacity_frames\":");
        streamMmap = std::strstr(status, "\"mmap\":") ? number("\"mmap\":") : -1;
        if (const char* at = std::strstr(status, "\"path\":\"")) {
            at += std::strlen("\"path\":\"");
            const char* end = std::strchr(at, '"');
            streamPath.assign(at, end ? static_cast<size_t>(end - at) : 0);
        }
        caw_free(status);
    }
    {
        const int32_t core = meter->core.load(std::memory_order_relaxed);
        const tuning::CoreClock c = tuning::coreClock(core);
        out.coreEnd = core;
        out.khzEnd = c.currentKHz;
        out.maxKHz = std::max(out.maxKHz, c.maxKHz);
    }
    out.mixWorkers = e->engine->mixWorkers();
    out.mixActive = e->engine->mixActiveWorkers();
    {
        // Against the engine's process() calls, not the device's callbacks: a 1024-frame callback renders two
        // 512-frame chunks (BlockFifo), which read as 200 % before 2026-12-09.
        const double timed = static_cast<double>(e->engine->processCalls() - callsFrom);
        out.mixPooledPct = timed > 0 ? 100.0 * static_cast<double>(e->engine->mixPooledCallbacks() - pooledFrom) / timed : 0.0;
        out.offloadPct = timed > 0 ? 100.0 * static_cast<double>(e->engine->mixOffloadCallbacks() - offloadFrom) / timed : 0.0;
    }
    // Live: the callback's scheduling and the performance hint as they were at the timed span's end (#234).
    out.audioThreads = e->engine->audioThreadsJson();
    aheadDelta(*e->engine, aheadFrom, out, std::chrono::duration<double>(Clock::now() - t0).count());
    if (script) script->close(*e->engine);
    caw_audio_stop(e);  // the callback has stopped once this returns
    e->stress.store(nullptr, std::memory_order_release);
    const int64_t total = meter->written.load(std::memory_order_acquire);
    const int64_t to = std::min<int64_t>(total, static_cast<int64_t>(capacity));
    std::vector<double> us;
    std::vector<int64_t> startFrame;  // each timed callback's first frame, counted from Play
    us.reserve(static_cast<size_t>(std::max<int64_t>(0, to - from)));
    startFrame.reserve(us.capacity());
    int64_t at = 0;
    for (int64_t c = from; c < to; ++c) {
        us.push_back(meter->times[static_cast<size_t>(c)]);
        startFrame.push_back(at);
        at += meter->frames[static_cast<size_t>(c)];
    }
    // The parts a live run has: the callback's device I/O (the FIFO, the input bridge), the live output's safety
    // stage (the mono check and safety limiter, API 35: "master", which a live run's process() doesn't split out)
    // and the rest, Engine::process (a live run is not profiled, so that stays whole, as "other").
    if (!us.empty()) {
        std::vector<uint64_t> partNs(us.size() * kPartCount, 0);
        for (size_t c = 0; c < us.size(); ++c) {
            const double io = std::min<double>(us[c], meter->deviceIo[static_cast<size_t>(from) + c]);
            const double safe = std::min<double>(us[c] - io, meter->safety[static_cast<size_t>(from) + c]);
            partNs[c * kPartCount + static_cast<int>(Part::DeviceIo)] = static_cast<uint64_t>(io * 1000.0);
            partNs[c * kPartCount + static_cast<int>(Part::Master)] = static_cast<uint64_t>(safe * 1000.0);
            partNs[c * kPartCount + static_cast<int>(Part::Other)] = static_cast<uint64_t>((us[c] - io - safe) * 1000.0);
        }
        out.parts = partRows(partNs.data(), static_cast<int64_t>(us.size()));
    }
    if (script) out.aheadEvents = script->finish(us.data(), static_cast<int64_t>(us.size()), startFrame.data(), r.frames);
    {
        std::lock_guard<std::mutex> lock(j.mutex);
        j.deviceFrames = deviceFrames;
        j.deviceRate = r.rate;
        j.xruns = xrunsFrom >= 0 && xrunsTo >= xrunsFrom ? xrunsTo - xrunsFrom : -1;
        j.deviceSizes = deviceSizes;
        j.streamRate = streamRate;
        j.engineRate = engineRate;
        j.lowLatencyGranted = lowLatencyGranted;
        j.exclusiveGranted = exclusiveGranted;
        j.modesReadBack = readBack;
        j.streamBuffer = streamBuffer;
        j.streamBurst = streamBurst;
        j.streamCapacity = streamCapacity;
        j.streamMmap = streamMmap;
        j.streamPath = streamPath;
        j.warmupXruns = xrunsPlay >= 0 && xrunsFrom >= xrunsPlay ? xrunsFrom - xrunsPlay : -1;
        j.callbackCore = meter->core.load(std::memory_order_relaxed);
    }
    out.callbacks = total - from;
    out.overBudget = meter->overBudget.load(std::memory_order_relaxed) - overFrom;
    // Callback sizes may vary: the budget is the mean of the callbacks' own, the audio the sum of their frames.
    const int64_t budgetNs = meter->budgetNs.load(std::memory_order_relaxed) - budgetStart;
    out.budgetUs = out.callbacks > 0 ? 1e-3 * static_cast<double>(budgetNs) / static_cast<double>(out.callbacks) : 0;
    out.seconds = static_cast<double>(meter->framesSum.load(std::memory_order_relaxed) - framesStart) / r.rate;
    if (!us.empty()) {
        const SuiteStats st = stats(us, 0, us.size());
        out.meanUs = st.meanUs;
        out.p99Us = st.p99Us;
        out.worstUs = st.maxUs;
        out.spikes = static_cast<int64_t>(st.spikes);
        out.worstAtS = out.warmupS + static_cast<double>(startFrame[st.maxAt]) / r.rate;  // from Play
        if (us.size() >= 20) {
            const size_t tenth = us.size() / 10;
            out.meanFirstUs = caw::stress::stats(us, 0, tenth).meanUs;
            out.meanLastUs = caw::stress::stats(us, us.size() - tenth, us.size()).meanUs;
        }
        // The trend: each callback's share of its own budget (%) against its time (minutes).
        std::vector<double> x(us.size()), y(us.size());
        for (size_t c = 0; c < us.size(); ++c) {
            const int32_t f = meter->frames[static_cast<size_t>(from) + c];
            x[c] = static_cast<double>(startFrame[c]) / r.rate / 60.0;
            y[c] = f > 0 ? 100.0 * us[c] / (1e6 * f / r.rate) : 0.0;
        }
        out.slopePctPerMin = slope(x.data(), y.data(), x.size());
    }
    if (stalled) return failed("the audio device stopped calling back (another app or a route change took it)");
    out.ok = !stopped && out.callbacks > 0;
    out.stopReason = stopped ? "cancelled" : out.callbacks > 0 ? "done" : "error";
    if (!stopped && out.callbacks == 0) out.error = "the audio device ran no callback";
    return out;
}

}  // namespace

std::shared_ptr<Job> makeJob(const CawStressRequest* q, std::string& error) {
    constexpr size_t minimumSize = offsetof(CawStressRequest, work_dir) + sizeof(const char*);
    if (!q || q->struct_size < minimumSize) {
        error = "struct_size";
        return nullptr;
    }
    if (q->kind < CAW_STRESS_PLAIN || q->kind > CAW_STRESS_PROFILE || (q->mode != CAW_STRESS_DSP && q->mode != CAW_STRESS_LIVE) ||
        (q->mode == CAW_STRESS_LIVE && q->kind != CAW_STRESS_PLAIN && q->kind != CAW_STRESS_SUSTAINED) ||
        !(q->seconds >= 0.05 && q->seconds <= 600) || q->threads != 0 || q->quality < 0 || q->quality > 2 ||
        (q->mode == CAW_STRESS_DSP && q->frames != 0 && (q->frames < 16 || q->frames > 8192)) ||
        (q->mode == CAW_STRESS_LIVE && (q->frames < 0 || q->frames > 8192))) {
        error = "bad request";
        return nullptr;
    }
    const bool ramp = q->kind >= CAW_STRESS_RAMP_TRACKS && q->kind <= CAW_STRESS_RAMP_EFFECTS;
    const std::string scenario = q->scenario ? std::string(q->scenario).substr(0, 64) : std::string();
    if (!ramp && !findScenario(benchmarkScenarios(), scenario)) {
        error = "scenario";
        return nullptr;
    }
    auto j = std::make_shared<Job>();
    j->request.scenario = scenario;
    j->scenarioId = ramp ? std::string() : scenario;
    if (!ramp) {
        const std::vector<SuiteScenario> all = benchmarkScenarios();  // alive while its entry is read
        if (const SuiteScenario* s = findScenario(all, scenario)) j->feature = s->feature;
    }
    j->request.kind = static_cast<Kind>(q->kind);
    j->request.seconds = q->seconds;
    j->request.frames = q->mode == CAW_STRESS_DSP ? (q->frames ? q->frames : 256) : q->frames;
    j->request.quality = q->quality;
    j->request.workDir = q->work_dir ? std::string(q->work_dir).substr(0, 4096) : std::string();
    if (q->struct_size >= offsetof(CawStressRequest, play_ahead) + sizeof(int32_t)) j->request.playAhead = q->play_ahead != 0;
    // API 49-52's struct ended at play_ahead plus its tail padding; `reserved` must lie past that size.
    static_assert((offsetof(CawStressRequest, play_ahead) + sizeof(int32_t) + alignof(CawStressRequest) - 1) /
                          alignof(CawStressRequest) * alignof(CawStressRequest) <
                      offsetof(CawStressRequest, reserved) + sizeof(int32_t),
                  "an API 49-52 struct_size must not cover ahead_script");
    // ahead_script lies in API 49-52's tail padding: read only from a struct that reaches past it (`reserved`).
    if (q->struct_size >= offsetof(CawStressRequest, reserved) + sizeof(int32_t)) j->request.aheadScript = q->ahead_script != 0;
    j->mode = q->mode;
    return j;
}

std::string runJob(Job& j) {
    RunResult r;
    if (j.mode == CAW_STRESS_LIVE) {
        r = runLive(j);
    } else {
        r = run(j.request, j.progress, &j.history, &j.cancel);
    }
    std::lock_guard<std::mutex> lock(j.mutex);
    j.result = std::move(r);
    if (j.mode == CAW_STRESS_DSP) {
        j.deviceFrames = j.request.frames;
        j.deviceRate = j.request.rate;
    }
    j.finished = true;
    return resultJson(j);
}

}  // namespace caw::stress

using caw::stress::jobOf;

extern "C" {

char* caw_stress_scenarios(void) try {
    std::string o = "{\"version\":1,\"scenarios\":[";
    const std::vector<caw::stress::SuiteScenario> all = caw::stress::benchmarkScenarios();
    for (size_t k = 0; k < all.size(); ++k)
        o += std::string(k ? "," : "") + "{\"id\":\"" + all[k].id + "\",\"name\":\"" + caw::jsonEscape(all[k].name) +
             "\",\"tier\":\"" + caw::stress::tierName(all[k].tier) + "\",\"feature\":\"" + all[k].feature +
             "\",\"memory_mib\":" + std::to_string(all[k].memoryMiB) + "}";
    o += "],\"ramps\":[";
    const std::pair<const char*, caw::stress::Kind> ramps[] = {{"tracks", caw::stress::Kind::RampTracks},
                                                              {"voices", caw::stress::Kind::RampVoices},
                                                              {"effects", caw::stress::Kind::RampEffects}};
    for (size_t k = 0; k < 3; ++k) {
        o += std::string(k ? "," : "") + "{\"kind\":\"" + ramps[k].first + "\",\"counts\":[";
        const std::vector<int32_t> counts = caw::stress::rampCounts(ramps[k].second);
        for (size_t c = 0; c < counts.size(); ++c) o += (c ? "," : "") + std::to_string(counts[c]);
        o += "]}";
    }
    o += "],\"hold_p99\":" + std::to_string(caw::stress::kHoldP99) + "}";
    return caw::stress::duplicate(o);
} catch (...) {
    return nullptr;
}

int32_t caw_stress_progress(CawJob* job, CawStressProgress* out) try {
    const auto j = jobOf(job);
    if (!j || !out) return 1;
    if (out->struct_size < offsetof(CawStressProgress, over_budget) + sizeof(int64_t)) return 2;
    const caw::stress::Progress& p = j->progress;
    out->permille = p.permille.load(std::memory_order_relaxed);
    out->step = p.step.load(std::memory_order_relaxed);
    out->count = p.count.load(std::memory_order_relaxed);
    out->held = p.held.load(std::memory_order_relaxed);
    out->load = p.load.load(std::memory_order_relaxed);
    out->callbacks = p.callbacks.load(std::memory_order_relaxed);
    out->over_budget = p.overBudget.load(std::memory_order_relaxed);
    return 0;
} catch (...) {
    return 1;
}

int32_t caw_stress_history(CawJob* job, uint32_t from, float* out, int32_t max, uint32_t* next) try {
    const auto j = jobOf(job);
    if (!j) return -1;
    if (!out || max <= 0) {
        if (next) *next = std::min(from, j->history.written());
        return 0;
    }
    return j->history.read(from, out, max, next);
} catch (...) {
    return -1;
}

int32_t caw_stress_result(CawJob* job, CawStressResult* out) try {
    const auto j = jobOf(job);
    if (!j || !out) return 1;
    if (out->struct_size < offsetof(CawStressResult, error) + sizeof(out->error)) return 2;
    std::lock_guard<std::mutex> lock(j->mutex);
    if (!j->finished) return 3;
    const caw::stress::RunResult& r = j->result;
    const bool live = j->mode == CAW_STRESS_LIVE;
    out->ok = r.ok || r.stopReason == "over_budget" ? 1 : 0;
    out->mode = j->mode;
    out->frames = j->deviceFrames;
    out->sample_rate = j->deviceRate;
    out->limit = r.limit;
    out->first_failed = r.firstFailed;
    out->steps = r.steps;
    out->xruns = j->xruns;
    out->callback_core = j->callbackCore;
    out->budget_us = r.budgetUs;
    out->mean_us = r.meanUs;
    out->p99_us = r.p99Us;
    out->worst_us = r.worstUs;
    out->worst_at_s = r.worstAtS;
    out->mean_first_us = r.meanFirstUs;
    out->mean_last_us = r.meanLastUs;
    out->seconds = r.seconds;
    out->callbacks = r.callbacks;
    out->over_budget = r.overBudget;
    out->dropouts = live && j->xruns >= 0 ? j->xruns : r.overBudget;
    std::memset(out->stop_reason, 0, sizeof out->stop_reason);
    std::strncpy(out->stop_reason, r.stopReason.c_str(), sizeof out->stop_reason - 1);
    std::memset(out->error, 0, sizeof out->error);
    std::strncpy(out->error, r.error.c_str(), sizeof out->error - 1);
    return 0;
} catch (...) {
    return 1;
}

int32_t caw_stress_costs(CawJob* job, CawStressCost* out, int32_t max) try {
    const auto j = jobOf(job);
    if (!j) return -1;
    std::lock_guard<std::mutex> lock(j->mutex);
    if (!j->finished) return -1;
    const std::vector<caw::stress::CostRow>& rows = j->result.costs;
    for (int32_t k = 0; out && k < max && k < static_cast<int32_t>(rows.size()); ++k) {
        CawStressCost& c = out[k];
        std::memset(c.id, 0, sizeof c.id);
        std::strncpy(c.id, rows[static_cast<size_t>(k)].id.c_str(), sizeof c.id - 1);
        c.ns = rows[static_cast<size_t>(k)].ns;
        c.pct = static_cast<float>(rows[static_cast<size_t>(k)].pct);
        c.ran_pct = static_cast<float>(rows[static_cast<size_t>(k)].ranPct);
        c.instances = rows[static_cast<size_t>(k)].instances;
        c.modulator = rows[static_cast<size_t>(k)].modulator ? 1 : 0;
    }
    return static_cast<int32_t>(rows.size());
} catch (...) {
    return -1;
}

}  // extern "C"

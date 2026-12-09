// The Benchmark's timed runs: each on its own Engine (shedding off, its own profile, the mix pool on Auto as the app's), timed like caw_bench's suite.
#include "stress_run.h"

#include <algorithm>
#include <chrono>
#include <thread>
#include <cmath>
#include <limits>
#include <map>

#include "component_chain.h"
#include "engine.h"
#include "thread_tuning.h"

namespace caw::stress {

namespace {

using Clock = std::chrono::steady_clock;

bool cancelled(const std::atomic<int32_t>* cancel) noexcept {
    return cancel && cancel->load(std::memory_order_relaxed) != 0;
}

// A scenario's project; false (and `error`) when it can't be made.
bool scenarioProject(const std::string& id, const std::string& dir, ProjectSpec& out, std::string& error) {
    const std::vector<SuiteScenario> all = benchmarkScenarios();
    const SuiteScenario* s = findScenario(all, id);
    if (!s) {
        error = "no scenario '" + id + "'";
        return false;
    }
    return makeScenario(*s, dir, out, error);  // the WAV-writing ones need the work folder
}

// A fresh engine set up as the Benchmark measures: the quality asked, nothing shed, the mix pool as the app's live
// device has it (Engine::useBenchmarkMixPool: MixPool::defaultWorkers(), Auto) unless `serial` (Profile), the project applied (0.25 s stopped,
// as caw_bench's suite does), then playing, and the warm-up played untimed (warmUp below).
// With play-ahead on, each callback waits for its deadline, as a device's does: the ahead thread has the time between
// callbacks it has on a device (back to back, ring-only callbacks would drain the rings far faster than real time and
// underrun). Off, callbacks run back to back as before.
struct RealTime {
    RealTime(const Engine& e, int frames)
        : on(e.playAhead()), period(static_cast<int64_t>(1e9 * frames / e.sampleRate())), next(Clock::now()) {}
    void wait() {
        if (!on) return;
        std::this_thread::sleep_until(next);
        next += period;
    }
    bool on;
    std::chrono::nanoseconds period;
    Clock::time_point next;
};

bool prepare(Engine& e, const ProjectSpec& p, const RunRequest& r, bool serial, std::vector<float>& l,
             std::vector<float>& rr, std::string& error) {
    e.setQuality(r.quality);
    e.setShedding(false);
    if (r.playAhead) e.setPlayAhead(true);
    // A profile measures each part's live work, so nothing renders ahead from the start: with a 10 ms quiet time
    // tracks would otherwise go ahead in the warm-up, and profiling only stops new ones.
    if (serial) e.setPlayAhead(false);
    if (serial) e.setMixParallel(Engine::MixParallel::Never);
    else e.useBenchmarkMixPool();  // offline workers on Auto; serial while a live device runs (engine.h)
    const std::string warn = e.setProject(p);
    if (warn.find("\"ok\":true") == std::string::npos) {
        error = "the project did not load: " + warn.substr(0, 300);
        return false;
    }
    for (int c = 0; c < r.rate / 4 / r.frames; ++c) e.process(l.data(), rr.data(), r.frames);
    e.play();
    return true;
}

// After Play, untimed: the warm-up's callbacks, each reported as a device callback's load (so Auto decides and
// settles before the timed span), the first one's time kept apart. Returns false when cancelled.
bool warmUp(Engine& e, const RunRequest& r, bool pool, std::vector<float>& l, std::vector<float>& rr, RunResult& out,
            const std::atomic<int32_t>* cancel) {
    const double budgetUs = 1e6 * r.frames / r.rate;
    // Play-ahead: tracks go ahead after 3 s untouched and a lead; the timed span starts once they have.
    const double warm = r.playAhead ? std::max(warmupSeconds(pool), 4.0) : warmupSeconds(pool);
    const int64_t calls = std::max<int64_t>(1, static_cast<int64_t>(warm * r.rate / r.frames));
    RealTime pace(e, r.frames);
    for (int64_t c = 0; c < calls; ++c) {
        if (cancelled(cancel)) return false;
        pace.wait();
        const auto t0 = Clock::now();
        e.process(l.data(), rr.data(), r.frames);
        const double took = std::chrono::duration<double, std::micro>(Clock::now() - t0).count();
        if (c == 0) out.firstCallbackUs = took;
        e.reportLoad(took / budgetUs, r.frames, r.frames);
    }
    out.warmupS = static_cast<double>(calls) * r.frames / r.rate;
    return true;
}

// The calling thread's core and its clock, before or after the timed span.
void readCore(int32_t& core, int64_t& khz, int64_t& maxKHz) {
    core = tuning::currentCpu();
    const tuning::CoreClock c = tuning::coreClock(core);
    khz = c.currentKHz;
    if (c.maxKHz > maxKHz) maxKHz = c.maxKHz;
}

void fill(RunResult& out, const std::vector<double>& us, int64_t n, const RunRequest& r) {
    const SuiteStats s = stats(us, 0, static_cast<size_t>(n));
    out.meanUs = s.meanUs;
    out.p99Us = s.p99Us;
    out.worstUs = s.maxUs;
    out.spikes = static_cast<int64_t>(s.spikes);
    out.worstAtS = out.warmupS + static_cast<double>(s.maxAt) * r.frames / r.rate;  // from Play
    out.callbacks = n;
    out.overBudget = 0;
    for (int64_t c = 0; c < n; ++c)
        if (us[static_cast<size_t>(c)] > out.budgetUs) ++out.overBudget;
    out.seconds = static_cast<double>(n) * r.frames / r.rate;
    if (n >= 20) {
        const size_t tenth = static_cast<size_t>(n) / 10;
        out.meanFirstUs = stats(us, 0, tenth).meanUs;
        out.meanLastUs = stats(us, static_cast<size_t>(n) - tenth, static_cast<size_t>(n)).meanUs;
    }
    // The trend: each callback's share of the budget (%) against its time (minutes).
    std::vector<double> x(static_cast<size_t>(n)), y(static_cast<size_t>(n));
    for (int64_t c = 0; c < n; ++c) {
        x[static_cast<size_t>(c)] = static_cast<double>(c) * r.frames / r.rate / 60.0;
        y[static_cast<size_t>(c)] = out.budgetUs > 0 ? 100.0 * us[static_cast<size_t>(c)] / out.budgetUs : 0.0;
    }
    out.slopePctPerMin = slope(x.data(), y.data(), x.size());
}

int64_t callsFor(double seconds, const RunRequest& r) {
    return std::max<int64_t>(1, static_cast<int64_t>(seconds * r.rate / r.frames));
}

void setSpan(Progress& p, int32_t from, int32_t to) {
    p.spanFrom = from;
    p.spanTo = to;
    p.permille.store(from, std::memory_order_relaxed);
}

}  // namespace

double warmupSeconds(bool pool) noexcept {
    return kWarmupSeconds + (pool ? Engine::kMixParallelSeconds + Engine::kMixSettleSeconds : 0.0);
}

double slope(const double* x, const double* y, size_t n) noexcept {
    if (n < 2) return 0;
    double mx = 0, my = 0;
    for (size_t i = 0; i < n; ++i) mx += x[i], my += y[i];
    mx /= static_cast<double>(n);
    my /= static_cast<double>(n);
    double sxy = 0, sxx = 0;
    for (size_t i = 0; i < n; ++i) {
        sxy += (x[i] - mx) * (y[i] - my);
        sxx += (x[i] - mx) * (x[i] - mx);
    }
    return sxx > 0 && std::isfinite(sxy / sxx) ? sxy / sxx : 0.0;
}

void LoadHistory::push(float load) noexcept {
    const uint32_t at = written_.load(std::memory_order_relaxed);
    points_[at % kCapacity].store(load, std::memory_order_relaxed);
    written_.store(at + 1, std::memory_order_release);
}

int32_t LoadHistory::read(uint32_t from, float* out, int32_t max, uint32_t* next) const noexcept {
    const uint32_t end = written();
    if (from > end) from = end;
    if (end - from > kCapacity) from = end - kCapacity;  // overwritten: the oldest still kept
    int32_t n = 0;
    while (from < end && n < max) out[n++] = points_[from++ % kCapacity].load(std::memory_order_relaxed);
    if (next) *next = from;
    return n;
}

int64_t timeCallbacks(Engine& e, int frames, int64_t calls, double* us, float* l, float* r, Progress* progress,
                      LoadHistory* history, const std::atomic<int32_t>* cancel, PartProfile* parts,
                      uint64_t* partNs) noexcept {
    const double budgetUs = 1e6 * frames / e.sampleRate();
    const int64_t pointFrames = std::max<int64_t>(1, static_cast<int64_t>(e.sampleRate() / 10));  // a history point per 100 ms of audio
    int64_t framesInPoint = 0;
    double usInPoint = 0;
    int64_t c = 0;
    RealTime pace(e, frames);
    for (; c < calls; ++c) {
        if (cancelled(cancel)) break;
        pace.wait();
        const auto t0 = Clock::now();
        e.process(l, r, frames);
        const double took = std::chrono::duration<double, std::micro>(Clock::now() - t0).count();
        us[c] = took;
        if (parts && partNs) {
            for (int k = 0; k < kPartCount; ++k) {
                partNs[c * kPartCount + k] = parts->ns[k];
                parts->ns[k] = 0;
            }
        }
        e.reportLoad(took / budgetUs, frames, frames);  // as a device callback (caw_bench --mode auto)
        framesInPoint += frames;
        usInPoint += took;
        if (progress) {
            progress->callbacks.fetch_add(1, std::memory_order_relaxed);
            if (took > budgetUs) progress->overBudget.fetch_add(1, std::memory_order_relaxed);
        }
        if (framesInPoint >= pointFrames) {
            const float load = static_cast<float>(usInPoint / (1e6 * static_cast<double>(framesInPoint) / e.sampleRate()));
            if (history) history->push(load);
            if (progress) {
                progress->load.store(load, std::memory_order_relaxed);
                const int64_t span = progress->spanTo - progress->spanFrom;
                progress->permille.store(static_cast<int32_t>(progress->spanFrom + span * (c + 1) / calls), std::memory_order_relaxed);
            }
            framesInPoint = 0;
            usInPoint = 0;
        }
    }
    return c;
}

bool rampCapRefusal(const std::string& why) {
    // The engine's words (engine.cpp): "native components; at most 256 can run", and its memory budgets ("this
    // device's memory budget allows at most", "budget is", "project-state memory budget", "budget of").
    return why.find("native components; at most") != std::string::npos || why.find("budget") != std::string::npos;
}

std::string rampCapReason(const std::string& refused, int32_t count) {
    // The engine's own words only (1.1.2: the owner's Benchmark showed the whole refused load, which read as a
    // failure): `"error":"..."` out of a refused load's JSON, else the text as it is.
    std::string why = refused;
    const std::string key = "\"error\":\"";
    if (const size_t at = refused.find(key); at != std::string::npos) {
        const size_t from = at + key.size(), to = refused.find('"', from);
        why = refused.substr(from, to == std::string::npos ? std::string::npos : to - from);
    }
    return "the engine's own limit, not this device's: at " + std::to_string(count) + ", " + why;
}

RampOutcome rampSearch(const std::vector<int32_t>& counts, const std::function<int(int32_t)>& step) {
    RampOutcome o;
    for (const int32_t n : counts) {
        ++o.steps;
        const int held = step(n);
        if (held < 0) {
            o.stopped = true;
            return o;
        }
        if (held == kRampCapped) {
            o.cappedAt = n;
            return o;  // the engine's own limit: nothing above it can run
        }
        if (!held) {
            o.firstFailed = n;
            break;
        }
        o.limit = n;
    }
    // Between the last count that held and the first that didn't, halve the gap (never above the failed one).
    while (o.firstFailed > 0 && o.firstFailed - o.limit > 1) {
        const int32_t n = o.limit + (o.firstFailed - o.limit) / 2;
        ++o.steps;
        const int held = step(n);
        if (held < 0) {
            o.stopped = true;
            return o;
        }
        if (held == 1) o.limit = n;
        else o.firstFailed = n;  // over budget, or (rarely, between two counts) refused: it doesn't run either way
    }
    return o;
}

std::vector<int32_t> rampCounts(Kind kind) {
    switch (kind) {
        case Kind::RampTracks: return {1, 2, 4, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128};
        case Kind::RampVoices: return {1, 2, 4, 8, 12, 16, 24, 32, 48, 64};
        case Kind::RampEffects: return {1, 2, 4, 8, 12, 16, 24, 32, 48, 64};
        default: return {};
    }
}

ProjectSpec rampProject(Kind kind, int32_t n) {
    if (kind == Kind::RampTracks) return bigSong(n, false);  // the typical song's tracks, buses, master and LFOs
    if (kind == Kind::RampVoices) return flagshipVoices(n);
    return effectsChain(n);
}

std::vector<PartRow> partRows(const uint64_t* partNs, int64_t calls) {
    std::vector<PartRow> rows;
    if (!partNs || calls <= 0) return rows;
    uint64_t all = 0;
    for (int64_t i = 0; i < calls * kPartCount; ++i) all += partNs[i];
    std::vector<double> us(static_cast<size_t>(calls));
    for (int k = 0; k < kPartCount; ++k) {
        uint64_t sum = 0;
        for (int64_t c = 0; c < calls; ++c) {
            const uint64_t v = partNs[c * kPartCount + k];
            sum += v;
            us[static_cast<size_t>(c)] = 1e-3 * static_cast<double>(v);
        }
        PartRow r;
        r.part = static_cast<Part>(k);
        r.pct = all > 0 ? 100.0 * static_cast<double>(sum) / static_cast<double>(all) : 0.0;
        r.meanUs = 1e-3 * static_cast<double>(sum) / static_cast<double>(calls);
        r.p99Us = stats(us, 0, us.size()).p99Us;
        rows.push_back(r);
    }
    return rows;
}

std::vector<CostRow> profileCosts(const ChainProfile& profile, uint64_t totalNs, int64_t callbacks) {
    struct Sum { uint64_t ns = 0, ran = 0, calls = 0; int n = 0; bool modulator = false; };
    std::map<std::string, Sum> byId;
    uint64_t inComponents = 0;
    for (uint32_t s = 0; s < profile.used; ++s) {
        const ChainProfile::Slot& x = profile.slots[s];
        Sum& g = byId[x.id ? *x.id : std::string("?")];
        g.ns += x.ns;
        g.ran += x.ran;
        g.calls += x.calls;
        g.n += 1;
        g.modulator = g.modulator || x.modulator;
        inComponents += x.ns;
    }
    const double per = callbacks > 0 ? 1.0 / static_cast<double>(callbacks) : 0.0;
    const double total = totalNs > 0 ? static_cast<double>(totalNs) : 1.0;
    std::vector<CostRow> rows;
    const uint64_t host = totalNs - std::min(totalNs, inComponents);
    rows.push_back({"host", static_cast<uint64_t>(host * per), 100.0 * host / total, 100.0, 1, false});
    for (const auto& [id, g] : byId)
        rows.push_back({id, static_cast<uint64_t>(g.ns * per), 100.0 * g.ns / total, g.calls ? 100.0 * g.ran / g.calls : 0.0, g.n,
                        g.modulator});
    std::sort(rows.begin(), rows.end(), [](const CostRow& a, const CostRow& b) { return a.ns > b.ns; });
    return rows;
}

RunResult run(const RunRequest& r, Progress& progress, LoadHistory* history, const std::atomic<int32_t>* cancel) {
    RunResult out;
    out.budgetUs = 1e6 * r.frames / r.rate;
    if (r.frames < 16 || r.frames > 8192 || !(r.seconds >= 0.05 && r.seconds <= 600) || r.rate < 8000 || r.rate > 192000 ||
        r.quality < 0 || r.quality > 2) {
        out.stopReason = "error";
        out.error = "bad request: frames 16..8192, seconds 0.05..600, quality 0..2";
        return out;
    }
    std::vector<float> l(static_cast<size_t>(r.frames)), rr(static_cast<size_t>(r.frames));
    auto failed = [&](const std::string& why) {
        out.ok = false;
        out.stopReason = "error";
        out.error = why;
        return out;
    };

    if (r.kind == Kind::RampTracks || r.kind == Kind::RampVoices || r.kind == Kind::RampEffects) {
        const std::vector<int32_t> counts = rampCounts(r.kind);
        const int64_t calls = callsFor(r.seconds, r);
        std::vector<double> us(static_cast<size_t>(calls)), heldUs;
        int64_t heldN = 0;
        RunResult heldStep;  // the last step that held: its warm-up, first callback, core and pool
        const int32_t expected = static_cast<int32_t>(counts.size()) + 4;
        std::string error;
        const RampOutcome o = rampSearch(counts, [&](int32_t n) -> int {
            if (cancelled(cancel)) return -1;
            const int32_t s = progress.step.load(std::memory_order_relaxed);
            setSpan(progress, std::min(990, 1000 * s / expected), std::min(990, 1000 * (s + 1) / expected));
            progress.count.store(n, std::memory_order_relaxed);
            Engine e(r.rate);
            std::string refused;
            if (!prepare(e, rampProject(r.kind, n), r, false, l, rr, refused)) {
                // Past the engine's budget (its component cap, its memory) after a count that ran: the ramp's end.
                if ((heldN > 0 || n > counts.front()) && rampCapRefusal(refused)) {
                    out.cappedBy = rampCapReason(refused, n);
                    return kRampCapped;
                }
                error = refused;
                return -1;
            }
            RunResult step;
            if (!warmUp(e, r, true, l, rr, step, cancel)) return -1;
            readCore(step.coreStart, step.khzStart, step.maxKHz);
            const uint64_t pooledFrom = e.mixPooledCallbacks(), offloadFrom = e.mixOffloadCallbacks();
            const int64_t done = timeCallbacks(e, r.frames, calls, us.data(), l.data(), rr.data(), &progress, history, cancel);
            step.mixPooledPct = done > 0 ? 100.0 * static_cast<double>(e.mixPooledCallbacks() - pooledFrom) / static_cast<double>(done) : 0.0;
            step.offloadPct = done > 0 ? 100.0 * static_cast<double>(e.mixOffloadCallbacks() - offloadFrom) / static_cast<double>(done) : 0.0;
            readCore(step.coreEnd, step.khzEnd, step.maxKHz);
            step.mixWorkers = e.mixWorkers();
            step.mixActive = e.mixActiveWorkers();
            progress.step.fetch_add(1, std::memory_order_relaxed);
            if (done < calls) return -1;  // cancelled mid-step
            SuiteStats st = stats(us, 0, static_cast<size_t>(done));
            bool held = st.p99Us <= out.budgetUs * kHoldP99;
            if (!held) {
                // Over budget: timed once more on the same engine before the count counts as over, so a one-off stall
                // (another process, an interrupt: a short step's p99 is one or two callbacks) doesn't end the ramp.
                // A count really over budget is over twice.
                std::vector<double> again(us.size());
                const int64_t redo = timeCallbacks(e, r.frames, calls, again.data(), l.data(), rr.data(), &progress, history, cancel);
                if (redo < calls) return -1;
                const SuiteStats st2 = stats(again, 0, static_cast<size_t>(redo));
                if (st2.p99Us <= out.budgetUs * kHoldP99) {
                    us = std::move(again);
                    st = st2;
                    held = true;
                }
            }
            if (held) {
                heldUs = us;
                heldN = done;
                heldStep = step;
                progress.held.store(std::max(progress.held.load(std::memory_order_relaxed), n), std::memory_order_relaxed);
            }
            return held ? 1 : 0;
        });
        if (!error.empty()) return failed(error);
        out.limit = o.limit;
        out.firstFailed = o.firstFailed;
        out.steps = o.steps;
        if (heldN > 0) {
            out.firstCallbackUs = heldStep.firstCallbackUs;
            out.warmupS = heldStep.warmupS;
            out.coreStart = heldStep.coreStart, out.coreEnd = heldStep.coreEnd;
            out.khzStart = heldStep.khzStart, out.khzEnd = heldStep.khzEnd, out.maxKHz = heldStep.maxKHz;
            out.mixWorkers = heldStep.mixWorkers, out.mixActive = heldStep.mixActive, out.mixPooledPct = heldStep.mixPooledPct;
            out.offloadPct = heldStep.offloadPct;
            fill(out, heldUs, heldN, r);
        }
        out.ok = !o.stopped;
        out.stopReason = o.stopped ? "cancelled" : o.firstFailed > 0 ? "over_budget" : o.cappedAt > 0 ? "capped" : "done";
        if (o.cappedAt <= 0) out.cappedBy.clear();
        progress.permille.store(1000, std::memory_order_relaxed);
        return out;
    }

    ProjectSpec p;
    std::string error;
    if (!scenarioProject(r.scenario, r.workDir, p, error)) return failed(error);
    Engine e(r.rate);
    const bool serial = r.kind == Kind::Profile;
    if (!prepare(e, p, r, serial, l, rr, error)) return failed(error);
    const int64_t calls = callsFor(r.seconds, r);
    std::vector<double> us(static_cast<size_t>(calls));
    std::unique_ptr<ChainProfile> profile;
    setSpan(progress, 0, 1000);
    if (!warmUp(e, r, !serial, l, rr, out, cancel)) {
        out.stopReason = "cancelled";
        return out;
    }
    if (r.kind == Kind::Profile) {
        // 1 s in all before the profile starts, as before the warm-up was every run's.
        const int extra = static_cast<int>((1.0 - out.warmupS) * r.rate / r.frames);
        for (int c = 0; c < extra && !cancelled(cancel); ++c) e.process(l.data(), rr.data(), r.frames);
        out.warmupS += std::max(0, extra) * static_cast<double>(r.frames) / r.rate;
        profile = std::make_unique<ChainProfile>();
        e.setProfile(profile.get());
    }
    std::vector<uint64_t> partNs(profile ? static_cast<size_t>(calls) * kPartCount : 0);
    if (profile) profile->parts = PartProfile{};  // the warm-up's are not the timed span's
    readCore(out.coreStart, out.khzStart, out.maxKHz);
    const uint64_t pooledFrom = e.mixPooledCallbacks(), offloadFrom = e.mixOffloadCallbacks();
    const AheadMark aheadFrom = aheadMark(e);
    int64_t n = 0;
    if (r.aheadScript && r.playAhead && r.kind == Kind::Plain) {
        // The Play-ahead check's script: the span timed in pieces, each action applied between two callbacks.
        AheadScript script(p, static_cast<double>(calls) * r.frames / r.rate, r.rate);
        while (n < calls && !cancelled(cancel)) {
            const double at = script.nextAt();
            const int64_t due = std::isfinite(at) ? std::clamp<int64_t>(static_cast<int64_t>(std::ceil(at * r.rate / r.frames)), n, calls) : calls;
            if (due > n) {
                setSpan(progress, static_cast<int32_t>(1000 * n / calls), static_cast<int32_t>(1000 * due / calls));
                const int64_t want = due - n;
                const int64_t ran = timeCallbacks(e, r.frames, want, us.data() + n, l.data(), rr.data(), &progress, history, cancel);
                n += ran;
                if (ran < want) break;  // cancelled
            }
            if (n < calls) script.apply(e, static_cast<double>(n) * r.frames / r.rate, n);
        }
        script.close(e);
        out.aheadEvents = script.finish(us.data(), n, nullptr, r.frames);
    } else {
        n = timeCallbacks(e, r.frames, calls, us.data(), l.data(), rr.data(), &progress, history, cancel,
                          profile ? &profile->parts : nullptr, profile ? partNs.data() : nullptr);
    }
    readCore(out.coreEnd, out.khzEnd, out.maxKHz);
    out.mixWorkers = e.mixWorkers();
    out.mixActive = e.mixActiveWorkers();
    out.mixPooledPct = n > 0 ? 100.0 * static_cast<double>(e.mixPooledCallbacks() - pooledFrom) / static_cast<double>(n) : 0.0;
    out.offloadPct = n > 0 ? 100.0 * static_cast<double>(e.mixOffloadCallbacks() - offloadFrom) / static_cast<double>(n) : 0.0;
    aheadDelta(e, aheadFrom, out, static_cast<double>(n) * r.frames / r.rate);
    e.setProfile(nullptr);
    if (n > 0) fill(out, us, n, r);
    if (profile && n > 0) {
        uint64_t totalNs = 0;
        for (int64_t c = 0; c < n; ++c) totalNs += static_cast<uint64_t>(us[static_cast<size_t>(c)] * 1000.0);
        out.costs = profileCosts(*profile, totalNs, n);
        out.parts = partRows(partNs.data(), n);
    }
    out.ok = n == calls;
    out.stopReason = n == calls ? "done" : "cancelled";
    progress.permille.store(1000, std::memory_order_relaxed);
    return out;
}

AheadMark aheadMark(const Engine& e) noexcept {
    const Engine::AheadStats st = e.aheadStats();
    static_assert(Engine::kAheadCauses == kAheadCauseCount, "the stress result's causes are the Engine's");
    AheadMark m{st.underruns, st.workNs, st.workFrames};
    std::copy(st.causes, st.causes + kAheadCauseCount, m.causes);
    m.leads = st.leads;
    m.discarded = st.discardedFrames;
    m.handBacks = st.handBacks;
    m.stageEdits = st.stageEdits;
    return m;
}

void aheadDelta(Engine& e, const AheadMark& from, RunResult& out, double playedSeconds) {
    const Engine::AheadStats st = e.aheadStats();
    out.aheadTracks = st.tracks;
    out.aheadUnderruns = st.underruns - from.underruns;
    out.aheadLoadUs = playedSeconds > 0 ? (static_cast<double>(st.workNs - from.workNs) / 1000.0) / playedSeconds : 0.0;
    for (int k = 0; k < Engine::kAheadCauses; ++k) out.aheadCauses[k] = st.causes[k] - from.causes[k];
    out.aheadLeads = st.leads - from.leads;
    out.aheadDiscarded = st.discardedFrames - from.discarded;
    out.aheadHandBacks = st.handBacks - from.handBacks;
    if (e.playAhead())
        for (auto& [layer, why] : e.aheadReasons())
            if (why != "ahead") out.aheadLive.emplace_back(layer, why);
}

// The script's actions (AheadScript): what each does.
namespace {
enum ScriptAction : int { kStop = 0, kPlay, kEdit, kUnmute, kSeek };
constexpr double kRestartGapSeconds = 0.25, kUnmuteSeconds = 0.5, kEventWorstSeconds = 1.0;

// A track the edit may move: not a folder, with an instrument and an effect that names a value.
const ComponentSpec* editable(const LayerSpec& l) {
    if (l.folder || !l.hasInstrument) return nullptr;
    for (const ComponentSpec& c : l.components)
        for (const auto& [param, value] : c.params)
            if (param != "mode") return &c;
    return nullptr;
}
}  // namespace

AheadScript::AheadScript(const ProjectSpec& project, double seconds, int rate) : project_(project), rate_(rate) {
    loopSteps_ = static_cast<double>(std::max(1, project.loopBars)) * std::max(1, project.beatsPerBar) * 4;
    const double third = seconds / 3, half = seconds / 2, twoThirds = 2 * seconds / 3;
    actions_ = {{third, kStop}, {third + kRestartGapSeconds, kPlay}, {half, kEdit}, {half + kUnmuteSeconds, kUnmute},
                {twoThirds, kSeek}};
}

double AheadScript::nextAt() const noexcept {
    return next_ < actions_.size() ? actions_[next_].at : std::numeric_limits<double>::infinity();
}

void AheadScript::endEdit(Engine& e) {
    if (events_.empty()) return;
    // Every window: why the tracks not ahead at its end stay live (the phone's "13 -> 5 after a seek").
    std::vector<std::pair<std::string, int>>& live = events_.back().liveAfter;
    for (const auto& [layer, why] : e.aheadReasons()) {
        if (why == "ahead") continue;
        auto it = std::find_if(live.begin(), live.end(), [&](const auto& x) { return x.first == why; });
        if (it == live.end()) live.emplace_back(why, 1);
        else ++it->second;
    }
    if (events_.back().name != "edit" || events_.back().track.empty()) return;
    for (const auto& [layer, why] : e.aheadReasons())
        if (layer == events_.back().track) events_.back().trackWhyEnd = why;
}

void AheadScript::begin(Engine& e, const char* name, double atS, int64_t call) {
    endEdit(e);
    AheadEvent ev;
    ev.name = name;
    ev.atS = atS;
    ev.tracksBefore = e.aheadStats().tracks;
    events_.push_back(ev);
    eventCall_.push_back(call);
    marks_.push_back(aheadMark(e));
}

void AheadScript::edit(Engine& e) {
    // The tracks ahead now, in the project's order: the first with an effect value is edited, the next muted.
    std::vector<std::string> ahead;
    const std::vector<std::pair<std::string, std::string>> reasons = e.aheadReasons();
    for (const auto& [layer, why] : reasons)
        if (why == "ahead") ahead.push_back(layer);
    auto isAhead = [&](const std::string& id) { return std::find(ahead.begin(), ahead.end(), id) != ahead.end(); };
    const LayerSpec* edited = nullptr;
    for (int pass = 0; pass < 2 && !edited; ++pass)  // a track ahead first; any track with an effect value else
        for (const LayerSpec& l : project_.layers)
            if (editable(l) && (pass == 1 || isAhead(l.id))) {
                edited = &l;
                break;
            }
    AheadEvent& ev = events_.back();
    if (edited) {
        const ComponentSpec* c = editable(*edited);
        uint32_t index = 0;
        while (&edited->components[index] != c) ++index;
        for (const auto& [param, value] : c->params) {
            if (param == "mode") continue;
            // As the app's knob does before a value (a device edit: a track ahead alone with stages takes it at that
            // device, with no drain; elsewhere it is the track's touch).
            e.playAheadDeviceIntent(edited->id, index, Engine::AheadIntent::Edit);
            e.setComponentParam(edited->id, index, param, value + std::max(0.01, 0.05 * std::fabs(value)));
            break;
        }
        ev.track = edited->id;
        ev.trackAhead = isAhead(edited->id);
        for (const auto& [layer, why] : reasons)
            if (layer == edited->id) ev.trackWhy = why;
    }
    for (int pass = 0; pass < 2 && !muted_; ++pass)  // another track ahead; the edited one else
        for (const LayerSpec& l : project_.layers)
            if (!l.folder && l.hasInstrument && isAhead(l.id) && (pass == 1 || &l != edited)) {
                muted_ = &l;
                break;
            }
    if (muted_) {
        e.setLayerMix(muted_->id, muted_->volume, muted_->pan, true, muted_->solo);
        ev.muted = muted_->id;
    }
}

void AheadScript::apply(Engine& e, double atS, int64_t call) {
    for (; next_ < actions_.size() && actions_[next_].at <= atS; ++next_) {
        switch (actions_[next_].what) {
            case kStop:
                begin(e, "restart", atS, call);
                e.stop();
                break;
            case kPlay:
                e.play();
                break;
            case kEdit:
                begin(e, "edit", atS, call);
                edit(e);
                break;
            case kUnmute:
                if (muted_) e.setLayerMix(muted_->id, muted_->volume, muted_->pan, muted_->mute, muted_->solo);
                break;
            case kSeek:
                begin(e, "seek", atS, call);
                e.play(loopSteps_ / 2);  // a jump while playing
                break;
            default:
                break;
        }
    }
}

void AheadScript::close(Engine& e) {
    endEdit(e);
    end_ = aheadMark(e);
    tracksEnd_ = e.aheadStats().tracks;
}

std::vector<AheadEvent> AheadScript::finish(const double* us, int64_t n, const int64_t* startFrame, int frames) {
    const AheadMark& end = end_;
    const int tracksEnd = tracksEnd_;
    auto start = [&](int64_t c) { return startFrame ? startFrame[c] : c * static_cast<int64_t>(frames); };
    for (size_t k = 0; k < events_.size(); ++k) {
        AheadEvent& ev = events_[k];
        const AheadMark& from = marks_[k];
        const AheadMark& to = k + 1 < marks_.size() ? marks_[k + 1] : end;
        ev.tracksAfter = k + 1 < events_.size() ? events_[k + 1].tracksBefore : tracksEnd;
        ev.reRendered = 0;
        for (int c = 0; c < kAheadCauseCount; ++c) {
            ev.causes[c] = to.causes[c] - from.causes[c];
            ev.reRendered += ev.causes[c];
        }
        ev.leads = to.leads - from.leads;
        ev.handBacks = to.handBacks - from.handBacks;
        ev.underruns = to.underruns - from.underruns;
        ev.discarded = to.discarded - from.discarded;
        ev.staged = to.stageEdits - from.stageEdits;
        const int64_t c0 = eventCall_[k];
        if (c0 < 0 || c0 >= n) continue;
        const int64_t window = static_cast<int64_t>(kEventWorstSeconds * rate_);
        for (int64_t c = c0; c < n && start(c) - start(c0) < window; ++c)
            if (us[c] > ev.worstUs) {
                ev.worstUs = us[c];
                ev.worstAfterMs = 1000.0 * static_cast<double>(start(c) - start(c0)) / rate_;
            }
    }
    return events_;
}

}  // namespace caw::stress

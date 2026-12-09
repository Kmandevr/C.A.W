// Play-ahead's thread: renders the tracks the callback handed over into their rings, and lets go when asked.
#include "play_ahead.h"

#include <array>

#include <algorithm>
#include <chrono>

#include "fp_mode.h"
#include "thread_tuning.h"

namespace caw {

std::atomic<uint64_t> PlayAhead::loopsForTest{0};
std::atomic<bool> PlayAhead::coldOffForTest{false};

namespace {
thread_local int tProducer = 0;  // PlayAhead::run's id on a producer thread
thread_local tuning::Napper* tNapper = nullptr;  // PlayAhead::run's napper on a producer thread
}

int PlayAhead::currentProducer() noexcept { return tProducer; }

void PlayAhead::nap(int64_t ns) noexcept {
    if (tNapper) tuning::nap(tNapper, ns);
    else std::this_thread::sleep_for(std::chrono::nanoseconds(ns));
}

PlayAhead::PlayAhead(int64_t depth, int64_t lead, bool thread, RenderFn render, void* ctx, int64_t history, int producers)
    : depth_(std::max<int64_t>(depth, 4 * AheadTrack::kBlock)), lead_(std::max<int64_t>(lead, 2 * AheadTrack::kBlock)),
      history_(std::max<int64_t>(0, history)), render_(render), ctx_(ctx), tracks_(new AheadTrack[kTracks]) {
    for (int i = 0; i < kTracks; ++i) {
        tracks_[i].allocate(depth_, history_.load(std::memory_order_relaxed));
        tracks_[i].index = i;
    }
    if (thread) {
        const int want = std::clamp(producers, 1, kMaxProducers);
        extraReports_.reset(new tuning::AheadReport[static_cast<size_t>(std::max(1, want - 1))]);
        thread_ = std::thread([this] { run(0); });  // as before: a failure here throws with nothing started
        // The others as far as the system lets (a thread or memory limit): those started are the producers (thread 0
        // reads the count for busy(), an atomic it may see grow).
        int started = 1;
        try {
            extra_.reserve(static_cast<size_t>(want - 1));
            for (int k = 1; k < want; ++k, ++started) {
                extra_.emplace_back([this, k] { run(k); });
                producers_.store(started + 1, std::memory_order_relaxed);
            }
        } catch (...) {
        }
    } else {  // tests: filled on the calling thread
        prefaultAll();
    }
}

// Every ring's first 2 x depth frames and records written (AheadTrack::prefault), then tracks may go ahead.
void PlayAhead::prefaultAll() noexcept {
    for (int i = 0; i < kTracks; ++i) {
        AheadTrack& t = tracks_[i];
        t.prefault(2 * t.size, 2 * t.metaSize, 0);
    }
    ready_.store(true, std::memory_order_release);
}

void PlayAhead::resizeHistory(int64_t history) {
    history = std::max<int64_t>(0, history);
    collectRings();
    // Every ring gets new arrays (any not taken yet are replaced): a ring's own size is the callback's to know, and
    // Engine::setAheadMemoryBudget calls this only when the history changes. All are made first, so a failed
    // allocation (it throws) publishes nothing: the history and the rings stay as they were and a retry is not skipped.
    std::array<std::unique_ptr<AheadTrack::Rings>, kTracks> made;
    for (auto& m : made) {
        m = std::make_unique<AheadTrack::Rings>(depth_, history);
        m->prefault(depth_);
    }
    for (int i = 0; i < kTracks; ++i)
        delete tracks_[i].pending.exchange(made[static_cast<size_t>(i)].release(), std::memory_order_acq_rel);
    history_.store(history, std::memory_order_relaxed);
    ringsWaiting_.store(true, std::memory_order_release);
}

void PlayAhead::takeRings() noexcept {
    if (!ready() || !ringsWaiting_.load(std::memory_order_relaxed)) return;  // (before ready the thread writes every ring)
    // Taken with an exchange: a resize publishing between a load and a store would lose its flag.
    if (!ringsWaiting_.exchange(false, std::memory_order_acq_rel)) return;
    bool left = false;
    for (int i = 0; i < kTracks; ++i) {
        AheadTrack& t = tracks_[i];
        if (!t.pending.load(std::memory_order_acquire)) continue;
        // Free and held by no producer. The release store of Released (or Free) already orders every write to the
        // arrays before this; `serving` only covers a selection scan holding the track, which reads its state alone.
        if (t.state.load(std::memory_order_acquire) != AheadTrack::Free || t.serving.load(std::memory_order_acquire) ||
            !t.takePending())
            left = true;
    }
    if (left) ringsWaiting_.store(true, std::memory_order_relaxed);
}

void PlayAhead::collectRings() noexcept {
    for (int i = 0; i < kTracks; ++i) delete tracks_[i].retired.exchange(nullptr, std::memory_order_acq_rel);
}

uint64_t PlayAhead::ringBytes() const noexcept {
    uint64_t n = 0;
    for (int i = 0; i < kTracks; ++i) n += tracks_[i].bytes.load(std::memory_order_relaxed);
    return n;
}

uint64_t PlayAhead::usedBytes() const noexcept {
    uint64_t n = 0;
    for (int i = 0; i < kTracks; ++i) n += tracks_[i].usedBytes();
    return n;
}

bool PlayAhead::ringsSettledForTest() const noexcept {
    const uint64_t want = AheadTrack::Rings::bytesFor(depth_, history_.load(std::memory_order_relaxed));
    for (int i = 0; i < kTracks; ++i)
        if (tracks_[i].pending.load(std::memory_order_acquire) || tracks_[i].bytes.load(std::memory_order_relaxed) != want)
            return false;
    return true;
}

PlayAhead::~PlayAhead() {
    quit_.store(true, std::memory_order_release);
    rouse();
    for (std::thread& x : extra_) x.join();
    if (thread_.joinable()) thread_.join();
}

void PlayAhead::rouse() noexcept {
    roused_.fetch_add(1, std::memory_order_seq_cst);
    // Nobody asleep or going to sleep: no lock, no system call. One that is going to sleep sees the count moved
    // (seq_cst both ways with coldSleep), or is seen here.
    if (cold_.load(std::memory_order_seq_cst) == 0) return;
    { std::lock_guard<std::mutex> g(coldMu_); }  // it is waiting (it held the lock until then)
    coldCv_.notify_all();
}

// A producer with nothing to do for kColdAfterMs: one sleep of up to kColdSleepMs (or until rouse() or the end),
// unless the callback wants it meanwhile (hot). False when it did not sleep. idleSinceNs: when it last had work or was
// wanted (0: it is busy now).
bool PlayAhead::coldSleep(int64_t& idleSinceNs, uint32_t& seen) noexcept {
    using namespace std::chrono;
    const int64_t now = duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count();
    if (const uint32_t r = roused_.load(std::memory_order_relaxed); r != seen) {  // a command came: awake a while
        seen = r;
        idleSinceNs = 0;
    }
    if (idleSinceNs == 0) idleSinceNs = now;
    if (coldOffForTest.load(std::memory_order_relaxed)) return false;
    if (now - idleSinceNs < int64_t{kColdAfterMs} * 1000000) return false;
    std::unique_lock<std::mutex> lock(coldMu_);
    cold_.fetch_add(1, std::memory_order_seq_cst);
    // After cold_ is up: the callback either sees it (and hands nothing over) or set hot before, seen here; rouse()
    // likewise, with roused_.
    const auto wanted = [&] {
        return hot.load(std::memory_order_seq_cst) || soon.load(std::memory_order_seq_cst) ||
               roused_.load(std::memory_order_seq_cst) != seen || quit_.load(std::memory_order_acquire);
    };
    if (!wanted()) coldCv_.wait_for(lock, milliseconds(kColdSleepMs), wanted);
    const uint32_t r = roused_.load(std::memory_order_relaxed);
    if (r != seen || hot.load(std::memory_order_relaxed) || soon.load(std::memory_order_relaxed))
        idleSinceNs = 0;  // nap as before for a while
    seen = r;
    cold_.fetch_sub(1, std::memory_order_seq_cst);
    return true;
}

void PlayAhead::noteCallback(int32_t tid, int policy, int priority, int nice) noexcept {
    cbTid_.store(tid, std::memory_order_relaxed);
    cbPolicy_.store(policy, std::memory_order_relaxed);
    cbPriority_.store(priority, std::memory_order_relaxed);
    cbNice_.store(nice, std::memory_order_relaxed);
    cbGen_.fetch_add(1, std::memory_order_release);
}

// One producer at a time holds a track for its whole batch (letting go, its loop change, its stages and chunks): the
// others pass it over. The acquire and release order each batch after the previous one, whichever thread ran it.
bool PlayAhead::service(AheadTrack& t, int64_t target, int64_t minBatch, int64_t batch) noexcept {
    if (t.state.load(std::memory_order_acquire) != AheadTrack::Worker) return false;
    bool free = false;
    if (!t.serving.compare_exchange_strong(free, true, std::memory_order_acq_rel)) return false;
    const bool did = serveHeld(t, target, minBatch, batch);
    t.serving.store(false, std::memory_order_release);
    return did;
}

bool PlayAhead::serveHeld(AheadTrack& t, int64_t target, int64_t minBatch, int64_t batch) noexcept {
    if (t.state.load(std::memory_order_acquire) != AheadTrack::Worker) return false;
    if (t.letGo()) {
        t.state.store(AheadTrack::Released, std::memory_order_release);
        return true;
    }
    if (stallForTest.load(std::memory_order_relaxed)) {
        // A stalled thread (tests) renders nothing but still writes the pages ahead (unless a test says not), so the
        // callback's catch-ups that cover for it stay off fresh pages.
        if (!prefaultOffForTest.load(std::memory_order_relaxed)) t.prefaultAhead();
        return false;
    }
    // A loop change first, whatever the ring holds (Engine::aheadPostLoop dropped any whose ring it reached).
    if (!t.loopTaken()) return false;
    // Draining a little later (a staggered hand-back): up to the frame asked, then let go.
    const bool draining = t.drain.load(std::memory_order_acquire);
    int64_t want = draining ? t.drainAt.load(std::memory_order_relaxed) - t.head.load(std::memory_order_relaxed)
                            : std::min(target, t.size) - t.headFill();
    // A staged track's later stages trail its instrument (within their limit, or to its frontier before it lets go).
    const bool stageWork = t.stageWork();
    if (want < (draining ? 1 : minBatch) && !stageWork) return false;
    if (stageWork) want = std::max<int64_t>(want, AheadTrack::kBlock);
    batch = std::min(want, std::max<int64_t>(AheadTrack::kBlock, batch));
    const auto start = std::chrono::steady_clock::now();
    int64_t done = 0;
    // The drain flag is read before every chunk, so the callback gets the track back within one chunk's render.
    while (done < batch && (t.room() || t.stageWork()) && (draining || !t.drain.load(std::memory_order_acquire)) && !t.letGo() &&
           !stallForTest.load(std::memory_order_relaxed)) {
        int idle = 0;
        if (t.callbackWants.load(std::memory_order_acquire) || t.detachWants.load(std::memory_order_acquire) ||
            !t.producing.compare_exchange_strong(idle, 1, std::memory_order_acq_rel))
            break;  // the callback renders it
        const auto chunkStart = std::chrono::steady_clock::now();
        const int n = render_(ctx_, t, static_cast<int>(std::min<int64_t>(batch - done, AheadTrack::kBlock)));
        const auto chunkNs = static_cast<uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - chunkStart).count());
        const uint64_t most = t.chunkNsMost.load(std::memory_order_relaxed);
        t.chunkNsMost.store(std::max(chunkNs, most - most / 16), std::memory_order_relaxed);
        t.producing.store(0, std::memory_order_release);
        if (n <= 0) break;
        done += n;
    }
    const auto ns = static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - start).count());
    workNs.fetch_add(ns, std::memory_order_relaxed);
    workFrames.fetch_add(static_cast<uint64_t>(done), std::memory_order_relaxed);
    t.costNs.fetch_add(ns, std::memory_order_relaxed);
    t.costFrames.fetch_add(static_cast<uint64_t>(done), std::memory_order_relaxed);
    t.noteCost(ns, done, 4 * depth_);  // about the last second
    t.prefaultAhead();  // the pages its ring reaches next, here rather than on the callback (outside the timing)
    if (done >= 2 * AheadTrack::kBlock) {
        const uint64_t per = ns * 1024 / static_cast<uint64_t>(done);
        if (per < t.costLeast.load(std::memory_order_relaxed)) t.costLeast.store(per, std::memory_order_relaxed);
    }
    return done > 0;
}

void PlayAhead::serviceSync(AheadTrack& t, int64_t target) noexcept {
    // Each call renders one batch at most: to the target, or lets go.
    for (int guard = 0; guard < 64 && (t.fill() < target || t.stageWork()) && service(t, target, 1, t.size / 4); ++guard)
        if (t.state.load(std::memory_order_relaxed) != AheadTrack::Worker) break;
    if (t.drain.load(std::memory_order_acquire))
        for (int guard = 0; guard < 64 && t.state.load(std::memory_order_relaxed) == AheadTrack::Worker; ++guard)
            if (!service(t, target, 1, t.size / 4)) break;
}

void PlayAhead::run(int id) noexcept {
    using namespace std::chrono;
    const ScopedFlushDenormals flush;  // as the callback renders (fp_mode.h): the same bits
    tuning::WorkerState tuning;
    tuning::Napper* const napper = tuning::napOpen();
    uint32_t tunedGen = 0;
    // A batch is worth starting once a ring has room for 1/16 of its depth (or a request to let go).
    const int64_t minBatch = std::max<int64_t>(AheadTrack::kBlock, depth_ / 16);
    auto windowStart = steady_clock::now();
    uint64_t windowNs = workNs.load(std::memory_order_relaxed);
    tProducer = id;
    tNapper = napper;
    tuning::AheadReport& mine = id == 0 ? report : extraReports_[static_cast<size_t>(id - 1)];
    // Before any track goes ahead (ready), off the control thread and the callback: the first producer writes the
    // rings' first pages; the others wait for it.
    if (id == 0) prefaultAll();
    while (id != 0 && !ready_.load(std::memory_order_acquire) && !quit_.load(std::memory_order_acquire))
        tuning::nap(napper, 1000000LL);
    int64_t idleSince = 0;  // coldSleep
    uint32_t seenRouse = roused_.load(std::memory_order_relaxed);
    while (!quit_.load(std::memory_order_acquire)) {
        {  // a turn of every producer (loopsForTest); one starting a turn meanwhile is left for the next
            const uint32_t all = (1u << producers_.load(std::memory_order_acquire)) - 1, bit = 1u << id;
            const uint32_t was = turnMask_.fetch_or(bit, std::memory_order_acq_rel);
            if (was != all && (was | bit) == all) {
                loopsForTest.fetch_add(1, std::memory_order_acq_rel);
                turnMask_.store(0, std::memory_order_release);
            }
        }
        if (stuckForTest.load(std::memory_order_relaxed)) {
            tuning::nap(napper, 1000000LL);
            continue;
        }
        // Tuned against the callback's scheduling: time-sharing by default (tuning::AheadMode), never above it.
        if (const uint32_t gen = cbGen_.load(std::memory_order_acquire); gen != tunedGen) {
            tunedGen = gen;
            tuning::CallbackThread cb;
            cb.known = true;
            cb.tid = cbTid_.load(std::memory_order_relaxed);
            cb.policy = cbPolicy_.load(std::memory_order_relaxed);
            cb.priority = cbPriority_.load(std::memory_order_relaxed);
            cb.nice = cbNice_.load(std::memory_order_relaxed);
            tuning::tuneAhead(tuning::aheadMode(), cb, tuning, mine);
        }
        // The ring with the least audio first, one batch each, so a new track's short lead is topped up before
        // a full one's: a batch is at most lead / (2 × tracks ahead).
        int active = 0;
        for (int i = 0; i < kTracks; ++i)
            if (tracks_[i].state.load(std::memory_order_acquire) == AheadTrack::Worker) ++active;
        const int64_t batch = std::max<int64_t>(2 * AheadTrack::kBlock, lead_ / (2 * std::max(1, active)));
        bool did = false;
        uint32_t skip = 0;  // tracks with nothing to do this turn (a staged one held at its limit)
        static_assert(kTracks <= 32, "skip is a mask");
        for (int round = 0; round < active; ++round) {
            AheadTrack* next = nullptr;
            int64_t least = INT64_MAX;
            for (int i = 0; i < kTracks; ++i) {
                AheadTrack& t = tracks_[i];
                if ((skip >> i) & 1u) continue;
                if (t.state.load(std::memory_order_acquire) != AheadTrack::Worker) continue;
                // Its plain fields (stages, frontiers) are read only while held, as service() reads them: no other
                // producer writes them meanwhile, and one that let it go did so before releasing it (state re-read).
                bool free = false;
                if (!t.serving.compare_exchange_strong(free, true, std::memory_order_acq_rel)) continue;  // another has it
                if (t.state.load(std::memory_order_acquire) != AheadTrack::Worker) {
                    t.serving.store(false, std::memory_order_release);
                    continue;
                }
                const int64_t f = t.headFill();
                // Letting go, or rendering up to a staggered hand-back's frame (Engine::aheadStagger): first, so a ring
                // the callback is told ends later never runs dry before it does.
                const bool first = t.letGo() || (t.drain.load(std::memory_order_acquire) && (t.size - f >= AheadTrack::kBlock || t.stageWork()));
                // A staged track's stages held near the playhead: what the callback plays next, before any ring's depth.
                const bool urgent = !first && t.staged && t.fill() < f && t.stageWork();
                t.serving.store(false, std::memory_order_release);
                if (first) {
                    next = &t;
                    break;
                }
                if ((t.size - f >= minBatch || urgent) && (urgent ? -1 : f) < least) {
                    least = urgent ? -1 : f;
                    next = &t;
                }
            }
            // A ring still short of about 80 ms (a track just handed over) gets small batches, so every such ring is
            // topped up often and none waits behind a long batch of another.
            if (!next) break;
            const bool shortRing = next->headFill() < depth_ * 4 / 15;
            const int64_t small = shortRing ? std::min<int64_t>(batch, 4 * AheadTrack::kBlock) : batch;
            if (!service(*next, depth_, shortRing ? std::min(minBatch, small) : minBatch, small)) {
                skip |= 1u << next->index;
                continue;
            }
            did = true;
        }
        if (did) mine.sample();
        const auto now = steady_clock::now();
        if (id == 0 && now - windowStart >= milliseconds(250)) {  // every producer's work, over all of them
            const uint64_t ns = workNs.load(std::memory_order_relaxed);
            busy_.store(static_cast<float>(static_cast<double>(ns - windowNs) /
                                           (static_cast<double>(duration_cast<nanoseconds>(now - windowStart).count()) * producers_.load(std::memory_order_relaxed))),
                        std::memory_order_relaxed);
            windowStart = now;
            windowNs = ns;
        }
        // Nothing to do: a short sleep. The callback never wakes this thread (no system call on the audio thread);
        // a ring has at least its lead (up to 85 ms) and a 300 ms depth, so 1 ms is far inside it.
        // (tuning::nap: on time on Windows too, where a 1 ms sleep_for lasts the system timer's ~15.6 ms.)
        if (did || active > 0 || hot.load(std::memory_order_relaxed) || soon.load(std::memory_order_relaxed)) idleSince = 0;
        if (!did && !(active == 0 && coldSleep(idleSince, seenRouse)))
            tuning::nap(napper, (active > 0 || hot.load(std::memory_order_relaxed) ? 1 : 5) * 1000000LL);
    }
    tNapper = nullptr;
    tuning::napClose(napper);
    tuning::untuneWorker(tuning);
}

}  // namespace caw

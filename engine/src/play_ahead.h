// Play-ahead (docs/engine.md): tracks nobody touches rendered before they are heard, into rings a dedicated thread fills.
#pragma once
#include <algorithm>
#include <atomic>
#include <cassert>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

#include "thread_tuning.h"

namespace caw {

struct SongTime;
struct ChainProfile;
struct PartProfile;

// The transport as a track's instrument and inserts read it for one chunk (Engine::planTrack, instrumentNotes,
// runInstrument, runInserts). The Engine fills its own from its members at each chunk; an ahead track's producer
// steps a copy with the same wrap rule as Engine::process.
struct TrackClock {
    int64_t g = 0;          // the chunk's first sample in the project loop
    int64_t epoch = 0;      // project loops completed since Play
    const SongTime* song = nullptr;
    double stepLen = 0;
    int64_t loopLen = 0;
    bool timeConstant = true;
    double bpm = 120;
    int beatsPerBar = 4;
    const double* steps = nullptr;  // with a tempo map: the song step at each frame of the chunk
    bool playing = false;
    bool previewChunk = false;
    ChainProfile* profile = nullptr;
    uint32_t seed = 0;
    int stopFade = 0;
    uint64_t touchEpoch = 0;
    int64_t chunk = 0;      // the chunk counter keys are stamped with (an ahead track's: one no key ever has)
    bool loopRange = false;
    int64_t loopFrom = 0, loopTo = 0;
    // On the ahead renderer: no project modulation, per-note FX, device MIDI or Benchmark parts (an ahead track has
    // none of them, Engine::aheadEligible).
    bool ahead = false;
    // A group with modulated members (Engine::aheadModulation): the modulation clock of the chunk's first frame (frames
    // since Play, as ModulationHost counts them), and that its members read modulation worked out ahead.
    int64_t modClock = 0;
    bool aheadMod = false;
    void* group = nullptr;  // the group's leading AheadTrack (its members' captures)
    PartProfile* parts() const noexcept;  // the Benchmark's parts (null: none); engine.h
    // Where playback from g goes back (Engine::wrapAt).
    int64_t wrapAt() const noexcept { return loopRange && g < loopTo ? loopTo : loopLen; }
    // Moves on by m frames, as Engine::process does after a chunk.
    void advance(int m) noexcept {
        const int64_t wrap = wrapAt();
        g += m;
        if (g >= wrap) {
            g = loopRange ? loopFrom : 0;
            ++epoch;
        }
    }
};

// One ahead track: a ring of its pre-fader audio and its producer's state. Single producer (the ahead thread, or the
// callback while it builds the lead), single consumer (the callback). Allocated off the audio thread.
struct AheadTrack {
    static constexpr int kBlock = 64;
    // Free: no slot. Lead: the callback renders it ahead itself (twice its share) until the ring holds the lead.
    // Worker: the ahead thread renders it. Released: the ahead thread saw drain and let go; the callback owns the
    // slot's instrument and inserts again and plays out what the ring holds.
    // Member: a ring of a group's (routed tracks rendered together, in routing order); its leader, the group's first
    // track, produces into it and holds the group's state (Engine::aheadForm).
    enum State : int { Free, Lead, Worker, Released, Member };
    std::atomic<int> state{Free};
    // Who renders the group's next chunk (0 nobody, 1 the thread, 2 the callback): a group starting with too little
    // in its ring has the callback render the shortfall itself (Engine::planAheadGroup), never at once with the thread.
    std::atomic<int> producing{0};
    // The callback waits for the thread's chunk to take the next one itself: the thread starts no chunk meanwhile.
    std::atomic<bool> callbackWants{false};
    // A group member split off waits for the producer to be in no chunk (Engine::aheadGroupDetach): the thread starts
    // none meanwhile (its own flag: the catch-up rewrites callbackWants every chunk).
    std::atomic<bool> detachWants{false};
    // A producer thread holds the track for its batch (PlayAhead::service): with several threads, one renders it at a time.
    std::atomic<bool> serving{false};
    int behind = 0;  // the callback's: chunks it rendered for the group after its ring had grown (the thread behind)
    // The callback's, a track ahead alone with a stage held close (Engine::planAhead): the callback (aheadNow_) it last
    // needed to catch the held stages up in, the frames it may still run in that one (below 0: it ran over, by less
    // than a chunk), the last callback it ran any in, and the frames of such callbacks in a row.
    int64_t stageCatchSeen = -1, stageCatchLeft = 0, stageCatchAt = -1, stageCatchRun = 0;
    // The thread's longest recent chunk (ns, decaying by 1/16 each chunk): a chunk it is in lands within this.
    std::atomic<uint64_t> chunkNsMost{0};
    std::atomic<bool> drain{false};  // the callback asks the producer to stop and let go ...
    // ... once its ring has this many frames written (-1: at once): hand-backs staggered a callback apart
    // (Engine::aheadRequestDrain), so tracks never come back live on the same callback. Stored before drain.
    std::atomic<int64_t> drainAt{-1};
    // The producer's render time and frames for this track (the ahead thread's; a share of a core when it is back).
    std::atomic<uint64_t> costNs{0}, costFrames{0};
    // ... and its fastest batch (ns per 1,024 frames, of batches of at least two chunks): wall time on a core that can
    // be preempted, so the least is the track's own cost.
    std::atomic<uint64_t> costLeast{UINT64_MAX};
    // ... and of about its last second (decaying sums, the producer's): what it costs now, not since it went ahead
    // (Engine::aheadKeepThreadShare).
    std::atomic<double> recentNs{0}, recentFrames{0};
    void noteCost(uint64_t ns, int64_t frames, int64_t window) noexcept {
        const double keep = std::max(0.0, 1.0 - static_cast<double>(frames) / static_cast<double>(std::max<int64_t>(1, window)));
        recentNs.store(recentNs.load(std::memory_order_relaxed) * keep + static_cast<double>(ns), std::memory_order_relaxed);
        recentFrames.store(recentFrames.load(std::memory_order_relaxed) * keep + static_cast<double>(frames), std::memory_order_relaxed);
    }
    bool heavyBack = false;  // the callback's: coming back with a cost that turns the mix pool on (Engine::aheadStagger)
    // A drain that keeps the bits (an edit, a hold, a mute: not a note, an underrun or a drop): a staged track's
    // stages all reach the instrument's frontier first, so the callback takes the chain over in one state. Stored
    // before drain.
    std::atomic<bool> exact{false};
    // Callback: let go now, keeping no bits (a drop, a jump, a fast drain). drainAt last, with release (letGo reads it
    // with acquire): a producer that sees -1 sees exact false too, even on a track already draining, where the drain
    // store orders nothing new (#324).
    void askLetGo() noexcept {
        exact.store(false, std::memory_order_relaxed);
        drain.store(true, std::memory_order_release);
        drainAt.store(-1, std::memory_order_release);
    }
    // Producer: whether to let go now (drain asked, and drainAt reached; staged, every stage at the instrument's).
    bool letGo() const noexcept {
        if (!drain.load(std::memory_order_acquire)) return false;
        const int64_t at = drainAt.load(std::memory_order_acquire);  // askLetGo stores it last
        const int64_t w = written.load(std::memory_order_relaxed);
        if (at >= 0 && w < at) return false;
        return !staged || (at < 0 && !exact.load(std::memory_order_relaxed)) || w == head.load(std::memory_order_relaxed);
    }

    // Each chunk the producer rendered: its first frame (on the ring's frame count), the frame in the layer's loop it
    // started on and the loop's length, so the callback publishes the progress meter as the frames are heard.
    // A staged track's stages run each chunk later on the clock it was rendered on (g, the Play and the chunk tag).
    // Trivial (no member initializers): `new Meta[n]` leaves its pages untouched until written (allocate, prefault).
    struct Meta {
        int64_t at;
        int64_t n0;
        double layerLen;
        int64_t g;
        uint64_t touchEpoch;
        int64_t chunk;
        bool playing;
    };
    int64_t size = 0;      // frames the ring holds at most (the depth)
    int64_t metaSize = 0;
    // History (behind the playhead, docs/engine.md "History"): the arrays hold `cap` frames, the depth and up to
    // histCap frames already played, kept from keepFrom on (the callback moves it; the producer never writes over it),
    // so a jump back inside them plays them again (Engine::aheadRewind). Meta likewise: metaCap, kept from metaKeep.
    int64_t cap = 0, histCap = 0, metaCap = 0;
    std::atomic<int64_t> keepFrom{0}, metaKeep{0};
    bool keepThroughSeek = false;  // the callback's: a jump about to land finds what it needs here (Engine::aheadRewind)
    // The callback, after frames are read up to `rd` (a group member: its leader's read): what is kept slides on
    // behind the playhead (at most histCap frames).
    void keepUpTo(int64_t rd) noexcept {
        const int64_t from = std::max(keepFrom.load(std::memory_order_relaxed), rd - histCap);
        int64_t mk = metaKeep.load(std::memory_order_relaxed);
        const int64_t mr = metaRead.load(std::memory_order_relaxed);
        while (mk < mr && meta[(mk + 1) % metaCap].at <= from) ++mk;
        keepFrom.store(from, std::memory_order_release);
        metaKeep.store(mk, std::memory_order_release);
    }
    // The callback: nothing kept behind the playhead any more (an edit, a loop change: what was played is not what
    // would play now), nor anything up to `from` (past the playhead: the frames the producer rendered before it read
    // the edit, which would be history rendered the old way once heard). Kept again from `from` on.
    void forgetHistory(int64_t from) noexcept {
        keepFrom.store(from, std::memory_order_release);
        metaKeep.store(metaRead.load(std::memory_order_relaxed), std::memory_order_release);
    }
    // Where song frame g is in what is kept: the ring frame (and its chunk record) whose recorded song frame is g, the
    // latest one at or before `rd` (the playhead) and from keepFrom on; -1 when none is. A pass's records follow on
    // from each other (g - at the same), and only a loop's wrap moves g back against at, never on: each run of records
    // with one g - at is found by binary search and searched by binary search, newest first, at most kHistoryRuns
    // runs (past them: none, as if not kept). `probes`: the records read (tests: the cost stays logarithmic).
    static constexpr int kHistoryRuns = 8;
    int64_t historyAt(int64_t g, int64_t rd, int64_t& metaIndex, int* probes = nullptr) const noexcept {
        const int64_t keep = keepFrom.load(std::memory_order_acquire), mk = metaKeep.load(std::memory_order_acquire);
        const int64_t mw = metaWritten.load(std::memory_order_acquire), hd = head.load(std::memory_order_acquire);
        int64_t hi = std::min(metaRead.load(std::memory_order_relaxed), mw - 1);
        int n = 0;
        auto rec = [&](int64_t i) noexcept -> const Meta& {
            ++n;
            return meta[i % metaCap];
        };
        auto endOf = [&](int64_t i) noexcept { return i + 1 < mw ? rec(i + 1).at : hd; };
        int64_t found = -1;
        if (keep <= rd)
            for (int run = 0; run < kHistoryRuns && hi >= mk && hi >= 0; ++run) {
                const Meta& top = rec(hi);
                const int64_t d = top.g - top.at;
                // The run's first record: the earliest from mk with the same g - at (it only grows going back).
                int64_t lo = std::max<int64_t>(mk, 0), a = lo, b = hi;
                while (a < b) {
                    const int64_t mid = a + (b - a) / 2;
                    const Meta& e = rec(mid);
                    if (e.g - e.at == d) b = mid;
                    else a = mid + 1;
                }
                lo = a;
                const int64_t f = g - d;  // where g would be in this run
                if (f >= rec(lo).at && f < endOf(hi) && f <= rd) {  // (ahead of the playhead: an older pass may hold it)
                    if (f < keep) break;  // not kept: older runs are older still
                    // The record holding f: the last with at <= f.
                    int64_t x = lo, y = hi;
                    while (x < y) {
                        const int64_t mid = x + (y - x + 1) / 2;
                        if (rec(mid).at <= f) x = mid;
                        else y = mid - 1;
                    }
                    if (rec(x).g - rec(x).at == d) {  // (a run told wrong, were g ever to jump on: none found)
                        metaIndex = x;
                        found = f;
                    }
                    break;
                }
                hi = lo - 1;
            }
        if (probes) *probes = n;
        return found;
    }

    // Pages are written (zeroed) before the ring first reaches them, so the callback (a lead, a group's catch-up) never
    // faults one in: the first 2 x depth frames and their records by the thread before any track goes ahead
    // (PlayAhead::ready), then the producer keeps 2 x depth ahead of its head after each batch (prefaultAhead, outside
    // its timing), until the whole of each array has been. `touched` (frames from 0; the records' alike) is released
    // after the pages are written: the callback's catch-up renders below it only (Engine::planAheadGroup).
    std::atomic<int64_t> touched{0}, metaTouched{0};
    // The callback: a chunk of up to kBlock frames may be written at ring frame h (and a record each member) without a
    // page fault.
    bool chunkTouched(int64_t h) const noexcept {
        for (int k = 0; k < members; ++k) {
            const AheadTrack& e = *member[k];
            const int64_t to = e.touched.load(std::memory_order_acquire), mto = e.metaTouched.load(std::memory_order_acquire);
            if (to < e.cap && h + kBlock > to) return false;
            if (mto < e.metaCap && e.metaWritten.load(std::memory_order_relaxed) + 1 > mto) return false;
        }
        return true;
    }
    // The producer (never over what is written: `frontier`, the ring frames written so far, a member's its leader's
    // head; the callback writes only below `touched`).
    void prefault(int64_t to, int64_t metaTo, int64_t frontier) noexcept {
        to = std::min(to, cap);
        int64_t from = std::max(touched.load(std::memory_order_relaxed), std::min(frontier, cap));
        if (to > from) {
            std::memset(l.get() + from, 0, static_cast<size_t>(to - from) * sizeof(float));
            std::memset(r.get() + from, 0, static_cast<size_t>(to - from) * sizeof(float));
            from = to;
        }
        touched.store(from, std::memory_order_release);
        metaTo = std::min(metaTo, metaCap);
        int64_t mfrom = std::max(metaTouched.load(std::memory_order_relaxed),
                                 std::min(metaWritten.load(std::memory_order_relaxed), metaCap));
        if (metaTo > mfrom) {
            std::memset(static_cast<void*>(meta.get() + mfrom), 0, static_cast<size_t>(metaTo - mfrom) * sizeof(Meta));
            mfrom = metaTo;
        }
        metaTouched.store(mfrom, std::memory_order_release);
    }
    // The producer, after a batch: 2 x depth ahead of its head, in its ring and every member's.
    void prefaultAhead() noexcept {
        const int64_t h = head.load(std::memory_order_acquire);
        for (int k = 0; k < members; ++k)
            if (AheadTrack& e = *member[k]; e.touched.load(std::memory_order_relaxed) < e.cap ||
                                            e.metaTouched.load(std::memory_order_relaxed) < e.metaCap)
                e.prefault(h + 2 * size, e.metaWritten.load(std::memory_order_relaxed) + 2 * metaSize, h);
    }
    std::unique_ptr<float[]> l, r;
    std::unique_ptr<Meta[]> meta;
    std::atomic<int64_t> written{0}, read{0};          // frames
    // Stages (a single track's inserts, docs/engine.md "Per-device stages"): the ring holds, in place, each frame as
    // far as its stages have taken it. head: frames the instrument has rendered (written: frames every stage has, the
    // ones the callback may play). A track without stages keeps head == written.
    std::atomic<int64_t> head{0};
    static constexpr int kStages = 24;  // insert devices a track may have to run in stages (more: none, as before)
    bool staged = false;  // set before the track is handed to a producer (Lead or Worker), cleared with it Free
    int stages = 0;       // its inserts' devices (stage k > 0 runs device k - 1; stage 0 is the instrument)
    // The callback asks: stages from limitStage on (0: the instrument too) stay within limitFrames of the playhead,
    // so an edit to their devices lands that soon (the devices before them keep the ring's depth).
    std::atomic<int> limitStage{kStages + 1};
    std::atomic<int64_t> limitFrames{0};
    // Automation tables handed to the producer (0: the instrument's, 1: the inserts'). autoState 0: nothing; 1: the
    // callback put a table (possibly none) in autoPtr; the producer swaps it in before its next chunk, so each device
    // reads the new lanes from its own frontier on, and leaves the one it replaced there (2) for the callback to retire.
    std::atomic<int> autoState[2] = {};
    void* autoPtr[2] = {};
    // An edit offered to the producer (Engine::aheadTakeOffer: a pattern or length edit that may lie wholly past what the
    // ring holds). offerState 0: none; 1: the callback put it in offerCmd (an Engine::Cmd of its own), with offerAt, the
    // ring frame the playhead was on, and released this; the producer, before its next chunk, takes it (2: the Cmd now
    // holds what it replaced, for the callback to retire) or refuses it (3: the callback parks it and drains, as before).
    std::atomic<int> offerState{0};
    void* offerCmd = nullptr;
    int64_t offerAt = 0;
    // The producer's own: where its current run started (the ring frame from which every chunk continued the last one
    // in the song and in the layer's pass: no wrap, no new pass), and where the next chunk would continue it.
    int64_t runFrom = 0, runG = INT64_MIN, runN0 = INT64_MIN;
    // Whoever renders the track (`producing`): each stage's frontier (front[0] the instrument's, front[stages] =
    // written) and the meta index of its next chunk. The frontiers are atomics (relaxed) because a producer holding the
    // track (`serving`) reads them between its chunks (stageWork) while the callback may be the one rendering
    // (Engine::aheadCatchUpStages).
    std::atomic<int64_t> front[kStages + 1] = {};
    int64_t frontMeta[kStages + 1] = {};
    int64_t frontAt(int k) const noexcept { return front[k].load(std::memory_order_relaxed); }
    // Producer: whether stage k may run a chunk starting at ring frame `at` (within its limit; a drain lifts limits).
    bool stageFree(int k, int64_t at, int64_t rd) const noexcept {
        return k < limitStage.load(std::memory_order_relaxed) || drain.load(std::memory_order_relaxed) ||
               at < rd + limitFrames.load(std::memory_order_relaxed);
    }
    // Producer: whether stage k may run its next chunk now (it trails the stage before it, within its limit).
    bool stageMay(int k, int64_t rd) const noexcept {
        const int64_t at = frontAt(k);
        return at < frontAt(k - 1) && stageFree(k, at, rd);
    }
    // Producer: whether any stage after the instrument has a chunk it may run now.
    bool stageWork() const noexcept {
        if (!staged) return false;
        const int64_t rd = read.load(std::memory_order_acquire);
        for (int k = 1; k <= stages; ++k)
            if (stageMay(k, rd)) return true;
        return false;
    }
    // The frames the instrument has rendered past the playhead (fill() for a track without stages).
    int64_t headFill() const noexcept {
        return head.load(std::memory_order_acquire) - read.load(std::memory_order_relaxed);
    }
    std::atomic<int64_t> metaWritten{0}, metaRead{0};  // chunks

    // A group (Engine::aheadForm): the leader's members, itself first, in routing order (1: a single track). Every
    // member's ring holds the same frames (the leader's written and read count them); each has its own meta.
    static constexpr int kMembers = 32;
    int members = 1;
    bool group = false;  // rendered as a group (aheadRenderGroup), even of one: its members' fader and modulation there
    AheadTrack* member[kMembers] = {};
    int index = -1;            // its place in PlayAhead's tracks (the Engine's plan for it: Engine::aheadMembers_)
    int64_t keyTag = 0;        // the leader's producer: its chunk tag for sidechain keys (never a live chunk's)
    uint64_t routingSeq = 0;   // the leader's: the routing it was formed on (Engine::aheadGroupCheck)
    int64_t take = 0;          // the leader's, this chunk: the frames each member's node takes (Engine::aheadPreGraph)
    int fadeStart = 0;         // ... and the underrun fade left at the chunk's start
    int64_t plannedChunk = -1; // the leader's: the chunk its group was planned in (Engine::planAheadGroup)
    bool plannedAhead = false; // ... and whether it still plays from its rings then
    double groupLoad = 0;      // the leader's: its members' live cost when it formed, a share of real time
    bool speedSeen = false;    // the leader's: its thread cost was taken into Engine::aheadSpeedRatio_

    // The producer's own (whoever produces).
    int slot = -1;
    void* slotRef = nullptr;  // the Engine's Slot (slots never move)
    TrackClock clock;
    double steps[kBlock] = {};
    float bufL[kBlock] = {}, bufR[kBlock] = {};

    // The callback's own.
    int64_t pos = 0;        // frames the playhead moved through since the track went ahead
    int64_t unheard = 0;    // ... of them, since the last frame heard (a fade's end, a drop's wait: silent chunks)
    bool underrun = false;  // fading out or silent until the producer lets go
    int fadeLeft = 0, fadeLen = 0;
    // A jump into its history while heard (Engine::aheadRewind): the frames from xfadeFrom on (what played on before
    // the jump) fade out over xfadeLen as the history fades in (a group's leader: for every member's ring).
    int64_t xfadeFrom = 0;
    int xfadeLeft = 0, xfadeLen = 0, xfadeStart = 0;
    bool dropped = false;   // a seek, loop, tempo or project change: nothing more from the ring is heard
    bool dropCounted = false;  // counted in the Engine's drops (a threaded drop first fades what the ring holds)
    int dropWaits = 0;         // the drop's tries while nothing of the ring is heard (Engine::aheadDropGivesUp; bounded)
    int64_t dropPos = -1;      // pos at the drop's last try (a fade heard since moves it)
    bool silentBack = false;   // muted and faded to 0: back live as a silent slot, with no fade or chase
    bool stopBack = false;     // the transport stopped: back with no fade, its notes released and tails rung out
    int64_t lastN0 = 0;     // the last frame heard's place in the layer's loop, and the loop's length
    double lastLayerLen = 1;
    int parked = 0;         // commands waiting for the ring's end (Engine::aheadInbox_)
    int64_t landAt = -1;    // the callback frame count (Engine::aheadNow_) its ring should end at, once drained

    // A new loop or song length while the track is ahead (Engine::aheadPostLoop): the callback writes `loopNext` and
    // then bumps loopSeq; whoever produces (the ahead thread, the callback's lead, or the callback once the producer
    // let go) takes it before its next chunk and acks. The rings stay when what they hold is still what plays: no wrap
    // not yet heard moves and the clock is not past the new end (takeLoop); otherwise loopConflict, and the callback
    // drops the track (cause kAheadLoop).
    struct LoopBounds {
        int64_t loopLen = 0, loopFrom = 0, loopTo = 0;
        bool loopRange = false;
        int64_t at = 0;   // the ring frame the playhead was on at the change ...
        int64_t atG = 0;  // ... and its place in the project loop
    };
    LoopBounds loopNext;
    std::atomic<uint32_t> loopSeq{0}, loopAck{0};
    std::atomic<bool> loopConflict{false};
    // The producer's: its last wraps (the ring frame after each, and the frames it wrapped from and to).
    static constexpr int kWraps = 4;
    struct Wrap {
        int64_t frame = -1, from = 0, to = 0;
    };
    Wrap wraps[kWraps];
    int wrapCount = 0;
    // The producer: a wrap at ring frame `frame` from `from` to `to` (TrackClock::advance's).
    void noteWrap(int64_t frame, int64_t from, int64_t to) noexcept {
        wraps[wrapCount % kWraps] = {frame, from, to};
        ++wrapCount;
    }
    // The producer: takes loopNext into its clock if every frame rendered past `at` still plays as rendered.
    bool takeLoop() noexcept {
        const LoopBounds& b = loopNext;
        TrackClock n = clock;
        n.loopLen = b.loopLen;
        n.loopRange = b.loopRange;
        n.loopFrom = b.loopFrom;
        n.loopTo = b.loopTo;
        // The wraps after `at`, oldest first (all of them must be known).
        int first = wrapCount;
        while (first > 0 && wrapCount - first < kWraps && wraps[(first - 1) % kWraps].frame > b.at) --first;
        if (first > 0 && wrapCount - first == kWraps) return false;  // older wraps past `at` may be forgotten
        // Each stretch between them runs from its start up to the next wrap (or the clock): under the new bounds it
        // must reach no wrap sooner, and wrap where it did, to the same place.
        int64_t start = b.atG;
        for (int k = first; k < wrapCount; ++k) {
            const Wrap& w = wraps[k % kWraps];
            TrackClock at = n;
            at.g = start;
            if (w.from != at.wrapAt() || (n.loopRange ? n.loopFrom : 0) != w.to || start >= w.from) return false;
            start = w.to;
        }
        TrackClock at = n;
        at.g = start;
        if (clock.g >= at.wrapAt() || clock.g < start) return false;
        clock.loopLen = n.loopLen;
        clock.loopRange = n.loopRange;
        clock.loopFrom = n.loopFrom;
        clock.loopTo = n.loopTo;
        return true;
    }
    // The producer: takes a posted loop change before its next chunk; false while it conflicts.
    bool loopTaken() noexcept {
        const uint32_t q = loopSeq.load(std::memory_order_acquire);
        if (q != loopAck.load(std::memory_order_relaxed)) {
            if (!loopConflict.load(std::memory_order_relaxed) && !takeLoop())
                loopConflict.store(true, std::memory_order_release);
            loopAck.store(q, std::memory_order_release);
        }
        return !loopConflict.load(std::memory_order_relaxed);
    }
    bool causeCounted = false;  // why it goes back live is counted (Engine::aheadCauses_), once
    bool starvedBack = false;   // an underrun or missed catch-up among its causes (Engine::aheadKeepThreadShare)
    bool grown = false;         // its ring has held a quarter of its depth: an underrun from then on is a strike

    // `history`: frames kept behind the playhead. No page is touched here: the thread writes the first 2 x depth
    // frames' (PlayAhead::run), the rest as the ring first fills, so memory is used only by rings that play.
    void allocate(int64_t frames, int64_t history = 0) {
        size = frames;
        metaSize = frames / 16 + 4;
        Rings n(frames, history);
        std::swap(l, n.l);
        std::swap(r, n.r);
        std::swap(meta, n.meta);
        cap = n.cap;
        histCap = n.histCap;
        metaCap = n.metaCap;
        touched.store(0, std::memory_order_relaxed);
        metaTouched.store(0, std::memory_order_relaxed);
        bytes.store(n.bytes(), std::memory_order_relaxed);
    }

    // A new memory budget (Engine::setAheadMemoryBudget): arrays for another history, made and their first pages
    // written on the control thread (PlayAhead::resizeHistory), taken in by the callback while the track is Free
    // (takePending: pointers swapped, nothing allocated or freed there), the arrays they replace handed back in
    // `retired` and freed on the control thread (PlayAhead::collectRings). No producer reads a Free track's arrays.
    struct Rings {
        std::unique_ptr<float[]> l, r;
        std::unique_ptr<Meta[]> meta;
        int64_t cap = 0, histCap = 0, metaCap = 0, touched = 0, metaTouched = 0;
        Rings(int64_t frames, int64_t history)
            : cap(frames + history), histCap(history), metaCap(frames / 16 + 4 + history / 32 + 4) {  // a chunk is 64 frames but at a pass's end or a wrap
            l.reset(new float[static_cast<size_t>(cap)]);
            r.reset(new float[static_cast<size_t>(cap)]);
            meta.reset(new Meta[static_cast<size_t>(metaCap)]);
        }
        uint64_t bytes() const noexcept { return bytesOf(cap, metaCap); }
        static uint64_t bytesOf(int64_t cap, int64_t metaCap) noexcept {
            return static_cast<uint64_t>(cap) * 2 * sizeof(float) + static_cast<uint64_t>(metaCap) * sizeof(Meta);
        }
        static uint64_t bytesFor(int64_t frames, int64_t history) noexcept {
            return bytesOf(frames + history, frames / 16 + 4 + history / 32 + 4);
        }
        // Control thread: the first 2 x depth frames and records written, as the thread does for the first arrays
        // (PlayAhead::prefaultAll), so the callback's lead never faults a page in.
        void prefault(int64_t frames) noexcept {
            touched = std::min(cap, 2 * frames);
            metaTouched = std::min(metaCap, 2 * (frames / 16 + 4));
            std::memset(l.get(), 0, static_cast<size_t>(touched) * sizeof(float));
            std::memset(r.get(), 0, static_cast<size_t>(touched) * sizeof(float));
            std::memset(static_cast<void*>(meta.get()), 0, static_cast<size_t>(metaTouched) * sizeof(Meta));
        }
    };
    std::atomic<Rings*> pending{nullptr}, retired{nullptr};
    std::atomic<uint64_t> bytes{0};  // the arrays' size now (any thread reads it)
    AheadTrack() = default;
    AheadTrack(const AheadTrack&) = delete;
    AheadTrack& operator=(const AheadTrack&) = delete;
    ~AheadTrack() {
        delete pending.load(std::memory_order_acquire);
        delete retired.load(std::memory_order_acquire);
    }
    // The callback, with the track Free: the pending arrays in place of its own. False while the last ones it
    // replaced are not freed yet (it tries again at a later callback).
    bool takePending() noexcept {
        if (retired.load(std::memory_order_acquire)) return pending.load(std::memory_order_relaxed) == nullptr;
        Rings* p = pending.exchange(nullptr, std::memory_order_acq_rel);
        if (!p) return true;
        std::swap(l, p->l);
        std::swap(r, p->r);
        std::swap(meta, p->meta);
        std::swap(cap, p->cap);
        std::swap(histCap, p->histCap);
        std::swap(metaCap, p->metaCap);
        const int64_t to = touched.load(std::memory_order_relaxed), mto = metaTouched.load(std::memory_order_relaxed);
        touched.store(p->touched, std::memory_order_relaxed);
        metaTouched.store(p->metaTouched, std::memory_order_relaxed);
        p->touched = to;
        p->metaTouched = mto;
        bytes.store(Rings::bytesOf(cap, metaCap), std::memory_order_relaxed);
        retired.store(p, std::memory_order_release);
        return true;
    }
    // The pages written in the arrays now (bytes): what the ring holds in memory.
    uint64_t usedBytes() const noexcept {
        return static_cast<uint64_t>(touched.load(std::memory_order_relaxed)) * 2 * sizeof(float) +
               static_cast<uint64_t>(metaTouched.load(std::memory_order_relaxed)) * sizeof(Meta);
    }
    // The callback, with the track Free (no producer): empty.
    void clear() noexcept {
        written.store(0, std::memory_order_relaxed);
        head.store(0, std::memory_order_relaxed);
        read.store(0, std::memory_order_relaxed);
        exact.store(false, std::memory_order_relaxed);
        staged = false;
        stages = 0;
        limitStage.store(kStages + 1, std::memory_order_relaxed);
        limitFrames.store(0, std::memory_order_relaxed);
        for (int k = 0; k <= kStages; ++k) {
            front[k].store(0, std::memory_order_relaxed);
            frontMeta[k] = 0;
        }
        runFrom = 0;
        runG = runN0 = INT64_MIN;
        assert(offerState.load(std::memory_order_relaxed) == 0 && !offerCmd);  // resolved at the hand-back
        offerState.store(0, std::memory_order_relaxed);
        offerCmd = nullptr;
        for (int i = 0; i < 2; ++i) {
            autoState[i].store(0, std::memory_order_relaxed);
            autoPtr[i] = nullptr;
        }
        metaWritten.store(0, std::memory_order_relaxed);
        metaRead.store(0, std::memory_order_relaxed);
        keepFrom.store(0, std::memory_order_relaxed);
        metaKeep.store(0, std::memory_order_relaxed);
        keepThroughSeek = false;
        drain.store(false, std::memory_order_relaxed);
        drainAt.store(-1, std::memory_order_relaxed);
        costNs.store(0, std::memory_order_relaxed);
        costFrames.store(0, std::memory_order_relaxed);
        costLeast.store(UINT64_MAX, std::memory_order_relaxed);
        recentNs.store(0, std::memory_order_relaxed);
        recentFrames.store(0, std::memory_order_relaxed);
        xfadeLeft = xfadeLen = xfadeStart = 0;
        heavyBack = false;
        starvedBack = false;
        landAt = -1;
        pos = unheard = 0;
        underrun = dropped = dropCounted = silentBack = stopBack = causeCounted = grown = false;
        fadeLeft = fadeLen = dropWaits = 0;
        dropPos = -1;
        loopSeq.store(0, std::memory_order_relaxed);
        loopAck.store(0, std::memory_order_relaxed);
        loopConflict.store(false, std::memory_order_relaxed);
        wrapCount = 0;
        members = 1;
        group = false;
        behind = 0;
        stageCatchSeen = stageCatchAt = -1;
        stageCatchLeft = stageCatchRun = 0;
        callbackWants.store(false, std::memory_order_relaxed);
        detachWants.store(false, std::memory_order_relaxed);
        chunkNsMost.store(0, std::memory_order_relaxed);
        member[0] = this;
        take = 0;
        fadeStart = 0;
        plannedChunk = -1;
        plannedAhead = false;
        speedSeen = false;
    }
    int64_t fill() const noexcept {
        return written.load(std::memory_order_acquire) - read.load(std::memory_order_relaxed);
    }
    // Producer: room for a chunk of up to kBlock frames.
    bool room() const noexcept {
        const int64_t h = head.load(std::memory_order_relaxed), mw = metaWritten.load(std::memory_order_relaxed);
        return h + kBlock - read.load(std::memory_order_acquire) <= size &&
               mw - metaRead.load(std::memory_order_acquire) < metaSize &&
               h + kBlock - keepFrom.load(std::memory_order_acquire) <= cap &&
               mw - metaKeep.load(std::memory_order_acquire) < metaCap;
    }
    // A group's producer: a member's chunk at ring frame w (the leader's written; it stores written once every member
    // has its chunk), with its own meta.
    void pushAt(int64_t w, const float* L, const float* R, int m, int64_t n0, double layerLen, int64_t g) noexcept {
        const int64_t mw = metaWritten.load(std::memory_order_relaxed);
        meta[mw % metaCap] = {w, n0, layerLen, g, 0, 0, false};
        for (int i = 0; i < m; ++i) {
            const int64_t at = (w + i) % cap;
            l[at] = L[i];
            r[at] = R[i];
        }
        metaWritten.store(mw + 1, std::memory_order_release);
    }
    // A group's consumer: the place in the layer's loop of ring frame `last` (the member's meta from metaRead on), and
    // the meta index it is in (read only: the callback moves metaRead after the graph, Engine::aheadPostGraph).
    int64_t peekMeta(int64_t last, int64_t& n0Last, double& layerLen) const noexcept {
        int64_t mr = metaRead.load(std::memory_order_relaxed);
        const int64_t mw = metaWritten.load(std::memory_order_acquire);
        while (mr + 1 < mw && meta[(mr + 1) % metaCap].at <= last) ++mr;
        const Meta& e = meta[mr % metaCap];
        n0Last = e.n0 + (last - e.at);
        layerLen = e.layerLen > 0 ? e.layerLen : 1;  // (a record not written yet reads 0)
        return mr;
    }
    // Producer: a rendered chunk (room() was true).
    void push(const float* L, const float* R, int m, int64_t n0, double layerLen, int64_t g) noexcept {
        const int64_t w = written.load(std::memory_order_relaxed);
        const int64_t mw = metaWritten.load(std::memory_order_relaxed);
        meta[mw % metaCap] = {w, n0, layerLen, g, 0, 0, false};
        for (int i = 0; i < m; ++i) {
            const int64_t at = (w + i) % cap;
            l[at] = L[i];
            r[at] = R[i];
        }
        metaWritten.store(mw + 1, std::memory_order_release);
        head.store(w + m, std::memory_order_release);
        written.store(w + m, std::memory_order_release);
    }
    // A staged track's producer: the instrument's chunk at head (its stages run it later, Engine::aheadStage), with
    // the clock it was rendered on.
    void pushHead(const float* L, const float* R, int m, int64_t n0, double layerLen, const TrackClock& c) noexcept {
        const int64_t w = head.load(std::memory_order_relaxed);
        const int64_t mw = metaWritten.load(std::memory_order_relaxed);
        meta[mw % metaCap] = {w, n0, layerLen, c.g, c.touchEpoch, c.chunk, c.playing && !c.previewChunk};
        for (int i = 0; i < m; ++i) {
            const int64_t at = (w + i) % cap;
            l[at] = L[i];
            r[at] = R[i];
        }
        metaWritten.store(mw + 1, std::memory_order_release);
        head.store(w + m, std::memory_order_release);
    }
    // Consumer: m frames (at most fill()) into L/R (null: dropped), and the last one's place in the layer's loop.
    void pop(float* L, float* R, int m, int64_t& n0Last, double& layerLen) noexcept {
        const int64_t rd = read.load(std::memory_order_relaxed);
        if (L)
            for (int i = 0; i < m; ++i) {
                const int64_t at = (rd + i) % cap;
                L[i] = l[at];
                R[i] = r[at];
            }
        const int64_t last = rd + m - 1;
        int64_t mr = metaRead.load(std::memory_order_relaxed);
        const int64_t mw = metaWritten.load(std::memory_order_acquire);
        while (mr + 1 < mw && meta[(mr + 1) % metaCap].at <= last) ++mr;
        const Meta& e = meta[mr % metaCap];
        n0Last = e.n0 + (last - e.at);
        layerLen = e.layerLen > 0 ? e.layerLen : 1;
        metaRead.store(mr, std::memory_order_release);
        read.store(rd + m, std::memory_order_release);
    }
};

// The ahead threads (one or more producers, each taking whichever track needs it most and holding it for a batch) and
// the tracks they render. Built on the control thread (setPlayAhead); the callback hands tracks to them and takes them
// back without waiting (AheadTrack::state, drain). A track or group is only ever rendered by one producer at a time and
// in order, so which thread renders it never changes its bits.
class PlayAhead {
public:
    // Tracks ahead at once at most (their rings are allocated up front: 32 x 300 ms at 48 kHz, 3.7 MB): a group of
    // routed tracks takes one per member.
    static constexpr int kTracks = 32;
    static_assert(kTracks == AheadTrack::kMembers, "a group may hold every ring");
    static constexpr int kMaxProducers = 8;
    // The calling thread's producer number (0 on any thread that is not a producer: the callback, tests' sync fills).
    static int currentProducer() noexcept;
    // A short sleep on the calling thread: a producer's tuning::nap (on time on Windows too, where a sleep_for of under
    // a millisecond lasts the system timer's ~15.6 ms), elsewhere sleep_for. Never on the callback.
    static void nap(int64_t ns) noexcept;
    // Renders the track's next chunk (at most `most` frames, at most kBlock) into its ring; returns its frames.
    using RenderFn = int (*)(void* ctx, AheadTrack& t, int most) noexcept;
    // depth: each ring's frames; lead: the frames a track's ring holds when the thread takes it over (a batch is at
    // most lead / (2 × tracks ahead), so no ring is left waiting long); thread: false for tests, which fill the rings
    // on the callback (serviceSync).
    // history: frames each ring keeps behind the playhead (AheadTrack::allocate). producers: threads rendering (with
    // `thread`; at least 1).
    PlayAhead(int64_t depth, int64_t lead, bool thread, RenderFn render, void* ctx, int64_t history = 0, int producers = 1);
    ~PlayAhead();
    PlayAhead(const PlayAhead&) = delete;
    PlayAhead& operator=(const PlayAhead&) = delete;

    AheadTrack& track(int i) noexcept { return tracks_[i]; }
    bool threaded() const noexcept { return thread_.joinable(); }
    int producers() const noexcept { return threaded() ? producers_.load(std::memory_order_relaxed) : 0; }
    int64_t depth() const noexcept { return depth_; }
    int64_t lead() const noexcept { return lead_; }
    // The history every ring takes (Engine::setAheadMemoryBudget; a ring a track plays from keeps its own until the
    // track lets go).
    int64_t history() const noexcept { return history_.load(std::memory_order_relaxed); }
    // Control thread: every ring to `history` frames (AheadTrack::Rings), taken in by the callback while each is Free.
    void resizeHistory(int64_t history);
    // Callback (aheadBegin): the Free tracks take their pending arrays (pointer swaps only).
    void takeRings() noexcept;
    // Any thread but the callback: frees the arrays the callback handed back.
    void collectRings() noexcept;
    // The rings' arrays now and the pages written in them, in bytes.
    uint64_t ringBytes() const noexcept;
    uint64_t usedBytes() const noexcept;
    // Tests: every ring has the history asked for (none pending).
    bool ringsSettledForTest() const noexcept;
    // Every ring's first pages are written (by the thread as it starts; tests with no thread: at once): no track goes
    // ahead before (Engine::aheadBegin, aheadEnd).
    bool ready() const noexcept { return ready_.load(std::memory_order_acquire); }
    // Tests (no thread): on the calling thread, a Worker track to `target` frames in its ring, or let go.
    void serviceSync(AheadTrack& t, int64_t target) noexcept;
    // Callback: how it is scheduled (tuning::describeCallbackThread's), for the thread's own priority, which never
    // goes above it (thread_tuning.h, as the mix pool's workers). Atomics only.
    void noteCallback(int32_t tid, int policy, int priority, int nice) noexcept;
    // The share of their time the threads spent rendering over the last quarter second or so (0..1, their average).
    float busy() const noexcept { return busy_.load(std::memory_order_relaxed); }

    std::atomic<uint64_t> workNs{0}, workFrames{0};  // the producer's time and the frames it rendered
    std::atomic<bool> stallForTest{false};           // the producer renders nothing while set (underrun tests)
    std::atomic<bool> prefaultOffForTest{false};     // ... nor writes pages ahead (a thread not scheduled at all)
    // The callback, each callback: the transport plays with play-ahead on. The thread then naps 1 ms when idle (5 ms
    // otherwise), so a group formed at a callback's end has its first frames before the next (Engine::aheadEnd).
    std::atomic<bool> hot{false};
    // Idle (no track ahead, the transport stopped) for kColdAfterMs, the producers stop napping every 5 ms (200
    // wake-ups a second each, for as long as the engine exists) and sleep kColdSleepMs at a time instead, or until
    // rouse(). Callback: before handing a track over, `hot` is set and the thread must be awake (canHandOver): a
    // track handed to a cold producer would wait up to kColdSleepMs. Every command the control thread sends rouses
    // them (Engine::send), so a Play finds them awake; a start with no command (a scheduled start, API 56) hands its
    // tracks over a sleep later and plays them live meanwhile.
    static constexpr int kColdAfterMs = 1000, kColdSleepMs = 250;
    // Callback: `hot` as it is now, and `soon` (a count-in or a scheduled start waits: the transport will play with
    // no command from the control thread, so the producers stay out of their cold sleep, napping 5 ms as before);
    // true when no producer is in its cold sleep (seq_cst both ways with the producer's check before it sleeps, so
    // one of the two sees the other). Atomic stores and a load only: no system call.
    bool canHandOver(bool playing, bool startSoon = false) noexcept {
        hot.store(playing, std::memory_order_seq_cst);
        soon.store(startSoon, std::memory_order_seq_cst);
        return cold_.load(std::memory_order_seq_cst) == 0;
    }
    std::atomic<bool> soon{false};
    // Control thread (never the callback: it may take a lock and wake a thread): producers in their cold sleep wake.
    void rouse() noexcept;
    // Producers in their cold sleep now (tests, the idle bench).
    int coldForTest() const noexcept { return cold_.load(std::memory_order_relaxed); }
    // Tests and the idle bench: no cold sleep (the 5 ms naps it replaced), for every PlayAhead.
    static std::atomic<bool> coldOffForTest;
    std::atomic<bool> stuckForTest{false};           // the thread does nothing at all, not even let go (a stuck producer)
    // Tests: the ahead threads' turns of their loops, a turn counted once every producer has started one since the
    // last (a test tells a starved thread from a slow command; paceAhead's two turns: each thread, one that was in a
    // chunk too, has finished what it was doing).
    static std::atomic<uint64_t> loopsForTest;
    // How the first thread is scheduled and where its batches ran (thread_tuning.h; caw_audio_threads' "ahead"), and
    // each producer's (reportOf(0) is `report`).
    tuning::AheadReport report;
    const tuning::AheadReport& reportOf(int k) const noexcept { return k <= 0 ? report : extraReports_[static_cast<size_t>(k - 1)]; }

private:
    // A Worker track: let go if asked, else render up to `target` frames ahead in one batch of at most `batch`
    // frames; true if it did anything.
    bool service(AheadTrack& t, int64_t target, int64_t minBatch, int64_t batch) noexcept;
    bool serveHeld(AheadTrack& t, int64_t target, int64_t minBatch, int64_t batch) noexcept;
    void run(int id) noexcept;

    const int64_t depth_, lead_;
    std::atomic<int64_t> history_;
    std::atomic<bool> ringsWaiting_{false};  // a track may have pending arrays (resizeHistory)
    RenderFn render_;
    void* ctx_;
    std::unique_ptr<AheadTrack[]> tracks_;
    std::atomic<bool> quit_{false};
    std::atomic<bool> ready_{false};
    // Producers in their cold sleep (or deciding to enter it); rouse() wakes them through coldCv_.
    std::atomic<int> cold_{0};
    std::atomic<uint32_t> roused_{0};
    std::mutex coldMu_;
    std::condition_variable coldCv_;
    bool coldSleep(int64_t& idleSinceNs, uint32_t& seenRouse) noexcept;
    void prefaultAll() noexcept;
    std::atomic<float> busy_{0};
    std::atomic<int32_t> cbTid_{0}, cbPolicy_{0}, cbPriority_{0}, cbNice_{0};
    std::atomic<uint32_t> cbGen_{0};
    std::atomic<int> producers_{1};  // the threads started (thread 0 reads it for busy())
    std::atomic<uint32_t> turnMask_{0};  // the producers that started a turn since loopsForTest last counted one
    std::unique_ptr<tuning::AheadReport[]> extraReports_;  // producers 1.. (producer 0 reports in `report`)
    std::thread thread_;                    // producer 0: it writes the rings' first pages (ready) and measures busy
    std::vector<std::thread> extra_;        // producers 1..
};

}  // namespace caw

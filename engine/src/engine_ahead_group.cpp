// Play-ahead's groups (docs/engine.md, Play-ahead): routed tracks (folder buses, send receivers, keyed effects) and
// everything that feeds them, formed together and rendered ahead by one producer in routing order.

#include "engine_impl.h"
#include "params.h"

namespace caw {

namespace {
// A group's producer tags its chunks for sidechain keys from here: far above any live chunk count, and 2^32 further
// for each group formed, so a key one producer wrote never matches a live chunk or a later group's.
constexpr int64_t kAheadKeyTagBase = int64_t{1} << 61;

double laneValue(const std::vector<AutomationPointSpec>& p, double at, double fallback) noexcept {
    return automationLaneValue(p.data(), p.size(), at, fallback);  // automationValue's rule (engine.cpp)
}
}  // namespace

Engine::AheadMember& Engine::aheadPlan(const AheadTrack& t) noexcept { return aheadMembers_[static_cast<size_t>(t.index)]; }

// ---------- forming (the callback, aheadBegin) ----------

namespace {
std::atomic<double> gTestGroupCap{-1.0};  // tests: every new Engine's group cap (<0: the default)
std::atomic<uint32_t> gTestChunkHold{0};  // tests: the ahead thread's next group chunk waits out this many callbacks (once)
std::atomic<uint32_t> gAheadSlowChunkMs{0};  // tests: the ahead thread's next group chunk takes this long first
constexpr double kAheadBusyMostShare = 0.7;  // the thread's share of real time past which no group is added (kAheadBusyMost)
// A member split off: its ring's fade out and its live fade in (engine_ahead.cpp's kAheadFadeSeconds), and how long the
// mix around it stays still before it may rejoin (kAheadQuietLongSeconds: the next fader move would split it again).
constexpr double kSplitFadeSeconds = 0.005, kSplitQuietSeconds = 3.0;
}  // namespace

void Engine::setAheadGroupCapForTest(double cap) noexcept { gTestGroupCap.store(cap, std::memory_order_relaxed); }
void Engine::holdAheadChunkForTest(uint32_t callbacks) noexcept { gTestChunkHold.store(callbacks, std::memory_order_relaxed); }
void Engine::slowAheadChunkForTest(uint32_t ms) noexcept { gAheadSlowChunkMs.store(ms, std::memory_order_relaxed); }
uint64_t Engine::aheadThreadLoopsForTest() noexcept { return PlayAhead::loopsForTest.load(std::memory_order_relaxed); }
uint64_t Engine::aheadProducerBatchesForTest(int k) const noexcept {
    const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
    return a && k >= 0 && k < a->producers() ? a->reportOf(k).batches.load(std::memory_order_relaxed) : 0;
}
int Engine::aheadProducersForTest() const noexcept {
    const PlayAhead* a = aheadPtr_.load(std::memory_order_acquire);
    return a ? a->producers() : 0;
}
double Engine::groupCapForTest() noexcept { return gTestGroupCap.load(std::memory_order_relaxed); }

// Which slots may go ahead and how they group: each live slot on its own (aheadBaseBlock, held, banned, quiet), then
// along the routing order every slot fed by one that stays live stays live too (a held or touched source keeps its
// folder bus, its send receivers and the effects it keys live, transitively), and so does a slot fed through
// something the producer cannot render for it (a latency crossfade, a VCA, modulation of a fader or send, a feedback
// send, more than AheadMember::kRoutes routes into the group). Connected slots form a group; a lone track goes ahead
// as a single track. A group that does not fit (more members than free rings, or its members' live cost over what
// the ahead thread may take on, aheadGroupCap_) is split: what receives stays live and its sources without inputs go
// ahead alone, as before groups. A group that fits but holds tracks already ahead waits for them to come back first.
// Called twice a callback: at its start for single tracks (a lead each, one a callback), at its end for groups (no
// lead: the thread renders their first frames before the next callback, aheadEnd). Returns true once one went ahead.
bool Engine::aheadForm(bool groups, bool lead, int64_t quiet) noexcept {
    MixGraph& g = *mixGraph_;
    PlayAhead& a = *ahead_;
    const bool threaded = a.threaded();
    // Each slot on its own, and a hash of all of it with the routing and the rings in use: unchanged since a pass that
    // did nothing, nothing would change now (the propagation and grouping below are skipped).
    bool any = false;
    const bool catchingUp = modulation_->aheadCatchingUp();
    uint64_t hash = routingSeq_ * 0x9E3779B97F4A7C15ull + (groups ? 1 : 2);
    auto mix = [&](uint64_t v) noexcept { hash = (hash ^ v) * 0x100000001B3ull; };
    for (int k = 0; k < liveCount_; ++k) {
        const int x = live_[k];
        Slot& s = slotAt(x);
        g.aheadComp[x] = x;
        g.aheadSize[x] = 0;
        g.aheadOk[x] = 0;
        int why = kWhyOk;
        if (!g.routable[x]) {
            why = kWhyInactive;
        } else if (s.ahead >= 0) {
            g.aheadOk[x] = 2;  // ahead already (alone or in a group): it may join a larger group, and comes back first
        } else {
            why = aheadBaseBlock(s);
            if (why == kWhyOk && (s.aheadHeld.load(std::memory_order_relaxed) ||
                                  (s.aheadHeldStage.load(std::memory_order_relaxed) >= 0 && !aheadStageable(s))))
                why = kWhyHeld;
            if (why == kWhyOk && (s.aheadBanLeft > 0 || s.aheadStageMiss)) why = kWhyBanned;
            if (why == kWhyOk && s.aheadQuiet < (threaded ? std::max(quiet, s.aheadQuietNeed) : quiet)) why = kWhyQuiet;
            if (why == kWhyOk && s.aheadQuiet < s.aheadRejoinNeed) why = kWhyQuiet;  // split off (aheadGroupSplit)
            if (why == kWhyOk && s.mode != (s.bus ? Slot::Mode::Bus : Slot::Mode::Play)) why = kWhyInactive;
            g.aheadOk[x] = why == kWhyOk;
            any = any || why == kWhyOk;
            // Waiting for the modulator copy (after Play or a jump, ModulationHost::aheadCatchingUp: about 40 ms): it
            // joins a few callbacks from now, so it counts as may-go for the routing and grouping below, and what it
            // connects to waits with it (else that would go ahead without it, be drained and formed again with it, a
            // re-render on every start). Marked by kWhyModulated with aheadOk set; nothing else goes ahead.
            if (why == kWhyModulated && catchingUp && modulation_->modulatesChains(s.index)) g.aheadOk[x] = 1;
        }
        g.aheadWhy[x] = static_cast<uint8_t>(why);
        mix(static_cast<uint64_t>(x) << 8 | static_cast<uint64_t>(why) << 2 | g.aheadOk[x]);
        mix(static_cast<uint64_t>(s.ahead + 1));
        // What decides whether it may feed another (feedBlock, latency): a latency crossfade, a VCA, modulation of its
        // fader, pan or sends; none of them moves routingSeq_ when it ends.
        uint64_t feed = (s.delayFading || s.delayFadeLeft > 0 ? 1u : 0u) | (s.vcaOn || s.vcaOffset != 0.0 ? 2u : 0u) |
                        (vca_ && vca_->bits(x).level != 0 ? 4u : 0u) | (modulation_->volume(x) ? 8u : 0u) |
                        (modulation_->pan(x) ? 16u : 0u);
        if (s.sends)
            for (int k = 0; k < s.sends->count; ++k)
                if (modulation_->send(x, k)) feed |= 32u << k;
        mix(feed);
    }
    if (!any) return false;
    int freeRings = 0;
    for (int i = 0; i < PlayAhead::kTracks; ++i)
        if (a.track(i).state.load(std::memory_order_acquire) == AheadTrack::Free && a.track(i).parked == 0) ++freeRings;
    // (Tests may lift the cap past 1: no cost gate, so a slow sanitizer build still forms its groups.)
    const double room = threaded && aheadGroupCap_ <= 1.0 ? std::min(aheadGroupCap_, kAheadBusyMostShare - a.busy()) : 1e9;
    mix(static_cast<uint64_t>(freeRings));
    mix(static_cast<uint64_t>(std::max(0.0, room) * 20.0));
    // Nothing changed since a pass that did nothing: its reasons still hold (unless a group waiting on a ring deeper
    // than its depth may go now).
    if (hash == aheadFormHashes_[groups] && !(groups && aheadFormDeepAt_ > 0 && aheadNow_ >= aheadFormDeepAt_)) {
        for (int k = 0; k < liveCount_; ++k) {
            const int x = live_[k];
            if (slotAt(x).ahead < 0 && g.routable[x]) g.aheadWhy[x] = slotAt(x).aheadWhyFormed;
        }
        return false;
    }
    // Why slot x cannot feed another member (kWhyOk: it can): its fader would have to run on the producer as well.
    auto feedBlock = [&](int x) noexcept -> int {
        const Slot& s = slotAt(x);
        if (s.vcaOn || s.vcaOffset != 0.0 || (vca_ && vca_->bits(x).level != 0)) return kWhyVca;
        if (modulation_->volume(x) || modulation_->pan(x)) return kWhyModulated;
        return kWhyOk;
    };
    auto stay = [&](int d, int why, bool& changed) noexcept {
        if (!g.aheadOk[d]) return;
        g.aheadOk[d] = 0;
        g.aheadWhy[d] = static_cast<uint8_t>(why);
        changed = true;
    };
    bool changed = true;
    for (int pass = 0; changed && pass <= g.orderCount; ++pass) {
        changed = false;
        for (int o = 0; o < g.orderCount; ++o) {
            const int x = g.slotOrder[o];
            const Slot& s = slotAt(x);
            const bool ok = g.aheadOk[x] != 0;
            const int feed = ok ? feedBlock(x) : kWhyLiveDependency;
            const int p = g.target[x];
            if (p >= 0 && p != g.master && g.position[x] < g.position[p])
                if (const int why = feed != kWhyOk                                      ? feed
                                    : s.delayFading || s.delayFadeLeft > 0 || (s.delay && !s.delay->twin) ? kWhyLatency
                                                                                        : kWhyOk;
                    why != kWhyOk)
                    stay(p, why, changed);
            if (!s.sends) continue;
            int into = 0;
            for (int k = 0; k < s.sends->count; ++k) {
                const SendTable::Route& r = s.sends->routes[k];
                if (!r.ok) continue;
                if (r.feedback) {
                    stay(r.dest, kWhyFeedback, changed);
                    continue;
                }
                if (!g.aheadOk[r.dest]) {
                    // Its notes and key reach a live effect only from a live track (keyNotes): it stays live too.
                    if (r.key >= 0 && ok) stay(x, kWhyKeysOut, changed);
                    continue;
                }
                ++into;
                const int why = feed != kWhyOk ? feed
                                : r.delay && !r.delay->twin ? kWhyLatency
                                : r.key < 0 && modulation_->send(x, k) ? kWhyModulated
                                : into > AheadMember::kRoutes ? kWhyRoutes
                                                              : kWhyOk;
                if (why != kWhyOk) stay(r.dest, why, changed);
            }
        }
    }
    // Groups: what connects slots that may go ahead.
    auto find = [&](int x) noexcept {
        while (g.aheadComp[x] != x) {
            g.aheadComp[x] = g.aheadComp[g.aheadComp[x]];
            x = g.aheadComp[x];
        }
        return x;
    };
    auto unite = [&](int x, int y) noexcept {
        x = find(x);
        y = find(y);
        if (x != y) g.aheadComp[y] = x;
    };
    auto feedsInto = [&](int x, auto&& each) noexcept {  // each(dest, key) for x's edges to slots that may go ahead
        const Slot& s = slotAt(x);
        const int p = g.target[x];
        if (p >= 0 && p != g.master && g.position[x] < g.position[p] && g.aheadOk[p]) each(p, false);
        if (s.sends)
            for (int k = 0; k < s.sends->count; ++k) {
                const SendTable::Route& r = s.sends->routes[k];
                if (r.ok && !r.feedback && g.aheadOk[r.dest]) each(r.dest, r.key >= 0);
            }
    };
    for (int o = 0; o < g.orderCount; ++o)
        if (const int x = g.slotOrder[o]; g.aheadOk[x]) feedsInto(x, [&](int d, bool) noexcept { unite(x, d); });
    for (int o = 0; o < g.orderCount; ++o)
        if (const int x = g.slotOrder[o]; g.aheadOk[x]) ++g.aheadSize[find(x)];
    // What a slot waiting for the modulator copy connects to waits too (passed over below).
    if (catchingUp)
        for (int o = 0; o < g.orderCount; ++o)
            if (const int x = g.slotOrder[o]; g.aheadOk[x] == 1 && g.aheadWhy[x] == kWhyModulated) g.aheadSize[find(x)] = -3;
    // Each group's fit: a ring per member, and its members' live cost within what the thread may take on.
    auto fits = [&](int root, int size, int& held) noexcept {
        held = 0;
        double load = 0;
        for (int o = 0; o < g.orderCount; ++o) {
            const int y = g.slotOrder[o];
            if (!g.aheadOk[y] || find(y) != root) continue;
            if (slotAt(y).ahead >= 0) ++held;
            // Ahead: what its ring costs the thread now; live: what it cost when last ahead while that is recent, else
            // its live cost as the thread will see it (aheadSpeedRatio_: a fast core's thread beside a slow callback);
            // aheadSlotShare.
            load += aheadSlotShare(slotAt(y));
        }
        return size <= AheadTrack::kMembers && freeRings + held >= size && (!threaded || load <= room);
    };
    // A group that does not fit: what receives stays live, its sources without inputs may go ahead alone.
    auto split = [&](int root) noexcept {
        for (int o = 0; o < g.orderCount; ++o) {
            const int y = g.slotOrder[o];
            if (!g.aheadOk[y] || find(y) != root) continue;
            bool receives = slotAt(y).bus || g.inCount[y] > 0;
            if (receives && slotAt(y).ahead < 0) {
                g.aheadOk[y] = 0;
                g.aheadWhy[y] = kWhyNoRing;
            }
        }
        for (int o = 0; o < g.orderCount; ++o) {
            const int y = g.slotOrder[o];
            if (!g.aheadOk[y] || find(y) != root) continue;
            bool keys = false;
            feedsInto(y, [&](int, bool key) noexcept { keys = keys || key; });
            if (keys || (slotAt(y).sends && slotAt(y).sends->keys)) {
                g.aheadOk[y] = 0;
                g.aheadWhy[y] = kWhyKeysOut;  // its key would reach an effect left live
            }
        }
    };
    bool went = false;
    int64_t deepWait = 0;  // the soonest a root held back by a deep ring may be fitted again (frames)
    for (int o = 0; o < g.orderCount; ++o) {
        const int x = g.slotOrder[o];
        if (!g.aheadOk[x] || slotAt(x).ahead >= 0) continue;
        const int root = find(x);
        const int size = g.aheadSize[root];
        if (size == 1 || size == -2) {  // alone, or what a split left
            if (slotAt(x).bus || slotAt(x).ahead >= 0) {
                if (size == 1) g.aheadWhy[x] = kWhyBus;  // a folder with nothing ahead in it: nothing to render ahead
                continue;
            }
            if (modulation_->modulatesChains(x)) {  // its modulation is worked out ahead in a group: of one
                if (size == 1 && groups && aheadFormGroup(root, 1, false)) {
                    went = true;
                    break;
                }
                if (size == -2) g.aheadWhy[x] = kWhyModulated;
                continue;
            }
            if (!groups && aheadFormSingle(slotAt(x), lead)) {
                went = true;
                if (lead) break;
            }
            continue;
        }
        if (size < 0) continue;  // passed over already
        int held = 0;
        if (!fits(root, size, held)) {
            split(root);
            g.aheadSize[root] = -2;
            --o;  // this slot again, as what the split left
            continue;
        }
        g.aheadSize[root] = -1;
        if (!groups) continue;
        if (held > 0) {  // tracks or groups ahead in it come back first (staggered, with their bits)
            // ... not while one plays on from its history (deeper than its depth, aheadDeep): played out exactly it
            // would come back seconds later, so the group waits (a pass a callback meanwhile).
            // The pass is retried once the deepest has played down to its depth (aheadFormDeepAt_), not every callback:
            // the rest of the pass is the same until then.
            int64_t deepFor = 0;
            for (int o2 = 0; o2 < g.orderCount; ++o2) {
                const int y = g.slotOrder[o2];
                if (!g.aheadOk[y] || slotAt(y).ahead < 0 || find(y) != root) continue;
                const AheadTrack& t = a.track(slotAt(y).ahead);
                if (aheadDeep(t))
                    deepFor = std::max<int64_t>(deepFor, t.head.load(std::memory_order_acquire) -
                                                             t.read.load(std::memory_order_relaxed) - t.size);
            }
            if (deepFor > 0) {
                deepWait = deepWait > 0 ? std::min(deepWait, deepFor) : deepFor;
                continue;
            }
            for (int o2 = 0; o2 < g.orderCount; ++o2) {
                const int y = g.slotOrder[o2];
                if (!g.aheadOk[y] || slotAt(y).ahead < 0 || find(y) != root) continue;
                AheadTrack& t = a.track(slotAt(y).ahead);
                if (!t.drain.load(std::memory_order_relaxed)) aheadRequestDrain(t, false, kAheadRegroup);
            }
            went = true;
            continue;
        }
        if (aheadFormGroup(root, size, false)) {
            went = true;
            break;  // one a callback
        }
    }
    aheadFormHashes_[groups] = went ? 0 : hash;
    if (groups) aheadFormDeepAt_ = deepWait > 0 && !went ? aheadNow_ + deepWait : 0;
    for (int k = 0; k < liveCount_; ++k) slotAt(live_[k]).aheadWhyFormed = g.aheadWhy[live_[k]];
    return went;
}

// A lone track goes ahead (the first slice's way): false when no ring is free or an edit is on its way.
bool Engine::aheadFormSingle(Slot& s, bool lead) noexcept {
    PlayAhead& a = *ahead_;
    int free = 0;
    while (free < PlayAhead::kTracks &&
           (a.track(free).state.load(std::memory_order_acquire) != AheadTrack::Free || a.track(free).parked > 0))
        ++free;
    if (free == PlayAhead::kTracks) {
        mixGraph_->aheadWhy[s.index] = kWhyNoRing;
        return false;
    }
    // An edit on its way stops it (aheadEdit's other half).
    s.aheadOwned.store(true, std::memory_order_seq_cst);
    if (s.aheadTouch.load(std::memory_order_seq_cst) != s.aheadTouchSeen) {
        s.aheadOwned.store(false, std::memory_order_seq_cst);
        return false;
    }
    s.aheadQuietNeed = 0;
    s.aheadRejoinNeed = 0;
    AheadTrack& t = a.track(free);
    t.clear();
    t.slot = s.index;
    t.slotRef = &s;
    t.lastN0 = s.lastN;
    t.lastLayerLen = s.layerLen;
    syncClock();
    t.clock = clock_;
    t.clock.ahead = true;
    t.clock.profile = nullptr;
    t.clock.previewChunk = false;
    t.clock.chunk = -2;  // no key is ever stamped with it: a keyed effect hears silence, as with no key routed
    t.clock.steps = t.steps;
    t.groupLoad = s.aheadCost * 1e-9 * sr_;  // its live cost (aheadSpeedRatio_)
    // Per-device stages (aheadRenderStaged): the instrument and each insert run on their own frontier, so an edit to
    // one device lands there and the track stays ahead. Not with a chain crossfade or a reset still due (they run the
    // chain whole), nor with more inserts than the stages hold.
    {
        const ComponentChain* ins = s.inserts;
        const size_t n = ins ? ins->audioEntries() : 0;
        t.staged = aheadStagesOn_ && !s.insertsIdle && !s.insertsFading && s.insertsFadeLeft == 0 &&
                   (!ins || ins->size() == n) && n <= static_cast<size_t>(AheadTrack::kStages);
        t.stages = t.staged ? static_cast<int>(n) : 0;
        t.limitFrames.store(aheadStageFrames_, std::memory_order_relaxed);
        t.limitStage.store(std::min(s.aheadStageLimit, AheadTrack::kStages + 1), std::memory_order_relaxed);
        s.aheadStaged.store(t.staged, std::memory_order_seq_cst);
    }
    s.ahead = free;
    s.aheadMember = 0;
    aheadTracks_.fetch_add(1, std::memory_order_relaxed);
    if (lead) aheadLeads_.fetch_add(1, std::memory_order_relaxed);
    t.state.store(lead ? AheadTrack::Lead : AheadTrack::Worker, std::memory_order_release);
    return true;
}

// A group goes ahead: its slots in routing order, each on a free ring, the first leading (its producer renders them
// all, aheadRenderGroup), with what each feeds inside the group and its mix as it is now. False (nothing changed)
// when there are too few free rings or an edit is on its way to one of them.
bool Engine::aheadFormGroup(int root, int size, bool lead) noexcept {
    MixGraph& g = *mixGraph_;
    PlayAhead& a = *ahead_;
    auto inGroup = [&](int x) noexcept {
        int y = x;
        while (g.aheadComp[y] != y) y = g.aheadComp[y];
        return g.aheadOk[x] && y == root;
    };
    int slots[AheadTrack::kMembers];
    int count = 0;
    for (int o = 0; o < g.orderCount && count < AheadTrack::kMembers; ++o)
        if (inGroup(g.slotOrder[o])) slots[count++] = g.slotOrder[o];
    int rings[AheadTrack::kMembers];
    int free = 0;
    // Members share the leader's history bounds (keepFrom, room, a rewind), so every ring in a group has the same
    // history length: after a budget change, one still on its old arrays (handed back after takeRings) waits.
    for (int i = 0; i < PlayAhead::kTracks && free < size; ++i) {
        const AheadTrack& r = a.track(i);
        if (r.state.load(std::memory_order_acquire) != AheadTrack::Free || r.parked != 0) continue;
        if (free > 0 && r.histCap != a.track(rings[0]).histCap) continue;
        rings[free++] = i;
    }
    if (size > AheadTrack::kMembers || count != size || free < size) {
        for (int k = 0; k < count; ++k) g.aheadWhy[slots[k]] = kWhyNoRing;
        return false;
    }
    // An edit on its way to any of them stops the group (aheadEdit's other half, as for a single track).
    for (int k = 0; k < count; ++k) {
        Slot& s = slotAt(slots[k]);
        s.aheadOwned.store(true, std::memory_order_seq_cst);
        if (s.aheadTouch.load(std::memory_order_seq_cst) != s.aheadTouchSeen) {
            for (int j = 0; j <= k; ++j) slotAt(slots[j]).aheadOwned.store(false, std::memory_order_seq_cst);
            return false;
        }
    }
    // Modulated members' captures first (aheadReady said they could be): one that fails keeps the group from going
    // ahead (never ahead unmodulated).
    for (int k = 0; k < count; ++k) {
        Slot& s = slotAt(slots[k]);
        AheadModCapture& cap = aheadMembers_[static_cast<size_t>(rings[k])].mod;
        if (!modulation_->aheadCapture(s.index, s.instrument, s.inserts, cap) ||
            (modulation_->modulatesChains(s.index) && cap.dests == 0)) {
            for (int j = 0; j < count; ++j) slotAt(slots[j]).aheadOwned.store(false, std::memory_order_seq_cst);
            for (int j = 0; j < count; ++j) g.aheadWhy[slots[j]] = kWhyModulated;
            return false;
        }
    }
    AheadTrack& lead0 = a.track(rings[0]);
    auto memberOf = [&](int x) noexcept {
        for (int k = 0; k < count; ++k)
            if (slots[k] == x) return k;
        return -1;
    };
    for (int k = 0; k < count; ++k) {
        Slot& s = slotAt(slots[k]);
        AheadTrack& e = a.track(rings[k]);
        e.clear();
        e.slot = s.index;
        e.slotRef = &s;
        e.lastN0 = s.lastN;
        e.lastLayerLen = s.layerLen;
        lead0.member[k] = &e;
        AheadMember& p = aheadMembers_[static_cast<size_t>(rings[k])];
        p.slot = s.index;
        p.s = &s;
        p.bus = s.bus;
        p.inserts = s.inserts != nullptr;
        const int to = g.target[s.index];
        p.parent = to >= 0 && to != g.master && g.position[s.index] < g.position[to] ? memberOf(to) : -1;
        p.target = slotTarget(s);
        p.vol = bitsToDouble(s.vol.load(std::memory_order_relaxed));
        p.pan = bitsToDouble(s.pan.load(std::memory_order_relaxed));
        p.gain = s.gain;
        const lib::PanGains pg = lib::constantPowerPan(p.pan);
        p.gl = pg.left;
        p.gr = pg.right;
        p.routes = 0;
        p.keys = false;
        p.received = false;
        p.keyEventCount = 0;
        if (s.sends)
            for (int j = 0; j < s.sends->count && p.routes < AheadMember::kRoutes; ++j) {
                const SendTable::Route& r = s.sends->routes[j];
                const int d = r.ok && !r.feedback ? memberOf(r.dest) : -1;
                if (d < 0) continue;
                AheadMember::Route& q = p.route[p.routes++];
                q.k = j;
                q.dest = d;
                q.key = r.key;
                q.level = r.level;
                q.gain = r.gain;
                q.mute = r.mute;
                q.pre = r.pre;
                q.tapPre = r.tapPre;
                q.delay = r.delay;
                p.keys = p.keys || r.key >= 0;
            }
        p.shadow = p.parent >= 0 || p.routes > 0;
        p.leaving = p.silent = p.live = p.cut = false;
        p.fadeLen = p.fadeLeft = 0;
        p.fadeStart = -1;
        p.seenTarget = p.target;
        p.seenVol = p.vol;
        p.seenPan = p.pan;
        // Latency compensation on what it feeds: the producer's copies start from the lines' state now (cleared, as
        // the live node will clear them, when they hold audio from before a stop or a silence).
        p.delay = p.parent >= 0 ? s.delay : nullptr;
        if (p.delay) p.delay->twin->copyFrom(*p.delay, s.delayStale);
        for (int j = 0; j < p.routes; ++j)
            if (DelayLine* d = p.route[j].delay) d->twin->copyFrom(*d, s.routesStale);
    }
    lead0.members = count;
    lead0.group = true;
    // Device edits (docs/engine.md, Per-device stages): a member's device takes an edit at the group's next chunk, with
    // no drain; while one of its devices is held or just edited the whole group stays within aheadStageFrames_ of the
    // playhead (the group is one stage: its members feed each other chunk by chunk).
    lead0.staged = aheadStagesOn_;
    lead0.stages = 0;
    lead0.limitFrames.store(aheadStageFrames_, std::memory_order_relaxed);
    {
        bool held = false;
        for (int k = 0; k < count; ++k) held = held || slotAt(slots[k]).aheadStageLimit < (1 << 30);
        lead0.limitStage.store(held ? 0 : AheadTrack::kStages + 1, std::memory_order_relaxed);
    }
    for (int k = 0; k < count; ++k) slotAt(slots[k]).aheadStaged.store(lead0.staged, std::memory_order_seq_cst);
    lead0.routingSeq = routingSeq_;
    lead0.groupLoad = 0;
    for (int k = 0; k < count; ++k) lead0.groupLoad += slotAt(slots[k]).aheadCost * 1e-9 * sr_;
    syncClock();
    lead0.clock = clock_;
    lead0.clock.ahead = true;
    lead0.clock.profile = nullptr;
    lead0.clock.previewChunk = false;
    lead0.keyTag = kAheadKeyTagBase + (++aheadKeyTag_ << 32);
    lead0.clock.chunk = lead0.keyTag;
    lead0.clock.steps = lead0.steps;
    lead0.clock.modClock = modulation_->clock();
    lead0.clock.group = &lead0;
    lead0.clock.aheadMod = false;
    for (int k = 0; k < count; ++k) lead0.clock.aheadMod = lead0.clock.aheadMod || aheadMembers_[static_cast<size_t>(rings[k])].mod.dests > 0;
    for (int k = 0; k < count; ++k) {
        Slot& s = slotAt(slots[k]);
        s.ahead = rings[0];
        s.aheadMember = k;
        s.aheadQuietNeed = 0;
        s.aheadRejoinNeed = 0;
        if (k > 0) a.track(rings[k]).state.store(AheadTrack::Member, std::memory_order_release);
    }
    aheadTracks_.fetch_add(count, std::memory_order_relaxed);
    ++aheadGroups_;
    if (lead) aheadLeads_.fetch_add(1, std::memory_order_relaxed);
    // The thread starts no chunk before the callback's first look (its first chunk, in flight then, could not be
    // waited for: one core, a slow build): the callback renders the group's first callback and margin, then the
    // thread takes over (planAheadGroup).
    lead0.callbackWants.store(a.threaded(), std::memory_order_release);
    lead0.state.store(lead ? AheadTrack::Lead : AheadTrack::Worker, std::memory_order_release);
    return true;
}

// Every chunk the group plays from its rings: -1 while it may stay ahead, else why it comes back (an AheadCause).
// What live would hear at once comes back the fast way (`fast`: 5 ms fade, chased): a member muted, soloed out or
// shed, an audio track that may hear its input (armed or monitoring; checked over every member first, so no slower
// reason of an earlier member hides it), a routing change into or inside the group (a track newly routed into a
// folder, a new send). A mix change of a member feeding another (its fader, pan, a VCA, modulation of them or of a
// send into the group) brings back only what it feeds (aheadGroupSplit), or the whole group where that cannot leave
// alone. The rest drains (its rings play out): a member that may not be ahead any more for another reason, a change of
// the members' order. Members split off (live) are live slots: nothing here is theirs.
int Engine::aheadGroupCheck(AheadTrack& t, bool& fast) noexcept {
    fast = false;
    // An audio track armed or monitoring (a project update): its input heard at once, whatever else blocks another
    // member first (a slow reason found earlier in the members' order would otherwise keep the group draining).
    for (int k = 0; k < t.members; ++k) {
        if (aheadPlan(*t.member[k]).live) continue;
        const Slot& s = *aheadPlan(*t.member[k]).s;
        if ((!s.bus && s.instrument && s.instrument->liveInput()) || (s.inserts && s.inserts->liveInput())) {
            fast = true;
            return kAheadProject;
        }
    }
    if (t.routingSeq != routingSeq_) {
        const int routing = aheadGroupRouting(t);
        if (routing == 2) {
            fast = true;
            return kAheadProject;
        }
        if (routing == 1) return kAheadProject;
        t.routingSeq = routingSeq_;
    }
    bool anyLive = false;
    for (int k = 0; k < t.members; ++k) anyLive = anyLive || aheadPlan(*t.member[k]).live || aheadPlan(*t.member[k]).leaving;
    for (int k = 0; k < t.members; ++k) {
        AheadMember& p = aheadPlan(*t.member[k]);
        if (p.live) continue;
        const Slot& s = *p.s;
        int why = aheadBaseBlock(s);
        // Its fader at 0 (no mute, solo or shedding): a fader move. What it feeds comes back, and a track live would
        // plan Silent (no keys out) goes silent once its gain is 0 (aheadGroupDetach); a bus runs on at 0 live too.
        const bool faderShut = why == kWhyMuted && slotOpen(s);
        if (faderShut) {
            why = kWhyOk;
            if (!p.leaving && !s.bus && !(s.sends && s.sends->keys)) {
                if (k == 0 || !aheadGroupSplit(t, k, -1, true)) {  // (the leader leaves only with its group)
                    fast = true;
                    return kAheadMute;
                }
            }
        } else if (p.leaving && p.silent) {
            p.leaving = p.silent = false;  // raised again before its gain reached 0: it stays ahead
        }
        if (why == kWhyMuted || why == kWhyShed) {
            fast = true;
            return kAheadMute;
        }
        if (why == kWhyPreviewing || why == kWhyAudition) {
            fast = true;
            return kAheadPreview;
        }
        if (why == kWhyInactive) return kAheadProject;
        if (why == kWhyLiveInput) {  // its input turned on since the scan above (the control thread's flag)
            fast = true;
            return kAheadProject;
        }
        if (why != kWhyOk && why != kWhyModulated) return kAheadOther;
        // Its modulation (aheadStill: the copy in step, the same links and amounts), as live hears it: at once.
        if (!modulation_->aheadStill(aheadPlan(*t.member[k]).mod, s.instrument, s.inserts)) {
            fast = true;
            return kAheadEdit;
        }
        // A member that feeds one gone live moving its mix: those stay live a while longer (no regroup mid-drag).
        if (anyLive && (p.parent >= 0 || p.routes > 0)) {
            const double vol = bitsToDouble(s.vol.load(std::memory_order_relaxed));
            const double pan = bitsToDouble(s.pan.load(std::memory_order_relaxed));
            const double target = slotTarget(s);
            if (target != p.seenTarget || vol != p.seenVol || pan != p.seenPan) {
                p.seenTarget = target;
                p.seenVol = vol;
                p.seenPan = pan;
                for (int j = 0; j < t.members; ++j)
                    if (const AheadMember& q = aheadPlan(*t.member[j]); q.live) {
                        q.s->aheadQuiet = 0;
                        q.s->aheadRejoinNeed = static_cast<int64_t>(kSplitQuietSeconds * sr_);
                    }
            }
        }
        if (!p.shadow) continue;
        if (aheadMixMoved(p) && !aheadGroupSplit(t, k, -1, false)) {
            fast = true;
            return faderShut ? kAheadMute : kAheadEdit;
        }
        for (int j = 0; j < p.routes; ++j)
            if (p.route[j].key < 0 && modulation_->send(p.slot, p.route[j].k) && !aheadGroupSplit(t, k, j, false)) {
                fast = true;
                return kAheadEdit;
            }
    }
    return -1;
}

// Whether a member's mix (its fader, pan, a VCA, modulation of them) is other than the producer works it out from.
bool Engine::aheadMixMoved(const AheadMember& p) noexcept {
    const Slot& s = *p.s;
    return slotTarget(s) != p.target || bitsToDouble(s.vol.load(std::memory_order_relaxed)) != p.vol ||
           bitsToDouble(s.pan.load(std::memory_order_relaxed)) != p.pan || s.vcaOn || s.vcaOffset != 0.0 ||
           (vca_ && vca_->bits(p.slot).level != 0) || modulation_->volume(p.slot) || modulation_->pan(p.slot);
}

// A mix move of member `from` (route >= 0: modulation of that send alone; `silent`: its fader at 0, so it goes silent
// too): every member downstream of it, through folder buses and sends, leaves the group, the fast way (its ring fades
// out over 5 ms, then it is live: aheadGroupDetach), and every other member keeps its ring: their pre-fader signals do
// not depend on it, and their own tails were live already. A route that does not hear the move stays: a pre-fader
// send or key, unless the fader reached or left 0 (live silences a muted track's sends). False when the move reaches
// a member that cannot leave alone (the leader, or one a member staying ahead keys: its key notes are worked out on the
// group's clock only): the whole group comes back.
bool Engine::aheadGroupSplit(AheadTrack& t, int from, int route, bool silent) noexcept {
    const int n = t.members;
    bool out[AheadTrack::kMembers] = {};
    {
        const AheadMember& p = aheadPlan(*t.member[from]);
        const bool shut = (slotTarget(*p.s) > 0.0) != (p.target > 0.0);
        if (route < 0 && p.parent >= 0) out[p.parent] = true;
        for (int j = 0; j < p.routes; ++j) {
            const AheadMember::Route& r = p.route[j];
            if (route >= 0 ? j == route : !r.pre || (r.key < 0 && shut)) out[r.dest] = true;
        }
    }
    for (bool grew = true; grew;) {
        grew = false;
        for (int k = 0; k < n; ++k) {
            if (!out[k]) continue;
            const AheadMember& q = aheadPlan(*t.member[k]);
            auto mark = [&](int d) noexcept {
                if (d >= 0 && !out[d]) out[d] = grew = true;
            };
            mark(q.parent);
            for (int j = 0; j < q.routes; ++j) mark(q.route[j].dest);
        }
    }
    if (silent) out[from] = true;
    if (out[0]) return false;
    for (int k = 0; k < n; ++k) {
        const AheadMember& q = aheadPlan(*t.member[k]);
        if (out[k] || q.live) continue;
        for (int j = 0; j < q.routes; ++j)
            if (q.route[j].key >= 0 && out[q.route[j].dest]) return false;
    }
    bool any = false;
    const int fade = static_cast<int>(std::min<int64_t>(t.fill(), std::max<int64_t>(1, std::llround(kSplitFadeSeconds * sr_))));
    for (int k = 0; k < n; ++k) {
        AheadMember& q = aheadPlan(*t.member[k]);
        if (!out[k] || q.live || q.leaving) continue;
        q.leaving = true;
        q.silent = silent && k == from;
        q.cut = !q.silent && q.bus && !q.inserts && !q.s->inserts && q.s->insertsFadeLeft == 0;
        q.fadeLen = q.fadeLeft = q.silent || q.cut ? 0 : fade;  // a silent one: its own fader takes it to 0
        any = true;
    }
    if (any) aheadCount(kAheadEdit);
    return true;
}

// The callback, planning the group: members whose fade out ended (a silent one: its gain at 0) leave it, live from
// this chunk (as aheadHandBackGroup brings a member back), while the producer is in no chunk (`producing` taken: it
// reads which members are live only between chunks). Their rings stay the group's. True: `planning` left.
bool Engine::aheadGroupDetach(AheadTrack& t, const Slot& planning) noexcept {
    auto ready = [&](const AheadMember& q) noexcept {
        return q.leaving && (q.silent ? q.s->gain == 0.0 : q.fadeLeft == 0 || t.fill() == 0);
    };
    bool any = false;
    for (int k = 0; k < t.members; ++k) any = any || ready(aheadPlan(*t.member[k]));
    if (!any) return false;
    int idle = 0;
    // The thread in a chunk: it starts no other until this has run (detachWants), so the next chunk's try succeeds.
    if (ahead_->threaded()) {
        t.detachWants.store(true, std::memory_order_release);
        if (!t.producing.compare_exchange_strong(idle, 2, std::memory_order_acq_rel)) return false;
    }
    // A staged group's automation tables first (as aheadHandBackGroup's): one without room waits a chunk.
    bool left = false, tables = true;
    if (t.staged)
        for (int k = 0; k < t.members; ++k)
            if (ready(aheadPlan(*t.member[k]))) tables = aheadAutomationBack(*t.member[k], true) && tables;
    const bool forget = aheadRanAhead(t) > 0;  // what its instrument and effects ran ahead would be heard twice
    double liveSum = 0;
    for (int k = 0; k < t.members; ++k) liveSum += aheadPlan(*t.member[k]).s->aheadCost;
    for (int k = 0; k < t.members && tables; ++k) {
        AheadMember& q = aheadPlan(*t.member[k]);
        if (!ready(q)) continue;
        Slot& s = *q.s;
        aheadKeepThreadShare(t, s, liveSum > 0 ? s.aheadCost / liveSum : 1.0 / t.members);
        q.leaving = false;
        q.live = true;
        s.aheadOwned.store(false, std::memory_order_seq_cst);
        s.aheadStaged.store(false, std::memory_order_seq_cst);
        s.ahead = -1;
        s.aheadMember = 0;
        s.mode = s.bus ? Slot::Mode::Bus : Slot::Mode::Play;
        // It stays live while the mix around it moves (aheadGroupCheck), then may rejoin (a regroup).
        s.aheadQuiet = 0;
        s.aheadRejoinNeed = static_cast<int64_t>(kSplitQuietSeconds * sr_);
        // (a silent one is planned Silent: it starts afresh when raised, as live's; a bus that only sums carries on)
        if (!q.silent && !q.cut) {
            if (forget) aheadForgetAhead(s);
            if (!s.bus) s.epoch = -1;  // planTrack starts its pass over at the playhead: held notes go, the rest chased
            s.aheadFadeLen = s.aheadFadeIn = std::max(1, static_cast<int>(std::llround(kSplitFadeSeconds * sr_)));
        }
        q.silent = q.cut = false;
        aheadTracks_.fetch_sub(1, std::memory_order_relaxed);
        aheadHandBacks_.fetch_add(1, std::memory_order_relaxed);
        left = left || &s == &planning;
    }
    // What still feeds a member ahead keeps its shadow; the rest feed live members only (their own tails do that).
    for (int k = 0; k < t.members; ++k) {
        AheadMember& q = aheadPlan(*t.member[k]);
        if (q.live) continue;
        bool feeds = q.parent >= 0 && !aheadPlan(*t.member[q.parent]).live;
        for (int j = 0; j < q.routes; ++j) feeds = feeds || !aheadPlan(*t.member[q.route[j].dest]).live;
        q.shadow = feeds;
    }
    if (ahead_->threaded()) {
        if (tables) t.detachWants.store(false, std::memory_order_release);
        t.producing.store(0, std::memory_order_release);
    }
    routingDirty_ = true;
    return left;
}

// After a routing update: 0 when the group's routing is what it was formed on (each member's folder bus and routes
// into the group, nothing else arriving into a member, the members in the same order: the order the producer sums
// them in), 1 when only the members' order moved (a reorder: drained, as an edit), 2 when the routing changed.
int Engine::aheadGroupRouting(const AheadTrack& t) noexcept {
    const MixGraph& g = *mixGraph_;
    int memberOfSlot[AheadTrack::kMembers];
    for (int k = 0; k < t.members; ++k) memberOfSlot[k] = aheadPlan(*t.member[k]).slot;
    auto memberOf = [&](int x) noexcept {
        for (int k = 0; k < t.members; ++k)
            if (memberOfSlot[k] == x) return k;
        return -1;
    };
    int children[AheadTrack::kMembers] = {}, routesIn[AheadTrack::kMembers] = {};
    for (int k = 0; k < t.members; ++k) {
        const AheadMember& p = aheadPlan(*t.member[k]);
        const Slot& s = *p.s;
        if (!g.routable[p.slot]) return 2;
        const int to = g.target[p.slot];
        const int parent = to >= 0 && to != g.master && g.position[p.slot] < g.position[to] ? memberOf(to) : -1;
        if (parent != p.parent) return 2;
        if (parent >= 0) ++children[parent];
        int j = 0;
        if (s.sends)
            for (int r = 0; r < s.sends->count; ++r) {
                const SendTable::Route& route = s.sends->routes[r];
                const int d = route.ok ? memberOf(route.dest) : -1;
                if (d < 0) continue;
                if (route.feedback || j >= p.routes || p.route[j].k != r || p.route[j].dest != d) return 2;
                ++routesIn[d];
                ++j;
            }
        if (j != p.routes) return 2;
    }
    for (int k = 0; k < t.members; ++k) {
        const int x = memberOfSlot[k];
        if (g.inCount[x] != routesIn[k]) return 2;
        int kids = 0;
        for (int j = 0; j < liveCount_; ++j)
            if (const int y = live_[j]; g.routable[y] && g.target[y] == x && g.position[y] < g.position[x]) ++kids;
        if (kids != children[k]) return 2;
    }
    for (int k = 1; k < t.members; ++k)
        if (g.position[memberOfSlot[k - 1]] > g.position[memberOfSlot[k]]) return 1;
    return 0;
}

// ---------- the producer (the ahead thread, or the callback while it builds the lead) ----------

// A group's next chunk: every member in routing order, as the mix graph would run its node's pre-fader half (a track's
// instrument, the sends into it and its inserts; a bus's children summed as the graph sums them, the sends into it and
// its inserts), then, for a member feeding another, its fader, pan and routes into the group as its node's tail runs
// them (aheadShadow). Each member's pre-fader signal goes to its ring; the members' own tails stay live.
int Engine::aheadRenderGroup(AheadTrack& t, int most) noexcept {
    if (!t.room()) return 0;
    // Tests: the thread preempted inside a chunk (it holds `producing`) while this many callbacks run, once.
    if (gTestChunkHold.load(std::memory_order_relaxed) > 0 && t.producing.load(std::memory_order_relaxed) == 1)
        if (const uint32_t n = gTestChunkHold.exchange(0, std::memory_order_relaxed); n > 0) {
            const uint64_t from = aheadCallbacksForTest_.load(std::memory_order_relaxed);
            // (PlayAhead::nap: on time on Windows too; aheadRenderStaged's hold)
            for (int guard = 0; guard < 2000 && aheadCallbacksForTest_.load(std::memory_order_relaxed) < from + n; ++guard)
                PlayAhead::nap(500000LL);
        }
    TrackClock& c = t.clock;
    if (!t.loopTaken()) return 0;  // a loop change moved a wrap it rendered: nothing more (the callback drops it)
    int m = static_cast<int>(std::min<int64_t>({static_cast<int64_t>(most), kBlock, c.wrapAt() - c.g}));
    if (m <= 0) return 0;
    const int n = t.members;
    // A member's device held or just edited: the thread keeps the group within its limit of the playhead (the
    // callback's catch-up renders what the ring lacks whatever the limit).
    if (t.staged && t.limitStage.load(std::memory_order_relaxed) == 0 && !t.drain.load(std::memory_order_relaxed) &&
        t.producing.load(std::memory_order_relaxed) != 2 &&
        t.head.load(std::memory_order_relaxed) >= t.read.load(std::memory_order_acquire) + t.limitFrames.load(std::memory_order_relaxed))
        return 0;
    // Tests: the thread's chunk time reads this long while set (a slow or preempted core).
    if (const uint32_t ms = gAheadSlowChunkMs.load(std::memory_order_relaxed); ms > 0)
        t.chunkNsMost.store(static_cast<uint64_t>(ms) * 1000000u, std::memory_order_relaxed);
    // Automation tables handed over (aheadRoute): each member's in before this chunk (its devices read them from here).
    // (A member split off is live: nothing of it is the producer's, aheadGroupDetach.)
    for (int k = 0; k < n; ++k) {
        AheadTrack& e = *t.member[k];
        if (aheadPlan(e).live) continue;
        for (int i = 0; i < 2; ++i)
            if (e.autoState[i].load(std::memory_order_acquire) == 1) {
                Slot& s = *aheadPlan(e).s;
                ComponentChain* chain = i == 0 ? s.instrument : s.inserts;
                void* next = e.autoPtr[i];
                e.autoPtr[i] = chain ? chain->swapAutomation(static_cast<ComponentAutomation*>(next)) : next;
                e.autoState[i].store(2, std::memory_order_release);
            }
    }
    if (c.aheadMod)  // the modulators run ahead have not reached this chunk yet: wait (the callback keeps them ahead)
        for (int k = 0; k < n; ++k)
            if (!aheadPlan(*t.member[k]).live &&
                !modulation_->aheadCovers(aheadPlan(*t.member[k]).mod, c.modClock, static_cast<uint32_t>(m)))
                return 0;
    for (int k = 0; k < n; ++k)
        if (AheadMember& p = aheadPlan(*t.member[k]); !p.bus && !p.live) planTrack(*p.s, m, c);  // cut at its pass's end
    if (!c.timeConstant) c.song->tempo.stepsAt(c.g, m, t.steps);
    c.chunk = ++t.keyTag;  // this chunk's tag for the keys the members write and read
    for (int k = 0; k < n; ++k) {
        AheadMember& p = aheadPlan(*t.member[k]);
        p.received = false;
        if (p.bus && !p.live) {
            std::fill_n(p.sumL, m, 0.0f);
            std::fill_n(p.sumR, m, 0.0f);
        }
    }
    for (int k = 0; k < n; ++k) {
        AheadMember& p = aheadPlan(*t.member[k]);
        if (p.live) continue;
        Slot& s = *p.s;
        if (!p.bus) {
            runInstrument(s, m, c);
            if (p.received) {  // sends into the track sum with its instrument, before its inserts (runTrackNode)
                for (int i = 0; i < m; ++i) {
                    p.preL[i] = routeSample(static_cast<double>(s.instL[i]) + p.recvL[i]);
                    p.preR[i] = routeSample(static_cast<double>(s.instR[i]) + p.recvR[i]);
                }
            } else {
                std::copy_n(s.instL, m, p.preL);
                std::copy_n(s.instR, m, p.preR);
            }
            runInserts(s, p.preL, p.preR, m, c);
        } else if (p.received || p.inserts) {  // runBusNode's input stage
            for (int i = 0; i < m; ++i) {
                p.preL[i] = p.received ? routeSample(static_cast<double>(p.sumL[i]) + p.recvL[i]) : p.sumL[i];
                p.preR[i] = p.received ? routeSample(static_cast<double>(p.sumR[i]) + p.recvR[i]) : p.sumR[i];
            }
            if (p.inserts) runInserts(s, p.preL, p.preR, m, c);
        } else {
            std::copy_n(p.sumL, m, p.preL);
            std::copy_n(p.sumR, m, p.preR);
        }
        if (p.shadow) aheadShadow(p, t, m, c);
    }
    const int64_t w = t.written.load(std::memory_order_relaxed);
    for (int k = 0; k < n; ++k) {
        const AheadMember& p = aheadPlan(*t.member[k]);
        if (p.live) continue;
        t.member[k]->pushAt(w, p.preL, p.preR, m, p.bus ? 0 : p.s->n0, p.bus ? 1.0 : p.s->layerLen, c.g);
    }
    t.head.store(w + m, std::memory_order_release);
    t.written.store(w + m, std::memory_order_release);
    const int64_t wrap = c.wrapAt(), epoch = c.epoch;
    c.advance(m);
    c.modClock += m;
    if (c.epoch != epoch) t.noteWrap(t.head.load(std::memory_order_relaxed), wrap, c.g);
    return m;
}

const ChainModulation* Engine::aheadModulation(Slot& s, ModChainKind kind, const TrackClock& c, int m) noexcept {
    AheadTrack& t = *static_cast<AheadTrack*>(c.group);  // never ahead_ (it is reset while the thread stops)
    AheadMember& p = aheadPlan(*t.member[s.aheadMember]);
    // Whoever renders the group now (`producing`: 1 an ahead thread, its own scratch by its number; 2 the callback's
    // catch-up; 0 a test's sync fill, on the callback with no thread) writes its own scratch.
    static_assert(ModulationHost::kAheadScratches >= 1 + PlayAhead::kMaxProducers, "a scratch per producer");
    const int producer = t.producing.load(std::memory_order_relaxed) == 2 ? 0 : 1 + PlayAhead::currentProducer();
    return p.mod.dests ? modulation_->aheadForChain(p.mod, kind, c.modClock, static_cast<uint32_t>(m), producer) : nullptr;
}

// A member feeding another, after its pre-fader half: its fader and pan as its node's tail works them out
// (runTrackNode's per-sample loop, runBusNode's balance), from the mix it had when the group formed (aheadGroupCheck
// brings the group back on any change), into its folder bus's sum as the graph adds it; then its routes into the group
// as runRoutes works them out, summed into each destination as pullRoutes sums them.
void Engine::aheadShadow(AheadMember& p, AheadTrack& t, int m, const TrackClock& c) noexcept {
    Slot& s = *p.s;
    const bool volumeLane = s.automation && !s.automation->volume.empty();
    const bool panLane = s.automation && !s.automation->pan.empty();
    auto stepAt = [&](int i) noexcept {
        return c.timeConstant ? static_cast<double>(c.g + i) / c.stepLen : c.steps[i];  // songStep's
    };
    const double target = p.target;
    const double coef = trackGainCoef_;
    for (int i = 0; i < m; ++i) {
        const double step = volumeLane || panLane ? stepAt(i) : 0.0;
        const double desired = target > 0.0 ? (volumeLane ? target * laneValue(s.automation->volume, step, 1.0) : target) : 0.0;
        if (volumeLane) {
            p.gain = desired;
        } else if (p.gain != desired) {
            p.gain += (desired - p.gain) * coef;
            if (std::fabs(desired - p.gain) < 1e-6) p.gain = desired;
        }
        if (!p.bus) {
            const double vl = static_cast<double>(p.preL[i]) * p.gain;
            const double vr = static_cast<double>(p.preR[i]) * p.gain;
            double gl = p.gl, gr = p.gr;
            if (panLane) {
                const lib::PanGains g = lib::constantPowerPan(laneValue(s.automation->pan, step, p.pan));
                gl = g.left;
                gr = g.right;
            }
            p.outL[i] = routeSample(vl * gl);
            p.outR[i] = routeSample(vr * gr);
        } else {
            const double pan = panLane ? laneValue(s.automation->pan, step, p.pan) : p.pan;
            const double leftPan = pan > 0.0 ? 1.0 - pan : 1.0;
            const double rightPan = pan < 0.0 ? 1.0 + pan : 1.0;
            p.outL[i] = routeSample(static_cast<double>(p.preL[i]) * (p.gain * leftPan));
            p.outR[i] = routeSample(static_cast<double>(p.preR[i]) * (p.gain * rightPan));
        }
    }
    if (p.routes > 0) aheadShadowRoutes(p, t, m, c);  // its sends and keys read its fader's output before the delay
    // Into its folder bus (unless split off: live, it adds its children itself), in time (runDelay), as the graph's
    // summing input adds its children.
    if (p.parent >= 0 && !aheadPlan(*t.member[p.parent]).live) {
        if (p.delay) p.delay->twin->run(p.outL, p.outR, m);
        AheadMember& q = aheadPlan(*t.member[p.parent]);
        for (int i = 0; i < m; ++i) {
            q.sumL[i] = routeAdd(q.sumL[i], routeSample(p.outL[i]));
            q.sumR[i] = routeAdd(q.sumR[i], routeSample(p.outR[i]));
        }
    }
}

// runRoutes for a group member's routes into the group, each summed into its destination as pullRoutes sums it.
void Engine::aheadShadowRoutes(AheadMember& p, AheadTrack& t, int m, const TrackClock& c) noexcept {
    Slot& s = *p.s;
    const bool volumeLane = s.automation && !s.automation->volume.empty();
    const bool panLane = s.automation && !s.automation->pan.empty();
    auto stepAt = [&](int i) noexcept {
        return c.timeConstant ? static_cast<double>(c.g + i) / c.stepLen : c.steps[i];  // songStep's
    };
    const double target = p.target;
    // runRoutes for the routes into the group.
    double faderL[kBlock], faderR[kBlock];
    bool fader = false;
    auto faderGains = [&]() noexcept {
        if (fader) return;
        fader = true;
        auto gains = [&](double pan, double& l, double& r) noexcept {
            if (p.bus) {
                l = pan > 0.0 ? 1.0 - pan : 1.0;
                r = pan < 0.0 ? 1.0 + pan : 1.0;
            } else {
                const lib::PanGains g = lib::constantPowerPan(pan);
                l = g.left;
                r = g.right;
            }
        };
        double pl = 0.0, pr = 0.0;
        gains(p.pan, pl, pr);
        for (int i = 0; i < m; ++i) {
            const double step = stepAt(i);
            const double v = volumeLane ? p.vol * laneValue(s.automation->volume, step, 1.0) : p.vol;  // the fader trims the lane
            if (panLane) gains(laneValue(s.automation->pan, step, p.pan), pl, pr);
            faderL[i] = v * pl;
            faderR[i] = v * pr;
        }
    };
    p.keyEventCount = p.keys ? keyNotesAt(s, m, p.keyEvents, ComponentChain::kMaxKeyEvents, c) : 0;
    const bool silenced = !(target > 0.0);
    const double most = 1.0 / std::max(1.0, kGainSeconds * sr_);
    for (int k = 0; k < p.routes; ++k) {
        AheadMember::Route& r = p.route[k];
        if (aheadPlan(*t.member[r.dest]).live) continue;  // split off: the member's own live tail sends it there
        const bool key = r.key >= 0;
        const double want = r.mute || (!key && silenced) ? 0.0 : r.level;
        const double from = r.gain;
        if (from == 0.0 && want == 0.0 && !r.delay) {
            r.tapPre = r.pre;  // silent: the tap can change at once
            continue;
        }
        AheadMember& d = aheadPlan(*t.member[r.dest]);
        ComponentChain::KeyInput* in = nullptr;
        if (key) {
            in = d.s->inserts ? d.s->inserts->keyInput(static_cast<size_t>(r.key)) : nullptr;
            if (!in) {
                r.gain = want;
                continue;
            }
        }
        // It reaches its destination this chunk.
        const bool postKey = key && (!r.pre || !r.tapPre);
        if (postKey) faderGains();
        const float* xl = r.tapPre || key ? p.preL : p.outL;
        const float* xr = r.tapPre || key ? p.preR : p.outR;
        double g = from;
        bool audio = true;
        if (g == want && r.tapPre == r.pre && !(key && !r.tapPre) && !r.delay && peakAbs(xl, m) == 0.0f &&
            peakAbs(xr, m) == 0.0f) {
            audio = false;  // settled and silent: nothing added
        } else if (g == want && r.tapPre == r.pre && !(key && !r.tapPre)) {
            for (int i = 0; i < m; ++i) {
                r.outL[i] = routeSample(static_cast<double>(xl[i]) * g);
                r.outR[i] = routeSample(static_cast<double>(xr[i]) * g);
            }
        } else {
            for (int i = 0; i < m; ++i) {
                const double aim = r.tapPre == r.pre ? want : 0.0;  // changing tap: through silence
                if (g != aim) g = aim > g ? std::min(aim, g + most) : std::max(aim, g - most);
                if (g == 0.0 && r.tapPre != r.pre) {
                    r.tapPre = r.pre;
                    xl = r.tapPre || key ? p.preL : p.outL;
                    xr = r.tapPre || key ? p.preR : p.outR;
                }
                const bool faded = key && !r.tapPre;
                r.outL[i] = routeSample(static_cast<double>(xl[i]) * g * (faded ? faderL[i] : 1.0));
                r.outR[i] = routeSample(static_cast<double>(xr[i]) * g * (faded ? faderR[i] : 1.0));
            }
        }
        if (audio) {
            r.gain = g;
            if (r.delay) r.delay->twin->run(r.outL, r.outR, m);
        }
        // pullRoutes, at the destination: a key's notes merged by frame and its audio added; a send into its input.
        float* dl = nullptr;
        float* dr = nullptr;
        if (key) {
            if (in->begin(c.chunk)) in->tracked = true;  // it keeps `heard` (a sleeping ducker needn't scan)
            dl = in->l;
            dr = in->r;
            for (uint32_t k2 = 0; k2 < p.keyEventCount && in->count < ComponentChain::kMaxKeyEvents; ++k2) {
                uint32_t at = in->count++;
                while (at > 0 && in->events[at - 1].frame > p.keyEvents[k2].frame) {
                    in->events[at] = in->events[at - 1];
                    --at;
                }
                in->events[at] = p.keyEvents[k2];
            }
        } else {
            if (!d.received) {
                std::fill_n(d.recvL, m, 0.0f);
                std::fill_n(d.recvR, m, 0.0f);
                d.received = true;
            }
            dl = d.recvL;
            dr = d.recvR;
        }
        if (!audio) continue;
        if (key) in->heard = true;
        for (int i = 0; i < m; ++i) {
            dl[i] = routeAdd(dl[i], r.outL[i]);
            dr[i] = routeAdd(dr[i], r.outR[i]);
        }
    }
}

}  // namespace caw

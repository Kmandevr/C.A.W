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

// Which slots may go ahead and how they group: each live slot on its own (aheadBaseBlock, held, banned, quiet), then
// along the routing order every slot fed by one that stays live stays live too (a held or touched source keeps its
// folder bus, its send receivers and the effects it keys live, transitively), and so does a slot fed through
// something the producer cannot render for it (a latency delay, a VCA, modulation of a fader or send, a feedback
// send, more than AheadMember::kRoutes routes into the group). Connected slots form a group; a lone track goes ahead
// as a single track as before. A group whose members hold a single ahead track waits for it to come back first.
// Returns true once a group or single track went ahead with `lead` (one a callback); false when none did.
bool Engine::aheadForm(bool lead, int64_t quiet) noexcept {
    MixGraph& g = *mixGraph_;
    PlayAhead& a = *ahead_;
    bool any = false;
    for (int k = 0; k < liveCount_; ++k) {
        const int x = live_[k];
        Slot& s = slotAt(x);
        g.aheadComp[x] = x;
        g.aheadSize[x] = 0;
        g.aheadOk[x] = 0;
        if (!g.routable[x]) {
            g.aheadWhy[x] = kWhyInactive;
            continue;
        }
        if (s.ahead >= 0) {
            // Ahead already (alone or in a group): it may be part of a larger group, and then comes back first.
            g.aheadOk[x] = 2;
            g.aheadWhy[x] = kWhyOk;
            continue;
        }
        int why = aheadBaseBlock(s);
        if (why == kWhyOk && s.aheadHeld.load(std::memory_order_relaxed)) why = kWhyHeld;
        if (why == kWhyOk && s.aheadBanLeft > 0) why = kWhyBanned;
        if (why == kWhyOk && s.aheadQuiet < (a.threaded() ? std::max(quiet, s.aheadQuietNeed) : quiet)) why = kWhyQuiet;
        if (why == kWhyOk && s.mode != (s.bus ? Slot::Mode::Bus : Slot::Mode::Play)) why = kWhyInactive;
        g.aheadWhy[x] = static_cast<uint8_t>(why);
        g.aheadOk[x] = why == kWhyOk;
        any = any || why == kWhyOk;
    }
    if (!any) return false;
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
    for (int o = 0; o < g.orderCount; ++o) {
        const int x = g.slotOrder[o];
        if (!g.aheadOk[x]) continue;
        const Slot& s = slotAt(x);
        const int p = g.target[x];
        if (p >= 0 && p != g.master && g.position[x] < g.position[p] && g.aheadOk[p]) unite(p, x);
        if (s.sends)
            for (int k = 0; k < s.sends->count; ++k) {
                const SendTable::Route& r = s.sends->routes[k];
                if (r.ok && !r.feedback && g.aheadOk[r.dest]) unite(x, r.dest);
            }
    }
    for (int o = 0; o < g.orderCount; ++o)
        if (const int x = g.slotOrder[o]; g.aheadOk[x]) ++g.aheadSize[find(x)];
    // In routing order, the first group or lone track that may go ahead does (one a callback with a lead; all of them
    // without one: tests).
    bool went = false;
    for (int o = 0; o < g.orderCount; ++o) {
        const int x = g.slotOrder[o];
        if (!g.aheadOk[x]) continue;
        Slot& s = slotAt(x);
        if (s.ahead >= 0) continue;
        const int root = find(x);
        const int size = g.aheadSize[root];
        if (size < 0) continue;  // passed over already
        if (size == 1) {
            if (s.bus) {
                g.aheadWhy[x] = kWhyBus;  // a folder with nothing ahead in it: nothing to render ahead
                continue;
            }
            if (aheadFormSingle(s, lead)) {
                went = true;
                if (lead) return true;
            }
            continue;
        }
        g.aheadSize[root] = -1;
        // Tracks or groups ahead in it come back first (staggered, with their bits), if the whole group would then fit
        // in the rings: they are free once back, with those free now.
        int free = 0, held = 0;
        for (int i = 0; i < PlayAhead::kTracks; ++i)
            if (a.track(i).state.load(std::memory_order_acquire) == AheadTrack::Free && a.track(i).parked == 0) ++free;
        for (int o2 = 0; o2 < g.orderCount; ++o2)
            if (const int y = g.slotOrder[o2]; g.aheadOk[y] && slotAt(y).ahead >= 0 && find(y) == root) ++held;
        if (size > AheadTrack::kMembers || free + held < size) {
            for (int o2 = 0; o2 < g.orderCount; ++o2)
                if (const int y = g.slotOrder[o2]; g.aheadOk[y] && slotAt(y).ahead < 0 && find(y) == root) g.aheadWhy[y] = kWhyNoRing;
            continue;
        }
        if (held > 0) {
            for (int o2 = 0; o2 < g.orderCount; ++o2) {
                const int y = g.slotOrder[o2];
                if (!g.aheadOk[y] || slotAt(y).ahead < 0 || find(y) != root) continue;
                AheadTrack& t = a.track(slotAt(y).ahead);
                if (!t.drain.load(std::memory_order_relaxed)) aheadRequestDrain(t, false, kAheadProject);
            }
            continue;
        }
        if (aheadFormGroup(root, size, lead)) {
            went = true;
            if (lead) return true;
        }
    }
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
    for (int i = 0; i < PlayAhead::kTracks && free < size; ++i)
        if (a.track(i).state.load(std::memory_order_acquire) == AheadTrack::Free && a.track(i).parked == 0) rings[free++] = i;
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
        // Latency compensation on what it feeds: the producer's copies start from the lines' state now (cleared, as
        // the live node will clear them, when they hold audio from before a stop or a silence).
        p.delay = p.parent >= 0 ? s.delay : nullptr;
        if (p.delay) p.delay->twin->copyFrom(*p.delay, s.delayStale);
        for (int j = 0; j < p.routes; ++j)
            if (DelayLine* d = p.route[j].delay) d->twin->copyFrom(*d, s.routesStale);
    }
    lead0.members = count;
    lead0.routingSeq = routingSeq_;
    syncClock();
    lead0.clock = clock_;
    lead0.clock.ahead = true;
    lead0.clock.profile = nullptr;
    lead0.clock.previewChunk = false;
    lead0.keyTag = kAheadKeyTagBase + (++aheadKeyTag_ << 32);
    lead0.clock.chunk = lead0.keyTag;
    lead0.clock.steps = lead0.steps;
    for (int k = 0; k < count; ++k) {
        Slot& s = slotAt(slots[k]);
        s.ahead = rings[0];
        s.aheadMember = k;
        s.aheadQuietNeed = 0;
        if (k > 0) a.track(rings[k]).state.store(AheadTrack::Member, std::memory_order_release);
    }
    aheadTracks_.fetch_add(count, std::memory_order_relaxed);
    ++aheadGroups_;
    if (lead) aheadLeads_.fetch_add(1, std::memory_order_relaxed);
    lead0.state.store(lead ? AheadTrack::Lead : AheadTrack::Worker, std::memory_order_release);
    return true;
}

// Every chunk the group plays from its rings: -1 while it may stay ahead, else why it comes back (an AheadCause).
// A member that may not be ahead on its own any more (muted, shed, removed, a preview), a routing change inside or
// into the group, and a mix change of a member feeding another (its fader, pan, mute, a VCA, modulation) bring it
// back; that change reaches the members it feeds when their rings have played out, as an edit does.
int Engine::aheadGroupCheck(AheadTrack& t) noexcept {
    if (t.routingSeq != routingSeq_) {
        if (!aheadGroupRoutingSame(t)) return kAheadProject;
        t.routingSeq = routingSeq_;
    }
    for (int k = 0; k < t.members; ++k) {
        const AheadMember& p = aheadPlan(*t.member[k]);
        const Slot& s = *p.s;
        const int why = aheadBaseBlock(s);
        if (why == kWhyMuted || why == kWhyShed) return kAheadMute;
        if (why == kWhyPreviewing || why == kWhyAudition) return kAheadPreview;
        if (why == kWhyInactive) return kAheadProject;
        if (why != kWhyOk) return kAheadOther;
        if (!p.shadow) continue;
        if (slotTarget(s) != p.target || bitsToDouble(s.vol.load(std::memory_order_relaxed)) != p.vol ||
            bitsToDouble(s.pan.load(std::memory_order_relaxed)) != p.pan || s.vcaOn || s.vcaOffset != 0.0 ||
            (vca_ && vca_->bits(p.slot).level != 0) || modulation_->volume(p.slot) || modulation_->pan(p.slot))
            return kAheadEdit;
        for (int j = 0; j < p.routes; ++j)
            if (p.route[j].key < 0 && modulation_->send(p.slot, p.route[j].k)) return kAheadEdit;
    }
    return -1;
}

// After a routing update: whether the group's routing is still what it was formed on (each member's folder bus and
// routes into the group, and nothing else arriving into a member).
bool Engine::aheadGroupRoutingSame(const AheadTrack& t) noexcept {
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
        if (!g.routable[p.slot]) return false;
        const int to = g.target[p.slot];
        const int parent = to >= 0 && to != g.master && g.position[p.slot] < g.position[to] ? memberOf(to) : -1;
        if (parent != p.parent) return false;
        if (parent >= 0) ++children[parent];
        int j = 0;
        if (s.sends)
            for (int r = 0; r < s.sends->count; ++r) {
                const SendTable::Route& route = s.sends->routes[r];
                const int d = route.ok ? memberOf(route.dest) : -1;
                if (d < 0) continue;
                if (route.feedback || j >= p.routes || p.route[j].k != r || p.route[j].dest != d) return false;
                ++routesIn[d];
                ++j;
            }
        if (j != p.routes) return false;
    }
    for (int k = 0; k < t.members; ++k) {
        const int x = memberOfSlot[k];
        if (g.inCount[x] != routesIn[k]) return false;
        int kids = 0;
        for (int j = 0; j < liveCount_; ++j)
            if (const int y = live_[j]; g.routable[y] && g.target[y] == x && g.position[y] < g.position[x]) ++kids;
        if (kids != children[k]) return false;
    }
    return true;
}

// ---------- the producer (the ahead thread, or the callback while it builds the lead) ----------

// A group's next chunk: every member in routing order, as the mix graph would run its node's pre-fader half (a track's
// instrument, the sends into it and its inserts; a bus's children summed as the graph sums them, the sends into it and
// its inserts), then, for a member feeding another, its fader, pan and routes into the group as its node's tail runs
// them (aheadShadow). Each member's pre-fader signal goes to its ring; the members' own tails stay live.
int Engine::aheadRenderGroup(AheadTrack& t, int most) noexcept {
    if (!t.room()) return 0;
    TrackClock& c = t.clock;
    if (!t.loopTaken()) return 0;  // a loop change moved a wrap it rendered: nothing more (the callback drops it)
    int m = static_cast<int>(std::min<int64_t>({static_cast<int64_t>(most), kBlock, c.wrapAt() - c.g}));
    if (m <= 0) return 0;
    const int n = t.members;
    for (int k = 0; k < n; ++k)
        if (AheadMember& p = aheadPlan(*t.member[k]); !p.bus) planTrack(*p.s, m, c);  // cut at its pass's end
    if (!c.timeConstant) c.song->tempo.stepsAt(c.g, m, t.steps);
    c.chunk = ++t.keyTag;  // this chunk's tag for the keys the members write and read
    for (int k = 0; k < n; ++k) {
        AheadMember& p = aheadPlan(*t.member[k]);
        p.received = false;
        if (p.bus) {
            std::fill_n(p.sumL, m, 0.0f);
            std::fill_n(p.sumR, m, 0.0f);
        }
    }
    for (int k = 0; k < n; ++k) {
        AheadMember& p = aheadPlan(*t.member[k]);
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
        t.member[k]->pushAt(w, p.preL, p.preR, m, p.bus ? 0 : p.s->n0, p.bus ? 1.0 : p.s->layerLen);
    }
    t.written.store(w + m, std::memory_order_release);
    const int64_t wrap = c.wrapAt(), epoch = c.epoch;
    c.advance(m);
    if (c.epoch != epoch) t.noteWrap(t.written.load(std::memory_order_relaxed), wrap, c.g);
    return m;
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
        const double desired = target > 0.0 ? (volumeLane ? laneValue(s.automation->volume, step, target) : target) : 0.0;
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
    if (p.parent >= 0) {  // into its folder bus, in time (runDelay), as the graph's summing input adds its children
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
            const double v = volumeLane ? laneValue(s.automation->volume, step, 1.0) : p.vol;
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
            in->begin(c.chunk);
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
        for (int i = 0; i < m; ++i) {
            dl[i] = routeAdd(dl[i], r.outL[i]);
            dr[i] = routeAdd(dr[i], r.outR[i]);
        }
    }
}

}  // namespace caw

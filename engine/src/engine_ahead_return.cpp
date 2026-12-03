// Play-ahead's way back (docs/engine.md, Play-ahead): nothing its producer rendered past the playhead is rendered twice.
#include "engine_impl.h"

namespace caw {

namespace {
constexpr double kAheadPlayOutSeconds = 0.005;  // at most this far ahead, a fast return waits for the playhead
}  // namespace

// Frames the producer rendered past what was heard when the ring ended (its instrument's frontier, for a staged
// track), none after a stop (the song ends there: its tails ring from what was heard). The slot's instrument and
// effects hold them: rendered again live from the playhead, each echo, reverb tail and ringing voice of them would
// sound twice, the first time early by as much (the fast way back: an underrun, a mute, a mix move heard at once).
// After a drop (a jump, a loop or tempo change: the playhead moved) they were never heard at all, yet their echoes
// and tails would sound after it (1.1.3-alpha.18's echo on starting a project).
int64_t Engine::aheadRanAhead(const AheadTrack& t) const noexcept {
    if (t.stopBack || t.silentBack) return 0;
    const int64_t front = std::max(t.written.load(std::memory_order_acquire), t.head.load(std::memory_order_acquire));
    // A drop measures from the last frame heard: the silent chunks it waits through (up to kAheadDropWaitsMost
    // callbacks) move `pos` on past frames nobody heard, which the instrument and effects still hold.
    return std::max<int64_t>(0, front - (t.dropped ? t.pos - t.unheard : t.pos));
}

// Frames the slot (or group) stays silent before it comes back, its ring played out: a producer at most a fade's
// worth ahead (an underrun's: the thread was in the chunk the callback needed) is waited for, so the slot comes back
// where its producer stopped, with the live bits from there. Further ahead, waiting would hold back what live hears at
// once: it comes back now and forgets what it rendered ahead (aheadForgetAhead).
int64_t Engine::aheadPlayOut(const AheadTrack& t) const noexcept {
    const int64_t ahead = t.dropped ? 0 : aheadRanAhead(t);  // dropped: the playhead moved, nothing to wait for
    if (ahead <= 0 || t.head.load(std::memory_order_acquire) != t.written.load(std::memory_order_acquire)) return 0;
    return ahead <= std::max<int64_t>(1, std::llround(kAheadPlayOutSeconds * sr_)) ? ahead : 0;
}

// Back at the playhead while its instrument and effects ran ahead of it: they start from silence (as after a mute),
// and its notes sounding at the playhead are chased, so nothing they had rendered ahead sounds again.
void Engine::aheadForgetAhead(Slot& s) noexcept {
    s.insertsIdle = true;
    if (!s.bus) s.instrumentIdle = s.instrumentIdle || s.instrument || s.instrumentFading;
}

}  // namespace caw

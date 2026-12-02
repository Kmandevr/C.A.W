// Play-ahead's way back (docs/engine.md, Play-ahead): nothing its producer rendered past the playhead is rendered twice.
#include "engine_impl.h"

namespace caw {

namespace {
constexpr double kAheadPlayOutSeconds = 0.005;  // at most this far ahead, a fast return waits for the playhead
}  // namespace

// Frames the producer rendered past the playhead when the ring ended (its instrument's frontier, for a staged track),
// none after a drop or a stop (the playhead moved, or the song ends there). The slot's instrument and effects hold
// them: rendered again live from the playhead, each echo, reverb tail and ringing voice of them would sound twice, the
// first time early by as much (the fast way back: an underrun, a mute, a mix move heard at once).
int64_t Engine::aheadRanAhead(const AheadTrack& t) const noexcept {
    if (t.dropped || t.stopBack || t.silentBack) return 0;
    const int64_t front = std::max(t.written.load(std::memory_order_acquire), t.head.load(std::memory_order_acquire));
    return std::max<int64_t>(0, front - t.pos);
}

// Frames the slot (or group) stays silent before it comes back, its ring played out: a producer at most a fade's
// worth ahead (an underrun's: the thread was in the chunk the callback needed) is waited for, so the slot comes back
// where its producer stopped, with the live bits from there. Further ahead, waiting would hold back what live hears at
// once: it comes back now and forgets what it rendered ahead (aheadForgetAhead).
int64_t Engine::aheadPlayOut(const AheadTrack& t) const noexcept {
    const int64_t ahead = aheadRanAhead(t);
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

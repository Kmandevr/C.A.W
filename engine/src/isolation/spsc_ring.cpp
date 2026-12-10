// The shared block rings' layout, its checks on attach, and the lock-free producer and consumer (spsc_ring.h).
#include "isolation/spsc_ring.h"

#include <cstring>
#include <new>

namespace caw::isolation {

namespace {

constexpr std::size_t roundUp(std::size_t v, std::size_t to) { return (v + to - 1) / to * to; }

bool setError(std::string* error, const char* text) {
    if (error) *error = text;
    return false;
}

// Each ring's counters at most `slots` apart (unsigned: a read counter ahead of the write counter wraps to huge).
bool countersInRange(const RingView& ring) {
    const uint64_t w = ring.control->writeSeq.load(std::memory_order_acquire);
    const uint64_t r = ring.control->readSeq.load(std::memory_order_acquire);
    return w - r <= ring.layout.params.slots;
}

void viewRings(unsigned char* base, const RingLayout& layout, RegionView* out) {
    for (int i = 0; i < 2; ++i) {
        RingView& ring = out->ring[i];
        ring.layout = layout;
        ring.control = reinterpret_cast<RingControl*>(base + layout.ringOffset[i]);
        ring.slots = base + layout.ringOffset[i] + sizeof(RingControl);
    }
}

}  // namespace

bool computeLayout(const RingParams& p, RingLayout* out, std::string* error) {
    if (p.channels < 1 || p.channels > kMaxRingChannels) return setError(error, "ring channels out of range");
    if (p.frames < 1 || p.frames > kMaxRingFrames) return setError(error, "ring frames out of range");
    if (p.events > kMaxRingEvents) return setError(error, "ring events out of range");
    if (p.slots < 2 || p.slots > kMaxRingSlots || (p.slots & (p.slots - 1)) != 0)
        return setError(error, "ring slots must be a power of two from 2 to 16");
    RingLayout l;
    l.params = p;
    l.channelStride = roundUp(std::size_t{p.frames} * sizeof(float), kCacheLine);
    l.eventsOffset = sizeof(SlotHeader);
    l.audioOffset = l.eventsOffset + roundUp(std::size_t{p.events} * sizeof(BlockEvent), kCacheLine);
    l.slotBytes = l.audioOffset + p.channels * l.channelStride;
    l.ringBytes = sizeof(RingControl) + p.slots * l.slotBytes;
    l.ringOffset[0] = kCacheLine;  // after the header's line
    l.ringOffset[1] = l.ringOffset[0] + l.ringBytes;
    l.totalBytes = l.ringOffset[1] + l.ringBytes;
    *out = l;
    return true;
}

bool formatRegion(void* memory, std::size_t bytes, const RingParams& params, RegionView* out, std::string* error) {
    RingLayout layout;
    if (!computeLayout(params, &layout, error)) return false;
    if (!memory || reinterpret_cast<uintptr_t>(memory) % kCacheLine != 0)
        return setError(error, "region not aligned to a cache line");
    if (layout.totalBytes > bytes) return setError(error, "region too small for the ring layout");
    auto* base = static_cast<unsigned char*>(memory);
    std::memset(base, 0, layout.totalBytes);
    RegionHeader h{};
    h.magic = kRegionMagic;
    h.version = kRegionVersion;
    h.headerBytes = sizeof(RegionHeader);
    h.channels = params.channels;
    h.frames = params.frames;
    h.events = params.events;
    h.slots = params.slots;
    h.totalBytes = layout.totalBytes;
    h.ringOffset[0] = layout.ringOffset[0];
    h.ringOffset[1] = layout.ringOffset[1];
    h.slotBytes = layout.slotBytes;
    std::memcpy(base, &h, sizeof h);
    viewRings(base, layout, out);
    for (RingView& ring : out->ring) {
        new (ring.control) RingControl{};
        for (uint32_t s = 0; s < params.slots; ++s) new (ring.slot(s)) SlotHeader{};
    }
    return true;
}

bool attachRegion(void* memory, std::size_t bytes, RegionView* out, std::string* error) {
    if (!memory || reinterpret_cast<uintptr_t>(memory) % kCacheLine != 0)
        return setError(error, "region not aligned to a cache line");
    if (bytes < sizeof(RegionHeader)) return setError(error, "region smaller than its header");
    RegionHeader h;
    std::memcpy(&h, memory, sizeof h);  // read once: the other process may change it later
    if (h.magic != kRegionMagic) return setError(error, "region header: bad magic");
    if (h.version != kRegionVersion) return setError(error, "region header: unsupported version");
    if (h.headerBytes != sizeof(RegionHeader)) return setError(error, "region header: bad header size");
    const RingParams params{h.channels, h.frames, h.events, h.slots};
    RingLayout layout;
    std::string why;
    if (!computeLayout(params, &layout, &why)) return setError(error, ("region header: " + why).c_str());
    if (h.totalBytes != layout.totalBytes || h.slotBytes != layout.slotBytes ||
        h.ringOffset[0] != layout.ringOffset[0] || h.ringOffset[1] != layout.ringOffset[1])
        return setError(error, "region header: sizes or offsets do not match its parameters");
    if (layout.totalBytes > bytes) return setError(error, "region header: layout larger than the region");
    RegionView view;
    viewRings(static_cast<unsigned char*>(memory), layout, &view);
    for (const RingView& ring : view.ring)
        if (!countersInRange(ring)) return setError(error, "region ring: counters out of range");
    *out = view;
    return true;
}

bool BlockView::event(uint32_t i, BlockEvent* out) const noexcept {
    if (i >= eventCount) return false;
    BlockEvent e;
    std::memcpy(&e, events_ + std::size_t{i} * sizeof(BlockEvent), sizeof e);
    if (e.frame >= frames || e.size > sizeof e.bytes) return false;
    if (e.kind > static_cast<uint16_t>(BlockEventKind::Reset)) return false;
    if (e.kind == static_cast<uint16_t>(BlockEventKind::Reset) && (e.size != 0 || e.frame != 0)) return false;
    if (e.kind == static_cast<uint16_t>(BlockEventKind::Parameter) && e.size != 8) return false;
    *out = e;
    return true;
}

BlockEvent resetEvent() noexcept {
    BlockEvent e;
    e.kind = static_cast<uint16_t>(BlockEventKind::Reset);
    return e;
}

BlockEvent parameterEvent(uint32_t frame, uint32_t index, float value) noexcept {
    BlockEvent e;
    e.frame = frame;
    e.size = 8;
    e.kind = static_cast<uint16_t>(BlockEventKind::Parameter);
    uint32_t bits;
    std::memcpy(&bits, &value, sizeof bits);
    for (int i = 0; i < 4; ++i) {
        e.bytes[i] = static_cast<uint8_t>(index >> (8 * i));
        e.bytes[4 + i] = static_cast<uint8_t>(bits >> (8 * i));
    }
    return e;
}

bool readParameterEvent(const BlockEvent& e, uint32_t* index, float* value) noexcept {
    if (e.kind != static_cast<uint16_t>(BlockEventKind::Parameter) || e.size != 8) return false;
    uint32_t i = 0, bits = 0;
    for (int k = 0; k < 4; ++k) {
        i |= uint32_t{e.bytes[k]} << (8 * k);
        bits |= uint32_t{e.bytes[4 + k]} << (8 * k);
    }
    *index = i;
    std::memcpy(value, &bits, sizeof bits);
    return true;
}

void BlockProducer::bind(const RingView& ring) noexcept {
    ring_ = ring;
    write_ = ring.control->writeSeq.load(std::memory_order_acquire);
    faults_ = 0;
}

bool BlockProducer::begin(SlotWriter* out) noexcept {
    const uint64_t r = ring_.control->readSeq.load(std::memory_order_acquire);
    const uint64_t used = write_ - r;
    if (used > ring_.layout.params.slots) {
        ++faults_;
        return false;
    }
    if (used == ring_.layout.params.slots) return false;
    auto* base = reinterpret_cast<unsigned char*>(ring_.slot(write_));
    out->audio_ = base + ring_.layout.audioOffset;
    out->events_ = base + ring_.layout.eventsOffset;
    out->stride_ = ring_.layout.channelStride;
    return true;
}

void BlockProducer::commit(uint64_t seq, uint32_t frames, uint32_t channels, uint32_t eventCount) noexcept {
    const RingParams& p = ring_.layout.params;
    SlotHeader* s = ring_.slot(write_);
    s->seq.store(seq, std::memory_order_relaxed);
    s->frames.store(frames < p.frames ? frames : p.frames, std::memory_order_relaxed);
    s->channels.store(channels < p.channels ? channels : p.channels, std::memory_order_relaxed);
    s->eventCount.store(eventCount < p.events ? eventCount : p.events, std::memory_order_relaxed);
    ring_.control->writeSeq.store(++write_, std::memory_order_release);
}

bool BlockProducer::push(uint64_t seq, const float* const* audio, uint32_t channels, uint32_t frames,
                         const BlockEvent* events, uint32_t eventCount) noexcept {
    const RingParams& p = ring_.layout.params;
    if (channels > p.channels || frames > p.frames || eventCount > p.events) return false;
    SlotWriter w;
    if (!begin(&w)) return false;
    for (uint32_t c = 0; c < channels; ++c) std::memcpy(w.channel(c), audio[c], frames * sizeof(float));
    if (eventCount) std::memcpy(static_cast<void*>(w.events()), events, eventCount * sizeof(BlockEvent));
    commit(seq, frames, channels, eventCount);
    return true;
}

void BlockConsumer::bind(const RingView& ring) noexcept {
    ring_ = ring;
    read_ = ring.control->readSeq.load(std::memory_order_acquire);
    faults_ = 0;
}

bool BlockConsumer::ready() const noexcept {
    return ring_.control->writeSeq.load(std::memory_order_acquire) != read_;
}

bool BlockConsumer::newestSeq(uint64_t* seq) const noexcept {
    const uint64_t written = ring_.control->writeSeq.load(std::memory_order_acquire);
    const uint64_t avail = written - read_;
    if (avail == 0 || avail > ring_.layout.params.slots) return false;
    *seq = ring_.slot(written - 1)->seq.load(std::memory_order_relaxed);
    return true;
}

BlockConsumer::Status BlockConsumer::front(BlockView* out) noexcept {
    const uint64_t avail = ring_.control->writeSeq.load(std::memory_order_acquire) - read_;
    if (avail == 0) return Status::Empty;
    if (avail > ring_.layout.params.slots) {
        ++faults_;
        return Status::Corrupt;
    }
    const RingParams& p = ring_.layout.params;
    const SlotHeader* s = ring_.slot(read_);
    // Each field read once into a local, then checked: the producer cannot change them after the check.
    const uint64_t seq = s->seq.load(std::memory_order_relaxed);
    const uint32_t frames = s->frames.load(std::memory_order_relaxed);
    const uint32_t channels = s->channels.load(std::memory_order_relaxed);
    const uint32_t eventCount = s->eventCount.load(std::memory_order_relaxed);
    if (frames < 1 || frames > p.frames || channels < 1 || channels > p.channels || eventCount > p.events) {
        ++faults_;
        return Status::Corrupt;
    }
    const auto* base = reinterpret_cast<const unsigned char*>(s);
    out->seq = seq;
    out->frames = frames;
    out->channels = channels;
    out->eventCount = eventCount;
    out->audio_ = base + ring_.layout.audioOffset;
    out->events_ = base + ring_.layout.eventsOffset;
    out->stride_ = ring_.layout.channelStride;
    return Status::Ok;
}

void BlockConsumer::pop() noexcept {
    const uint64_t avail = ring_.control->writeSeq.load(std::memory_order_acquire) - read_;
    if (avail == 0 || avail > ring_.layout.params.slots) return;
    ring_.control->readSeq.store(++read_, std::memory_order_release);
}

uint64_t BlockConsumer::skipAll() noexcept {
    const uint64_t avail = ring_.control->writeSeq.load(std::memory_order_acquire) - read_;
    if (avail == 0) return 0;
    if (avail > ring_.layout.params.slots) {
        ++faults_;
        return 0;
    }
    read_ += avail;
    ring_.control->readSeq.store(read_, std::memory_order_release);
    return avail;
}

}  // namespace caw::isolation

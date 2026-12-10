// Single-producer single-consumer rings of audio blocks in a shared region, between the engine and a host process.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>

// The region's fixed layout (version 2), every offset a multiple of a 64-byte cache line:
//
//   RegionHeader (64 B)   magic "CAWI", version, the ring parameters, the total size and both rings' offsets
//   ring 0 (engine to host), then ring 1 (host to engine), each:
//     RingControl (192 B) writeSeq | readSeq | wake word, waiting flag and heartbeat, one cache line each
//     slots[slots]        SlotHeader (64 B: seq, frames, channels, event count), events[maxEvents] (16 B each,
//                         padded to a line), planar float audio [maxChannels][maxFrames] (each channel padded to a line)
//
// writeSeq and readSeq count blocks since the start (they never wrap in practice: 2^64 blocks). The producer fills
// slot writeSeq % slots and then stores writeSeq + 1 with release ordering; the consumer loads writeSeq with acquire,
// reads the slot, and stores readSeq + 1 with release; the producer loads readSeq with acquire before reusing a slot.
// Each side keeps its own counter in process memory and never reads it back from the region.
//
// The other process is untrusted. Its counters are checked (no more than `slots` blocks apart), a slot's header is
// read once into local values and checked against this side's copy of the parameters (never re-read from the region
// after attach), and its event fields are checked when read. Audio samples are only copied: a hostile peer can make
// them garbage but cannot make this side read or write outside the region. Nothing here allocates, locks, waits or
// makes a system call after setup.
namespace caw::isolation {

inline constexpr uint32_t kRegionMagic = 0x49574143u;  // "CAWI" in little-endian byte order
inline constexpr uint32_t kRegionVersion = 4;  // 2: the host's heartbeat in ring 1's control; 3: event kinds; 4: Reset
inline constexpr std::size_t kCacheLine = 64;
// Hard limits a header is checked against on attach.
inline constexpr uint32_t kMaxRingChannels = 16;
inline constexpr uint32_t kMaxRingFrames = 4096;
inline constexpr uint32_t kMaxRingEvents = 256;
inline constexpr uint32_t kMaxRingSlots = 16;  // a power of two, 2 or more

struct RingParams {
    uint32_t channels = 2;  // the most channels a block carries
    uint32_t frames = 512;  // the most frames a block carries
    uint32_t events = 64;   // the most events a block carries
    uint32_t slots = 4;     // blocks each ring holds
};

// What a BlockEvent carries.
enum class BlockEventKind : uint16_t {
    Midi = 0,       // a short MIDI message: `size` bytes (at most 8)
    Parameter = 1,  // engine to host: a parameter's new plain value from its frame on; size 8, bytes = u32 index (in
                    // the described parameter list's order) and f32 value, both little-endian (parameterEvent)
    Reset = 2,      // engine to host: reset the component before this block (resetEvent); size 0, frame 0
};
// A short MIDI or event message at a frame of its block.
struct BlockEvent {
    uint32_t frame = 0;  // within the block: below its frame count
    uint16_t size = 0;   // bytes used, at most 8
    uint16_t kind = 0;   // BlockEventKind
    uint8_t bytes[8] = {};
};
static_assert(sizeof(BlockEvent) == 16);
// A Parameter event; real-time safe.
BlockEvent parameterEvent(uint32_t frame, uint32_t index, float value) noexcept;
// A Reset event; real-time safe.
BlockEvent resetEvent() noexcept;
// A Parameter event's index and value; false for another kind or a wrong size (the value is not checked here).
bool readParameterEvent(const BlockEvent& e, uint32_t* index, float* value) noexcept;

struct RegionHeader {
    uint32_t magic;
    uint32_t version;
    uint32_t headerBytes;  // sizeof(RegionHeader)
    uint32_t channels;
    uint32_t frames;
    uint32_t events;
    uint32_t slots;
    uint32_t reserved;
    uint64_t totalBytes;  // the layout's size; the mapping may be larger (whole pages)
    uint64_t ringOffset[2];
    uint64_t slotBytes;
};
static_assert(sizeof(RegionHeader) <= kCacheLine);

struct RingControl {
    alignas(kCacheLine) std::atomic<uint64_t> writeSeq;  // the producer's
    alignas(kCacheLine) std::atomic<uint64_t> readSeq;   // the consumer's
    alignas(kCacheLine) std::atomic<uint32_t> wakeWord;  // the producer bumps it on an optional wake (wake.h)
    std::atomic<uint32_t> consumerWaiting;               // the consumer sets it while it sleeps on wakeWord
    std::atomic<uint64_t> heartbeat;  // ring 1's only: the host's loop counts here; a still count is a hung host
};
static_assert(sizeof(RingControl) == 3 * kCacheLine);

struct SlotHeader {
    alignas(kCacheLine) std::atomic<uint64_t> seq;  // the block's sequence number (writeSeq when it was written)
    std::atomic<uint32_t> frames;
    std::atomic<uint32_t> channels;
    std::atomic<uint32_t> eventCount;
};
static_assert(sizeof(SlotHeader) == kCacheLine);
// The counters are shared between processes: they must be lock-free (address-free) atomics.
static_assert(std::atomic<uint64_t>::is_always_lock_free && std::atomic<uint32_t>::is_always_lock_free);

// Byte offsets and sizes the parameters give. computeLayout fails (false, with the reason) on parameters outside
// the hard limits.
struct RingLayout {
    RingParams params;
    std::size_t channelStride = 0;  // bytes per channel, padded
    std::size_t eventsOffset = 0;   // within a slot
    std::size_t audioOffset = 0;    // within a slot
    std::size_t slotBytes = 0;
    std::size_t ringBytes = 0;  // RingControl + slots
    std::size_t ringOffset[2] = {0, 0};
    std::size_t totalBytes = 0;
};
bool computeLayout(const RingParams& params, RingLayout* out, std::string* error);

// One ring of a region seen by one side, with that side's copy of the layout.
struct RingView {
    RingControl* control = nullptr;
    unsigned char* slots = nullptr;
    RingLayout layout;
    SlotHeader* slot(uint64_t seq) const noexcept {
        return reinterpret_cast<SlotHeader*>(slots + (seq & (layout.params.slots - 1)) * layout.slotBytes);
    }
};

// A region's two rings, from formatRegion (the creating side) or attachRegion (the other side).
struct RegionView {
    RingView ring[2];  // 0: engine to host, 1: host to engine
};
// Writes a fresh header and zeroed rings into `memory` (setup only: before the region is shared).
bool formatRegion(void* memory, std::size_t bytes, const RingParams& params, RegionView* out, std::string* error);
// Checks a region another process formatted: magic, version, header size, parameters within the hard limits, the
// stored sizes and offsets against the ones they give, the total within `bytes`, and each ring's counters at most
// `slots` apart. Fails with an error naming the first problem.
bool attachRegion(void* memory, std::size_t bytes, RegionView* out, std::string* error);

// A block being read: its header fields as read once and checked, and pointers into the slot.
struct BlockView {
    uint64_t seq = 0;
    uint32_t frames = 0;
    uint32_t channels = 0;
    uint32_t eventCount = 0;
    const float* channel(uint32_t c) const noexcept {
        return reinterpret_cast<const float*>(audio_ + c * stride_);
    }
    // Copies event i (below eventCount) and checks it: false when its frame, size or kind is out of range (a Parameter
    // event must have size 8, a Reset event size 0 at frame 0).
    bool event(uint32_t i, BlockEvent* out) const noexcept;

private:
    friend class BlockConsumer;
    const unsigned char* audio_ = nullptr;
    const unsigned char* events_ = nullptr;
    std::size_t stride_ = 0;
};

// A slot being written: write up to the layout's channels and frames, then commit.
struct SlotWriter {
    float* channel(uint32_t c) const noexcept { return reinterpret_cast<float*>(audio_ + c * stride_); }
    BlockEvent* events() const noexcept { return reinterpret_cast<BlockEvent*>(events_); }

private:
    friend class BlockProducer;
    unsigned char* audio_ = nullptr;
    unsigned char* events_ = nullptr;
    std::size_t stride_ = 0;
};

class BlockProducer {
public:
    void bind(const RingView& ring) noexcept;
    // A free slot to write into, or false when the ring is full (or the consumer's counter is out of range, which
    // also counts a fault). Never waits.
    bool begin(SlotWriter* out) noexcept;
    // Publishes the slot begin() gave. Values above the layout's maxima are clamped.
    void commit(uint64_t seq, uint32_t frames, uint32_t channels, uint32_t eventCount) noexcept;
    // Copies one block in (begin + commit); false when the ring is full or the block is over the layout's maxima.
    bool push(uint64_t seq, const float* const* audio, uint32_t channels, uint32_t frames, const BlockEvent* events,
              uint32_t eventCount) noexcept;
    uint64_t faults() const noexcept { return faults_; }
    const RingLayout& layout() const noexcept { return ring_.layout; }

private:
    RingView ring_;
    uint64_t write_ = 0;
    uint64_t faults_ = 0;
};

class BlockConsumer {
public:
    enum class Status : uint8_t { Ok, Empty, Corrupt };
    void bind(const RingView& ring) noexcept;
    // The oldest block, checked. Corrupt: the producer's counter or the slot's header is out of range (a fault
    // is counted; pop() skips a bad slot). Never waits.
    Status front(BlockView* out) noexcept;
    void pop() noexcept;
    // Frees every block waiting (unread); returns how many. A counter out of range counts a fault and frees none.
    uint64_t skipAll() noexcept;
    bool ready() const noexcept;  // a block is waiting (a cheap check for waits and tests)
    // The sequence number of the newest block waiting (false when none): for tests' waits, never the audio path.
    bool newestSeq(uint64_t* seq) const noexcept;
    uint64_t faults() const noexcept { return faults_; }
    const RingLayout& layout() const noexcept { return ring_.layout; }

private:
    RingView ring_;
    uint64_t read_ = 0;
    uint64_t faults_ = 0;
};

}  // namespace caw::isolation

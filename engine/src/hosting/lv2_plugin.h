// Host-side LV2: an opened binary (lv2_descriptor / lv2_lib_descriptor) and the URID map every instance shares.
#pragma once

// Self-contained like the CLAP and VST3 adapters (the C++ standard library, the LV2 headers in lv2_plugin.cpp, and
// the bundle's Turtle model, scan/lv2_ttl.h), so the isolated host links it alone. Every call into the plug-in is
// untrusted: descriptors are checked before use, counts are bounded.
//
// Threads: the library is opened, listed and closed on the plug-in main thread (the loader's plug-in thread, or the
// isolated host's main thread), as each instance's instantiate, activate, deactivate, state and cleanup are
// (lv2_processor.h). The URID map is the one structure an instance's run() also uses: mapping and unmapping are
// lock-free and never allocate (see UridMap).

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#include "scan/lv2_ttl.h"

struct LV2_Descriptor;

namespace caw::hosting {

// The process's URID map (urid:map and urid:unmap), shared by every LV2 instance: a fixed table of kUridSlots
// entries and a fixed arena of kUridArenaBytes for the URIs, both made once. A lookup is a hash probe of atomically
// published slots; a new URI claims a slot and arena bytes with atomic operations (no lock, no allocation), so a
// plug-in may map from run(). Every URI the host itself uses is mapped before any plug-in is instantiated. A URI
// longer than kUridMaxBytes, or one past the table's or arena's room, maps to 0 (the urid:map spec's failure); a full
// arena leaves the table as it was (no slot is used up by a URI that did not fit). A slot another thread is writing
// is waited for: on the audio thread (inside a RealTimeScope) only a short spin, never a yield or sleep, and a slot
// not ready by then maps to 0; on any other thread until it is ready, yielding after a short spin.
class UridMap {
public:
    static constexpr uint32_t kUridSlots = 16384;
    static constexpr std::size_t kUridArenaBytes = 1u << 20;
    static constexpr std::size_t kUridMaxBytes = 4096;

    static UridMap& instance();
    // Tests: a map of its own, `slots` (a power of two) entries and `arenaBytes` of URI text.
    static std::unique_ptr<UridMap> makeForTest(uint32_t slots, std::size_t arenaBytes);
    uint32_t map(std::string_view uri) noexcept;
    // Marks this thread as the audio thread for a scope (a plug-in's run()): map() there never yields.
    class RealTimeScope {
    public:
        RealTimeScope() noexcept;
        ~RealTimeScope();
        RealTimeScope(const RealTimeScope&) = delete;
        RealTimeScope& operator=(const RealTimeScope&) = delete;

    private:
        bool was_;
    };
    // The URI of `urid`, or null; valid for the process's life.
    const char* unmap(uint32_t urid) const noexcept;
    uint32_t size() const noexcept { return used_.load(std::memory_order_relaxed); }
    // Tests: the slots no URI holds or is being written into.
    uint32_t freeSlotsForTest() const noexcept;
    // Tests: claims `uri`'s slot and writes it but leaves it being written (a writer preempted before publishing):
    // the URID it will have, or 0. finishWriteForTest publishes it.
    uint32_t startWriteForTest(std::string_view uri) noexcept;
    void finishWriteForTest(uint32_t urid) noexcept;

private:
    UridMap(uint32_t slots, std::size_t arenaBytes, bool hostUris);
    uint32_t mapOrHold(std::string_view uri, bool publish) noexcept;
    struct Slot {
        std::atomic<uint32_t> state{0};  // 0 empty, 1 being written, 2 ready
        uint32_t hash = 0;
        uint32_t length = 0;
        const char* text = nullptr;
    };
    const uint32_t slotCount_;
    const std::size_t arenaBytes_;
    std::unique_ptr<Slot[]> slots_;
    std::unique_ptr<char[]> arena_;
    std::atomic<std::size_t> arenaUsed_{0};
    std::atomic<uint32_t> used_{0};
};

// The host features an instance gets (instantiate, and state save and restore for the path ones), and whether one a
// plug-in requires is among them: urid:map, urid:unmap, options:options, buf-size:boundedBlockLength,
// worker:schedule, log:log, state:mapPath, state:freePath, and the core properties lv2:isLive, lv2:inPlaceBroken
// (honoured: inputs and outputs never share a buffer) and lv2:hardRTCapable, which ask nothing of a host.
bool lv2FeatureSupported(std::string_view uri) noexcept;
// Why C.A.W can't run `plugin` (an lv2:requiredFeature it lacks, a port of a kind it can't connect), or empty.
std::string lv2Unsupported(const lv2::Plugin& plugin);

// An opened LV2 binary and the bundle model it was scanned with. Its plug-ins are the model's whose URI the binary's
// descriptors name (in the model's order); one the binary does not export is skipped with the reason.
class Lv2Library {
public:
    // `binary` is the scanned binary's path, `loadFrom` what the system loader opens instead (the plug-in loader's
    // held file), `bundle` the bundle folder (passed to instantiate), `loadFd` the held file's descriptor (Android
    // loads from it: dlopenHeld). Null with `error`.
    static std::shared_ptr<Lv2Library> open(const std::string& binary, const std::string& loadFrom,
                                            const std::string& bundle, std::shared_ptr<const lv2::Bundle> model,
                                            std::string& error, int loadFd = -1);
    ~Lv2Library();  // the lib descriptor's cleanup, then the library unloaded (main thread)
    Lv2Library(const Lv2Library&) = delete;
    Lv2Library& operator=(const Lv2Library&) = delete;

    void* nativeHandle() const noexcept { return handle_; }
    const std::string& bundlePath() const noexcept { return bundlePath_; }  // with a trailing separator
    // The plug-ins it runs (model entries) and those it could not, each "uri: reason".
    const std::vector<const lv2::Plugin*>& plugins() const noexcept { return plugins_; }
    const std::vector<std::string>& skipped() const noexcept { return skipped_; }
    const LV2_Descriptor* descriptor(std::string_view uri) const noexcept;
    const lv2::Plugin* plugin(std::string_view uri) const noexcept;

private:
    Lv2Library() = default;
    void* handle_ = nullptr;
    const void* lib_ = nullptr;  // const LV2_Lib_Descriptor*, when the binary exports lv2_lib_descriptor
    std::string bundlePath_;
    std::shared_ptr<const lv2::Bundle> model_;
    std::vector<const lv2::Plugin*> plugins_;
    std::vector<const LV2_Descriptor*> descriptors_;  // parallel to plugins_
    std::vector<std::string> skipped_;
};

}  // namespace caw::hosting

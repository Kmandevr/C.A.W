// Host-side LV2 (lv2_plugin.h): the opened binary, its descriptors matched to the bundle's Turtle, and the URID map.
#include "lv2_plugin.h"

#include "dlopen_held.h"

#include <lv2/atom/atom.h>
#include <lv2/buf-size/buf-size.h>
#include <lv2/core/lv2.h>
#include <lv2/log/log.h>
#include <lv2/midi/midi.h>
#include <lv2/options/options.h>
#include <lv2/parameters/parameters.h>
#include <lv2/state/state.h>
#include <lv2/time/time.h>
#include <lv2/urid/urid.h>
#include <lv2/worker/worker.h>

#include <algorithm>
#include <cstring>
#include <filesystem>
#include <thread>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#endif

namespace caw::hosting {

namespace {

uint32_t fnv1a(std::string_view s) noexcept {
    uint32_t h = 2166136261u;
    for (char c : s) {
        h ^= static_cast<uint8_t>(c);
        h *= 16777619u;
    }
    return h;
}

constexpr uint32_t kMaxSpins = 256;      // the audio thread waiting for a slot another thread is writing: no yield
constexpr uint32_t kMaxDescriptors = 4096;  // descriptors read from one binary

// Every URI the host maps itself, mapped when the map is made (so the host's own lookups find a ready slot).
const char* const kHostUris[] = {
    LV2_ATOM__Atom, LV2_ATOM__Blank, LV2_ATOM__Bool, LV2_ATOM__Chunk, LV2_ATOM__Double, LV2_ATOM__Event,
    LV2_ATOM__Float, LV2_ATOM__Int, LV2_ATOM__Long, LV2_ATOM__Literal, LV2_ATOM__Object, LV2_ATOM__Path,
    LV2_ATOM__Property, LV2_ATOM__Resource, LV2_ATOM__Sequence, LV2_ATOM__String, LV2_ATOM__Tuple, LV2_ATOM__URI,
    LV2_ATOM__URID, LV2_ATOM__Vector, LV2_ATOM__frameTime, LV2_ATOM__beatTime, LV2_MIDI__MidiEvent,
    LV2_TIME__Position, LV2_TIME__bar, LV2_TIME__barBeat, LV2_TIME__beat, LV2_TIME__beatUnit, LV2_TIME__beatsPerBar,
    LV2_TIME__beatsPerMinute, LV2_TIME__frame, LV2_TIME__speed, LV2_BUF_SIZE__maxBlockLength,
    LV2_BUF_SIZE__minBlockLength, LV2_BUF_SIZE__nominalBlockLength, LV2_BUF_SIZE__sequenceSize,
    LV2_PARAMETERS__sampleRate, LV2_LOG__Entry, LV2_LOG__Error, LV2_LOG__Note, LV2_LOG__Trace, LV2_LOG__Warning,
};

thread_local bool tRealTime = false;  // in a UridMap::RealTimeScope (the audio thread, in a plug-in's run())

}  // namespace

UridMap::RealTimeScope::RealTimeScope() noexcept : was_(tRealTime) { tRealTime = true; }
UridMap::RealTimeScope::~RealTimeScope() { tRealTime = was_; }

UridMap::UridMap(uint32_t slots, std::size_t arenaBytes, bool hostUris)
    : slotCount_(slots), arenaBytes_(arenaBytes), slots_(new Slot[slots]), arena_(new char[arenaBytes]) {
    if (hostUris)
        for (const char* u : kHostUris) map(u);
}

UridMap& UridMap::instance() {
    static UridMap* map = new UridMap(kUridSlots, kUridArenaBytes, true);  // never freed: plug-ins may keep URIDs
    return *map;
}

std::unique_ptr<UridMap> UridMap::makeForTest(uint32_t slots, std::size_t arenaBytes) {
    return std::unique_ptr<UridMap>(new UridMap(slots, arenaBytes, false));
}

uint32_t UridMap::map(std::string_view uri) noexcept { return mapOrHold(uri, true); }

uint32_t UridMap::startWriteForTest(std::string_view uri) noexcept { return mapOrHold(uri, false); }

void UridMap::finishWriteForTest(uint32_t urid) noexcept {
    if (urid == 0 || urid > slotCount_) return;
    slots_[urid - 1].state.store(2, std::memory_order_release);
    used_.fetch_add(1, std::memory_order_relaxed);
}

uint32_t UridMap::mapOrHold(std::string_view uri, bool publish) noexcept {
    if (uri.empty() || uri.size() > kUridMaxBytes) return 0;
    const uint32_t hash = fnv1a(uri);
    const std::size_t need = uri.size() + 1;
    for (uint32_t probe = 0; probe < slotCount_; ++probe) {
        const uint32_t index = (hash + probe) & (slotCount_ - 1);
        Slot& slot = slots_[index];
        uint32_t state = slot.state.load(std::memory_order_acquire);
        if (state == 0) {
            // Room in the arena first: a URI that can't fit takes no slot (the arena only fills, so it never will).
            if (arenaUsed_.load(std::memory_order_relaxed) + need > arenaBytes_) return 0;
            uint32_t expected = 0;
            if (slot.state.compare_exchange_strong(expected, 1, std::memory_order_acq_rel)) {
                std::size_t at = arenaUsed_.load(std::memory_order_relaxed);
                do {
                    if (at + need > arenaBytes_) {
                        slot.state.store(0, std::memory_order_release);  // given back: the arena filled meanwhile
                        return 0;
                    }
                } while (!arenaUsed_.compare_exchange_weak(at, at + need, std::memory_order_relaxed));
                char* text = arena_.get() + at;
                std::memcpy(text, uri.data(), uri.size());
                text[uri.size()] = '\0';
                slot.hash = hash;
                slot.length = static_cast<uint32_t>(uri.size());
                slot.text = text;
                if (!publish) return index + 1;  // tests: left being written, as a writer preempted here
                slot.state.store(2, std::memory_order_release);
                used_.fetch_add(1, std::memory_order_relaxed);
                return index + 1;
            }
            state = expected;
        }
        // Being written by another thread. The audio thread spins a little, never yielding, and gives up (0); any
        // other thread waits for it, yielding (a writer preempted mid-copy finishes once it runs again), so a valid
        // URI never maps to 0 there.
        for (uint32_t spins = 0; state == 1; ++spins) {
            if (tRealTime) {
                if (spins >= kMaxSpins) return 0;
            } else if (spins >= kMaxSpins) {
                std::this_thread::yield();
            }
            state = slot.state.load(std::memory_order_acquire);
        }
        if (state == 0) {  // given back (the arena filled): this URI can't be added either
            return 0;
        }
        if (slot.hash == hash && slot.length == uri.size() && std::memcmp(slot.text, uri.data(), uri.size()) == 0)
            return index + 1;
    }
    return 0;
}

const char* UridMap::unmap(uint32_t urid) const noexcept {
    if (urid == 0 || urid > slotCount_) return nullptr;
    const Slot& slot = slots_[urid - 1];
    return slot.state.load(std::memory_order_acquire) == 2 ? slot.text : nullptr;
}

uint32_t UridMap::freeSlotsForTest() const noexcept {
    uint32_t n = 0;
    for (uint32_t i = 0; i < slotCount_; ++i) n += slots_[i].state.load(std::memory_order_acquire) == 0;
    return n;
}

bool lv2FeatureSupported(std::string_view uri) noexcept {
    static const char* const supported[] = {
        LV2_URID__map, LV2_URID__unmap, LV2_OPTIONS__options, LV2_BUF_SIZE__boundedBlockLength, LV2_WORKER__schedule,
        LV2_LOG__log, LV2_STATE__mapPath, LV2_STATE__freePath, LV2_STATE__threadSafeRestore, LV2_CORE__isLive,
        LV2_CORE__inPlaceBroken, LV2_CORE__hardRTCapable,
    };
    return std::any_of(std::begin(supported), std::end(supported), [&](const char* s) { return uri == s; });
}

std::string lv2Unsupported(const lv2::Plugin& plugin) {
    for (const std::string& f : plugin.requiredFeatures)
        if (!lv2FeatureSupported(f)) return "it requires the LV2 feature " + f + ", which C.A.W does not provide";
    bool audioOut = false;
    for (const lv2::Port& p : plugin.ports) {
        if (p.kind == lv2::PortKind::Audio && !p.input) audioOut = true;
        if (p.kind == lv2::PortKind::Atom && !p.sequence && !p.connectionOptional)
            return "its port " + p.symbol + " is an atom port that is not an atom:Sequence";
        if (p.kind == lv2::PortKind::Other && !p.connectionOptional)
            return "its port " + p.symbol + " is of a kind C.A.W can't connect (not audio, control, CV or atom)";
    }
    if (!audioOut) return "it has no audio output";
    return {};
}

Lv2Library::~Lv2Library() {
    if (lib_) {
        const auto* lib = static_cast<const LV2_Lib_Descriptor*>(lib_);
        if (lib->cleanup) lib->cleanup(lib->handle);
    }
#if defined(_WIN32)
    if (handle_) FreeLibrary(static_cast<HMODULE>(handle_));
#else
    if (handle_) dlclose(handle_);
#endif
}

std::shared_ptr<Lv2Library> Lv2Library::open(const std::string& binary, const std::string& loadFrom,
                                              const std::string& bundle, std::shared_ptr<const lv2::Bundle> model,
                                              std::string& error, int loadFd) {
    if (binary.empty() || bundle.empty() || !model) {
        error = "no binary, bundle or bundle data";
        return {};
    }
    std::error_code ec;
    const std::filesystem::path native(std::u8string(reinterpret_cast<const char8_t*>(binary.data()), binary.size()));
    const std::filesystem::path absolute = std::filesystem::absolute(native, ec);
    if (ec || !absolute.is_absolute() || !std::filesystem::is_regular_file(absolute, ec)) {
        error = "not a file: " + binary;
        return {};
    }
    std::shared_ptr<Lv2Library> lib(new Lv2Library());
    lib->model_ = std::move(model);
    {
        const std::filesystem::path folder(std::u8string(reinterpret_cast<const char8_t*>(bundle.data()), bundle.size()));
        const std::u8string text = std::filesystem::absolute(folder, ec).u8string();
        lib->bundlePath_.assign(reinterpret_cast<const char*>(text.data()), text.size());
        const char separator =
#if defined(_WIN32)
            '\\';
#else
            '/';
#endif
        if (lib->bundlePath_.empty() || (lib->bundlePath_.back() != '/' && lib->bundlePath_.back() != '\\'))
            lib->bundlePath_ += separator;
    }
#if defined(_WIN32)
    const std::filesystem::path loadPath =
        loadFrom.empty() ? absolute
                         : std::filesystem::path(std::u8string(reinterpret_cast<const char8_t*>(loadFrom.data()), loadFrom.size()));
    // As ClapBundle::open: with `loadFrom` the bundle's own libraries are loaded already, from what was scanned.
    HMODULE module = LoadLibraryExW(loadPath.c_str(), nullptr,
                                    loadFrom.empty() ? (LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)
                                                     : LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (!module) {
        error = "LoadLibrary failed with Windows error " + std::to_string(GetLastError());
        return {};
    }
    lib->handle_ = module;
    auto libFunction = reinterpret_cast<LV2_Lib_Descriptor_Function>(GetProcAddress(module, "lv2_lib_descriptor"));
    auto function = reinterpret_cast<LV2_Descriptor_Function>(GetProcAddress(module, "lv2_descriptor"));
#else
    dlerror();
    const std::u8string absoluteText = absolute.u8string();
    const std::string path(reinterpret_cast<const char*>(absoluteText.data()), absoluteText.size());
    void* handle = dlopenHeld(loadFrom.empty() ? path.c_str() : loadFrom.c_str(), loadFrom.empty() ? -1 : loadFd,
                              RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char* detail = dlerror();
        error = std::string("dlopen failed: ") + (detail ? detail : "unknown error");
        return {};
    }
    lib->handle_ = handle;
    auto libFunction = reinterpret_cast<LV2_Lib_Descriptor_Function>(dlsym(handle, "lv2_lib_descriptor"));
    auto function = reinterpret_cast<LV2_Descriptor_Function>(dlsym(handle, "lv2_descriptor"));
#endif
    // lv2_lib_descriptor first (it may need the bundle path), as lilv does; else lv2_descriptor.
    std::vector<const LV2_Descriptor*> found;
    if (libFunction) {
        static const LV2_Feature* const noFeatures[] = {nullptr};
        const LV2_Lib_Descriptor* d = libFunction(lib->bundlePath_.c_str(), noFeatures);
        if (d && d->get_plugin) {
            lib->lib_ = d;
            for (uint32_t i = 0; i < kMaxDescriptors; ++i) {
                const LV2_Descriptor* p = d->get_plugin(d->handle, i);
                if (!p) break;
                found.push_back(p);
            }
        }
    }
    if (!lib->lib_ && function)
        for (uint32_t i = 0; i < kMaxDescriptors; ++i) {
            const LV2_Descriptor* p = function(i);
            if (!p) break;
            found.push_back(p);
        }
    if (!lib->lib_ && !function) {
        error = "the binary exports neither lv2_descriptor nor lv2_lib_descriptor";
        return {};
    }
    for (const lv2::Plugin& p : lib->model_->plugins) {
        const LV2_Descriptor* match = nullptr;
        for (const LV2_Descriptor* d : found)
            if (d && d->URI && std::strncmp(d->URI, p.uri.c_str(), p.uri.size() + 1) == 0) {
                match = d;
                break;
            }
        if (!match) {
            lib->skipped_.push_back(p.uri + ": the binary does not export it");
            continue;
        }
        if (!match->instantiate || !match->connect_port || !match->run || !match->cleanup) {
            lib->skipped_.push_back(p.uri + ": its descriptor lacks instantiate, connect_port, run or cleanup");
            continue;
        }
        lib->plugins_.push_back(&p);
        lib->descriptors_.push_back(match);
    }
    for (const std::string& s : lib->model_->skipped) lib->skipped_.push_back(s);
    return lib;
}

const LV2_Descriptor* Lv2Library::descriptor(std::string_view uri) const noexcept {
    for (std::size_t i = 0; i < plugins_.size(); ++i)
        if (plugins_[i]->uri == uri) return descriptors_[i];
    return nullptr;
}

const lv2::Plugin* Lv2Library::plugin(std::string_view uri) const noexcept {
    for (const lv2::Plugin* p : plugins_)
        if (p->uri == uri) return p;
    return nullptr;
}

}  // namespace caw::hosting

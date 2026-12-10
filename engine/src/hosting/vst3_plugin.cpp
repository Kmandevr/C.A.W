// Host-side VST3 adapter: loading a module, its factory and classes, and one instance's lifecycle, parameters, state and process.
#include "vst3_plugin.h"

#include "dlopen_held.h"
#include "fp_environment.h"
#include "vst3_host_objects.h"

#include <pluginterfaces/base/ipluginbase.h>
#include <pluginterfaces/vst/ivstaudioprocessor.h>
#include <pluginterfaces/vst/ivstcomponent.h>
#include <pluginterfaces/vst/ivstmidicontrollers.h>
#include <pluginterfaces/vst/ivstprocesscontext.h>
#include <pluginterfaces/vst/vstspeaker.h>

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstring>
#include <filesystem>
#include <limits>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#endif

// The VST3 facts this file relies on, and where they come from:
// - GetPluginFactory: `IPluginFactory* PLUGIN_API GetPluginFactory ()` (pluginterfaces/base/ipluginbase.h).
// - Module entry and exit, which pluginterfaces does not declare: Linux `bool ModuleEntry (void*
//   sharedLibraryHandle)` and `bool ModuleExit (void)`, Windows `bool InitDll ()` and `bool ExitDll ()`, as
//   Steinberg's vst3_public_sdk source/main/linuxmain.cpp and dllmain.cpp define them (read 2026-12-08). Steinberg's
//   "VST Module Architecture" page (read 2026-12-08): on Linux both are required and "hosts must reject plug-ins
//   not exporting them", ModuleEntry is called after dlopen and before GetPluginFactory and ModuleExit before
//   dlclose; on Windows InitDll and ExitDll are optional (DllMain does the same), called at the same points. macOS's
//   bundleEntry needs a CFBundleRef and is not hosted here.
// - The calls' threads and states: the \note lines of pluginterfaces/vst/ivstcomponent.h, ivstaudioprocessor.h and
//   ivsteditcontroller.h (setupProcessing [UI-thread & (Initialized | Connected)], activateBus and
//   getLatencySamples [UI-thread & Setup Done], setProcessing [(UI-thread or processing-thread) & Activated],
//   process [processing-thread & Processing], getMidiControllerAssignment [UI-thread & Connected], ...).
// - MIDI: VST3 carries no raw MIDI. Control changes, channel pressure (kAfterTouch = 128) and pitch bend
//   (kPitchBend = 129) reach a plug-in only as parameters its controller maps through Vst::IMidiMapping
//   (ivsteditcontroller.h; Vst::ControllerNumbers in ivstmidicontrollers.h); notes and poly pressure are events
//   (ivstevents.h).

namespace caw::hosting {

using namespace Steinberg;

namespace {

Vst3Result fail(Vst3Error error, std::string message) { return {false, error, std::move(message)}; }

// A fixed char8 array of a VST3 struct: read up to its size, whether or not the plug-in terminated it.
template <size_t N>
std::string arrayText(const char8 (&value)[N]) {
    return std::string(value, strnlen(value, N));
}
template <size_t N>
std::string arrayText(const char16 (&value)[N]) {
    return vst3::utf8FromUtf16(value, N, 4 * N);
}

Vst3ClassId toClassId(const TUID cid) {
    Vst3ClassId id{};
    std::memcpy(id.data(), cid, id.size());
    return id;
}

bool okOrNotImplemented(tresult r) { return r == kResultOk || r == kNotImplemented; }

// A call into the plug-in whose exception (its C++ code throwing across the interface) must not escape: false if it
// threw.
template <class F>
bool shielded(F&& f) noexcept {
    try {
        f();
        return true;
    } catch (...) {
        return false;
    }
}

// Releases a plug-in's interface once (null-safe), whatever its release does, and clears the pointer.
template <class T>
void dropPlugin(T*& p) noexcept {
    if (p) {
        T* q = p;
        p = nullptr;
        shielded([q] { q->release(); });
    }
}

// A bounded stream the host made, released when it goes out of scope (also on an exception).
struct StreamRef {
    vst3::MemoryStream* p;
    explicit StreamRef(vst3::MemoryStream* stream) noexcept : p(stream) {}
    ~StreamRef() { vst3::releaseOnce(p); }
    StreamRef(const StreamRef&) = delete;
    StreamRef& operator=(const StreamRef&) = delete;
};

constexpr uint32_t kMidiControllers = Vst::kCountCtrlNumber;  // 0..127, kAfterTouch, kPitchBend

using EntryFn = bool (*)(void*);  // ModuleEntry
using ExitFn = bool (*)();        // ModuleExit, InitDll, ExitDll
using FactoryFn = IPluginFactory*(PLUGIN_API*)();

}  // namespace

std::string Vst3ClassInfo::idText() const {
    static const char* hex = "0123456789ABCDEF";
    std::string out;
    for (uint8_t b : cid) {
        out.push_back(hex[b >> 4]);
        out.push_back(hex[b & 15]);
    }
    return out;
}

bool Vst3ClassInfo::hasSubCategory(std::string_view token) const noexcept {
    std::string_view rest = subCategories;
    while (!rest.empty()) {
        const size_t bar = rest.find('|');
        if (rest.substr(0, bar) == token) return true;
        if (bar == std::string_view::npos) break;
        rest.remove_prefix(bar + 1);
    }
    return false;
}

const char* vst3ErrorName(Vst3Error error) noexcept {
    switch (error) {
        case Vst3Error::None: return "none";
        case Vst3Error::InvalidArgument: return "invalid_argument";
        case Vst3Error::LoadFailed: return "load_failed";
        case Vst3Error::MissingEntry: return "missing_entry";
        case Vst3Error::EntryFailed: return "entry_failed";
        case Vst3Error::MissingFactory: return "missing_factory";
        case Vst3Error::UnknownClass: return "unknown_class";
        case Vst3Error::CreateFailed: return "create_failed";
        case Vst3Error::InitializeFailed: return "initialize_failed";
        case Vst3Error::UnsupportedBuses: return "unsupported_buses";
        case Vst3Error::ActivateFailed: return "activate_failed";
        case Vst3Error::WrongState: return "wrong_state";
        case Vst3Error::StateFailed: return "state_failed";
        case Vst3Error::StateTooLarge: return "state_too_large";
        case Vst3Error::UnknownParameter: return "unknown_parameter";
        case Vst3Error::QueueFull: return "queue_full";
    }
    return "unknown";
}

// ---- The module

std::shared_ptr<Vst3Module> Vst3Module::open(const std::string& binaryPath, Vst3Result& result,
                                             const std::string& loadFrom, int loadFd) {
    result = {};
    if (binaryPath.empty()) {
        result = fail(Vst3Error::InvalidArgument, "no path");
        return nullptr;
    }
#if defined(__APPLE__)
    result = fail(Vst3Error::LoadFailed, "VST3 plug-ins are not hosted on macOS");
    return nullptr;
#else
    std::error_code ec;
    const std::filesystem::path native(
        std::u8string(reinterpret_cast<const char8_t*>(binaryPath.data()), binaryPath.size()));
    if (!std::filesystem::is_regular_file(native, ec)) {
        result = fail(Vst3Error::LoadFailed, "not a file: " + binaryPath + " (open the binary a .vst3 bundle holds)");
        return nullptr;
    }
    // Always an absolute path: given a bare name, the system loader would search its library path instead of
    // opening the file checked here.
    const std::filesystem::path absolute = std::filesystem::absolute(native, ec);
    if (ec || !absolute.is_absolute()) {
        result = fail(Vst3Error::LoadFailed, "no absolute path for " + binaryPath);
        return nullptr;
    }
    std::shared_ptr<Vst3Module> module(new Vst3Module());
    module->mainThread_ = std::this_thread::get_id();
    const std::u8string absoluteText = absolute.u8string();
    module->path_.assign(reinterpret_cast<const char*>(absoluteText.data()), absoluteText.size());
    IPluginFactory2* factory2 = nullptr;
    IPluginFactory3* factory3 = nullptr;
    try {
#if defined(_WIN32)
        // The plug-in's own dependencies come from its folder and the system folders, never the current folder or
        // PATH (as the CLAP adapter).
        const std::filesystem::path loadPath =
            loadFrom.empty() ? absolute
                             : std::filesystem::path(std::u8string(reinterpret_cast<const char8_t*>(loadFrom.data()), loadFrom.size()));
        // With `loadFrom` (the plug-in loader) the bundle's own libraries are loaded already, from what was scanned:
        // the plug-in's folder is not searched, so a DLL added there after the scan is never picked up.
        HMODULE handle = LoadLibraryExW(
            loadPath.c_str(), nullptr,
            loadFrom.empty() ? (LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)
                             : LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
        if (!handle) {
            result = fail(Vst3Error::LoadFailed, "LoadLibrary failed with Windows error " + std::to_string(GetLastError()));
            return nullptr;
        }
        module->handle_ = handle;
        auto symbol = [&](const char* name) { return reinterpret_cast<void*>(GetProcAddress(handle, name)); };
        // InitDll and ExitDll are optional on Windows.
        if (void* init = symbol("InitDll")) {
            if (!reinterpret_cast<ExitFn>(init)()) {
                result = fail(Vst3Error::EntryFailed, "InitDll returned false");
                return nullptr;
            }
            module->exit_ = symbol("ExitDll");
        }
#else
        dlerror();
        void* handle = dlopenHeld(loadFrom.empty() ? module->path_.c_str() : loadFrom.c_str(),
                                  loadFrom.empty() ? -1 : loadFd, RTLD_NOW | RTLD_LOCAL);
        if (!handle) {
            const char* detail = dlerror();
            result = fail(Vst3Error::LoadFailed, std::string("dlopen failed: ") + (detail ? detail : "unknown error"));
            return nullptr;
        }
        module->handle_ = handle;
        auto symbol = [&](const char* name) { return dlsym(handle, name); };
        // Required on Linux: Steinberg's hosts reject a module without them.
        void* entry = symbol("ModuleEntry");
        void* exit = symbol("ModuleExit");
        if (!entry || !exit) {
            result = fail(Vst3Error::MissingEntry, "the module exports no ModuleEntry and ModuleExit");
            return nullptr;
        }
        if (!reinterpret_cast<EntryFn>(entry)(handle)) {
            result = fail(Vst3Error::EntryFailed, "ModuleEntry returned false");
            return nullptr;
        }
        module->exit_ = exit;
#endif
        auto get = reinterpret_cast<FactoryFn>(symbol("GetPluginFactory"));
        if (!get) {
            result = fail(Vst3Error::MissingFactory, "the module exports no GetPluginFactory");
            return nullptr;
        }
        IPluginFactory* factory = get();
        if (!factory) {
            result = fail(Vst3Error::MissingFactory, "GetPluginFactory returned null");
            return nullptr;
        }
        module->factory_ = factory;  // GetPluginFactory hands over one reference (released at close)
        module->factoryVersion_ = 1;
        module->host_ = static_cast<Vst::IHostApplication*>(new vst3::HostApplication(std::this_thread::get_id()));

        void* obj = nullptr;
        if (factory->queryInterface(IPluginFactory3::iid, &obj) == kResultOk && obj) {
            factory3 = static_cast<IPluginFactory3*>(obj);
            module->factoryVersion_ = 3;
            factory3->setHostContext(static_cast<Vst::IHostApplication*>(module->host_));
        }
        obj = nullptr;
        if (factory->queryInterface(IPluginFactory2::iid, &obj) == kResultOk && obj) {
            factory2 = static_cast<IPluginFactory2*>(obj);
            if (!factory3) module->factoryVersion_ = 2;
        }

        const int32 listed = factory->countClasses();
        const uint32_t count = listed > 0 ? std::min(static_cast<uint32_t>(listed), kMaxVst3Classes) : 0u;
        for (uint32_t i = 0; i < count; ++i) {
            const int32 index = static_cast<int32>(i);
            Vst3ClassInfo c;
            bool read = false;
            if (factory3) {
                PClassInfoW w;
                if (factory3->getClassInfoUnicode(index, &w) == kResultOk) {
                    c.cid = toClassId(w.cid);
                    c.cardinality = w.cardinality;
                    c.category = arrayText(w.category);
                    c.name = arrayText(w.name);
                    c.classFlags = w.classFlags;
                    c.subCategories = arrayText(w.subCategories);
                    c.vendor = arrayText(w.vendor);
                    c.version = arrayText(w.version);
                    c.sdkVersion = arrayText(w.sdkVersion);
                    read = true;
                }
            }
            if (!read && factory2) {
                PClassInfo2 two;
                if (factory2->getClassInfo2(index, &two) == kResultOk) {
                    c.cid = toClassId(two.cid);
                    c.cardinality = two.cardinality;
                    c.category = arrayText(two.category);
                    c.name = arrayText(two.name);
                    c.classFlags = two.classFlags;
                    c.subCategories = arrayText(two.subCategories);
                    c.vendor = arrayText(two.vendor);
                    c.version = arrayText(two.version);
                    c.sdkVersion = arrayText(two.sdkVersion);
                    read = true;
                }
            }
            if (!read) {
                PClassInfo one;
                if (factory->getClassInfo(index, &one) == kResultOk) {
                    c.cid = toClassId(one.cid);
                    c.cardinality = one.cardinality;
                    c.category = arrayText(one.category);
                    c.name = arrayText(one.name);
                    read = true;
                }
            }
            if (!read) {
                module->skipped_.push_back("class " + std::to_string(i) + ": its info could not be read");
                continue;
            }
            if (c.category != kVstAudioEffectClass) continue;  // controllers and other categories are not listed
            if (module->find(c.cid)) {
                module->skipped_.push_back("class " + std::to_string(i) + ": duplicate class id " + c.idText());
                continue;
            }
            if (c.name.empty()) c.name = c.idText();
            module->classes_.push_back(std::move(c));
        }
        dropPlugin(factory2);
        dropPlugin(factory3);
    } catch (...) {
        // Out of memory, or the plug-in's code threw: the interfaces taken here are released, and the module's
        // destructor (on return) releases the factory, exits and unloads.
        dropPlugin(factory2);
        dropPlugin(factory3);
        result = fail(Vst3Error::LoadFailed, "out of memory or an exception while reading the module");
        return nullptr;
    }
    return module;
#endif
}

Vst3Module::~Vst3Module() {
    // Closed on its main thread (the exit function and the unload run the plug-in's code).
    assert(onMainThread());
    if (factory_) shielded([this] { static_cast<IPluginFactory*>(factory_)->release(); });
    if (exit_) shielded([this] { reinterpret_cast<ExitFn>(exit_)(); });
    if (host_) static_cast<Vst::IHostApplication*>(host_)->release();
#if defined(_WIN32)
    if (handle_) FreeLibrary(static_cast<HMODULE>(handle_));
#else
    if (handle_) dlclose(handle_);
#endif
}

bool Vst3Module::onMainThread() const noexcept {
    return std::this_thread::get_id() == mainThread_.load(std::memory_order_acquire);
}
void Vst3Module::bindMainThread() noexcept {
    mainThread_.store(std::this_thread::get_id(), std::memory_order_release);
    if (host_) static_cast<vst3::HostApplication*>(static_cast<Vst::IHostApplication*>(host_))->bindMainThread(
        std::this_thread::get_id());
}

const Vst3ClassInfo* Vst3Module::find(const Vst3ClassId& cid) const noexcept {
    for (const Vst3ClassInfo& c : classes_)
        if (c.cid == cid) return &c;
    return nullptr;
}

const Vst3ClassInfo* Vst3Module::findByName(std::string_view name) const noexcept {
    for (const Vst3ClassInfo& c : classes_)
        if (c.name == name) return &c;
    return nullptr;
}

// ---- One instance

struct Vst3Plugin::Impl final : vst3::HandlerTarget, vst3::ProxyOwner {
    std::shared_ptr<Vst3Module> module;  // first: released last, after every interface of the plug-in
    Vst3ClassInfo info;
    Vst::IComponent* component = nullptr;
    Vst::IAudioProcessor* processor = nullptr;
    Vst::IEditController* controller = nullptr;
    Vst::IConnectionPoint* componentPoint = nullptr;
    Vst::IConnectionPoint* controllerPoint = nullptr;
    Vst::IMidiMapping* midiMapping = nullptr;
    vst3::ComponentHandler* handler = nullptr;
    vst3::ConnectionProxy* toController = nullptr;  // the component's peer: passes its messages to the controller
    vst3::ConnectionProxy* toComponent = nullptr;   // the controller's peer
    bool componentInitialized = false, controllerInitialized = false, separate = false, connected = false;

    std::vector<Vst3BusInfo> inputs, outputs;
    uint32_t eventInputs = 0;
    std::vector<Vst3ParamInfo> paramInfo;
    std::vector<std::pair<uint32_t, uint32_t>> paramIndex;  // (id, slot), sorted by id

    std::atomic<std::thread::id> mainThread{};
    std::atomic<bool> active{false};
    std::atomic<bool> inProcess{false};  // a process() or reset() is running (the stop contract's debug check)
    std::atomic<bool> faulted{false};    // process() or reset() threw: silent until activate()
    std::atomic<bool> busesStale{false}, recreate{false};
    bool processing = false;
    uint32_t maxFrames = 0;
    uint32_t latency = 0;
    double sampleRate = 0.0;
    int64_t projectSamples = 0;

    // Audio buffers: one store per direction, every bus's channels in it.
    std::vector<float> inStore, outStore;
    std::vector<float*> inChannels, outChannels;
    std::vector<Vst::AudioBusBuffers> inBuses, outBuses;
    vst3::EventList* inEvents = nullptr;
    vst3::EventList* outEvents = nullptr;
    vst3::ParameterChanges* inChanges = nullptr;
    vst3::ParameterChanges* outChanges = nullptr;
    Vst::ProcessContext context{};
    std::vector<int32_t> midiMap;  // channel * kMidiControllers + controller -> parameter slot, or -1
    uint32_t delivered = 0;
    uint32_t outCount = 0;
    uint32_t lastFrames = 0;  // the last block's frames (output events are clamped to it)

    // Single-producer, single-consumer queues of (slot, normalized value): setParameter's, and the controller's
    // performEdit (main thread). Preallocated at create.
    struct Change {
        uint32_t slot;
        double value;
    };
    struct Queue {
        std::vector<Change> items;
        std::atomic<uint32_t> head{0}, tail{0};
        bool push(Change c) noexcept {
            const uint32_t t = tail.load(std::memory_order_relaxed);
            const uint32_t next = (t + 1) % static_cast<uint32_t>(items.size());
            if (next == head.load(std::memory_order_acquire)) return false;
            items[t] = c;
            tail.store(next, std::memory_order_release);
            return true;
        }
    };
    Queue queue, edits;
    Queue outValues;  // the audio thread's reported values (the last per parameter a block), for idle()
    std::vector<double> outputValues;   // main thread: the last reported value per slot
    std::vector<uint8_t> hasOutputValue;

    std::atomic<uint32_t> restartFlags{0}, pendingRestart{0}, editCount{0}, refusedEdits{0};
    std::atomic<uint64_t> droppedEvents{0}, droppedMessages{0}, droppedOutputValues{0};

    bool onMain() const noexcept { return std::this_thread::get_id() == mainThread.load(std::memory_order_acquire); }
    int32_t slotOf(uint32_t id) const noexcept {
        auto it = std::lower_bound(paramIndex.begin(), paramIndex.end(), std::make_pair(id, 0u));
        return it != paramIndex.end() && it->first == id ? static_cast<int32_t>(it->second) : -1;
    }

    // HandlerTarget: the controller's edits (main thread only, as [UI-thread & Connected] says) and restarts.
    tresult edit(Vst::ParamID id, Vst::ParamValue value) noexcept override {
        const int32_t slot = slotOf(id);
        if (!onMain() || slot < 0 || !std::isfinite(value)) {
            refusedEdits.fetch_add(1, std::memory_order_relaxed);
            return slot < 0 || !std::isfinite(value) ? kInvalidArgument : kResultFalse;
        }
        if (!edits.push({static_cast<uint32_t>(slot), std::clamp(value, 0.0, 1.0)})) {
            refusedEdits.fetch_add(1, std::memory_order_relaxed);
            return kResultFalse;
        }
        editCount.fetch_add(1, std::memory_order_relaxed);
        return kResultOk;
    }
    void restart(int32 flags) noexcept override {
        restartFlags.fetch_or(static_cast<uint32_t>(flags), std::memory_order_acq_rel);
        pendingRestart.fetch_or(static_cast<uint32_t>(flags), std::memory_order_acq_rel);
    }
    // ProxyOwner: messages pass on the main thread only.
    bool onMainThread() const noexcept override { return onMain(); }
    void droppedMessage() noexcept override { droppedMessages.fetch_add(1, std::memory_order_relaxed); }

    Vst3Result readBuses();
    void readParameters();
    void stop() noexcept;
    void destroy() noexcept;
    void releaseLists() noexcept {
        vst3::retireOnce(inEvents);
        vst3::retireOnce(outEvents);
        vst3::retireOnce(inChanges);
        vst3::retireOnce(outChanges);
    }
};

Vst3Result Vst3Plugin::Impl::readBuses() {
    const int32 nIn = component->getBusCount(Vst::kAudio, Vst::kInput);
    const int32 nOut = component->getBusCount(Vst::kAudio, Vst::kOutput);
    const int32 nEvents = component->getBusCount(Vst::kEvent, Vst::kInput);
    if (nIn < 0 || nOut < 0 || nIn > int32(kMaxVst3Buses) || nOut > int32(kMaxVst3Buses))
        return fail(Vst3Error::UnsupportedBuses, info.name + ": " + std::to_string(nIn) + " audio inputs and " +
                                                     std::to_string(nOut) + " outputs (at most " +
                                                     std::to_string(kMaxVst3Buses) + " each)");
    eventInputs = nEvents > 0 ? std::min(static_cast<uint32_t>(nEvents), kMaxVst3Buses) : 0u;

    // Stereo main buses where the plug-in takes them (IAudioProcessor::setBusArrangements); every other bus keeps
    // its own arrangement. A refusal keeps the plug-in's arrangement (its channel counts are read below).
    std::vector<Vst::SpeakerArrangement> ins(static_cast<size_t>(nIn)), outs(static_cast<size_t>(nOut));
    auto current = [&](Vst::BusDirection dir, int32 k) {
        Vst::SpeakerArrangement a = Vst::SpeakerArr::kEmpty;
        if (processor->getBusArrangement(dir, k, a) != kResultOk) a = Vst::SpeakerArr::kEmpty;
        return a;
    };
    for (int32 k = 0; k < nIn; ++k) ins[size_t(k)] = k == 0 ? Vst::SpeakerArr::kStereo : current(Vst::kInput, k);
    for (int32 k = 0; k < nOut; ++k) outs[size_t(k)] = k == 0 ? Vst::SpeakerArr::kStereo : current(Vst::kOutput, k);
    if (nIn || nOut)
        processor->setBusArrangements(nIn ? ins.data() : nullptr, nIn, nOut ? outs.data() : nullptr, nOut);

    auto read = [&](Vst::BusDirection dir, int32 n, std::vector<Vst3BusInfo>& out) -> Vst3Result {
        out.clear();
        for (int32 k = 0; k < n; ++k) {
            Vst::BusInfo b{};
            if (component->getBusInfo(Vst::kAudio, dir, k, b) != kResultOk)
                return fail(Vst3Error::UnsupportedBuses, info.name + ": no info for audio bus " + std::to_string(k));
            if (b.channelCount < 0 || b.channelCount > int32(kMaxVst3BusChannels))
                return fail(Vst3Error::UnsupportedBuses, info.name + ": audio bus " + std::to_string(k) + " has " +
                                                             std::to_string(b.channelCount) + " channels");
            Vst3BusInfo bus;
            bus.channels = static_cast<uint32_t>(b.channelCount);
            bus.busType = b.busType;
            bus.flags = b.flags;
            bus.name = arrayText(b.name);
            out.push_back(std::move(bus));
        }
        return {};
    };
    if (Vst3Result r = read(Vst::kInput, nIn, inputs); !r.ok) return r;
    return read(Vst::kOutput, nOut, outputs);
}

void Vst3Plugin::Impl::readParameters() {
    paramInfo.clear();
    paramIndex.clear();
    if (!controller) return;
    const int32 listed = controller->getParameterCount();
    const uint32_t count = listed > 0 ? std::min(static_cast<uint32_t>(listed), kMaxVst3Parameters) : 0u;
    for (uint32_t i = 0; i < count; ++i) {
        Vst::ParameterInfo p{};
        if (controller->getParameterInfo(static_cast<int32>(i), p) != kResultOk) continue;
        if (slotOf(p.id) >= 0) continue;  // a duplicate id
        Vst3ParamInfo q;
        q.id = p.id;
        q.title = arrayText(p.title);
        q.shortTitle = arrayText(p.shortTitle);
        q.units = arrayText(p.units);
        q.stepCount = p.stepCount > 0 ? p.stepCount : 0;
        q.defaultNormalized = std::isfinite(p.defaultNormalizedValue) ? std::clamp(p.defaultNormalizedValue, 0.0, 1.0) : 0.0;
        q.unitId = p.unitId;
        q.flags = p.flags;
        const auto slot = static_cast<uint32_t>(paramInfo.size());
        paramInfo.push_back(std::move(q));
        paramIndex.insert(std::lower_bound(paramIndex.begin(), paramIndex.end(), std::make_pair(p.id, 0u)),
                          {p.id, slot});
    }
}

void Vst3Plugin::Impl::stop() noexcept {
    if (!active.load(std::memory_order_seq_cst)) return;
    // Not active first: a process() that starts from here on outputs silence. The caller has stopped the audio
    // thread (the stop contract in vst3_plugin.h); a debug build checks that no block is running.
    active.store(false, std::memory_order_seq_cst);
    assert(!inProcess.load(std::memory_order_seq_cst) && "stop the audio thread before deactivating a VST3 plug-in");
    if (processing) shielded([this] { processor->setProcessing(false); });
    processing = false;
    shielded([this] { component->setActive(false); });
    latency = 0;
}

void Vst3Plugin::Impl::destroy() noexcept {
    stop();
    // Teardown in the reverse order of create (Steinberg's hosting does the same): the handler first, so the
    // controller releases it, then the connection, then terminate and release. Each call is shielded: a plug-in
    // that throws here still has every other step taken.
    if (controller && handler) shielded([this] { controller->setComponentHandler(nullptr); });
    if (handler) handler->detach();
    if (connected) {
        shielded([this] { componentPoint->disconnect(toController); });
        shielded([this] { controllerPoint->disconnect(toComponent); });
        connected = false;
    }
    if (toController) toController->detach();
    if (toComponent) toComponent->detach();
    vst3::retireOnce(toController);
    vst3::retireOnce(toComponent);
    dropPlugin(componentPoint);
    dropPlugin(controllerPoint);
    dropPlugin(midiMapping);
    if (separate && controllerInitialized) shielded([this] { controller->terminate(); });
    controllerInitialized = false;
    if (componentInitialized) shielded([this] { component->terminate(); });
    componentInitialized = false;
    dropPlugin(controller);
    dropPlugin(processor);
    dropPlugin(component);
    vst3::retireOnce(handler);
    releaseLists();
}

Vst3Plugin::Vst3Plugin(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}

Vst3Plugin::~Vst3Plugin() {
    // Destroyed on its main thread (terminate and release are [UI-thread]); the module may close here too.
    assert(!impl_ || impl_->onMain());
    if (impl_) impl_->destroy();
}

void Vst3Plugin::bindMainThread() noexcept {
    impl_->mainThread.store(std::this_thread::get_id(), std::memory_order_release);
    if (impl_->module) impl_->module->bindMainThread();
}

std::unique_ptr<Vst3Plugin> Vst3Plugin::create(std::shared_ptr<Vst3Module> module, const Vst3ClassId& cid,
                                               Vst3Result& result) {
    result = {};
    if (!module) {
        result = fail(Vst3Error::InvalidArgument, "no module");
        return nullptr;
    }
    if (!module->onMainThread()) {
        result = fail(Vst3Error::WrongState, "create is a main-thread call");
        return nullptr;
    }
    const Vst3ClassInfo* found = module->find(cid);
    if (!found) {
        Vst3ClassInfo unknown;
        unknown.cid = cid;
        result = fail(Vst3Error::UnknownClass, "no audio module class " + unknown.idText() + " in " + module->path());
        return nullptr;
    }
    auto impl = std::make_unique<Impl>();
    Impl& s = *impl;
    s.module = module;
    s.info = *found;
    s.mainThread = std::this_thread::get_id();
    auto* factory = static_cast<IPluginFactory*>(module->factory_);
    auto* host = static_cast<Vst::IHostApplication*>(module->host_);
    // Whatever fails below, the instance is taken apart in reverse order (destroy) before returning.
    auto refuse = [&](Vst3Error error, std::string message) -> std::unique_ptr<Vst3Plugin> {
        s.destroy();
        result = fail(error, std::move(message));
        return nullptr;
    };
    try {
        TUID id;
        std::memcpy(id, cid.data(), sizeof(TUID));
        void* obj = nullptr;
        if (factory->createInstance(id, Vst::IComponent::iid, &obj) != kResultOk || !obj)
            return refuse(Vst3Error::CreateFailed, s.info.name + ": createInstance gave no IComponent");
        s.component = static_cast<Vst::IComponent*>(obj);
        if (s.component->initialize(host) != kResultOk)
            return refuse(Vst3Error::InitializeFailed, s.info.name + ": IComponent::initialize failed");
        s.componentInitialized = true;
        obj = nullptr;
        if (s.component->queryInterface(Vst::IAudioProcessor::iid, &obj) != kResultOk || !obj)
            return refuse(Vst3Error::CreateFailed, s.info.name + ": the component has no IAudioProcessor");
        s.processor = static_cast<Vst::IAudioProcessor*>(obj);

        // The controller: the component itself (a single-component plug-in), else the class it names.
        obj = nullptr;
        if (s.component->queryInterface(Vst::IEditController::iid, &obj) == kResultOk && obj) {
            s.controller = static_cast<Vst::IEditController*>(obj);
        } else {
            TUID controllerId{};
            obj = nullptr;
            if (s.component->getControllerClassId(controllerId) == kResultOk &&
                factory->createInstance(controllerId, Vst::IEditController::iid, &obj) == kResultOk && obj) {
                s.controller = static_cast<Vst::IEditController*>(obj);
                s.separate = true;
                if (s.controller->initialize(host) != kResultOk)
                    return refuse(Vst3Error::InitializeFailed, s.info.name + ": IEditController::initialize failed");
                s.controllerInitialized = true;
                // Connected through the host's proxies: each side's notify reaches the other on the main thread only.
                void* a = nullptr;
                void* b = nullptr;
                if (s.component->queryInterface(Vst::IConnectionPoint::iid, &a) == kResultOk && a)
                    s.componentPoint = static_cast<Vst::IConnectionPoint*>(a);
                if (s.controller->queryInterface(Vst::IConnectionPoint::iid, &b) == kResultOk && b)
                    s.controllerPoint = static_cast<Vst::IConnectionPoint*>(b);
                if (s.componentPoint && s.controllerPoint) {
                    s.toController = new vst3::ConnectionProxy(s.controllerPoint, &s);
                    s.toComponent = new vst3::ConnectionProxy(s.componentPoint, &s);
                    s.connected = true;
                    s.componentPoint->connect(s.toController);
                    s.controllerPoint->connect(s.toComponent);
                }
            }
        }
        if (s.controller) {
            s.handler = new vst3::ComponentHandler(&s);
            s.controller->setComponentHandler(s.handler);
            obj = nullptr;
            if (s.controller->queryInterface(Vst::IMidiMapping::iid, &obj) == kResultOk && obj)
                s.midiMapping = static_cast<Vst::IMidiMapping*>(obj);
            // The controller starts from the component's state (setComponentState), as a host does after loading.
            StreamRef out(new vst3::MemoryStream(kMaxVst3StateBytes));
            if (s.component->getState(out.p) == kResultOk && !out.p->tooLarge()) {
                StreamRef in(new vst3::MemoryStream(out.p->bytes().data(), out.p->bytes().size()));
                s.controller->setComponentState(in.p);
            }
        }
        if (Vst3Result r = s.readBuses(); !r.ok) return refuse(r.error, r.message);
        s.readParameters();
        s.queue.items.assign(kVst3ParamQueueCapacity + 1, Impl::Change{});
        s.edits.items.assign(kVst3EditQueueCapacity + 1, Impl::Change{});
        s.outValues.items.assign(kVst3OutputValueQueueCapacity + 1, Impl::Change{});
        s.outputValues.assign(s.paramInfo.size(), 0.0);
        s.hasOutputValue.assign(s.paramInfo.size(), 0);
    } catch (...) {
        return refuse(Vst3Error::CreateFailed, s.info.name + ": out of memory or an exception while creating it");
    }
    return std::unique_ptr<Vst3Plugin>(new Vst3Plugin(std::move(impl)));
}

std::unique_ptr<Vst3Plugin> Vst3Plugin::createAnother(Vst3Result& result) const {
    return create(impl_->module, impl_->info.cid, result);
}

const Vst3ClassInfo& Vst3Plugin::info() const noexcept { return impl_->info; }
const std::vector<Vst3BusInfo>& Vst3Plugin::audioInputs() const noexcept { return impl_->inputs; }
const std::vector<Vst3BusInfo>& Vst3Plugin::audioOutputs() const noexcept { return impl_->outputs; }
bool Vst3Plugin::acceptsNotes() const noexcept { return impl_->eventInputs > 0; }
bool Vst3Plugin::separateController() const noexcept { return impl_->separate; }
bool Vst3Plugin::hasController() const noexcept { return impl_->controller != nullptr; }
bool Vst3Plugin::hasMidiMapping() const noexcept { return impl_->midiMapping != nullptr; }
bool Vst3Plugin::active() const noexcept { return impl_->active; }
bool Vst3Plugin::faulted() const noexcept { return impl_->faulted.load(std::memory_order_acquire); }
bool Vst3Plugin::needsReactivate() const noexcept { return impl_->busesStale.load(std::memory_order_acquire); }
bool Vst3Plugin::needsRecreate() const noexcept { return impl_->recreate.load(std::memory_order_acquire); }
uint64_t Vst3Plugin::droppedMessages() const noexcept {
    return impl_->droppedMessages.load(std::memory_order_relaxed);
}
uint64_t Vst3Plugin::droppedOutputValues() const noexcept {
    return impl_->droppedOutputValues.load(std::memory_order_relaxed);
}
uint32_t Vst3Plugin::latency() const noexcept { return impl_->latency; }
const std::vector<Vst3ParamInfo>& Vst3Plugin::parameters() const noexcept { return impl_->paramInfo; }
const Vst3ParamInfo* Vst3Plugin::parameter(uint32_t id) const noexcept {
    const int32_t slot = impl_->slotOf(id);
    return slot >= 0 ? &impl_->paramInfo[static_cast<uint32_t>(slot)] : nullptr;
}
bool Vst3Plugin::isMainThread() const noexcept { return impl_->onMain(); }
uint64_t Vst3Plugin::droppedEvents() const noexcept { return impl_->droppedEvents.load(std::memory_order_relaxed); }
uint32_t Vst3Plugin::deliveredEvents() const noexcept { return impl_->delivered; }
uint32_t Vst3Plugin::outputEventCount() const noexcept { return impl_->outCount; }

bool Vst3Plugin::outputEvent(uint32_t index, Vst3OutputEvent& out) const noexcept {
    const Impl& s = *impl_;
    if (index >= s.outCount || !s.outEvents) return false;
    const Vst::Event& e = s.outEvents->at(index);
    out = Vst3OutputEvent{};
    // Clamped to the block: a plug-in's offset is not trusted.
    const uint32_t last = s.lastFrames ? s.lastFrames - 1 : 0u;
    out.frame = e.sampleOffset > 0 ? std::min(static_cast<uint32_t>(e.sampleOffset), last) : 0u;
    out.type = e.type;
    switch (e.type) {
        case Vst::Event::kNoteOnEvent:
            out.noteId = e.noteOn.noteId;
            out.channel = e.noteOn.channel;
            out.key = e.noteOn.pitch;
            out.value = e.noteOn.velocity;
            break;
        case Vst::Event::kNoteOffEvent:
            out.noteId = e.noteOff.noteId;
            out.channel = e.noteOff.channel;
            out.key = e.noteOff.pitch;
            out.value = e.noteOff.velocity;
            break;
        case Vst::Event::kPolyPressureEvent:
            out.noteId = e.polyPressure.noteId;
            out.channel = e.polyPressure.channel;
            out.key = e.polyPressure.pitch;
            out.value = e.polyPressure.pressure;
            break;
        default: break;
    }
    return true;
}

Vst3Result Vst3Plugin::activate(double sampleRate, uint32_t maxFrames) {
    Impl& s = *impl_;
    if (!s.onMain()) return fail(Vst3Error::WrongState, "activate is a main-thread call");
    if (s.active) return fail(Vst3Error::WrongState, "already active");
    if (!(sampleRate > 0.0) || !std::isfinite(sampleRate) || maxFrames < 1 || maxFrames > (1u << 20))
        return fail(Vst3Error::InvalidArgument, "bad sample rate or block size");
    bool setActive = false;
    try {
        // Buses the plug-in changed (a kIoChanged or kReloadComponent restart) are read again first.
        if (s.busesStale.load(std::memory_order_acquire)) {
            if (Vst3Result r = s.readBuses(); !r.ok) return r;
            s.busesStale.store(false, std::memory_order_release);
        }
        // At most kMaxVst3BusBufferBytes of buffers a direction: 16 buses of 64 channels at 2^20 frames would be 4 GiB.
        auto bytes = [maxFrames](const std::vector<Vst3BusInfo>& buses) {
            size_t channels = 0;
            for (const Vst3BusInfo& b : buses) channels += b.channels;
            return channels * size_t(maxFrames) * sizeof(float);
        };
        if (bytes(s.inputs) > kMaxVst3BusBufferBytes || bytes(s.outputs) > kMaxVst3BusBufferBytes)
            return fail(Vst3Error::UnsupportedBuses,
                        s.info.name + ": its buses need more than " + std::to_string(kMaxVst3BusBufferBytes >> 20) +
                            " MiB of buffers a direction at " + std::to_string(maxFrames) + " frames");
        // Every buffer and list the audio thread uses, sized here.
        auto layout = [maxFrames](const std::vector<Vst3BusInfo>& buses, std::vector<float>& store,
                                  std::vector<float*>& channels, std::vector<Vst::AudioBusBuffers>& buffers) {
            size_t total = 0;
            for (const Vst3BusInfo& b : buses) total += b.channels;
            store.assign(total * maxFrames, 0.0f);
            channels.assign(total ? total : 1, nullptr);
            buffers.assign(buses.size(), Vst::AudioBusBuffers{});
            for (size_t k = 0; k < total; ++k) channels[k] = store.data() + k * maxFrames;
        };
        layout(s.inputs, s.inStore, s.inChannels, s.inBuses);
        layout(s.outputs, s.outStore, s.outChannels, s.outBuses);
        s.releaseLists();
        const auto params = static_cast<uint32_t>(s.paramInfo.size());
        s.inEvents = new vst3::EventList(kVst3EventCapacity, false);
        s.outEvents = new vst3::EventList(kVst3OutputEventCapacity, true);
        s.inChanges = new vst3::ParameterChanges(params, kVst3PointsPerParameter, params, false);
        s.outChanges = new vst3::ParameterChanges(std::min(params, kVst3OutputParameterQueues),
                                                  kVst3PointsPerParameter, 0, true);
        s.outCount = 0;

        // MIDI controllers to parameters ([UI-thread & Connected], so read here, not on the audio thread).
        s.midiMap.clear();
        if (s.midiMapping && s.eventInputs) {
            s.midiMap.assign(16u * kMidiControllers, -1);
            for (int16 channel = 0; channel < 16; ++channel)
                for (uint32_t c = 0; c < kMidiControllers; ++c) {
                    Vst::ParamID id = 0;
                    if (s.midiMapping->getMidiControllerAssignment(0, channel, static_cast<Vst::CtrlNumber>(c), id) ==
                        kResultOk)
                        s.midiMap[uint32_t(channel) * kMidiControllers + c] = s.slotOf(id);
                }
        }

        if (s.processor->canProcessSampleSize(Vst::kSample32) != kResultOk)
            return fail(Vst3Error::ActivateFailed, s.info.name + ": 32-bit float processing refused");
        Vst::ProcessSetup setup{Vst::kRealtime, Vst::kSample32, static_cast<int32>(maxFrames), sampleRate};
        if (s.processor->setupProcessing(setup) != kResultOk)
            return fail(Vst3Error::ActivateFailed, s.info.name + ": setupProcessing refused");
        if (!s.inputs.empty()) s.component->activateBus(Vst::kAudio, Vst::kInput, 0, true);
        if (!s.outputs.empty()) s.component->activateBus(Vst::kAudio, Vst::kOutput, 0, true);
        if (s.eventInputs) s.component->activateBus(Vst::kEvent, Vst::kInput, 0, true);
        if (s.component->setActive(true) != kResultOk)
            return fail(Vst3Error::ActivateFailed, s.info.name + ": setActive(true) refused");
        setActive = true;
        s.latency = s.processor->getLatencySamples();
        if (!okOrNotImplemented(s.processor->setProcessing(true))) {
            shielded([&s] { s.component->setActive(false); });
            return fail(Vst3Error::ActivateFailed, s.info.name + ": setProcessing(true) refused");
        }
    } catch (...) {
        if (setActive) shielded([&s] { s.component->setActive(false); });
        return fail(Vst3Error::ActivateFailed, s.info.name + ": out of memory or an exception while activating");
    }
    s.faulted.store(false, std::memory_order_release);
    s.processing = true;
    s.active = true;
    s.sampleRate = sampleRate;
    s.maxFrames = maxFrames;
    s.projectSamples = 0;
    s.pendingRestart.fetch_and(~uint32_t(Vst::kLatencyChanged), std::memory_order_acq_rel);
    return {};
}

void Vst3Plugin::deactivate() noexcept {
    Impl& s = *impl_;
    assert(s.onMain());
    if (!s.onMain()) return;
    s.stop();
}

bool Vst3Plugin::parameterValue(uint32_t id, double& normalized) const noexcept {
    const Impl& s = *impl_;
    if (!s.onMain() || !s.controller || s.slotOf(id) < 0) return false;
    double v = 0.0;
    if (!shielded([&] { v = s.controller->getParamNormalized(id); }) || !std::isfinite(v)) return false;
    normalized = v;
    return true;
}

bool Vst3Plugin::plainValue(uint32_t id, double normalized, double& plain) const noexcept {
    const Impl& s = *impl_;
    if (!s.onMain() || !s.controller || s.slotOf(id) < 0 || !std::isfinite(normalized)) return false;
    double v = 0.0;
    if (!shielded([&] { v = s.controller->normalizedParamToPlain(id, std::clamp(normalized, 0.0, 1.0)); }) ||
        !std::isfinite(v))
        return false;
    plain = v;
    return true;
}

Vst3Result Vst3Plugin::setParameter(uint32_t id, double normalized) noexcept {
    Impl& s = *impl_;
    const int32_t slot = s.slotOf(id);
    if (slot < 0) return {false, Vst3Error::UnknownParameter, {}};
    if (!std::isfinite(normalized)) return {false, Vst3Error::InvalidArgument, {}};
    normalized = std::clamp(normalized, 0.0, 1.0);
    if (!s.queue.push({static_cast<uint32_t>(slot), normalized})) return {false, Vst3Error::QueueFull, {}};
    // The processor has the value queued; a controller that throws is reported (WrongState), not trusted further.
    if (s.controller && s.onMain() && !shielded([&] { s.controller->setParamNormalized(id, normalized); }))
        return {false, Vst3Error::WrongState, {}};
    return {};
}

Vst3Result Vst3Plugin::saveState(std::vector<uint8_t>& component, std::vector<uint8_t>& controller) {
    Impl& s = *impl_;
    component.clear();
    controller.clear();
    if (!s.onMain()) return fail(Vst3Error::WrongState, "state is a main-thread call");
    try {
        StreamRef a(new vst3::MemoryStream(kMaxVst3StateBytes));
        const tresult r = s.component->getState(a.p);
        if (a.p->tooLarge())
            return fail(Vst3Error::StateTooLarge, s.info.name + ": state over " + std::to_string(kMaxVst3StateBytes) + " bytes");
        if (r != kResultOk) return fail(Vst3Error::StateFailed, s.info.name + ": IComponent::getState failed");
        component.swap(a.p->bytes());
        if (s.controller) {
            StreamRef b(new vst3::MemoryStream(kMaxVst3StateBytes - component.size()));
            const tresult c = s.controller->getState(b.p);
            if (b.p->tooLarge()) {
                component.clear();
                return fail(Vst3Error::StateTooLarge, s.info.name + ": state over " + std::to_string(kMaxVst3StateBytes) + " bytes");
            }
            if (!okOrNotImplemented(c)) {
                component.clear();
                return fail(Vst3Error::StateFailed, s.info.name + ": IEditController::getState failed");
            }
            if (c == kResultOk) controller.swap(b.p->bytes());
        }
    } catch (...) {
        component.clear();
        controller.clear();
        return fail(Vst3Error::StateFailed, s.info.name + ": out of memory or an exception while saving state");
    }
    return {};
}

Vst3Result Vst3Plugin::loadState(const uint8_t* component, size_t componentSize, const uint8_t* controller,
                                 size_t controllerSize) {
    Impl& s = *impl_;
    if (!s.onMain()) return fail(Vst3Error::WrongState, "state is a main-thread call");
    if (componentSize > kMaxVst3StateBytes || controllerSize > kMaxVst3StateBytes - componentSize)
        return fail(Vst3Error::StateTooLarge, "state over " + std::to_string(kMaxVst3StateBytes) + " bytes");
    if ((componentSize && !component) || (controllerSize && !controller))
        return fail(Vst3Error::InvalidArgument, "no state bytes");
    try {
        StreamRef a(new vst3::MemoryStream(component, componentSize));
        const tresult r = s.component->setState(a.p);
        if (r != kResultOk) return fail(Vst3Error::StateFailed, s.info.name + ": IComponent::setState failed");
        if (s.controller) {
            StreamRef again(new vst3::MemoryStream(component, componentSize));
            const tresult c = s.controller->setComponentState(again.p);
            if (!okOrNotImplemented(c))
                return fail(Vst3Error::StateFailed, s.info.name + ": IEditController::setComponentState failed");
            if (controllerSize) {
                StreamRef b(new vst3::MemoryStream(controller, controllerSize));
                const tresult d = s.controller->setState(b.p);
                if (!okOrNotImplemented(d))
                    return fail(Vst3Error::StateFailed, s.info.name + ": IEditController::setState failed");
            }
        }
    } catch (...) {
        return fail(Vst3Error::StateFailed, s.info.name + ": out of memory or an exception while loading state");
    }
    return {};
}

Vst3HostRequests Vst3Plugin::takeRequests() noexcept {
    Impl& s = *impl_;
    Vst3HostRequests r;
    r.restartFlags = s.restartFlags.exchange(0, std::memory_order_acq_rel);
    r.edits = s.editCount.exchange(0, std::memory_order_acq_rel);
    r.refusedEdits = s.refusedEdits.exchange(0, std::memory_order_acq_rel);
    return r;
}

bool Vst3Plugin::idle() noexcept {
    Impl& s = *impl_;
    if (!s.onMain()) return false;
    bool latencyChanged = false;
    const uint32_t flags = s.pendingRestart.exchange(0, std::memory_order_acq_rel);
    if ((flags & Vst::kLatencyChanged) && s.active) {
        uint32_t latency = s.latency;
        if (shielded([&] { latency = s.processor->getLatencySamples(); })) {
            latencyChanged = latency != s.latency;
            s.latency = latency;
        }
    }
    if (flags & (Vst::kIoChanged | Vst::kReloadComponent)) {
        // Buses: read again now while inactive (no block runs: the stop contract), else at the next activate().
        bool reread = false;
        if (!s.active) shielded([&] { reread = s.readBuses().ok; });
        s.busesStale.store(!reread, std::memory_order_release);
    }
    if (flags & Vst::kReloadComponent) s.recreate.store(true, std::memory_order_release);

    // The values the plug-in reported, oldest first: kept for outputValue() and given to the controller.
    Impl::Queue& q = s.outValues;
    for (uint32_t head = q.head.load(std::memory_order_relaxed); head != q.tail.load(std::memory_order_acquire);) {
        const Impl::Change c = q.items[head];
        head = (head + 1) % static_cast<uint32_t>(q.items.size());
        q.head.store(head, std::memory_order_release);
        if (c.slot >= s.outputValues.size()) continue;
        s.outputValues[c.slot] = c.value;
        s.hasOutputValue[c.slot] = 1;
        if (s.controller) shielded([&] { s.controller->setParamNormalized(s.paramInfo[c.slot].id, c.value); });
    }
    return latencyChanged;
}

bool Vst3Plugin::outputValue(uint32_t id, double& normalized) const noexcept {
    const Impl& s = *impl_;
    const int32_t slot = s.slotOf(id);
    if (!s.onMain() || slot < 0 || !s.hasOutputValue[uint32_t(slot)]) return false;
    normalized = s.outputValues[uint32_t(slot)];
    return true;
}

namespace {
// Marks a block running for the stop contract's debug check.
struct InProcess {
    std::atomic<bool>& flag;
    explicit InProcess(std::atomic<bool>& f) noexcept : flag(f) { flag.store(true, std::memory_order_seq_cst); }
    ~InProcess() { flag.store(false, std::memory_order_release); }
};
}  // namespace

void Vst3Plugin::reset() noexcept {
    Impl& s = *impl_;
    const InProcess running(s.inProcess);
    if (!s.active.load(std::memory_order_seq_cst) || !s.processing || s.faulted.load(std::memory_order_acquire)) return;
    const FpControlGuard keep;
    if (!shielded([&s] {
            s.processor->setProcessing(false);
            s.processor->setProcessing(true);
        }))
        s.faulted.store(true, std::memory_order_release);
}

bool Vst3Plugin::process(const float* const* in, float* const* out, uint32_t frames, const Vst3InputEvent* events,
                         uint32_t eventCount, const Vst3Transport* transport, uint8_t* accepted) noexcept {
    Impl& s = *impl_;
    const InProcess running(s.inProcess);
    s.delivered = 0;
    s.outCount = 0;
    if (accepted && events && eventCount) std::memset(accepted, 0, eventCount);
    auto silence = [&] {
        if (out && out[0] && out[1])
            for (uint32_t c = 0; c < 2; ++c) std::memset(out[c], 0, sizeof(float) * frames);
    };
    if (!s.active.load(std::memory_order_seq_cst) || s.faulted.load(std::memory_order_acquire) || frames == 0 ||
        frames > s.maxFrames || !out || !out[0] || !out[1]) {
        silence();
        return false;
    }

    // Parameter changes: the controller's edits and setParameter's queue at frame 0 (each parameter's queue keeps
    // the last value given for one frame), then the caller's events in frame order.
    s.inChanges->clear();
    s.outChanges->clear();
    s.inEvents->clear();
    s.outEvents->clear();
    auto drain = [&](Impl::Queue& q) {
        for (uint32_t head = q.head.load(std::memory_order_relaxed); head != q.tail.load(std::memory_order_acquire);) {
            const Impl::Change c = q.items[head];
            head = (head + 1) % static_cast<uint32_t>(q.items.size());
            q.head.store(head, std::memory_order_release);
            if (!s.inChanges->add(c.slot, s.paramInfo[c.slot].id, 0, c.value))
                s.droppedEvents.fetch_add(1, std::memory_order_relaxed);
        }
    };
    drain(s.edits);
    drain(s.queue);
    auto controllerToParam = [&](int32 channel, uint32_t number, double value, int32 frame) {
        if (s.midiMap.empty() || channel < 0 || channel > 15 || number >= kMidiControllers || !std::isfinite(value))
            return false;
        const int32_t slot = s.midiMap[uint32_t(channel) * kMidiControllers + number];
        return slot >= 0 && s.inChanges->add(uint32_t(slot), s.paramInfo[uint32_t(slot)].id, frame,
                                              std::clamp(value, 0.0, 1.0));
    };
    auto noteEvent = [&](bool on, int32 channel, int32 key, double velocity, int32 noteId, int32 frame) {
        if (!s.eventInputs || channel < 0 || channel > 15 || key < 0 || key > 127) return false;
        Vst::Event e{};
        e.busIndex = 0;
        e.sampleOffset = frame;
        const float v = std::isfinite(velocity) ? static_cast<float>(std::clamp(velocity, 0.0, 1.0)) : 0.0f;
        if (on) {
            e.type = Vst::Event::kNoteOnEvent;
            e.noteOn = {static_cast<int16>(channel), static_cast<int16>(key), 0.0f, v, 0, noteId >= 0 ? noteId : -1};
        } else {
            e.type = Vst::Event::kNoteOffEvent;
            e.noteOff = {static_cast<int16>(channel), static_cast<int16>(key), v, noteId >= 0 ? noteId : -1, 0.0f};
        }
        return s.inEvents->push(e);
    };
    auto pressureEvent = [&](int32 channel, int32 key, double pressure, int32 noteId, int32 frame) {
        if (!s.eventInputs || channel < 0 || channel > 15 || key < 0 || key > 127) return false;
        Vst::Event e{};
        e.busIndex = 0;
        e.sampleOffset = frame;
        e.type = Vst::Event::kPolyPressureEvent;
        const float p = std::isfinite(pressure) ? static_cast<float>(std::clamp(pressure, 0.0, 1.0)) : 0.0f;
        e.polyPressure = {static_cast<int16>(channel), static_cast<int16>(key), p, noteId >= 0 ? noteId : -1};
        return s.inEvents->push(e);
    };
    uint32_t lastFrame = 0;
    for (uint32_t k = 0; events && k < eventCount; ++k) {
        const Vst3InputEvent& e = events[k];
        uint32_t frame = e.frame < frames ? e.frame : frames - 1;
        if (frame < lastFrame) frame = lastFrame;
        const auto at = static_cast<int32>(frame);
        bool ok = false;
        switch (e.type) {
            case Vst3InputEvent::Type::NoteOn:
            case Vst3InputEvent::Type::NoteOff:
                ok = noteEvent(e.type == Vst3InputEvent::Type::NoteOn, e.channel, e.key, e.velocity, e.noteId, at);
                break;
            case Vst3InputEvent::Type::PolyPressure:
                ok = pressureEvent(e.channel, e.key, e.velocity, e.noteId, at);
                break;
            case Vst3InputEvent::Type::Controller: ok = controllerToParam(e.channel, e.controller, e.value, at); break;
            case Vst3InputEvent::Type::ParamValue:
                if (const int32_t slot = s.slotOf(e.paramId); slot >= 0 && std::isfinite(e.value))
                    ok = s.inChanges->add(uint32_t(slot), e.paramId, at, std::clamp(e.value, 0.0, 1.0));
                break;
            case Vst3InputEvent::Type::Midi: {
                const uint8_t status = e.midi[0];
                const int32 channel = status & 0x0F;
                const uint8_t a = e.midi[1] & 0x7F, b = e.midi[2] & 0x7F;
                switch (status & 0xF0) {
                    case 0x80:
                    case 0x90: ok = noteEvent((status & 0xF0) == 0x90 && b > 0, channel, a, b / 127.0, -1, at); break;
                    case 0xA0: ok = pressureEvent(channel, a, b / 127.0, -1, at); break;
                    case 0xB0: ok = controllerToParam(channel, a, b / 127.0, at); break;
                    case 0xD0: ok = controllerToParam(channel, Vst::kAfterTouch, a / 127.0, at); break;
                    case 0xE0:
                        ok = controllerToParam(channel, Vst::kPitchBend, double(a | (uint32_t(b) << 7)) / 16383.0, at);
                        break;
                    default: break;  // program change, system messages: no VST3 equivalent here
                }
                break;
            }
        }
        if (ok) {
            ++s.delivered;
            lastFrame = frame;
            if (accepted) accepted[k] = 1;
        } else {
            s.droppedEvents.fetch_add(1, std::memory_order_relaxed);
        }
    }

    // Audio: the caller's stereo into input bus 0 (a mono bus takes their mean), every other channel silent. The
    // pointer arrays are rebuilt each block, so a plug-in that wrote over them cannot redirect the next one.
    const size_t stride = s.maxFrames;
    auto bind = [frames, stride](const std::vector<Vst3BusInfo>& buses, std::vector<float>& store,
                                 std::vector<float*>& channels, std::vector<Vst::AudioBusBuffers>& buffers) {
        size_t at = 0;
        for (size_t k = 0; k < buses.size(); ++k) {
            buffers[k].numChannels = static_cast<int32>(buses[k].channels);
            buffers[k].silenceFlags = 0;
            buffers[k].channelBuffers32 = buses[k].channels ? channels.data() + at : nullptr;
            for (uint32_t c = 0; c < buses[k].channels; ++c, ++at) {
                channels[at] = store.data() + at * stride;
                std::memset(channels[at], 0, sizeof(float) * frames);
            }
        }
    };
    bind(s.inputs, s.inStore, s.inChannels, s.inBuses);
    bind(s.outputs, s.outStore, s.outChannels, s.outBuses);
    if (in && in[0] && in[1] && !s.inputs.empty() && s.inputs[0].channels) {
        float* l = s.inStore.data();
        if (s.inputs[0].channels == 1) {
            for (uint32_t i = 0; i < frames; ++i) l[i] = 0.5f * (in[0][i] + in[1][i]);
        } else {
            std::memcpy(l, in[0], sizeof(float) * frames);
            std::memcpy(l + stride, in[1], sizeof(float) * frames);
        }
    }

    Vst::ProcessContext& c = s.context;
    c = Vst::ProcessContext{};
    c.sampleRate = s.sampleRate;
    c.projectTimeSamples = s.projectSamples;
    c.continousTimeSamples = s.projectSamples;
    c.state = Vst::ProcessContext::kContTimeValid;
    if (transport) {
        const double beat = std::isfinite(transport->beat) ? std::clamp(transport->beat, -1.0e9, 1.0e9) : 0.0;
        const uint16_t perBar = transport->beatsPerBar ? transport->beatsPerBar : 4;
        c.tempo = std::isfinite(transport->tempo) && transport->tempo > 0.0 ? transport->tempo : 120.0;
        c.projectTimeMusic = beat;
        c.barPositionMusic = std::floor(beat / perBar) * perBar;
        c.timeSigNumerator = perBar;
        c.timeSigDenominator = 4;
        c.state |= Vst::ProcessContext::kTempoValid | Vst::ProcessContext::kTimeSigValid |
                   Vst::ProcessContext::kProjectTimeMusicValid | Vst::ProcessContext::kBarPositionValid |
                   (transport->playing ? uint32(Vst::ProcessContext::kPlaying) : 0u);
    }

    Vst::ProcessData data;
    data.processMode = Vst::kRealtime;
    data.symbolicSampleSize = Vst::kSample32;
    data.numSamples = static_cast<int32>(frames);
    data.numInputs = static_cast<int32>(s.inBuses.size());
    data.numOutputs = static_cast<int32>(s.outBuses.size());
    data.inputs = s.inBuses.empty() ? nullptr : s.inBuses.data();
    data.outputs = s.outBuses.empty() ? nullptr : s.outBuses.data();
    data.inputParameterChanges = s.inChanges;
    data.outputParameterChanges = s.outChanges;
    data.inputEvents = s.eventInputs ? s.inEvents : nullptr;
    data.outputEvents = s.outEvents;
    data.processContext = &c;
    tresult status = kResultFalse;
    s.lastFrames = frames;
    try {
        const FpControlGuard keep;  // the caller's rounding and flush-to-zero, whatever the plug-in does to them
        status = s.processor->process(data);
    } catch (...) {
        // The plug-in's code threw: whatever it left half done is not trusted again until activate().
        s.faulted.store(true, std::memory_order_release);
        s.outEvents->clear();
        silence();
        return false;
    }
    s.projectSamples += frames;
    s.outCount = s.outEvents->count();
    if (const uint64_t refused = s.outEvents->takeRefused())
        s.droppedEvents.fetch_add(refused, std::memory_order_relaxed);
    // The values it reported (the last point of each output parameter queue), for the controller and meters at idle().
    if (status == kResultOk) {
        const uint32_t reported = s.outChanges->used();
        for (uint32_t k = 0; k < reported; ++k) {
            Vst::IParamValueQueue* q = s.outChanges->getParameterData(static_cast<int32>(k));
            const int32 points = q ? q->getPointCount() : 0;
            int32 offset = 0;
            Vst::ParamValue value = 0.0;
            if (points <= 0 || q->getPoint(points - 1, offset, value) != kResultOk || !std::isfinite(value)) continue;
            const int32_t slot = s.slotOf(q->getParameterId());
            if (slot < 0) continue;
            if (!s.outValues.push({static_cast<uint32_t>(slot), std::clamp(value, 0.0, 1.0)}))
                s.droppedOutputValues.fetch_add(1, std::memory_order_relaxed);
        }
    }
    if (status != kResultOk || s.outputs.empty() || s.outputs[0].channels == 0) {
        silence();
        return status == kResultOk;  // a plug-in with no audio output processed fine (silence)
    }
    // Output bus 0 from the host's own store (not the plug-in's pointers) to the caller's stereo (a mono bus to
    // both sides); NaN and Inf become 0.
    const float* l = s.outStore.data();
    const float* r = s.outputs[0].channels > 1 ? l + stride : l;
    for (uint32_t i = 0; i < frames; ++i) {
        out[0][i] = std::isfinite(l[i]) ? l[i] : 0.0f;
        out[1][i] = std::isfinite(r[i]) ? r[i] : 0.0f;
    }
    return true;
}

}  // namespace caw::hosting

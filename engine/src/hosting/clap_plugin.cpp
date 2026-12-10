// Host-side CLAP adapter: loading a .clap, its minimal clap_host and one instance's lifecycle, parameters, state and process.
#include "clap_plugin.h"

#include "dlopen_held.h"
#include "fp_environment.h"

#include <clap/clap.h>

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstring>
#include <filesystem>
#include <limits>
#include <mutex>
#include <thread>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#endif

// The CLAP facts this file relies on are those of the pinned headers (free-audio/clap 1.2.9, cmake/CAWClap.cmake):
// clap/entry.h (init before anything else, deinit only after an init that returned true), clap/version.h
// (clap_version_is_compatible: major >= 1), clap/factory/plugin-factory.h, clap/plugin.h (the threads and states
// of each call), clap/host.h, clap/process.h, clap/events.h, clap/stream.h and the extensions in clap/ext/.

namespace caw::hosting {

namespace {

ClapResult fail(ClapError error, std::string message) {
    return {false, error, std::move(message)};
}

// A string the plug-in owns, copied with a bound: null reads as empty; longer than `limit` fails.
bool copyText(const char* value, size_t limit, std::string& out) {
    if (!value) {
        out.clear();
        return true;
    }
    const size_t length = strnlen(value, limit + 1);
    if (length > limit) return false;
    out.assign(value, length);
    return true;
}

// A fixed char array of a CLAP struct: read up to its size, whether or not the plug-in terminated it.
template <size_t N>
std::string arrayText(const char (&value)[N]) {
    return std::string(value, strnlen(value, N));
}

union AnyEvent {
    clap_event_header_t header;
    clap_event_note_t note;
    clap_event_note_expression_t expression;
    clap_event_param_value_t value;
    clap_event_param_mod_t mod;
    clap_event_param_gesture_t gesture;
    clap_event_transport_t transport;
    clap_event_midi_t midi;
    clap_event_midi2_t midi2;
};

// The request bits recorded from the plug-in's host calls.
enum : uint32_t {
    kRequestRestart = 1u << 0,
    kRequestProcess = 1u << 1,
    kRequestCallback = 1u << 2,
    kRequestFlush = 1u << 3,
    kRequestDirty = 1u << 4,
    kRequestLatency = 1u << 5,
    kRequestParamInfo = 1u << 6,
};

}  // namespace

bool ClapPluginInfo::hasFeature(std::string_view feature) const noexcept {
    return std::find(features.begin(), features.end(), feature) != features.end();
}

const char* clapErrorName(ClapError error) noexcept {
    switch (error) {
        case ClapError::None: return "none";
        case ClapError::InvalidArgument: return "invalid argument";
        case ClapError::LoadFailed: return "load failed";
        case ClapError::MissingEntry: return "missing clap_entry";
        case ClapError::IncompatibleVersion: return "incompatible CLAP version";
        case ClapError::InitFailed: return "entry init failed";
        case ClapError::MissingFactory: return "missing plug-in factory";
        case ClapError::UnknownId: return "unknown plug-in id";
        case ClapError::CreateFailed: return "create failed";
        case ClapError::PluginInitFailed: return "plug-in init failed";
        case ClapError::UnsupportedPorts: return "unsupported audio ports";
        case ClapError::ActivateFailed: return "activate failed";
        case ClapError::WrongState: return "wrong state";
        case ClapError::StateFailed: return "state failed";
        case ClapError::StateTooLarge: return "state too large";
        case ClapError::UnknownParameter: return "unknown parameter";
        case ClapError::QueueFull: return "parameter queue full";
    }
    return "unknown";
}

// ---- The bundle

std::shared_ptr<ClapBundle> ClapBundle::open(const std::string& path, ClapResult& result, const std::string& loadFrom,
                                              int loadFd) {
    result = {};
    if (path.empty()) {
        result = fail(ClapError::InvalidArgument, "no path");
        return nullptr;
    }
    std::error_code ec;
    const std::filesystem::path native(std::u8string(reinterpret_cast<const char8_t*>(path.data()), path.size()));
    if (!std::filesystem::is_regular_file(native, ec)) {
        result = fail(ClapError::LoadFailed, "not a file: " + path);
        return nullptr;
    }
    // Always an absolute path: given a bare name, the system loader would search its library path (LD_LIBRARY_PATH,
    // the system folders, PATH) instead of opening the file checked here.
    const std::filesystem::path absolute = std::filesystem::absolute(native, ec);
    if (ec || !absolute.is_absolute()) {
        result = fail(ClapError::LoadFailed, "no absolute path for " + path);
        return nullptr;
    }
    std::shared_ptr<ClapBundle> bundle(new ClapBundle());
    bundle->mainThread_ = std::this_thread::get_id();
    const std::u8string absoluteText = absolute.u8string();
    bundle->path_.assign(reinterpret_cast<const char*>(absoluteText.data()), absoluteText.size());
#if defined(_WIN32)
    // The plug-in's own dependencies come from its folder and the system folders, never the current folder or PATH.
    const std::filesystem::path loadPath =
        loadFrom.empty() ? absolute
                         : std::filesystem::path(std::u8string(reinterpret_cast<const char8_t*>(loadFrom.data()), loadFrom.size()));
    // With `loadFrom` (the plug-in loader) the bundle's own libraries are loaded already, from what was scanned:
    // the plug-in's folder is not searched, so a DLL added there after the scan is never picked up.
    HMODULE module = LoadLibraryExW(loadPath.c_str(), nullptr,
                                    loadFrom.empty() ? (LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)
                                                     : LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (!module) {
        result = fail(ClapError::LoadFailed, "LoadLibrary failed with Windows error " + std::to_string(GetLastError()));
        return nullptr;
    }
    bundle->handle_ = module;
    const auto* entry = reinterpret_cast<const clap_plugin_entry_t*>(GetProcAddress(module, "clap_entry"));
#else
    dlerror();
    void* handle = dlopenHeld(loadFrom.empty() ? bundle->path_.c_str() : loadFrom.c_str(), loadFrom.empty() ? -1 : loadFd,
                              RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char* detail = dlerror();
        result = fail(ClapError::LoadFailed, std::string("dlopen failed: ") + (detail ? detail : "unknown error"));
        return nullptr;
    }
    bundle->handle_ = handle;
    const auto* entry = static_cast<const clap_plugin_entry_t*>(dlsym(handle, "clap_entry"));
#endif
    if (!entry) {
        result = fail(ClapError::MissingEntry, "the file exports no clap_entry");
        return nullptr;
    }
    if (!clap_version_is_compatible(entry->clap_version)) {
        result = fail(ClapError::IncompatibleVersion,
                      "clap_entry has CLAP version " + std::to_string(entry->clap_version.major) + "." +
                          std::to_string(entry->clap_version.minor) + "." + std::to_string(entry->clap_version.revision));
        return nullptr;
    }
    if (!entry->init || !entry->deinit || !entry->get_factory) {
        result = fail(ClapError::MissingEntry, "clap_entry lacks init, deinit or get_factory");
        return nullptr;
    }
    bundle->entry_ = entry;
    if (!entry->init(bundle->path_.c_str())) {
        result = fail(ClapError::InitFailed, "clap_entry.init returned false");
        return nullptr;
    }
    bundle->initialised_ = true;
    const auto* factory = static_cast<const clap_plugin_factory_t*>(entry->get_factory(CLAP_PLUGIN_FACTORY_ID));
    if (!factory || !factory->get_plugin_count || !factory->get_plugin_descriptor || !factory->create_plugin) {
        result = fail(ClapError::MissingFactory, "no complete clap.plugin-factory");
        return nullptr;
    }
    bundle->factory_ = factory;

    const uint32_t count = std::min(factory->get_plugin_count(factory), kMaxClapPlugins);
    for (uint32_t i = 0; i < count; ++i) {
        const clap_plugin_descriptor_t* d = factory->get_plugin_descriptor(factory, i);
        const std::string where = "descriptor " + std::to_string(i);
        if (!d) {
            bundle->skipped_.push_back(where + ": null");
            continue;
        }
        if (!clap_version_is_compatible(d->clap_version)) {
            bundle->skipped_.push_back(where + ": incompatible CLAP version");
            continue;
        }
        ClapPluginInfo info;
        if (!copyText(d->id, kMaxClapText, info.id) || info.id.empty()) {
            bundle->skipped_.push_back(where + ": missing or over-long id");
            continue;
        }
        if (bundle->find(info.id)) {
            bundle->skipped_.push_back(where + ": duplicate id " + info.id);
            continue;
        }
        if (!copyText(d->name, kMaxClapText, info.name) || !copyText(d->vendor, kMaxClapText, info.vendor) ||
            !copyText(d->url, kMaxClapText, info.url) || !copyText(d->version, kMaxClapText, info.version) ||
            !copyText(d->description, kMaxClapText, info.description)) {
            bundle->skipped_.push_back(where + " (" + info.id + "): over-long text");
            continue;
        }
        if (info.name.empty()) info.name = info.id;
        for (uint32_t f = 0; d->features && f < kMaxClapFeatures && d->features[f]; ++f) {
            std::string feature;
            if (copyText(d->features[f], kMaxClapText, feature) && !feature.empty()) info.features.push_back(feature);
        }
        bundle->plugins_.push_back(std::move(info));
    }
    return bundle;
}

ClapBundle::~ClapBundle() {
    // Closed on its main thread (deinit and the unload run the plug-in's code; never on the audio thread).
    assert(onMainThread());
    if (initialised_) static_cast<const clap_plugin_entry_t*>(entry_)->deinit();
#if defined(_WIN32)
    if (handle_) FreeLibrary(static_cast<HMODULE>(handle_));
#else
    if (handle_) dlclose(handle_);
#endif
}

bool ClapBundle::onMainThread() const noexcept {
    return std::this_thread::get_id() == mainThread_.load(std::memory_order_acquire);
}
void ClapBundle::bindMainThread() noexcept { mainThread_.store(std::this_thread::get_id(), std::memory_order_release); }

const ClapPluginInfo* ClapBundle::find(std::string_view id) const noexcept {
    for (const ClapPluginInfo& p : plugins_)
        if (p.id == id) return &p;
    return nullptr;
}

// ---- The instance

struct ClapPlugin::Impl {
    std::shared_ptr<ClapBundle> bundle;
    ClapPluginInfo info;
    clap_host_t host{};
    const clap_plugin_t* plugin = nullptr;
    const clap_plugin_params_t* params = nullptr;
    const clap_plugin_state_t* state = nullptr;
    const clap_plugin_latency_t* latencyExt = nullptr;
    const clap_plugin_audio_ports_t* audioPorts = nullptr;
    const clap_plugin_note_ports_t* notePorts = nullptr;
    std::vector<ClapPortInfo> inputs, outputs;
    uint32_t noteDialects = 0;  // note input port 0's supported dialects; 0 = no note input

    std::vector<ClapParamInfo> paramInfo;
    std::vector<std::pair<uint32_t, uint32_t>> paramIndex;  // (id, index in paramInfo), sorted by id

    std::atomic<std::thread::id> mainThread{};  // bindMainThread may move it; the plug-in may ask from any thread
    std::atomic<std::thread::id> audioThread{};
    std::atomic<bool> inAudioCall{false};

    std::atomic<bool> active{false};  // written on the main thread, read by setParameter from any thread
    bool processing = false;  // audio thread while active; main thread otherwise
    uint32_t maxFrames = 0;
    uint32_t latency = 0;
    int64_t steadyTime = 0;

    // Audio buffers: one scratch store per direction, every port's channels in it.
    std::vector<float> inStore, outStore;
    std::vector<float*> inChannels, outChannels;
    std::vector<clap_audio_buffer_t> inBuffers, outBuffers;

    // Event lists (preallocated at activate).
    std::vector<AnyEvent> events;
    uint32_t eventCount = 0;
    uint32_t delivered = 0;  // the caller's events placed in the last block's list (0 when it failed before)
    clap_input_events_t inList{};
    std::vector<AnyEvent> outEvents;
    uint32_t outCount = 0;
    clap_output_events_t outList{};
    clap_event_transport_t transport{};

    // setParameter's single-producer, single-consumer queue (preallocated at create).
    struct Change {
        uint32_t id;
        double value;
    };
    std::vector<Change> queue;
    std::atomic<uint32_t> queueHead{0}, queueTail{0};

    std::atomic<uint32_t> pending{0}, report{0};  // request bits: for idle(), and for takeRequests()
    std::atomic<uint32_t> paramsRescan{0}, portsRescan{0};
    std::atomic<uint64_t> droppedEvents{0}, droppedLogs{0};

    std::mutex logMutex;
    LogSink logSink;

    // Parameter info held fixed while a ClapProcessor keeps views of it: a rescan is only recorded.
    bool infoLocked = false;
    std::atomic<bool> rescanNeeded{false};

    bool onMain() const noexcept { return std::this_thread::get_id() == mainThread.load(std::memory_order_acquire); }
    bool onAudio() const noexcept { return std::this_thread::get_id() == audioThread.load(std::memory_order_acquire); }
    void request(uint32_t bits) noexcept {
        pending.fetch_or(bits, std::memory_order_acq_rel);
        report.fetch_or(bits, std::memory_order_acq_rel);
    }

    const ClapParamInfo* findParam(uint32_t id) const noexcept {
        auto it = std::lower_bound(paramIndex.begin(), paramIndex.end(), std::make_pair(id, 0u));
        return it != paramIndex.end() && it->first == id ? &paramInfo[it->second] : nullptr;
    }
    void readParameters();
    void readPorts(bool input, std::vector<ClapPortInfo>& out, std::string& error);
    void readLatency() noexcept {
        latency = active && latencyExt ? latencyExt->get(plugin) : 0;
    }
    bool stopProcessing() noexcept;
    void drainQueue() noexcept;
    void destroy() noexcept;
};

namespace {

ClapPlugin::Impl* implOf(const clap_host_t* host) noexcept {
    return host ? static_cast<ClapPlugin::Impl*>(host->host_data) : nullptr;
}

// ---- The host's extensions (clap/ext/*.h). Every one is [thread-safe] or [main-thread] in the headers; they only
// record, so none blocks, and none allocates except the log sink off the audio thread.

void CLAP_ABI hostLog(const clap_host_t* host, clap_log_severity severity, const char* message) {
    ClapPlugin::Impl* s = implOf(host);
    if (!s) return;
    // Never on the audio thread: logging there could allocate or block, so the message is counted and dropped.
    if (s->inAudioCall.load(std::memory_order_acquire) && s->onAudio()) {
        s->droppedLogs.fetch_add(1, std::memory_order_relaxed);
        return;
    }
    // Nothing may throw back into the plug-in's C frames: a failure (no memory, a throwing sink) drops the message.
    try {
        std::string text;
        if (message) text.assign(message, strnlen(message, kMaxClapText));
        std::lock_guard<std::mutex> lock(s->logMutex);
        if (s->logSink) s->logSink(severity, text);
        else s->droppedLogs.fetch_add(1, std::memory_order_relaxed);
    } catch (...) {
        s->droppedLogs.fetch_add(1, std::memory_order_relaxed);
    }
}
const clap_host_log_t kHostLog = {hostLog};

bool CLAP_ABI hostIsMainThread(const clap_host_t* host) {
    const ClapPlugin::Impl* s = implOf(host);
    return s && s->onMain();
}
bool CLAP_ABI hostIsAudioThread(const clap_host_t* host) {
    const ClapPlugin::Impl* s = implOf(host);
    return s && s->onAudio();
}
const clap_host_thread_check_t kHostThreadCheck = {hostIsMainThread, hostIsAudioThread};

void CLAP_ABI hostParamsRescan(const clap_host_t* host, clap_param_rescan_flags flags) {
    if (ClapPlugin::Impl* s = implOf(host)) {
        s->paramsRescan.fetch_or(flags, std::memory_order_acq_rel);
        if (flags & (CLAP_PARAM_RESCAN_INFO | CLAP_PARAM_RESCAN_ALL)) s->request(kRequestParamInfo);
    }
}
void CLAP_ABI hostParamsClear(const clap_host_t*, clap_id, clap_param_clear_flags) {}  // no automation or modulation is kept here
void CLAP_ABI hostParamsRequestFlush(const clap_host_t* host) {
    if (ClapPlugin::Impl* s = implOf(host)) s->request(kRequestFlush);
}
const clap_host_params_t kHostParams = {hostParamsRescan, hostParamsClear, hostParamsRequestFlush};

void CLAP_ABI hostStateMarkDirty(const clap_host_t* host) {
    if (ClapPlugin::Impl* s = implOf(host)) s->request(kRequestDirty);
}
const clap_host_state_t kHostState = {hostStateMarkDirty};

void CLAP_ABI hostLatencyChanged(const clap_host_t* host) {
    if (ClapPlugin::Impl* s = implOf(host)) s->request(kRequestLatency);
}
const clap_host_latency_t kHostLatency = {hostLatencyChanged};

// The host lets the plug-in change none of its audio ports (it reads them once, at create).
bool CLAP_ABI hostPortsFlagSupported(const clap_host_t*, uint32_t) { return false; }
void CLAP_ABI hostPortsRescan(const clap_host_t* host, uint32_t flags) {
    if (ClapPlugin::Impl* s = implOf(host)) s->portsRescan.fetch_or(flags, std::memory_order_acq_rel);
}
const clap_host_audio_ports_t kHostAudioPorts = {hostPortsFlagSupported, hostPortsRescan};

const void* CLAP_ABI hostGetExtension(const clap_host_t* host, const char* id) {
    if (!implOf(host) || !id) return nullptr;
    const std::string_view name(id, strnlen(id, 256));
    if (name == CLAP_EXT_LOG) return &kHostLog;
    if (name == CLAP_EXT_THREAD_CHECK) return &kHostThreadCheck;
    if (name == CLAP_EXT_PARAMS) return &kHostParams;
    if (name == CLAP_EXT_STATE) return &kHostState;
    if (name == CLAP_EXT_LATENCY) return &kHostLatency;
    if (name == CLAP_EXT_AUDIO_PORTS) return &kHostAudioPorts;
    return nullptr;
}
void CLAP_ABI hostRequestRestart(const clap_host_t* host) {
    if (ClapPlugin::Impl* s = implOf(host)) s->request(kRequestRestart);
}
void CLAP_ABI hostRequestProcess(const clap_host_t* host) {
    if (ClapPlugin::Impl* s = implOf(host)) s->request(kRequestProcess);
}
void CLAP_ABI hostRequestCallback(const clap_host_t* host) {
    if (ClapPlugin::Impl* s = implOf(host)) s->request(kRequestCallback);
}

// ---- Event lists handed to the plug-in

uint32_t CLAP_ABI inSize(const clap_input_events_t* list) {
    return list && list->ctx ? static_cast<const ClapPlugin::Impl*>(list->ctx)->eventCount : 0;
}
const clap_event_header_t* CLAP_ABI inGet(const clap_input_events_t* list, uint32_t index) {
    if (!list || !list->ctx) return nullptr;
    const auto* s = static_cast<const ClapPlugin::Impl*>(list->ctx);
    return index < s->eventCount ? &s->events[index].header : nullptr;
}
// An empty list (flush with nothing to say, and the output side of a flush whose events are ignored).
uint32_t CLAP_ABI emptySize(const clap_input_events_t*) { return 0; }
const clap_event_header_t* CLAP_ABI emptyGet(const clap_input_events_t*, uint32_t) { return nullptr; }
bool CLAP_ABI discardPush(const clap_output_events_t*, const clap_event_header_t*) { return true; }

bool CLAP_ABI outPush(const clap_output_events_t* list, const clap_event_header_t* event) {
    if (!list || !list->ctx) return false;
    auto* s = static_cast<ClapPlugin::Impl*>(list->ctx);
    if (!event || event->size < sizeof(clap_event_header_t) || event->size > sizeof(AnyEvent) ||
        s->outCount >= s->outEvents.size()) {
        s->droppedEvents.fetch_add(1, std::memory_order_relaxed);
        return false;
    }
    std::memcpy(&s->outEvents[s->outCount++], event, event->size);
    return true;
}

// One event for a flush outside process (main thread, inactive).
struct SingleEvent {
    AnyEvent event{};
    clap_input_events_t api{this, size, get};
    static uint32_t CLAP_ABI size(const clap_input_events_t*) { return 1; }
    static const clap_event_header_t* CLAP_ABI get(const clap_input_events_t* list, uint32_t index) {
        return index == 0 && list ? &static_cast<SingleEvent*>(list->ctx)->event.header : nullptr;
    }
};

void paramEvent(AnyEvent& e, uint32_t frame, const ClapParamInfo& p, double value) noexcept {
    e = AnyEvent{};
    e.value.header = {sizeof(clap_event_param_value_t), frame, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_PARAM_VALUE, 0};
    e.value.param_id = p.id;
    e.value.cookie = p.cookie;
    e.value.note_id = -1;
    e.value.port_index = e.value.channel = e.value.key = -1;
    e.value.value = value;
}

double clampTo(const ClapParamInfo& p, double value) noexcept {
    return value < p.minimum ? p.minimum : (value > p.maximum ? p.maximum : value);
}

// State streams (clap/stream.h): a write returns the bytes taken or -1; a read the bytes given, 0 at the end, -1
// on error. The sink refuses past kMaxClapStateBytes; the source never reads past its bytes.
struct StateSink {
    std::vector<uint8_t>* bytes;
    bool tooLarge = false;
};
int64_t CLAP_ABI stateWrite(const clap_ostream_t* stream, const void* buffer, uint64_t size) {
    if (!stream || !stream->ctx) return -1;
    auto* k = static_cast<StateSink*>(stream->ctx);
    if (size == 0) return 0;
    if (!buffer) return -1;
    if (size > kMaxClapStateBytes - k->bytes->size()) {
        k->tooLarge = true;
        return -1;
    }
    const auto* b = static_cast<const uint8_t*>(buffer);
    try {  // never throw into the plug-in's C frames
        k->bytes->insert(k->bytes->end(), b, b + size);
    } catch (...) {
        return -1;
    }
    return static_cast<int64_t>(size);
}
struct StateSource {
    const uint8_t* data;
    size_t size, at;
};
int64_t CLAP_ABI stateRead(const clap_istream_t* stream, void* buffer, uint64_t want) {
    if (!stream || !stream->ctx) return -1;
    auto* k = static_cast<StateSource*>(stream->ctx);
    const uint64_t left = k->size - k->at;
    const uint64_t n = want < left ? want : left;
    if (n == 0) return 0;
    if (!buffer) return -1;
    std::memcpy(buffer, k->data + k->at, static_cast<size_t>(n));
    k->at += static_cast<size_t>(n);
    return static_cast<int64_t>(n);
}

}  // namespace

void ClapPlugin::Impl::readParameters() {
    paramInfo.clear();
    paramIndex.clear();
    if (!params) return;
    const uint32_t count = std::min(params->count(plugin), kMaxClapParameters);
    for (uint32_t i = 0; i < count; ++i) {
        clap_param_info_t c{};
        if (!params->get_info(plugin, i, &c)) continue;
        // clap/ext/params.h: min and max finite, the default inside them. Anything else is left out.
        if (!std::isfinite(c.min_value) || !std::isfinite(c.max_value) || !std::isfinite(c.default_value) ||
            c.min_value > c.max_value || c.id == CLAP_INVALID_ID || findParam(c.id))
            continue;
        ClapParamInfo p;
        p.id = c.id;
        p.flags = c.flags;
        p.cookie = c.cookie;
        p.name = arrayText(c.name);
        p.module = arrayText(c.module);
        p.minimum = c.min_value;
        p.maximum = c.max_value;
        p.defaultValue = clampTo(p, c.default_value);
        paramInfo.push_back(std::move(p));
        const auto entry = std::make_pair(c.id, static_cast<uint32_t>(paramInfo.size() - 1));
        paramIndex.insert(std::lower_bound(paramIndex.begin(), paramIndex.end(), entry), entry);
    }
}

void ClapPlugin::Impl::readPorts(bool input, std::vector<ClapPortInfo>& out, std::string& error) {
    out.clear();
    if (!audioPorts) return;  // no audio-ports extension: no audio ports
    const uint32_t count = audioPorts->count(plugin, input);
    if (count > kMaxClapAudioPorts) {
        error = std::to_string(count) + (input ? " audio inputs" : " audio outputs") + " (at most " +
                std::to_string(kMaxClapAudioPorts) + ")";
        return;
    }
    for (uint32_t i = 0; i < count; ++i) {
        clap_audio_port_info_t c{};
        if (!audioPorts->get(plugin, i, input, &c)) {
            error = std::string("audio ") + (input ? "input " : "output ") + std::to_string(i) + " has no info";
            return;
        }
        if (c.channel_count > kMaxClapPortChannels) {
            error = std::string("audio ") + (input ? "input " : "output ") + std::to_string(i) + " has " +
                    std::to_string(c.channel_count) + " channels (at most " + std::to_string(kMaxClapPortChannels) + ")";
            return;
        }
        out.push_back({c.id, c.channel_count, c.flags, arrayText(c.name)});
    }
}

bool ClapPlugin::Impl::stopProcessing() noexcept {
    if (!processing) return false;
    // The audio thread no longer runs this instance (deactivate's contract), so the calling thread is the one audio
    // thread for this call (clap/ext/thread-check.h lets a host mark any thread, the main one included).
    audioThread.store(std::this_thread::get_id(), std::memory_order_release);
    plugin->stop_processing(plugin);
    audioThread.store(std::thread::id{}, std::memory_order_release);  // no thread is the audio thread now
    processing = false;
    return true;
}

// The changes setParameter queued that no block took: flushed now (main thread, inactive), in order, so a value set
// after them is not overridden at the next activate.
void ClapPlugin::Impl::drainQueue() noexcept {
    const clap_output_events_t out{nullptr, discardPush};
    uint32_t head = queueHead.load(std::memory_order_relaxed);
    while (head != queueTail.load(std::memory_order_acquire)) {
        const Change change = queue[head];
        head = (head + 1) % static_cast<uint32_t>(queue.size());
        queueHead.store(head, std::memory_order_release);
        if (const ClapParamInfo* p = findParam(change.id); p && params) {
            SingleEvent one;
            paramEvent(one.event, 0, *p, change.value);
            params->flush(plugin, &one.api, &out);
        }
    }
}

void ClapPlugin::Impl::destroy() noexcept {
    if (!plugin) return;
    stopProcessing();
    if (active) plugin->deactivate(plugin);
    active = false;
    plugin->destroy(plugin);
    plugin = nullptr;
}

ClapPlugin::ClapPlugin(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}

ClapPlugin::~ClapPlugin() {
    // Destroyed on its main thread (clap_plugin.destroy is [main-thread]); the bundle may close here too.
    assert(!impl_ || impl_->onMain());
    if (impl_) impl_->destroy();
}

void ClapPlugin::bindMainThread() noexcept {
    impl_->mainThread.store(std::this_thread::get_id(), std::memory_order_release);
    if (impl_->bundle) impl_->bundle->bindMainThread();
}

std::unique_ptr<ClapPlugin> ClapPlugin::create(std::shared_ptr<ClapBundle> bundle, std::string_view id,
                                               ClapResult& result) {
    result = {};
    if (!bundle || !bundle->factory_) {
        result = fail(ClapError::InvalidArgument, "no open bundle");
        return nullptr;
    }
    if (id.empty()) {
        result = fail(ClapError::InvalidArgument, "no plug-in id");
        return nullptr;
    }
    const ClapPluginInfo* listed = bundle->find(id);
    if (!listed) {
        result = fail(ClapError::UnknownId, "the bundle lists no plug-in " + std::string(id));
        return nullptr;
    }
    auto impl = std::make_unique<Impl>();
    Impl& s = *impl;
    s.bundle = bundle;
    if (!bundle->onMainThread()) {
        result = fail(ClapError::WrongState, "create is a call on the bundle's main thread");
        return nullptr;
    }
    s.info = *listed;
    s.mainThread.store(std::this_thread::get_id(), std::memory_order_release);
    s.host.clap_version = CLAP_VERSION;
    s.host.host_data = &s;
    s.host.name = "C.A.W";
    s.host.vendor = "C.A.W";
    s.host.url = "";
    s.host.version = "1.1.5";
    s.host.get_extension = hostGetExtension;
    s.host.request_restart = hostRequestRestart;
    s.host.request_process = hostRequestProcess;
    s.host.request_callback = hostRequestCallback;
    s.queue.resize(kClapParamQueueCapacity + 1);

    const auto* factory = static_cast<const clap_plugin_factory_t*>(bundle->factory_);
    const clap_plugin_t* p = factory->create_plugin(factory, &s.host, s.info.id.c_str());
    if (!p) {
        result = fail(ClapError::CreateFailed, "create_plugin returned null for " + s.info.id);
        return nullptr;
    }
    if (!p->destroy) {
        // Nothing can free it: refused (its memory is lost; the library stays loaded while the bundle is held).
        result = fail(ClapError::CreateFailed, s.info.id + " has no destroy function");
        return nullptr;
    }
    std::string madeId;
    const bool complete = p->init && p->activate && p->deactivate && p->start_processing && p->stop_processing &&
                          p->reset && p->process && p->get_extension && p->on_main_thread;
    const bool same = p->desc && clap_version_is_compatible(p->desc->clap_version) &&
                      copyText(p->desc->id, kMaxClapText, madeId) && madeId == s.info.id;
    if (!complete || !same) {
        p->destroy(p);
        result = fail(ClapError::CreateFailed, complete ? "create_plugin made another plug-in than " + s.info.id
                                                        : s.info.id + " lacks a required clap_plugin function");
        return nullptr;
    }
    if (!p->init(p)) {
        p->destroy(p);
        result = fail(ClapError::PluginInitFailed, s.info.id + ": clap_plugin.init returned false");
        return nullptr;
    }
    s.plugin = p;

    // Extensions, each only with every function this host calls.
    if (const auto* e = static_cast<const clap_plugin_params_t*>(p->get_extension(p, CLAP_EXT_PARAMS));
        e && e->count && e->get_info && e->get_value && e->flush)
        s.params = e;
    if (const auto* e = static_cast<const clap_plugin_state_t*>(p->get_extension(p, CLAP_EXT_STATE)); e && e->save && e->load)
        s.state = e;
    if (const auto* e = static_cast<const clap_plugin_latency_t*>(p->get_extension(p, CLAP_EXT_LATENCY)); e && e->get)
        s.latencyExt = e;
    if (const auto* e = static_cast<const clap_plugin_audio_ports_t*>(p->get_extension(p, CLAP_EXT_AUDIO_PORTS));
        e && e->count && e->get)
        s.audioPorts = e;
    if (const auto* e = static_cast<const clap_plugin_note_ports_t*>(p->get_extension(p, CLAP_EXT_NOTE_PORTS));
        e && e->count && e->get)
        s.notePorts = e;

    std::string error;
    s.readPorts(true, s.inputs, error);
    if (error.empty()) s.readPorts(false, s.outputs, error);
    if (!error.empty()) {
        s.destroy();
        result = fail(ClapError::UnsupportedPorts, s.info.id + ": " + error);
        return nullptr;
    }
    if (s.notePorts && s.notePorts->count(p, true) > 0) {
        clap_note_port_info_t note{};
        if (s.notePorts->get(p, 0, true, &note)) s.noteDialects = note.supported_dialects;
    }
    s.readParameters();
    return std::unique_ptr<ClapPlugin>(new ClapPlugin(std::move(impl)));
}

const ClapPluginInfo& ClapPlugin::info() const noexcept { return impl_->info; }
const std::vector<ClapPortInfo>& ClapPlugin::audioInputs() const noexcept { return impl_->inputs; }
const std::vector<ClapPortInfo>& ClapPlugin::audioOutputs() const noexcept { return impl_->outputs; }
bool ClapPlugin::acceptsNotes() const noexcept {
    return (impl_->noteDialects & (CLAP_NOTE_DIALECT_CLAP | CLAP_NOTE_DIALECT_MIDI)) != 0;
}
bool ClapPlugin::active() const noexcept { return impl_->active; }
uint32_t ClapPlugin::latency() const noexcept { return impl_->latency; }
const std::vector<ClapParamInfo>& ClapPlugin::parameters() const noexcept { return impl_->paramInfo; }
const ClapParamInfo* ClapPlugin::parameter(uint32_t id) const noexcept { return impl_->findParam(id); }
bool ClapPlugin::isMainThread() const noexcept { return impl_->onMain(); }
bool ClapPlugin::isAudioThread() const noexcept { return impl_->onAudio(); }
uint64_t ClapPlugin::droppedEvents() const noexcept { return impl_->droppedEvents.load(std::memory_order_relaxed); }
uint64_t ClapPlugin::droppedLogMessages() const noexcept { return impl_->droppedLogs.load(std::memory_order_relaxed); }
uint32_t ClapPlugin::outputEventCount() const noexcept { return impl_->outCount; }

void ClapPlugin::setLogSink(LogSink sink) {
    std::lock_guard<std::mutex> lock(impl_->logMutex);
    impl_->logSink = std::move(sink);
}

ClapResult ClapPlugin::activate(double sampleRate, uint32_t minFrames, uint32_t maxFrames) {
    Impl& s = *impl_;
    if (!s.onMain()) return fail(ClapError::WrongState, "activate is a main-thread call");
    if (s.active) return fail(ClapError::WrongState, "already active");
    // clap/plugin.h: frame counts within [1, INT32_MAX]; a finite, positive sample rate.
    constexpr uint32_t kMaxFrames = static_cast<uint32_t>(std::numeric_limits<int32_t>::max());
    if (!(sampleRate > 0.0) || !std::isfinite(sampleRate) || minFrames < 1 || maxFrames < minFrames ||
        maxFrames > kMaxFrames || maxFrames > (1u << 20))
        return fail(ClapError::InvalidArgument, "bad sample rate or frame range");

    // Every buffer and list the audio thread uses, sized here.
    auto layout = [maxFrames](const std::vector<ClapPortInfo>& ports, std::vector<float>& store,
                              std::vector<float*>& channels, std::vector<clap_audio_buffer_t>& buffers) {
        size_t total = 0;
        for (const ClapPortInfo& port : ports) total += port.channels;
        store.assign(total * maxFrames, 0.0f);
        channels.assign(total, nullptr);
        buffers.assign(ports.size(), clap_audio_buffer_t{});
        size_t at = 0;
        for (size_t k = 0; k < ports.size(); ++k) {
            buffers[k].data32 = ports[k].channels ? channels.data() + at : nullptr;
            buffers[k].channel_count = ports[k].channels;
            for (uint32_t c = 0; c < ports[k].channels; ++c, ++at) channels[at] = store.data() + at * maxFrames;
        }
    };
    layout(s.inputs, s.inStore, s.inChannels, s.inBuffers);
    layout(s.outputs, s.outStore, s.outChannels, s.outBuffers);
    // Room for every caller event (kClapEventCapacity) and one value per parameter (the engine's), so the queue
    // never crowds them out (process() drains the queue into what is left).
    s.events.assign(kClapEventCapacity + s.paramInfo.size(), AnyEvent{});
    s.outEvents.assign(kClapOutputEventCapacity, AnyEvent{});
    s.eventCount = s.outCount = 0;
    s.inList = {&s, inSize, inGet};
    s.outList = {&s, outPush};

    if (!s.plugin->activate(s.plugin, sampleRate, minFrames, maxFrames))
        return fail(ClapError::ActivateFailed, s.info.id + ": clap_plugin.activate returned false");
    s.active = true;
    s.processing = false;
    s.maxFrames = maxFrames;
    s.steadyTime = 0;
    s.readLatency();
    return {};
}

void ClapPlugin::deactivate() noexcept {
    Impl& s = *impl_;
    assert(s.onMain());
    if (!s.active || !s.onMain()) return;
    s.stopProcessing();
    s.plugin->deactivate(s.plugin);
    s.active = false;
    s.latency = 0;
    s.drainQueue();
}

bool ClapPlugin::parameterValue(uint32_t id, double& value) const noexcept {
    const Impl& s = *impl_;
    if (!s.onMain() || !s.params || !s.findParam(id)) return false;  // get_value is [main-thread]
    double v = 0.0;
    if (!s.params->get_value(s.plugin, id, &v) || !std::isfinite(v)) return false;
    value = v;
    return true;
}

ClapResult ClapPlugin::setParameter(uint32_t id, double value) noexcept {
    Impl& s = *impl_;
    const ClapParamInfo* p = s.findParam(id);
    if (!s.params || !p) return {false, ClapError::UnknownParameter, {}};
    if (!std::isfinite(value)) return {false, ClapError::InvalidArgument, {}};
    value = clampTo(*p, value);
    if (!s.active && s.onMain()) {
        // clap/ext/params.h: flush is [active ? audio-thread : main-thread]; inactive, it applies at once.
        SingleEvent one;
        paramEvent(one.event, 0, *p, value);
        const clap_output_events_t out{nullptr, discardPush};
        s.params->flush(s.plugin, &one.api, &out);
        return {};
    }
    const uint32_t tail = s.queueTail.load(std::memory_order_relaxed);
    const uint32_t next = (tail + 1) % static_cast<uint32_t>(s.queue.size());
    if (next == s.queueHead.load(std::memory_order_acquire)) return {false, ClapError::QueueFull, {}};
    s.queue[tail] = {id, value};
    s.queueTail.store(next, std::memory_order_release);
    return {};
}

ClapResult ClapPlugin::saveState(std::vector<uint8_t>& out) {
    Impl& s = *impl_;
    out.clear();
    if (!s.onMain()) return fail(ClapError::WrongState, "state is a main-thread call");
    if (!s.state) return fail(ClapError::StateFailed, s.info.id + " has no state extension");
    StateSink sink{&out};
    const clap_ostream_t stream{&sink, stateWrite};
    const bool ok = s.state->save(s.plugin, &stream);
    if (sink.tooLarge) {
        out.clear();
        return fail(ClapError::StateTooLarge, s.info.id + ": state over " + std::to_string(kMaxClapStateBytes) + " bytes");
    }
    if (!ok) {
        out.clear();
        return fail(ClapError::StateFailed, s.info.id + ": clap_plugin_state.save returned false");
    }
    return {};
}

ClapResult ClapPlugin::loadState(const uint8_t* data, size_t size) {
    Impl& s = *impl_;
    if (!s.onMain()) return fail(ClapError::WrongState, "state is a main-thread call");
    if (!s.state) return fail(ClapError::StateFailed, s.info.id + " has no state extension");
    if (size > kMaxClapStateBytes) return fail(ClapError::StateTooLarge, "state over " + std::to_string(kMaxClapStateBytes) + " bytes");
    if (size && !data) return fail(ClapError::InvalidArgument, "no state bytes");
    StateSource source{data, size, 0};
    const clap_istream_t stream{&source, stateRead};
    if (!s.state->load(s.plugin, &stream))
        return fail(ClapError::StateFailed, s.info.id + ": clap_plugin_state.load returned false");
    return {};
}

ClapHostRequests ClapPlugin::takeRequests() noexcept {
    Impl& s = *impl_;
    const uint32_t bits = s.report.exchange(0, std::memory_order_acq_rel);
    ClapHostRequests r;
    r.restart = bits & kRequestRestart;
    r.process = bits & kRequestProcess;
    r.callback = bits & kRequestCallback;
    r.paramsFlush = bits & kRequestFlush;
    r.stateDirty = bits & kRequestDirty;
    r.latencyChanged = bits & kRequestLatency;
    r.paramsRescan = s.paramsRescan.exchange(0, std::memory_order_acq_rel);
    r.audioPortsRescan = s.portsRescan.exchange(0, std::memory_order_acq_rel);
    return r;
}

void ClapPlugin::idle() {
    Impl& s = *impl_;
    if (!s.onMain()) return;
    if (s.pending.fetch_and(~kRequestCallback, std::memory_order_acq_rel) & kRequestCallback) s.plugin->on_main_thread(s.plugin);
    // A flush is the main thread's only while inactive; active, the next process() carries it.
    if (!s.active && s.params && (s.pending.fetch_and(~kRequestFlush, std::memory_order_acq_rel) & kRequestFlush)) {
        const clap_input_events_t none{nullptr, emptySize, emptyGet};
        const clap_output_events_t out{nullptr, discardPush};
        s.params->flush(s.plugin, &none, &out);
    }
    if (s.active && (s.pending.fetch_and(~kRequestLatency, std::memory_order_acq_rel) & kRequestLatency)) s.readLatency();
    // Parameter info is read by the audio thread while active, so it is read again only while inactive.
    // While a ClapProcessor holds the parameter list (lockParameterInfo), a rescan is recorded instead.
    if (!s.active && (s.pending.fetch_and(~kRequestParamInfo, std::memory_order_acq_rel) & kRequestParamInfo)) {
        if (s.infoLocked) s.rescanNeeded.store(true, std::memory_order_release);
        else s.readParameters();
    }
}

bool ClapPlugin::takeRestartRequest() noexcept {
    Impl& s = *impl_;
    if (!s.onMain()) return false;
    return (s.pending.fetch_and(~kRequestRestart, std::memory_order_acq_rel) & kRequestRestart) != 0;
}

ClapResult ClapPlugin::rescanAudioPorts() {
    Impl& s = *impl_;
    if (!s.onMain() || s.active) return fail(ClapError::WrongState, "audio ports are read on the main thread, inactive");
    std::string error;
    s.readPorts(true, s.inputs, error);
    if (error.empty()) s.readPorts(false, s.outputs, error);
    if (!error.empty()) {
        s.inputs.clear();
        s.outputs.clear();
        return fail(ClapError::UnsupportedPorts, s.info.id + ": " + error);
    }
    return {};
}

void ClapPlugin::lockParameterInfo() noexcept { impl_->infoLocked = true; }
bool ClapPlugin::parameterRescanNeeded() const noexcept { return impl_->rescanNeeded.load(std::memory_order_acquire); }
uint32_t ClapPlugin::deliveredEvents() const noexcept { return impl_->delivered; }

bool ClapPlugin::outputEvent(uint32_t index, ClapOutputEvent& out) const noexcept {
    const Impl& s = *impl_;
    if (index >= s.outCount) return false;
    const AnyEvent& e = s.outEvents[index];
    out = ClapOutputEvent{};
    out.frame = e.header.time;
    out.spaceId = e.header.space_id;
    out.type = e.header.type;
    if (e.header.space_id != CLAP_CORE_EVENT_SPACE_ID) return true;
    switch (e.header.type) {
        case CLAP_EVENT_NOTE_ON:
        case CLAP_EVENT_NOTE_OFF:
        case CLAP_EVENT_NOTE_CHOKE:
        case CLAP_EVENT_NOTE_END:
            if (e.header.size >= sizeof(clap_event_note_t)) {
                out.noteId = e.note.note_id;
                out.channel = e.note.channel;
                out.key = e.note.key;
                out.value = e.note.velocity;
            }
            break;
        case CLAP_EVENT_PARAM_VALUE:
            if (e.header.size >= sizeof(clap_event_param_value_t)) {
                out.paramId = e.value.param_id;
                out.value = e.value.value;
            }
            break;
        case CLAP_EVENT_MIDI:
            if (e.header.size >= sizeof(clap_event_midi_t)) std::memcpy(out.midi, e.midi.data, 3);
            break;
        default: break;
    }
    return true;
}

// ---- Audio thread

void ClapPlugin::reset() noexcept {
    Impl& s = *impl_;
    if (!s.active) return;
    s.audioThread.store(std::this_thread::get_id(), std::memory_order_release);
    s.inAudioCall.store(true, std::memory_order_release);
    const FpControlGuard keep;
    s.plugin->reset(s.plugin);
    s.inAudioCall.store(false, std::memory_order_release);
}

bool ClapPlugin::process(const float* const* in, float* const* out, uint32_t frames, const ClapInputEvent* events,
                         uint32_t eventCount, const ClapTransport* transport) noexcept {
    Impl& s = *impl_;
    s.delivered = 0;
    auto silence = [&] {
        if (out && out[0] && out[1])
            for (uint32_t c = 0; c < 2; ++c) std::memset(out[c], 0, sizeof(float) * frames);
    };
    if (!s.active || frames == 0 || frames > s.maxFrames || !out || !out[0] || !out[1]) {
        silence();
        return false;
    }
    s.audioThread.store(std::this_thread::get_id(), std::memory_order_release);
    s.inAudioCall.store(true, std::memory_order_release);
    if (!s.processing) {
        const FpControlGuard keep;
        s.processing = s.plugin->start_processing(s.plugin);
        if (!s.processing) {
            s.inAudioCall.store(false, std::memory_order_release);
            silence();
            return false;
        }
    }

    // Input events: queued parameter changes at frame 0, then the caller's, kept in frame order and inside the
    // block. The caller's events have room first (the list holds kClapEventCapacity of theirs and one per
    // parameter): the queue takes what is left, and a change that does not fit waits for the next block.
    s.eventCount = 0;
    s.delivered = 0;
    const uint32_t capacity = static_cast<uint32_t>(s.events.size());
    const uint32_t callerRoom = std::min(events ? eventCount : 0u, capacity);
    for (uint32_t head = s.queueHead.load(std::memory_order_relaxed);
         head != s.queueTail.load(std::memory_order_acquire) && s.eventCount < capacity - callerRoom;) {
        const Impl::Change change = s.queue[head];
        head = (head + 1) % static_cast<uint32_t>(s.queue.size());
        s.queueHead.store(head, std::memory_order_release);
        if (const ClapParamInfo* p = s.findParam(change.id)) paramEvent(s.events[s.eventCount++], 0, *p, change.value);
    }
    const bool clapNotes = s.noteDialects & CLAP_NOTE_DIALECT_CLAP, midiNotes = s.noteDialects & CLAP_NOTE_DIALECT_MIDI;
    uint32_t lastFrame = 0;
    for (uint32_t k = 0; events && k < eventCount; ++k) {
        if (s.eventCount >= capacity) {
            s.droppedEvents.fetch_add(eventCount - k, std::memory_order_relaxed);
            break;
        }
        const ClapInputEvent& e = events[k];
        uint32_t frame = e.frame < frames ? e.frame : frames - 1;
        if (frame < lastFrame) frame = lastFrame;
        AnyEvent& a = s.events[s.eventCount];
        a = AnyEvent{};
        bool ok = false;
        switch (e.type) {
            case ClapInputEvent::Type::NoteOn:
            case ClapInputEvent::Type::NoteOff: {
                const bool on = e.type == ClapInputEvent::Type::NoteOn;
                const bool tuple = e.channel >= 0 && e.channel <= 15 && e.key >= 0 && e.key <= 127;
                const double velocity = std::isfinite(e.velocity) ? std::clamp(e.velocity, 0.0, 1.0) : 0.0;
                if (clapNotes && (tuple || (!on && e.channel >= -1 && e.channel <= 15 && e.key >= -1 && e.key <= 127))) {
                    a.note.header = {sizeof(clap_event_note_t), frame, CLAP_CORE_EVENT_SPACE_ID,
                                     uint16_t(on ? CLAP_EVENT_NOTE_ON : CLAP_EVENT_NOTE_OFF), 0};
                    a.note.note_id = e.noteId >= 0 ? e.noteId : -1;
                    a.note.port_index = 0;
                    a.note.channel = e.channel;
                    a.note.key = e.key;
                    a.note.velocity = velocity;
                    ok = true;
                } else if (midiNotes && tuple) {
                    a.midi.header = {sizeof(clap_event_midi_t), frame, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_MIDI, 0};
                    a.midi.port_index = 0;
                    a.midi.data[0] = static_cast<uint8_t>((on ? 0x90 : 0x80) | e.channel);
                    a.midi.data[1] = static_cast<uint8_t>(e.key);
                    const int v = static_cast<int>(std::lround(velocity * 127.0));
                    a.midi.data[2] = static_cast<uint8_t>(on ? std::max(v, 1) : v);  // a velocity-0 note on is a note off
                    ok = true;
                }
                break;
            }
            case ClapInputEvent::Type::ParamValue:
                if (const ClapParamInfo* p = s.findParam(e.paramId); p && std::isfinite(e.value)) {
                    paramEvent(a, frame, *p, clampTo(*p, e.value));
                    ok = true;
                }
                break;
            case ClapInputEvent::Type::Midi:
                if (midiNotes) {
                    a.midi.header = {sizeof(clap_event_midi_t), frame, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_MIDI, 0};
                    a.midi.port_index = 0;
                    std::memcpy(a.midi.data, e.midi, 3);
                    ok = true;
                }
                break;
        }
        if (ok) {
            ++s.eventCount;
            ++s.delivered;
            lastFrame = frame;
        } else {
            s.droppedEvents.fetch_add(1, std::memory_order_relaxed);
        }
    }

    // Audio: the caller's stereo into input port 0 (a mono port takes their mean), every other channel silent.
    for (float* channel : s.inChannels) std::memset(channel, 0, sizeof(float) * frames);
    for (float* channel : s.outChannels) std::memset(channel, 0, sizeof(float) * frames);
    if (in && in[0] && in[1] && !s.inputs.empty() && s.inputs[0].channels) {
        float* const* port = s.inBuffers[0].data32;
        if (s.inputs[0].channels == 1) {
            for (uint32_t i = 0; i < frames; ++i) port[0][i] = 0.5f * (in[0][i] + in[1][i]);
        } else {
            std::memcpy(port[0], in[0], sizeof(float) * frames);
            std::memcpy(port[1], in[1], sizeof(float) * frames);
        }
    }
    clap_process_t proc{};
    proc.steady_time = s.steadyTime;
    proc.frames_count = frames;
    if (transport) {
        clap_event_transport_t& t = s.transport;
        t = clap_event_transport_t{};
        t.header = {sizeof(clap_event_transport_t), 0, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_TRANSPORT, 0};
        t.flags = CLAP_TRANSPORT_HAS_TEMPO | CLAP_TRANSPORT_HAS_BEATS_TIMELINE | CLAP_TRANSPORT_HAS_TIME_SIGNATURE |
                  (transport->playing ? uint32_t(CLAP_TRANSPORT_IS_PLAYING) : 0u);
        t.tempo = std::isfinite(transport->tempo) ? transport->tempo : 120.0;
        const double beat = std::isfinite(transport->beat) ? std::clamp(transport->beat, -1.0e9, 1.0e9) : 0.0;
        t.song_pos_beats = static_cast<clap_beattime>(std::llround(beat * double(CLAP_BEATTIME_FACTOR)));
        const uint16_t perBar = transport->beatsPerBar ? transport->beatsPerBar : 4;
        const double bars = std::floor(beat / perBar);
        t.bar_number = static_cast<int32_t>(bars);
        t.bar_start = static_cast<clap_beattime>(std::llround(bars * perBar * double(CLAP_BEATTIME_FACTOR)));
        t.tsig_num = perBar;
        t.tsig_denom = 4;
        proc.transport = &t;
    }
    proc.audio_inputs = s.inBuffers.empty() ? nullptr : s.inBuffers.data();
    proc.audio_inputs_count = static_cast<uint32_t>(s.inBuffers.size());
    proc.audio_outputs = s.outBuffers.empty() ? nullptr : s.outBuffers.data();
    proc.audio_outputs_count = static_cast<uint32_t>(s.outBuffers.size());
    proc.in_events = &s.inList;
    proc.out_events = &s.outList;
    s.outCount = 0;
    for (clap_audio_buffer_t& b : s.outBuffers) b.constant_mask = 0;
    clap_process_status status;
    {
        const FpControlGuard keep;  // the caller's rounding and flush-to-zero, whatever the plug-in does to them
        status = s.plugin->process(s.plugin, &proc);
    }
    s.steadyTime += frames;
    s.inAudioCall.store(false, std::memory_order_release);
    if (status == CLAP_PROCESS_ERROR || s.outputs.empty() || s.outputs[0].channels == 0) {
        silence();
        return status != CLAP_PROCESS_ERROR;  // a plug-in with no audio output processed fine (silence)
    }
    // Output port 0 to the caller's stereo (a mono port to both sides); NaN and Inf become 0.
    float* const* port = s.outBuffers[0].data32;
    const uint32_t right = s.outputs[0].channels > 1 ? 1 : 0;
    for (uint32_t i = 0; i < frames; ++i) {
        const float l = port[0][i], r = port[right][i];
        out[0][i] = std::isfinite(l) ? l : 0.0f;
        out[1][i] = std::isfinite(r) ? r : 0.0f;
    }
    return true;
}

}  // namespace caw::hosting

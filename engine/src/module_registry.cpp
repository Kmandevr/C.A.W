// Native module registry: static factories, components loaded through the C interface (caw_component.h), foreign ones.
#include "module_registry.h"

#include <cctype>
#include <charconv>
#include <cstring>
#include <deque>
#include <mutex>
#include <filesystem>
#include <new>
#include <utility>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif
#ifdef __ANDROID__
#include <android/dlext.h>
#endif

#include "caw_component.h"
#include "component_file.h"
#include "component_profile.h"
#include "json.h"
#include "library_warm.h"
#include "scan/scan_file.h"
#if CAW_ISOLATED_HOST
#include "isolation/isolated_module.h"
#endif

namespace caw {

static std::mutex gLastWarmMutex;
static LibraryWarmStats gLastWarm;

static void rememberLibraryWarm(const LibraryWarmStats& stats) {
    std::lock_guard<std::mutex> lock(gLastWarmMutex);
    gLastWarm = stats;
}

struct NativeLibrary {
#ifdef _WIN32
    HMODULE handle = nullptr;
#else
    void* handle = nullptr;
    int fd = -1;  // the scanned file, kept open while loaded (Linux loads it as /proc/self/fd/N)
#endif

    ~NativeLibrary() {
#ifdef _WIN32
        if (handle) FreeLibrary(handle);
#else
        if (handle) dlclose(handle);
#if defined(__linux__) && !defined(__ANDROID__)
        // glibc may keep a library loaded after dlclose (a C++ library with unique symbols is never unloaded).
        // Its name, /proc/self/fd/N, then stays taken: closing N would let the next component's descriptor get
        // the same number, and dlopen would hand back this library by name. Keep N open while it stays loaded.
        if (handle && fd >= 0) {
            const std::string byDescriptor = "/proc/self/fd/" + std::to_string(fd);
            if (void* still = dlopen(byDescriptor.c_str(), RTLD_NOW | RTLD_NOLOAD)) {
                dlclose(still);
                return;
            }
        }
#endif
        if (fd >= 0) close(fd);
#endif
    }

    // Loads the scanned file through its open handle.
    bool open(const std::string& path, ComponentFile& file, std::string& error) {
#ifdef _WIN32
        // The handle stays open (no writer, renamer or deleter allowed) while the loader maps the file. The
        // component's own dependencies come only from the application folder and System32 (never the current
        // folder or PATH); the scan allows only system ones.
        const std::filesystem::path nativePath = std::filesystem::u8path(path);
        handle = LoadLibraryExW(nativePath.c_str(), nullptr, LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
        if (!handle) {
            error = "LoadLibrary failed with Windows error " + std::to_string(GetLastError());
            return false;
        }
#else
        fd = file.fd;
        file.fd = -1;
        dlerror();
#if defined(__ANDROID__)
        // bionic maps the library from the descriptor (ANDROID_DLEXT_USE_LIBRARY_FD, android/dlext.h, API 21+);
        // the path names it.
        android_dlextinfo info{};
        info.flags = ANDROID_DLEXT_USE_LIBRARY_FD;
        info.library_fd = fd;
        handle = android_dlopen_ext(path.c_str(), RTLD_NOW | RTLD_LOCAL, &info);
#elif defined(__linux__)
        // glibc opens /proc/self/fd/N: the inode the scan read, whatever the path names now. The descriptor stays
        // open while the library is loaded, so the name is never reused for another file meanwhile.
        const std::string byDescriptor = "/proc/self/fd/" + std::to_string(fd);
        handle = dlopen(byDescriptor.c_str(), RTLD_NOW | RTLD_LOCAL);
#else
        (void)file;
        handle = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);  // no descriptor loading here (Mach-O is refused anyway)
#endif
        if (!handle) {
            const char* detail = dlerror();
            error = detail ? detail : "dlopen failed";
            return false;
        }
#endif
        return true;
    }

    template <class Function>
    Function resolve(const char* name) const noexcept {
#ifdef _WIN32
        return handle ? reinterpret_cast<Function>(GetProcAddress(handle, name)) : nullptr;
#else
        return handle ? reinterpret_cast<Function>(dlsym(handle, name)) : nullptr;
#endif
    }
};

// The engine-owned copy of a component's descriptor (the C one is only the wire format: the engine
// works with caw::ModuleDescriptor, backed by these strings and arrays), plus its C table and the
// host struct handed to its instances. Shared by the registration and every instance, so it
// outlives them all; the library is released after it.
struct LoadedComponent {
    std::shared_ptr<NativeLibrary> library;
    const CawComponentV3* table = nullptr;
    CawHost host{};
    std::deque<std::string> strings;  // stable addresses for the string_views below
    std::vector<PortDescriptor> ports;
    std::vector<ParameterDescriptor> parameters;
    std::vector<std::vector<std::string_view>> choices;
    std::vector<UiControlDescriptor> uiControls;
    ModuleDescriptor descriptor;

    // Copies a component string, at most kMaxComponentText bytes (a longer one is refused, so a
    // missing terminator cannot run far). False for an over-long string.
    bool text(const char* value, std::string_view& out) {
        const size_t length = value ? strnlen(value, kMaxComponentText + 1) : 0;
        if (length > kMaxComponentText) return false;
        strings.emplace_back(value ? value : "", length);
        out = strings.back();
        return true;
    }
    static constexpr size_t kMaxComponentText = 4096;
};

namespace {

// Upper bounds checked before a component's arrays are read, so a bad count is refused rather
// than walked past the end of its array.
constexpr uint32_t kMaxComponentsPerLibrary = 4096;  // entries a bundle may list
constexpr uint32_t kMaxComponentPorts = 1024;
constexpr uint32_t kMaxComponentParameters = 4096;
constexpr uint32_t kMaxComponentUiControls = 4096;

void destroyWithDelete(ModuleProcessor* processor) noexcept {
    delete processor;
}

// An enum field from the C side, kept out of range (so validation refuses it) instead of being
// truncated into a valid value.
template <class Enum>
Enum enumFrom(uint32_t value) noexcept {
    return static_cast<Enum>(value > 255u ? 255u : value);
}

template <class Info>
const Info* element(const void* base, uint32_t stride, uint32_t index) noexcept {
    return reinterpret_cast<const Info*>(static_cast<const unsigned char*>(base) + static_cast<size_t>(stride) * index);
}

// Copies a component's C descriptor into engine-owned storage. False (with a message) when its
// sizes or pointers are unusable; field values are left to validateModuleDescriptor.
bool copyDescriptor(const CawComponentDescriptor& c, LoadedComponent& out, std::string& error) {
    if (c.struct_size < CAW_COMPONENT_DESCRIPTOR_SIZE_3_0 || c.abi_version != CAW_COMPONENT_ABI_VERSION) {
        error = "The component descriptor is from another C interface version.";
        return false;
    }
    if ((c.port_count && (!c.ports || c.port_info_size < sizeof(CawPortInfo))) ||
        (c.parameter_count && (!c.parameters || c.parameter_info_size < sizeof(CawParameterInfo))) ||
        (c.ui_control_count && (!c.ui_controls || c.ui_control_info_size < sizeof(CawUiControlInfo)))) {
        error = "The component descriptor has a missing array or an element stride smaller than this interface's.";
        return false;
    }
    if (c.port_count > kMaxComponentPorts || c.parameter_count > kMaxComponentParameters ||
        c.ui_control_count > kMaxComponentUiControls) {
        error = "The component declares more ports, parameters or UI controls than the host accepts.";
        return false;
    }
    bool textOk = true;
    auto text = [&](const char* value) {
        std::string_view view;
        if (!out.text(value, view)) textOk = false;
        return view;
    };
    out.ports.reserve(c.port_count);
    for (uint32_t i = 0; i < c.port_count; ++i) {
        const CawPortInfo& p = *element<CawPortInfo>(c.ports, c.port_info_size, i);
        PortDescriptor d;
        d.id = text(p.id);
        d.type = enumFrom<PortType>(p.type);
        d.layout = enumFrom<ChannelLayout>(p.layout);
        d.input = p.is_input != 0;
        d.channelCount = p.channel_count;
        d.summing = p.summing != 0;
        d.defaultValue = p.default_value;
        out.ports.push_back(d);
    }
    out.parameters.reserve(c.parameter_count);
    out.choices.resize(c.parameter_count);
    for (uint32_t i = 0; i < c.parameter_count; ++i) {
        const CawParameterInfo& p = *element<CawParameterInfo>(c.parameters, c.parameter_info_size, i);
        ParameterDescriptor d;
        d.id = text(p.id);
        d.name = text(p.name);
        d.unit = text(p.unit);
        d.defaultValue = p.default_value;
        d.minimum = p.minimum;
        d.maximum = p.maximum;
        d.step = p.step;
        d.curve = enumFrom<ParameterCurve>(p.curve);
        d.smoothingFrames = p.smoothing_frames;
        d.automatable = (p.flags & CAW_PARAMETER_AUTOMATABLE) != 0;
        d.modulatable = (p.flags & CAW_PARAMETER_MODULATABLE) != 0;
        d.midiMappable = (p.flags & CAW_PARAMETER_MIDI_MAPPABLE) != 0;
        if (p.choice_count) {
            // Bounded before reading so a bad count cannot walk far past the array.
            if (!p.choices || p.choice_count > kMaxParameterChoices) {
                error = "A choice parameter has no labels or more than the limit.";
                return false;
            }
            for (uint32_t k = 0; k < p.choice_count; ++k) out.choices[i].push_back(text(p.choices[k]));
            d.choices = out.choices[i].data();
            d.choiceCount = p.choice_count;
        }
        out.parameters.push_back(d);
    }
    out.uiControls.reserve(c.ui_control_count);
    for (uint32_t i = 0; i < c.ui_control_count; ++i) {
        const CawUiControlInfo& u = *element<CawUiControlInfo>(c.ui_controls, c.ui_control_info_size, i);
        UiControlDescriptor d;
        d.id = text(u.id);
        d.label = text(u.label);
        d.parameterId = text(u.parameter_id);
        d.kind = enumFrom<UiControlKind>(u.kind);
        d.minimum = u.minimum;
        d.maximum = u.maximum;
        out.uiControls.push_back(d);
    }
    ModuleDescriptor& d = out.descriptor;
    d.id = text(c.id);
    d.apiVersion = 1;
    d.ports = out.ports.empty() ? nullptr : out.ports.data();
    d.portCount = c.port_count;
    d.parameters = out.parameters.empty() ? nullptr : out.parameters.data();
    d.parameterCount = c.parameter_count;
    d.uiControls = out.uiControls.empty() ? nullptr : out.uiControls.data();
    d.uiControlCount = c.ui_control_count;
    d.customUiId = text(c.custom_ui_id);
    d.name = text(c.name);
    d.version = c.version;
    d.role = enumFrom<ModuleRole>(c.role);
    d.latencyFrames = c.latency_frames;
    d.tailFrames = c.tail_frames;
    d.maxStateBytes = c.max_state_bytes;
    // 3.1 (#120): read only when the component's struct has them; an older build runs whole-only. Out-of-range
    // values are kept (validation refuses them) rather than truncated into valid ones.
    if (c.struct_size >= offsetof(CawComponentDescriptor, cpu_class) + sizeof(c.cpu_class)) {
        d.domains = c.domains == 0 ? kDomainWhole : c.domains;
        d.capabilities = c.capabilities;
        d.cpuClass = enumFrom<CpuClass>(c.cpu_class);
    }
    if (!textOk) {
        error = "A component string is longer than the host accepts.";
        return false;
    }
    return true;
}

// A loaded component's instance as a ModuleProcessor. Its C views are sized from the descriptor
// here, on the control thread, so process() only copies a few small structs.
class ComponentProcessor final : public ModuleProcessor {
public:
    ComponentProcessor(std::shared_ptr<const LoadedComponent> component, void* instance)
        : component_(std::move(component)), instance_(instance) {
        const ModuleDescriptor& d = component_->descriptor;
        uint32_t audioIn = 0, audioOut = 0, eventIn = 0, eventOut = 0, other = 0;
        for (uint32_t p = 0; p < d.portCount; ++p) {
            const PortDescriptor& port = d.ports[p];
            if (port.type == PortType::Audio) ++(port.input ? audioIn : audioOut);
            else if (port.type == PortType::Event) ++(port.input ? eventIn : eventOut), ++other;
            else ++other;
        }
        audioIn_.resize(audioIn);
        audioOut_.resize(audioOut);
        eventIn_.resize(eventIn);
        eventOut_.resize(eventOut);
        parameters_.resize(d.parameterCount);
        portsPath_ = other != 0 || audioIn > 1 || audioOut > 1;
        for (uint32_t p = 0; p < d.portCount; ++p)
            if (d.ports[p].type == PortType::Audio) (d.ports[p].input ? inChannels_ : outChannels_) = portChannelCount(d.ports[p]);
        // Control thread: whether the component can say it has fallen silent (CAW_EXTENSION_QUIET).
        const CawComponentV3& t = *component_->table;
        if (t.get_extension) {
            const auto* q = static_cast<const CawQuietExtension*>(t.get_extension(instance_, CAW_EXTENSION_QUIET));
            if (q && q->struct_size >= sizeof(CawQuietExtension) && q->quiet) quiet_ = q->quiet;
            const auto* v = static_cast<const CawDisplayExtension*>(t.get_extension(instance_, CAW_EXTENSION_DISPLAY));
            if (v && v->struct_size >= sizeof(CawDisplayExtension) && v->read) display_ = v->read;
        }
    }
    ~ComponentProcessor() override {
        const CawComponentV3& t = *component_->table;
        if (active_) t.deactivate(instance_);
        t.destroy(instance_);
    }

    const ModuleDescriptor& descriptor() const noexcept override { return component_->descriptor; }
    bool usesProcessPorts() const noexcept override { return portsPath_; }

    bool activate(double sampleRate, uint32_t maxFrames) noexcept override {
        const CawComponentV3& t = *component_->table;
        if (active_) t.deactivate(instance_);
        active_ = maxFrames > 0 && t.activate(instance_, sampleRate, maxFrames) == 1;
        maxFrames_ = active_ ? maxFrames : 0;
        return active_;
    }
    void deactivate() noexcept override {
        if (active_) component_->table->deactivate(instance_);
        active_ = false;
    }
    void reset() noexcept override {
        if (active_) component_->table->reset(instance_);
    }
    bool quiet() const noexcept override { return active_ && quiet_ && quiet_(instance_) == 1; }
    // Any thread but the audio thread (CAW_EXTENSION_DISPLAY): never more than `max`, whatever the component says.
    uint32_t readDisplay(float* out, uint32_t max) const noexcept override {
        if (!display_ || !out || max == 0) return 0;
        const uint32_t n = display_(instance_, out, max);
        return n > max ? max : n;
    }

    bool process(const AudioProcessBlock& block) noexcept override {
        if (!active_ || portsPath_ || !audioProcessBlockValid(block) || block.frames > maxFrames_) return false;
        // A side the component has is passed with exactly its port's channels, or not at all.
        if ((block.input.channelCount && (audioIn_.empty() || block.input.channelCount != inChannels_)) ||
            (block.output.channelCount && (audioOut_.empty() || block.output.channelCount != outChannels_)))
            return false;
        CawProcessBlock c = baseBlock(block.frames, block.sampleRate, block.parameters, block.parameterCount, block.transport);
        if (!audioIn_.empty() && block.input.channelCount) {
            audioIn_[0] = {block.input.channels, block.input.channelCount, block.input.frames};
            c.audio_in = audioIn_.data();
            c.audio_in_count = 1;
        }
        if (!audioOut_.empty() && block.output.channelCount) {
            audioOut_[0] = {block.output.channels, block.output.channelCount, block.output.frames};
            c.audio_out = audioOut_.data();
            c.audio_out_count = 1;
        }
        return component_->table->process(instance_, &c) == 1;
    }
    void process(const StereoProcessBlock& block) noexcept override {
        const float* in[2] = {block.inputLeft, block.inputRight};
        float* out[2] = {block.outputLeft, block.outputRight};
        const bool hasIn = block.inputLeft && block.inputRight, hasOut = block.outputLeft && block.outputRight;
        AudioProcessBlock audio;
        audio.input = {hasIn ? in : nullptr, hasIn ? 2u : 0u, block.frames};
        audio.output = {hasOut ? out : nullptr, hasOut ? 2u : 0u, block.frames};
        audio.frames = block.frames;
        audio.sampleRate = block.sampleRate;
        process(audio);
    }

    bool processPorts(const ProcessBlock& block) noexcept override {
        if (!active_ || block.frames == 0 || block.frames > maxFrames_ || block.audioInCount > audioIn_.size() ||
            block.audioOutCount > audioOut_.size() ||
            block.eventInCount > eventIn_.size() || block.eventOutCount > eventOut_.size())
            return false;
        CawProcessBlock c = baseBlock(block.frames, block.sampleRate, block.parameters, block.parameterCount, block.transport);
        for (uint32_t k = 0; k < block.audioInCount; ++k)
            audioIn_[k] = {block.audioIn[k].channels, block.audioIn[k].channelCount, block.audioIn[k].frames};
        for (uint32_t k = 0; k < block.audioOutCount; ++k)
            audioOut_[k] = {block.audioOut[k].channels, block.audioOut[k].channelCount, block.audioOut[k].frames};
        // Event records have the same layout on both sides (checked in caw/module.hpp).
        for (uint32_t k = 0; k < block.eventInCount; ++k)
            eventIn_[k] = {reinterpret_cast<const CawEvent*>(block.eventIn[k].events), block.eventIn[k].count};
        for (uint32_t k = 0; k < block.eventOutCount; ++k)
            eventOut_[k] = {reinterpret_cast<CawEvent*>(block.eventOut[k].events), block.eventOut[k].capacity, 0};
        c.audio_in = audioIn_.data();
        c.audio_in_count = block.audioInCount;
        c.audio_out = audioOut_.data();
        c.audio_out_count = block.audioOutCount;
        c.modulation_in = block.modulationIn;
        c.modulation_in_count = block.modulationInCount;
        c.modulation_out = block.modulationOut;
        c.modulation_out_count = block.modulationOutCount;
        c.control_in = block.controlIn;
        c.control_in_count = block.controlInCount;
        c.control_out = block.controlOut;
        c.control_out_count = block.controlOutCount;
        c.event_in = eventIn_.data();
        c.event_in_count = block.eventInCount;
        c.event_out = eventOut_.data();
        c.event_out_count = block.eventOutCount;
        // The voice bus has the same layout on both sides (caw/module.hpp); a 3.0 component never reads it.
        c.voices = reinterpret_cast<const CawVoiceBus*>(block.voices);
        bool ok = component_->table->process(instance_, &c) == 1;
        // The EventOutput rule (caw/module.hpp): at most capacity, frames in order and inside the
        // block; anything else fails the block (and reports no events).
        for (uint32_t k = 0; k < block.eventOutCount; ++k) {
            const CawEventOutput& out = eventOut_[k];
            bool valid = out.count <= out.capacity;
            for (uint32_t e = 0; valid && e < out.count; ++e)
                valid = out.events[e].frame < block.frames && (e == 0 || out.events[e].frame >= out.events[e - 1].frame);
            if (!valid) ok = false;
            block.eventOut[k].count = valid ? out.count : 0;
        }
        return ok;
    }

    uint32_t stateVersion() const noexcept override { return stateVersion_; }
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override {
        uint32_t version = 1;
        written = 0;
        const bool ok = component_->table->save_state(instance_, destination, capacity, &written, &version) == 1;
        if (!ok || written > capacity) {
            written = 0;
            return false;
        }
        stateVersion_ = version;
        return true;
    }
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override {
        return component_->table->load_state(instance_, source, size, version) == 1;
    }

private:
    CawProcessBlock baseBlock(uint32_t frames, double sampleRate, const ParameterValue* parameters,
                              uint32_t parameterCount, const Transport* transport) noexcept {
        CawProcessBlock c{};
        c.struct_size = sizeof(CawProcessBlock);
        c.frames = frames;
        c.sample_rate = sampleRate;
        uint32_t count = parameterCount < parameters_.size() ? parameterCount : static_cast<uint32_t>(parameters_.size());
        if (!parameters) count = 0;
        for (uint32_t k = 0; k < count; ++k) parameters_[k] = {parameters[k].samples, parameters[k].value};
        c.parameters = parameters_.data();
        c.parameter_count = count;
        if (transport) {
            transport_ = {sizeof(CawTransport), transport->playing ? CAW_TRANSPORT_PLAYING : 0u, transport->tempo,
                          transport->beat, transport->beatsPerBar, 0};
            c.transport = &transport_;
        }
        return c;
    }

    std::shared_ptr<const LoadedComponent> component_;  // keeps the table and library alive
    void* instance_ = nullptr;
    bool active_ = false;
    int32_t (*quiet_)(void*) = nullptr;  // CAW_EXTENSION_QUIET, when the component offers it
    uint32_t (*display_)(void*, float*, uint32_t) = nullptr;  // CAW_EXTENSION_DISPLAY, when offered
    bool portsPath_ = false;
    uint32_t maxFrames_ = 0;  // the block size the component prepared for at activate
    uint32_t inChannels_ = 0, outChannels_ = 0;  // the single audio in/out port's channels (non-port path)
    mutable uint32_t stateVersion_ = 1;  // the version the component last saved with
    CawTransport transport_{};           // the block's transport as the C interface carries it
    std::vector<CawConstAudio> audioIn_;
    std::vector<CawAudio> audioOut_;
    std::vector<CawEventInput> eventIn_;
    std::vector<CawEventOutput> eventOut_;
    std::vector<CawParameterValue> parameters_;
};

}  // namespace

bool ModuleRegistry::add(const ModuleDescriptor& descriptor, ModuleFactory factory, ModuleDestroy destroy) {
    if (!factory || validateModuleDescriptor(descriptor) != ModuleValidation::Ok || find(descriptor.id))
        return false;
    registrations_.push_back({&descriptor, factory, destroy ? destroy : &destroyWithDelete, {}, {}});
    return true;
}

bool ModuleRegistry::addInternal(const ModuleDescriptor& descriptor, ModuleFactory factory) {
    if (!add(descriptor, factory)) return false;
    registrations_.back().internal = true;
    return true;
}

bool ModuleRegistry::replaceBuiltin(const ModuleDescriptor& descriptor, ModuleFactory factory) {
    if (!factory || validateModuleDescriptor(descriptor) != ModuleValidation::Ok) return false;
    for (ModuleRegistration& registration : registrations_)
        if (registration.descriptor && registration.descriptor->id == descriptor.id) {
            if (registration.component || registration.foreignCreate || registration.internal) return false;
            registration.descriptor = &descriptor;
            registration.factory = factory;
            registration.destroy = &destroyWithDelete;
            return true;
        }
    return add(descriptor, factory);
}

bool ModuleRegistry::retireBuiltin(std::string_view id) {
    for (auto it = registrations_.begin(); it != registrations_.end(); ++it)
        if (it->descriptor && it->descriptor->id == id) {
            if (it->component || it->foreignCreate || it->internal) return false;
            retired_.push_back(std::move(*it));
            registrations_.erase(it);
            return true;
        }
    return false;
}

void ModuleRegistry::restoreRetired() {
    for (ModuleRegistration& r : retired_)
        if (!find(r.descriptor->id)) registrations_.push_back(std::move(r));
    retired_.clear();
}

ModuleLoadResult ModuleRegistry::loadSharedLibrary(
    const std::string& path, std::string_view expectedId, NativeModuleTrust trust, bool replace,
    std::string_view legacySha256, std::string_view requiredSha256) {
    if (trust == NativeModuleTrust::Blocked)
        return {false, ModuleLoadError::Blocked, std::string(expectedId), "Native component is blocked by the user's trust setting."};
#if !CAW_ISOLATED_HOST
    if (trust == NativeModuleTrust::Isolated)
        return {false, ModuleLoadError::IsolationUnavailable, std::string(expectedId),
                "Isolated native execution is not part of this build (built without the isolated host); choose Trusted explicitly or keep the component Blocked."};
#endif
    if (trust != NativeModuleTrust::Trusted && trust != NativeModuleTrust::Isolated)
        return {false, ModuleLoadError::InvalidArgument, std::string(expectedId), "Unknown native component trust level."};
    if (path.empty() || expectedId.empty())
        return {false, ModuleLoadError::InvalidArgument, {}, "A component path and expected stable component ID are required."};

    try {
        // The pre-load scan, before anything of the file runs (the system loader runs its constructors), on the
        // bytes of the very handle the loader then loads from.
        ComponentFile file;
        std::vector<uint8_t> bytes;
        bool tooLarge = false;
        std::string readError;
        if (!file.open(path, readError) || !file.read(scan::Limits{}.maxFileBytes, bytes, tooLarge, readError))
            return {false, ModuleLoadError::LoadFailed, std::string(expectedId),
                    "The pre-load scan could not read the file: " + readError + "."};
        const scan::FileScan scanned = scan::scanBytes(path, std::move(bytes), tooLarge, expectedId);
        if (!requiredSha256.empty()) {
            std::string required(requiredSha256);
            for (char& c : required) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
            if (scanned.sha256.empty() || required != scanned.sha256)
                return {false, ModuleLoadError::LoadFailed, std::string(expectedId),
                        "The file is not the one that was scanned and trusted (its SHA-256 differs).",
                        scanned.sha256, {}, false};
        }
        // The legacy grace is for one exact file: the one whose hash the user trusted before 1.0.7.
        bool legacyGrace = false;
        if (!legacySha256.empty()) {
            std::string expected(legacySha256);
            for (char& c : expected) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
            if (scanned.sha256.empty() || expected != scanned.sha256)
                return {false, ModuleLoadError::ScanBlocked, std::string(expectedId),
                        "The legacy grace is for the file trusted before 1.0.7, and this file is not it (its SHA-256 "
                        "differs). Rebuild the component with this version of C.A.W.",
                        scanned.sha256, "blocked", false};
            legacyGrace = true;
        }
        const scan::Decision decision =
            scan::decide(*scanned.report, {scan::Host::Component, legacyGrace});
        ModuleLoadResult scanResult{false, ModuleLoadError::ScanBlocked, std::string(expectedId), decision.reason,
                                    scanned.sha256, scan::verdictId(decision.verdict), decision.graceApplied};
        if (decision.verdict == scan::Verdict::Blocked) return scanResult;
        auto withScan = [&](ModuleLoadResult r) {
            r.sha256 = scanResult.sha256;
            r.scanVerdict = scanResult.scanVerdict;
            r.graceApplied = scanResult.graceApplied;
            return r;
        };
        if (trust == NativeModuleTrust::Isolated) {
            // Nothing of it opens in this process: the host loads it by its path (and scans it again there).
            return withScan(registerIsolated(path, expectedId, replace, scanResult.sha256));
        }
        return withScan(openScanned(path, file, expectedId, replace));
    } catch (const std::bad_alloc&) {
        return {false, ModuleLoadError::LoadFailed, std::string(expectedId), "Out of memory while loading the component."};
    }
}

ModuleLoadResult ModuleRegistry::openScanned(const std::string& path, ComponentFile& file, std::string_view expectedId,
                                             bool replace) {
    try {
        auto library = std::make_shared<NativeLibrary>();
        std::string loadError;
        if (!library->open(path, file, loadError))
            return {false, ModuleLoadError::LoadFailed, std::string(expectedId), std::move(loadError)};

        const auto entry = library->resolve<CawGetComponentV3Fn>(CAW_COMPONENT_ENTRY_SYMBOL);
        if (!entry)
            return {false, ModuleLoadError::MissingEntryPoint, std::string(expectedId),
                    "The library does not export caw_get_component_v3 (build it with this C.A.W. SDK)."};
        // Its code and read-only data paged in here, on the control thread, so the audio thread's first call into
        // it does not wait on page faults (library_warm.h). Never fails the load.
        rememberLibraryWarm(warmLibrary(reinterpret_cast<const void*>(entry)));
        // A library may be a bundle: take the component with the expected id, checking each entry's
        // version and sizes before reading its id.
        const CawComponentV3* table = nullptr;
        // Entries from another interface version are skipped (a bundle may mix them); the
        // expected id must appear exactly once among the usable ones.
        bool listsAny = false, skippedIncompatible = false, duplicate = false;
        for (uint32_t index = 0; index < kMaxComponentsPerLibrary; ++index) {
            const CawComponentV3* candidate = entry(index);
            if (!candidate) break;
            listsAny = true;
            if (candidate->struct_size < sizeof(CawComponentV3) || candidate->abi_version != CAW_COMPONENT_ABI_VERSION ||
                !candidate->descriptor || candidate->descriptor->struct_size < CAW_COMPONENT_DESCRIPTOR_SIZE_3_0 ||
                candidate->descriptor->abi_version != CAW_COMPONENT_ABI_VERSION) {
                skippedIncompatible = true;
                continue;
            }
            const char* id = candidate->descriptor->id;
            if (id && strnlen(id, expectedId.size() + 1) == expectedId.size() &&
                std::memcmp(id, expectedId.data(), expectedId.size()) == 0) {
                if (table) duplicate = true;
                else table = candidate;
            }
        }
        if (!listsAny)
            return {false, ModuleLoadError::MissingEntryPoint, std::string(expectedId),
                    "The library's caw_get_component_v3 lists no components."};
        if (duplicate)
            return {false, ModuleLoadError::InvalidDescriptor, std::string(expectedId),
                    "The library lists this component ID more than once."};
        if (!table)
            return {false, skippedIncompatible ? ModuleLoadError::IncompatibleAbi : ModuleLoadError::ComponentIdMismatch,
                    std::string(expectedId),
                    skippedIncompatible ? "The library has no usable component with this ID: some entries use another C "
                                          "interface version (rebuild with this C.A.W. SDK)."
                                        : "The library has no component with the project manifest ID."};
        if (!table->create || !table->destroy || !table->activate || !table->deactivate || !table->reset ||
            !table->process || !table->save_state || !table->load_state)
            return {false, ModuleLoadError::IncompleteTable, std::string(expectedId),
                    "The component's function table is missing a required entry."};

        auto component = std::make_shared<LoadedComponent>();
        std::string copyError;
        if (!copyDescriptor(*table->descriptor, *component, copyError))
            return {false,
                    table->descriptor->abi_version != CAW_COMPONENT_ABI_VERSION ||
                            table->descriptor->struct_size < CAW_COMPONENT_DESCRIPTOR_SIZE_3_0
                        ? ModuleLoadError::IncompatibleAbi
                        : ModuleLoadError::InvalidDescriptor,
                    std::string(expectedId), std::move(copyError)};
        if (validateModuleDescriptor(component->descriptor) != ModuleValidation::Ok)
            return {false, ModuleLoadError::InvalidDescriptor, std::string(expectedId),
                    "The component's exported descriptor is invalid."};
        if (component->descriptor.id != expectedId)
            return {false, ModuleLoadError::ComponentIdMismatch, std::string(expectedId),
                    "The built component ID does not match the project manifest ID."};
        ModuleRegistration* existing = nullptr;
        for (ModuleRegistration& r : registrations_)
            if (r.descriptor && r.descriptor->id == component->descriptor.id) existing = &r;
        if (existing && (!replace || !existing->component))
            return {false, ModuleLoadError::DuplicateId, std::string(component->descriptor.id),
                    "A component with this stable ID is already loaded."};

        component->table = table;
        component->host = CawHost{sizeof(CawHost), CAW_COMPONENT_ABI_VERSION, "C.A.W", "1", nullptr, &profile::hostExtension};
        component->library = std::move(library);
        const std::string id(component->descriptor.id);
        if (existing) {
            *existing = {&component->descriptor, nullptr, nullptr, component->library, std::move(component)};
        } else {
            registrations_.push_back({&component->descriptor, nullptr, nullptr, component->library, std::move(component)});
        }
        return {true, ModuleLoadError::None, id, {}};
    } catch (const std::bad_alloc&) {
        return {false, ModuleLoadError::LoadFailed, std::string(expectedId), "Out of memory while loading the component."};
    }
}

ModuleLoadResult ModuleRegistry::registerIsolated(const std::string& path, std::string_view expectedId, bool replace,
                                                  const std::string& sha256) {
#if CAW_ISOLATED_HOST
    try {
        ModuleRegistration* existing = nullptr;
        for (ModuleRegistration& r : registrations_)
            if (r.descriptor && r.descriptor->id == expectedId) existing = &r;
        if (existing && (!replace || !(existing->component || existing->isolated)))
            return {false, ModuleLoadError::DuplicateId, std::string(expectedId),
                    "A component with this stable ID is already loaded."};
        ModuleLoadError code = ModuleLoadError::None;
        std::string error;
        std::shared_ptr<isolation::IsolatedComponent> component =
            isolation::describeIsolatedComponent(path, expectedId, sha256, &code, &error);
        if (!component) return {false, code, std::string(expectedId), std::move(error)};
        if (validateModuleDescriptor(component->descriptor) != ModuleValidation::Ok)
            return {false, ModuleLoadError::InvalidDescriptor, std::string(expectedId),
                    "The component's description is invalid."};
        ModuleRegistration registration;
        registration.descriptor = &component->descriptor;
        // As addForeign: the registry's own reference, so use_count() counts the entry and its instances.
        auto holder = std::make_shared<std::shared_ptr<void>>(std::move(component));
        registration.foreignOwner = std::shared_ptr<void>(holder, holder->get());
        registration.foreignCreate = &isolation::createIsolatedModule;
        registration.isolated = true;
        // A rebuild: instances made before keep the old entry's owner (and their hosts) until they are destroyed.
        if (existing) *existing = std::move(registration);
        else registrations_.push_back(std::move(registration));
        return {true, ModuleLoadError::None, std::string(expectedId), {}};
    } catch (const std::bad_alloc&) {
        return {false, ModuleLoadError::LoadFailed, std::string(expectedId), "Out of memory while loading the component."};
    }
#else
    (void)path;
    (void)replace;
    (void)sha256;
    return {false, ModuleLoadError::IsolationUnavailable, std::string(expectedId),
            "Isolated native execution is not part of this build (built without the isolated host); choose Trusted explicitly or keep the component Blocked."};
#endif
}

ModuleLoadResult ModuleRegistry::addForeign(const ModuleDescriptor& descriptor, std::shared_ptr<void> owner,
                                            ForeignCreate create, ForeignLend lend, WithdrawnFlag withdrawn) {
    const std::string id(descriptor.id);
    if (!owner || !create)
        return {false, ModuleLoadError::InvalidArgument, id, "A foreign component needs an owner and a create function."};
    if (validateModuleDescriptor(descriptor) != ModuleValidation::Ok)
        return {false, ModuleLoadError::InvalidDescriptor, id, "The foreign component's descriptor is invalid."};
    if (descriptor.id.substr(0, 8) == "org.caw.")
        return {false, ModuleLoadError::InvalidDescriptor, id,
                "The org.caw. namespace is reserved for C.A.W's own components."};
    if (find(descriptor.id))
        return {false, ModuleLoadError::DuplicateId, id, "A component with this stable ID is already registered."};
    try {
        // The registry's own reference: a holder of the loader's owner, aliased to it, so use_count() counts only
        // the registration and its instances (the loader may keep its own references without blocking an unload).
        auto holder = std::make_shared<std::shared_ptr<void>>(std::move(owner));
        ModuleRegistration registration;
        registration.descriptor = &descriptor;
        registration.foreignOwner = std::shared_ptr<void>(holder, holder->get());
        registration.foreignCreate = create;
        registration.foreignLend = lend;
        registration.withdrawn = std::move(withdrawn);
        registrations_.push_back(std::move(registration));
    } catch (const std::bad_alloc&) {
        return {false, ModuleLoadError::LoadFailed, id, "Out of memory while registering the foreign component."};
    }
    return {true, ModuleLoadError::None, id, {}};
}

bool ModuleRegistry::removeForeign(std::string_view id, WithdrawnFlag* keep) {
    for (auto it = registrations_.begin(); it != registrations_.end(); ++it) {
        if (!it->descriptor || it->descriptor->id != id) continue;
        // Only a foreign entry, and only once the registration's own reference is the only one: no instance lives.
        if (!it->foreignCreate || it->isolated || it->foreignOwner.use_count() != 1) return false;
        if (keep) *keep = it->withdrawn;  // the caller decides (a removal it may still undo)
        else if (it->withdrawn) it->withdrawn->store(true, std::memory_order_release);  // renders that borrowed it refuse it
        registrations_.erase(it);
        return true;
    }
    return false;
}

bool ModuleRegistry::unload(std::string_view id) {
    for (auto it = registrations_.begin(); it != registrations_.end(); ++it) {
        if (!it->descriptor || it->descriptor->id != id || !(it->component || it->isolated)) continue;
        // The registration's own reference is the only one: no instance still uses the component.
        if ((it->component ? it->component.use_count() : it->foreignOwner.use_count()) != 1) return false;
        if (it->withdrawn) it->withdrawn->store(true, std::memory_order_release);  // renders that borrowed it refuse it
        registrations_.erase(it);
        return true;
    }
    return false;
}

bool ModuleRegistry::withhold(std::string_view id) {
    for (ModuleRegistration& r : registrations_) {
        if (!r.descriptor || r.descriptor->id != id || !(r.component || r.isolated || r.foreignLend)) continue;
        if (!r.withdrawn) r.withdrawn = std::make_shared<std::atomic<bool>>(false);
        r.withdrawn->store(true, std::memory_order_release);
        return true;
    }
    return false;
}

LentComponents ModuleRegistry::lend(const std::vector<std::string>& ids) const {
    std::vector<ModuleRegistration> out;
    for (const ModuleRegistration& r : registrations_) {
        if (!r.descriptor) continue;
        // Only loaded libraries (Trusted), Isolated entries and foreign entries with a lend hook (hosted plug-ins):
        // never another foreign entry, nor a built-in.
        const bool loadedLibrary = r.component && !r.foreignCreate && !r.isolated;
        const bool isolatedEntry = r.isolated && r.foreignCreate && !r.component;
        const bool lendableForeign = r.foreignLend && r.foreignCreate && !r.isolated && !r.component;
        if (!loadedLibrary && !isolatedEntry && !lendableForeign) continue;
        bool asked = false;
        for (const std::string& id : ids) asked = asked || r.descriptor->id == id;
        if (!asked) continue;
        if (!r.withdrawn) r.withdrawn = std::make_shared<std::atomic<bool>>(false);
        if (r.withdrawn->load(std::memory_order_acquire)) continue;  // withheld: Blocked since it loaded
        if (loadedLibrary) {
            ModuleRegistration copy = r;  // a Trusted library: shared by reference, kept loaded until the render ends
            copy.lent = true;
            out.push_back(std::move(copy));
            continue;
        }
        if (lendableForeign) {
            // A hosted plug-in: its loader says what the render holds (ForeignLend).
            const ForeignLoan loan = r.foreignLend(r.foreignOwner);
            if (!loan.owner || !loan.descriptor || !loan.create) continue;
            ModuleRegistration lent;
            lent.descriptor = loan.descriptor;
            lent.foreignOwner = loan.owner;
            lent.foreignCreate = loan.create;
            lent.withdrawn = r.withdrawn;
            lent.lent = true;
            out.push_back(std::move(lent));
            continue;
        }
#if CAW_ISOLATED_HOST
        // An Isolated entry: a description of the render's own (its own load timeout; each instance still gets its own
        // host), so the render never holds, or releases on its thread, the live entry's owner.
        auto copy = isolation::copyIsolatedComponent(*static_cast<const isolation::IsolatedComponent*>(r.foreignOwner.get()));
        if (!copy) continue;
        ModuleRegistration lent;
        lent.descriptor = &copy->descriptor;
        auto holder = std::make_shared<std::shared_ptr<void>>(std::move(copy));
        lent.foreignOwner = std::shared_ptr<void>(holder, holder->get());
        lent.foreignCreate = &isolation::createIsolatedModule;
        lent.isolated = true;
        lent.withdrawn = r.withdrawn;
        lent.lent = true;
        out.push_back(std::move(lent));
#endif
    }
    if (out.empty()) return {};
    return std::make_shared<const std::vector<ModuleRegistration>>(std::move(out));
}

std::string withdrawnLentId(const LentComponents& lent) noexcept {
    if (!lent) return {};
    for (const ModuleRegistration& r : *lent)
        if (r.descriptor && r.withdrawn && r.withdrawn->load(std::memory_order_acquire)) {
            try {
                return std::string(r.descriptor->id);
            } catch (...) {
                return "?";
            }
        }
    return {};
}

void ModuleRegistry::borrow(const LentComponents& lent) {
    if (!lent) return;
    for (const ModuleRegistration& r : *lent) {
        // What lend() makes only (marked lent, its withdrawn flag shared with the live entry): a lent Trusted library,
        // an Isolated copy or a hosted plug-in's loan, never a live registration.
        if (!r.descriptor || !r.lent || !r.withdrawn || !(r.component || r.foreignCreate)) continue;
        if (!find(r.descriptor->id)) registrations_.push_back(r);
    }
}

const ModuleDescriptor* ModuleRegistry::find(std::string_view id) const noexcept {
    for (const ModuleRegistration& registration : registrations_)
        if (registration.descriptor && registration.descriptor->id == id)
            // A lent copy withdrawn since (Blocked, unloaded) reads as not loaded: a render's build fails "not loaded".
            return registration.lent && registration.withdrawn &&
                           registration.withdrawn->load(std::memory_order_acquire)
                       ? nullptr
                       : registration.descriptor;
    return nullptr;
}

bool ModuleRegistry::isLoadedComponent(std::string_view id) const noexcept {
    for (const ModuleRegistration& registration : registrations_) {  // the registration create(id) uses
        if (!registration.descriptor || registration.descriptor->id != id) continue;
        if (registration.component || registration.foreignCreate) return true;
        if (registration.factory) return false;
    }
    return false;
}

bool ModuleRegistry::isBuiltin(std::string_view id) const noexcept {
    for (const ModuleRegistration& registration : registrations_)
        if (registration.descriptor && registration.descriptor->id == id)
            return !registration.component && !registration.foreignCreate;
    return false;
}

std::vector<const ModuleDescriptor*> ModuleRegistry::loadedComponents() const {
    std::vector<const ModuleDescriptor*> out;
    for (const ModuleRegistration& registration : registrations_)
        if ((registration.component || registration.foreignCreate) && registration.descriptor)
            out.push_back(registration.descriptor);
    return out;
}

std::vector<const ModuleDescriptor*> ModuleRegistry::builtinComponents() const {
    std::vector<const ModuleDescriptor*> out;
    for (const ModuleRegistration& registration : registrations_)
        if (!registration.component && !registration.foreignCreate && !registration.internal && registration.factory &&
            registration.descriptor)
            out.push_back(registration.descriptor);
    return out;
}

namespace {
const char* layoutName(ChannelLayout layout) noexcept {
    switch (layout) {
        case ChannelLayout::None: return "none";
        case ChannelLayout::Mono: return "mono";
        case ChannelLayout::Stereo: return "stereo";
        case ChannelLayout::Quad: return "quad";
        case ChannelLayout::Surround51: return "5.1";
        case ChannelLayout::Surround71: return "7.1";
        case ChannelLayout::Discrete: return "discrete";
    }
    return "none";
}
const char* portTypeName(PortType type) noexcept {
    switch (type) {
        case PortType::Audio: return "audio";
        case PortType::Control: return "control";
        case PortType::Modulation: return "modulation";
        case PortType::Event: return "event";
    }
    return "audio";
}
const char* roleName(ModuleRole role) noexcept {
    switch (role) {
        case ModuleRole::Unspecified: return "unspecified";
        case ModuleRole::Instrument: return "instrument";
        case ModuleRole::Generator: return "generator";
        case ModuleRole::Effect: return "effect";
        case ModuleRole::Utility: return "utility";
        case ModuleRole::EventProcessor: return "event_processor";
        case ModuleRole::Analyzer: return "analyzer";
    }
    return "unspecified";
}
const char* cpuClassName(CpuClass c) noexcept {
    switch (c) {
        case CpuClass::Unspecified: return "unspecified";
        case CpuClass::Light: return "light";
        case CpuClass::Medium: return "medium";
        case CpuClass::Heavy: return "heavy";
    }
    return "unspecified";
}
// Bit names in bit order, as JSON strings.
std::string bitNames(uint32_t bits, const char* const* names, uint32_t count) {
    std::string j = "[";
    bool first = true;
    for (uint32_t b = 0; b < count; ++b)
        if (bits & (1u << b)) {
            j += std::string(first ? "\"" : ",\"") + names[b] + "\"";
            first = false;
        }
    return j + "]";
}
constexpr const char* kDomainNames[] = {"whole", "per_channel", "per_voice", "per_note"};
constexpr const char* kCapabilityNames[] = {"notes_in", "midi_in", "events_out", "sample_assets", "needs_transport",
                                            "export_clap"};
const char* uiKindName(UiControlKind kind) noexcept {
    switch (kind) {
        case UiControlKind::Slider: return "slider";
        case UiControlKind::Toggle: return "toggle";
        case UiControlKind::Dropdown: return "dropdown";
        case UiControlKind::XYPad: return "xy_pad";
        case UiControlKind::Button: return "button";
        case UiControlKind::Curve: return "curve";
    }
    return "slider";
}
// Valid UTF-8 kept; any invalid byte becomes U+FFFD, so one component's text can't break the list.
std::string validUtf8(std::string_view text) {
    std::string out;
    out.reserve(text.size());
    const auto* p = reinterpret_cast<const unsigned char*>(text.data());
    const size_t n = text.size();
    for (size_t i = 0; i < n;) {
        const unsigned char c = p[i];
        size_t len = c < 0x80 ? 1 : (c >> 5) == 0x6 ? 2 : (c >> 4) == 0xE ? 3 : (c >> 3) == 0x1E ? 4 : 0;
        bool ok = len != 0 && i + len <= n;
        for (size_t k = 1; ok && k < len; ++k) ok = (p[i + k] & 0xC0) == 0x80;
        if (ok && len == 2) ok = c >= 0xC2;                                   // no overlong forms
        if (ok && len == 3) ok = !(c == 0xE0 && p[i + 1] < 0xA0) && !(c == 0xED && p[i + 1] >= 0xA0);
        if (ok && len == 4) ok = c <= 0xF4 && !(c == 0xF0 && p[i + 1] < 0x90) && !(c == 0xF4 && p[i + 1] >= 0x90);
        if (ok) {
            out.append(text.data() + i, len);
            i += len;
        } else {
            out += "\xEF\xBF\xBD";
            ++i;
        }
    }
    return out;
}
std::string quoted(std::string_view text) { return "\"" + jsonEscape(validUtf8(text)) + "\""; }
// The shortest text that reads back as the same double, independent of the C locale.
std::string number(double value) {
    char text[32];
    const auto result = std::to_chars(text, text + sizeof text, value);
    return std::string(text, result.ptr);
}
}  // namespace

std::string moduleDescriptorJson(const ModuleDescriptor& d) {
    std::string j = "{\"id\":" + quoted(d.id) + ",\"name\":" + quoted(d.name) +
                    ",\"version\":" + std::to_string(d.version) + ",\"role\":\"" + roleName(d.role) +
                    "\",\"latency_frames\":" + std::to_string(d.latencyFrames) +
                    ",\"tail_frames\":" + (d.tailFrames == kInfiniteTail ? std::string("null") : std::to_string(d.tailFrames)) +
                    ",\"max_state_bytes\":" + std::to_string(d.maxStateBytes) + ",\"custom_ui_id\":" + quoted(d.customUiId) +
                    ",\"domains\":" + bitNames(d.domains, kDomainNames, 4) +
                    ",\"capabilities\":" + bitNames(d.capabilities, kCapabilityNames, 6) + ",\"cpu_class\":\"" +
                    cpuClassName(d.cpuClass) + "\",\"ports\":[";
    for (uint32_t i = 0; i < d.portCount; ++i) {
        const PortDescriptor& p = d.ports[i];
        j += std::string(i ? "," : "") + "{\"id\":" + quoted(p.id) + ",\"type\":\"" + portTypeName(p.type) +
             "\",\"input\":" + (p.input ? "true" : "false") + ",\"layout\":\"" + layoutName(p.layout) +
             "\",\"channels\":" + std::to_string(portChannelCount(p)) + ",\"summing\":" + (p.summing ? "true" : "false") + "}";
    }
    j += "],\"parameters\":[";
    for (uint32_t i = 0; i < d.parameterCount; ++i) {
        const ParameterDescriptor& p = d.parameters[i];
        j += std::string(i ? "," : "") + "{\"id\":" + quoted(p.id) + ",\"name\":" + quoted(p.name) +
             ",\"unit\":" + quoted(p.unit) + ",\"default\":" + number(p.defaultValue) +
             ",\"min\":" + number(p.minimum) + ",\"max\":" + number(p.maximum) + ",\"step\":" + number(p.step) +
             ",\"curve\":\"" + (p.curve == ParameterCurve::Exponential ? "exponential" : "linear") +
             "\",\"smoothing_frames\":" + std::to_string(p.smoothingFrames) +
             ",\"automatable\":" + (p.automatable ? "true" : "false") +
             ",\"modulatable\":" + (p.modulatable ? "true" : "false") +
             ",\"midi_mappable\":" + (p.midiMappable ? "true" : "false") +
             (p.group.empty() ? std::string() : ",\"group\":" + quoted(p.group)) + ",\"choices\":[";
        for (uint32_t c = 0; c < p.choiceCount; ++c) j += std::string(c ? "," : "") + quoted(p.choices[c]);
        j += "]}";
    }
    j += "],\"ui_controls\":[";
    for (uint32_t i = 0; i < d.uiControlCount; ++i) {
        const UiControlDescriptor& u = d.uiControls[i];
        j += std::string(i ? "," : "") + "{\"id\":" + quoted(u.id) + ",\"label\":" + quoted(u.label) +
             ",\"parameter_id\":" + quoted(u.parameterId) + ",\"kind\":\"" + uiKindName(u.kind) +
             "\",\"min\":" + number(u.minimum) + ",\"max\":" + number(u.maximum) + "}";
    }
    return j + "]}";
}

std::unique_ptr<ModuleProcessor> ModuleRegistry::create(std::string_view id) const noexcept {
    for (const ModuleRegistration& registration : registrations_) {
        if (!registration.descriptor || registration.descriptor->id != id) continue;
        // A lent copy whose live entry was withheld (Blocked) or unloaded since: no new instance of it.
        if (registration.lent && registration.withdrawn && registration.withdrawn->load(std::memory_order_acquire))
            return {};
        if (registration.component) {
            const LoadedComponent& c = *registration.component;
            void* instance = c.table->create(&c.host);
            if (!instance) return {};
            try {
                return std::make_unique<ComponentProcessor>(registration.component, instance);
            } catch (...) {  // its view arrays could not be allocated
                c.table->destroy(instance);
                return {};
            }
        }
        if (registration.foreignCreate) {
            // The instance must hold a copy of foreignOwner, so the entry can't be removed under it: one that took
            // none is refused. An instance that shows its copy (HeldForeignOwner: an Isolated one, a hosted plug-in's,
            // whose owner a render may copy or release on another thread meanwhile) is checked directly (the same
            // control block); any other by use_count() before and after (control thread, under the registry's lock;
            // such an owner has no lend hook, so no other thread copies it).
            const long before = registration.foreignOwner.use_count();
            std::unique_ptr<ModuleProcessor> processor = registration.foreignCreate(registration.foreignOwner);
            if (!processor) return {};
            bool holds = false;
            if (const auto* held = dynamic_cast<const HeldForeignOwner*>(processor.get())) {
                const std::shared_ptr<void>& o = held->heldForeignOwner();
                holds = o && !o.owner_before(registration.foreignOwner) && !registration.foreignOwner.owner_before(o);
            } else {
                holds = registration.foreignOwner.use_count() > before;
            }
            if (!holds || !moduleDescriptorsMatch(processor->descriptor(), *registration.descriptor)) return {};
            return processor;
        }
        if (!registration.factory) continue;
        ModuleProcessor* processor = registration.factory();
        if (!processor) return {};
        if (!moduleDescriptorsMatch(processor->descriptor(), *registration.descriptor)) {
            registration.destroy(processor);
            return {};
        }
        processor->reset();
        return std::unique_ptr<ModuleProcessor>(processor);
    }
    return {};
}

namespace {
// Two mono instances as one stereo processor (createDualMono).
class DualMonoProcessor final : public ModuleProcessor {
public:
    DualMonoProcessor(std::unique_ptr<ModuleProcessor> left, std::unique_ptr<ModuleProcessor> right)
        : left_(std::move(left)), right_(std::move(right)) {
        const ModuleDescriptor& mono = left_->descriptor();
        descriptor_ = mono;
        for (uint32_t p = 0; p < 2; ++p) {
            ports_[p] = mono.ports[p];
            ports_[p].layout = ChannelLayout::Stereo;
        }
        descriptor_.ports = ports_;
        descriptor_.domains = kDomainWhole;
    }
    const ModuleDescriptor& descriptor() const noexcept override { return descriptor_; }
    bool activate(double sampleRate, uint32_t maxFrames) noexcept override {
        return left_->activate(sampleRate, maxFrames) && right_->activate(sampleRate, maxFrames);
    }
    void deactivate() noexcept override {
        left_->deactivate();
        right_->deactivate();
    }
    void reset() noexcept override {
        left_->reset();
        right_->reset();
    }
    bool quiet() const noexcept override { return left_->quiet() && right_->quiet(); }
    uint32_t readDisplay(float* out, uint32_t max) const noexcept override { return left_->readDisplay(out, max); }
    bool process(const AudioProcessBlock& block) noexcept override {
        if (!audioProcessBlockValid(block) || block.input.channelCount != 2 || block.output.channelCount != 2) return false;
        bool ok = true;
        for (uint32_t c = 0; c < 2; ++c) {
            AudioProcessBlock one = block;
            one.input = {block.input.channels + c, 1, block.input.frames};
            one.output = {block.output.channels + c, 1, block.output.frames};
            ok = (c == 0 ? left_ : right_)->process(one) && ok;
        }
        return ok;
    }
    uint32_t stateVersion() const noexcept override { return left_->stateVersion(); }
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override {
        return left_->saveState(destination, capacity, written);
    }
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override {
        const bool a = left_->loadState(source, size, version);
        const bool b = right_->loadState(source, size, version);
        return a && b;
    }

private:
    std::unique_ptr<ModuleProcessor> left_, right_;
    PortDescriptor ports_[2];
    ModuleDescriptor descriptor_;
};
}  // namespace

std::unique_ptr<ModuleProcessor> ModuleRegistry::createDualMono(std::string_view id) const noexcept {
    const ModuleDescriptor* d = find(id);
    // validateModuleDescriptor's PerChannel rule: one mono audio input and one mono audio output. Only those two
    // ports, in this order, so the stereo copy keeps every port.
    if (!d || !(d->domains & kDomainPerChannel) || d->portCount != 2 || d->ports[0].type != PortType::Audio ||
        !d->ports[0].input || d->ports[1].type != PortType::Audio || d->ports[1].input ||
        d->ports[0].layout != ChannelLayout::Mono || d->ports[1].layout != ChannelLayout::Mono)
        return {};
    std::unique_ptr<ModuleProcessor> left = create(id), right = create(id);
    if (!left || !right || left->usesProcessPorts()) return {};
    try {
        return std::make_unique<DualMonoProcessor>(std::move(left), std::move(right));
    } catch (...) {
        return {};
    }
}

LibraryWarmStats lastLibraryWarmForTest() noexcept {
    std::lock_guard<std::mutex> lock(gLastWarmMutex);
    return gLastWarm;
}

}  // namespace caw

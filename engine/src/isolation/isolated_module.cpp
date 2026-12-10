// A C.A.W component run in the isolated host process as an engine component: probe, registration and instances.
#include "isolation/isolated_module.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <new>
#include <thread>
#include <utility>

#include "component_chain.h"
#include "device_render.h"
#include "isolation/host_process.h"
#include "isolation/shm_region.h"
#include "quality.h"
#include "utf8_path.h"

namespace caw::isolation {

static_assert(kIsolatedLatencyFrames == static_cast<uint32_t>(DeviceRender::kChunk),
              "the exchange's delay covers the most frames a device callback gives Engine::process");
static_assert(ComponentChain::kMaxFrames <= kIsolatedLatencyFrames, "an engine block fits the exchange's delay");

namespace {

constexpr uint32_t kChannels = 2;
constexpr uint32_t kMaxBlock = ComponentChain::kMaxFrames;
constexpr uint32_t kEventsPerParameter = (kMaxBlock + kIsolatedEventSpacing - 1) / kIsolatedEventSpacing;

std::mutex gTestMutex;  // the test overrides below
std::string gHostOverride;
std::string gHostMode;
IsolatedLimits gLimits;

std::atomic<bool> gTestFaults{false};
std::atomic<uint32_t> gLiveHosts{0};
std::atomic<uint32_t> gOfflineHosts{0};  // offline renders' hosts (export, stems): a cap of their own
// This thread's last activate refused for the offline renders' cap (takeOfflineHostCapRefusal).
thread_local bool tOfflineCapRefused = false;
std::mutex gLiveMutex;
std::vector<IsolatedModuleProcessor*> gLive;

// The project build's start deadline on this thread (IsolatedStartBudget), if any.
thread_local bool tBudgetSet = false;
thread_local std::chrono::steady_clock::time_point tBudgetEnd;

#ifdef _WIN32
constexpr const char* kHostName = "caw_plugin_host.exe";
#elif defined(__ANDROID__)
// Android extracts only lib*.so files from the APK into the native library folder beside libcaw.so, and that folder is
// the one an app targeting API 29+ may exec from (engine/CMakeLists.txt packs the host under this name).
constexpr const char* kHostName = "libcaw_plugin_host.so";
#else
constexpr const char* kHostName = "caw_plugin_host";
#endif

IsolatedLimits limits() {
    std::lock_guard<std::mutex> lock(gTestMutex);
    return gLimits;
}

IsolatedConfig baseConfig(const IsolatedComponent& c, std::string_view id, double sampleRate) {
    IsolatedConfig config;
    config.hostPath = c.hostPath;
    config.libraryPath = c.libraryPath;
    config.componentId = std::string(id);
    config.format = c.format;
    config.librarySha256 = c.sha256;
    config.sampleRate = sampleRate;
    config.maxFrames = kIsolatedLatencyFrames;  // the ring's block: a whole device callback's span
    config.channels = kChannels;
    config.latencyFrames = kIsolatedLatencyFrames;
    config.processFrames = kMaxBlock;  // the component activated for the engine's blocks, as in-process
    config.ringSlots = 16;  // blocks in flight within the delay: up to 512 / 64 + 1
    config.missPolicy = MissPolicy::Dry;
    config.loadTimeoutMs = limits().loadTimeoutMs;
    config.allowTestFaults = gTestFaults.load(std::memory_order_relaxed);
    if (config.allowTestFaults) {
        std::lock_guard<std::mutex> lock(gTestMutex);
        config.testHostMode = gHostMode;
    }
    return config;
}

bool timedOut(const std::string& why) { return why.find("in time") != std::string::npos; }

}  // namespace

std::string hostPathBeside(const std::string& binaryPath) {
    if (binaryPath.empty()) return {};
    try {
        namespace fs = std::filesystem;
        std::error_code ec;
        const fs::path dir = fs::weakly_canonical(utf8Path(binaryPath), ec).parent_path();
        if (ec || dir.empty()) return {};
        const fs::path host = dir / kHostName;
        const fs::path resolved = fs::weakly_canonical(host, ec);
        if (ec || resolved.parent_path() != dir) return {};  // a link to elsewhere
        return pathText(host);
    } catch (...) {
        return {};
    }
}

std::string isolatedHostPath() {
    {
        std::lock_guard<std::mutex> lock(gTestMutex);
        if (!gHostOverride.empty()) return gHostOverride;
    }
    return hostPathBeside(engineBinaryPath());
}

void setIsolatedHostPathForTest(const std::string& path) {
    std::lock_guard<std::mutex> lock(gTestMutex);
    gHostOverride = path;
}

void setIsolatedLimitsForTest(const IsolatedLimits& l) {
    std::lock_guard<std::mutex> lock(gTestMutex);
    gLimits = l;
}

void setIsolatedHostModeForTest(const std::string& mode) {
    std::lock_guard<std::mutex> lock(gTestMutex);
    gHostMode = mode;
}

uint32_t liveIsolatedHosts() noexcept { return gLiveHosts.load(std::memory_order_relaxed); }
uint32_t offlineIsolatedHosts() noexcept { return gOfflineHosts.load(std::memory_order_relaxed); }

bool takeOfflineHostCapRefusal() noexcept {
    const bool was = tOfflineCapRefused;
    tOfflineCapRefused = false;
    return was;
}

IsolatedStartBudget::IsolatedStartBudget() noexcept : outer_(!tBudgetSet) {
    if (!outer_) return;
    tBudgetSet = true;
    tBudgetEnd = std::chrono::steady_clock::now() + std::chrono::milliseconds(limits().startBudgetMs);
}

IsolatedStartBudget::~IsolatedStartBudget() {
    if (outer_) tBudgetSet = false;
}

// The engine's descriptor from the description (`described`), its strings viewing the description's (both live as
// long as the component). False when it is invalid.
static bool fillDescriptor(IsolatedComponent& c) {
    IsolatedComponent* component = &c;
    const IsolatedDescriptor& d = c.described;
    const auto role = static_cast<ModuleRole>(d.role);
    if (d.inputChannels) component->ports.push_back(stereoInput("in"));
    component->ports.push_back(stereoOutput("out"));
    component->parameters.reserve(d.parameters.size());
    for (const DescribedParameter& q : d.parameters) {
        ParameterDescriptor p;
        p.id = q.id;
        p.name = q.name;
        p.unit = q.unit;
        p.minimum = q.minimum;
        p.maximum = q.maximum;
        p.defaultValue = q.defaultValue;
        p.step = q.step;
        p.curve = q.curve == 1 ? ParameterCurve::Exponential : ParameterCurve::Linear;
        p.smoothingFrames = 0;  // the host smooths with the component's own
        p.automatable = (q.flags & kDescribedAutomatable) != 0;
        p.modulatable = (q.flags & kDescribedModulatable) != 0;
        p.midiMappable = (q.flags & kDescribedMidiMappable) != 0;
        component->parameters.push_back(p);
    }
    ModuleDescriptor& m = component->descriptor;
    m.id = d.id;
    m.name = d.name;
    m.apiVersion = 1;
    m.version = d.version;
    m.role = role;
    m.ports = component->ports.data();
    m.portCount = static_cast<uint32_t>(component->ports.size());
    m.parameters = component->parameters.empty() ? nullptr : component->parameters.data();
    m.parameterCount = static_cast<uint32_t>(component->parameters.size());
    m.latencyFrames = d.latencyFrames + kIsolatedLatencyFrames;  // described latency is at most 2^24
    m.tailFrames = d.tailFrames;
    m.maxStateBytes = d.maxStateBytes;
    m.domains = kDomainWhole;
    m.capabilities = 0;
    return validateModuleDescriptor(m) == ModuleValidation::Ok;
}

namespace {

// The host program, when isolation can run here: empty with `code` and `error` set when it cannot.
std::string usableHost(ModuleLoadError* code, std::string* error, const char* what) {
    const std::string hostPath = isolatedHostPath();
    std::error_code ec;
    if (hostPath.empty() || !std::filesystem::is_regular_file(utf8Path(hostPath), ec)) {
        *code = ModuleLoadError::IsolationUnavailable;
        *error = std::string("Isolated native execution is not available: the isolated host program (") + kHostName +
                 ") is missing beside the engine; choose Trusted explicitly or keep the " + what + " Blocked.";
        return {};
    }
    std::string why;
    ShmRegion probe = ShmRegion::createIsolated(4096, &why);
    if (!probe.valid()) {
        *code = ModuleLoadError::IsolationUnavailable;
        *error = "Isolated native execution is not available on this system (" + why +
                 "); choose Trusted explicitly or keep the " + what + " Blocked.";
        return {};
    }
    return hostPath;
}

}  // namespace

bool listIsolatedPlugins(const std::string& path, LoadFormat format, const std::string& sha256,
                         std::vector<ListedPlugin>* plugins, std::vector<std::string>* skipped, ModuleLoadError* code,
                         std::string* error) {
    const std::string hostPath = usableHost(code, error, "plug-in");
    if (hostPath.empty()) return false;
    IsolatedComponent file;
    file.libraryPath = path;
    file.hostPath = hostPath;
    file.sha256 = sha256;
    file.format = format;
    IsolatedProcessor lister;
    std::string why;
    if (!lister.list(baseConfig(file, {}, 48000.0), plugins, skipped, &why)) {
        *code = ModuleLoadError::LoadFailed;
        *error = "The isolated host could not list the plug-in file: " + why;
        return false;
    }
    return true;
}

std::shared_ptr<IsolatedComponent> describeIsolatedComponent(const std::string& path, std::string_view expectedId,
                                                             const std::string& sha256, ModuleLoadError* code,
                                                             std::string* error, LoadFormat format,
                                                             double sampleRate, uint32_t timeoutMs) {
    auto fail = [&](ModuleLoadError c, std::string why) {
        *code = c;
        *error = std::move(why);
        return std::shared_ptr<IsolatedComponent>{};
    };
    const bool plugin = format != LoadFormat::Component;
    const char* what = plugin ? "plug-in" : "component";
    const std::string hostPath = usableHost(code, error, what);
    if (hostPath.empty()) return {};

    auto component = std::make_shared<IsolatedComponent>();
    component->libraryPath = path;
    component->hostPath = hostPath;
    component->sha256 = sha256;
    component->format = format;
    // The probe: a host loads, describes and prepares the component once, then is shut down.
    {
        IsolatedProcessor probe;
        std::string why;
        IsolatedConfig config = baseConfig(*component, expectedId, sampleRate);
        if (timeoutMs) {
            config.loadTimeoutMs = std::min(config.loadTimeoutMs, timeoutMs);
            config.controlTimeoutMs = std::min(config.controlTimeoutMs, timeoutMs);
        }
        if (!probe.start(config, &why))
            return fail(ModuleLoadError::LoadFailed, std::string("The isolated host could not run the ") + what + ": " + why);
        component->described = probe.descriptor();
        probe.stop();
    }
    const IsolatedDescriptor& d = component->described;
    if (d.id != expectedId)
        return fail(ModuleLoadError::ComponentIdMismatch,
                    "The built component ID does not match the project manifest ID.");
    const auto role = static_cast<ModuleRole>(d.role);
    if (d.role > static_cast<uint32_t>(ModuleRole::Analyzer))
        return fail(ModuleLoadError::InvalidDescriptor, "The component's described role is unknown.");
    // What the host does not run yet, named.
    std::string problem;
    if (role == ModuleRole::Instrument) problem = "it is an instrument";
    else if (role == ModuleRole::EventProcessor) problem = "it processes notes or MIDI";
    else if (d.outputChannels != kChannels)
        problem = "it has " + std::to_string(d.outputChannels) + " output channels, not a stereo output";
    else if (d.inputChannels != 0 && d.inputChannels != kChannels)
        problem = "it has " + std::to_string(d.inputChannels) + " input channels, not a stereo input";
    if (!problem.empty())
        return fail(ModuleLoadError::LoadFailed,
                    std::string("Isolated runs ") + what + "s with a stereo output and a stereo input or none, for now (no "
                    "notes or MIDI reach the isolated host yet), and " + problem + "; choose Trusted to run this one.");

    if (!fillDescriptor(*component))
        return fail(ModuleLoadError::InvalidDescriptor, "The component's description is invalid.");
    return component;
}

std::shared_ptr<IsolatedComponent> copyIsolatedComponent(const IsolatedComponent& from) {
    auto copy = std::make_shared<IsolatedComponent>();
    copy->libraryPath = from.libraryPath;
    copy->hostPath = from.hostPath;
    copy->sha256 = from.sha256;
    copy->format = from.format;
    copy->described = from.described;
    // A start that timed out live stays timed out in the render: its instances fail at once, never waiting again.
    copy->loadTimedOut.store(from.loadTimedOut.load(std::memory_order_relaxed), std::memory_order_relaxed);
    if (!fillDescriptor(*copy)) return {};
    return copy;
}

std::unique_ptr<ModuleProcessor> createIsolatedModule(const std::shared_ptr<void>& owner) noexcept {
    try {
        return std::make_unique<IsolatedModuleProcessor>(owner);
    } catch (...) {
        return {};
    }
}

IsolatedModuleProcessor::IsolatedModuleProcessor(std::shared_ptr<void> owner)
    : owner_(std::move(owner)), component_(static_cast<const IsolatedComponent*>(owner_.get())),
      descriptor_(component_->descriptor) {
    const ModuleDescriptor& d = component_->descriptor;
    applied_.store(d.latencyFrames, std::memory_order_relaxed);
    reported_.store(d.latencyFrames, std::memory_order_relaxed);
    lastSent_.resize(d.parameterCount);
    for (uint32_t k = 0; k < d.parameterCount; ++k) lastSent_[k] = static_cast<float>(d.parameters[k].defaultValue);
    events_.resize(std::size_t{d.parameterCount} * kEventsPerParameter);
    std::lock_guard<std::mutex> lock(gLiveMutex);
    gLive.push_back(this);
}

IsolatedModuleProcessor::~IsolatedModuleProcessor() {
    deactivate();
    std::lock_guard<std::mutex> lock(gLiveMutex);
    gLive.erase(std::remove(gLive.begin(), gLive.end(), this), gLive.end());
}

void IsolatedModuleProcessor::setInitialParameters(const double* values, uint32_t count) noexcept {
    try {
        const ModuleDescriptor& d = component_->descriptor;
        initial_.clear();
        for (uint32_t k = 0; k < count && k < d.parameterCount; ++k)
            if (std::isfinite(values[k])) initial_.emplace_back(std::string(d.parameters[k].id), values[k]);
    } catch (...) {
        initial_.clear();  // the defaults, then the first block's events
    }
}

bool IsolatedModuleProcessor::activate(double sampleRate, uint32_t maxFrames) noexcept {
    deactivate();
    if (maxFrames == 0 || maxFrames > kMaxBlock) return false;  // the events list is sized for the chain's blocks
    IsolatedComponent& component = *static_cast<IsolatedComponent*>(owner_.get());
    if (component.loadTimedOut.load(std::memory_order_relaxed)) return false;  // another instance's start timed out
    // A place among the live hosts, or among the offline renders' (an export never takes playback's places).
    const IsolatedLimits l = limits();
    const bool offline = buildingOffline();
    std::atomic<uint32_t>& hosts = offline ? gOfflineHosts : gLiveHosts;
    if (hosts.fetch_add(1, std::memory_order_relaxed) >= (offline ? l.maxOfflineHosts : l.maxLiveHosts)) {
        hosts.fetch_sub(1, std::memory_order_relaxed);
        if (offline) tOfflineCapRefused = true;
        return false;
    }
    counted_ = true;
    countedOffline_ = offline;
    try {
        IsolatedConfig config = baseConfig(component, component.descriptor.id, sampleRate);
        config.initialParameters = initial_;
        config.offline = offline;
        // The project build's budget: what is left of it bounds this start's waits.
        bool clamped = false;
        if (tBudgetSet) {
            const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(tBudgetEnd - std::chrono::steady_clock::now()).count();
            if (left <= 0) {
                deactivate();
                return false;
            }
            const auto ms = static_cast<uint32_t>(std::min<long long>(left, 0xffffffffll));
            clamped = ms < config.loadTimeoutMs;
            config.loadTimeoutMs = std::min(config.loadTimeoutMs, ms);
            config.controlTimeoutMs = std::min(config.controlTimeoutMs, ms);
        }
        auto host = std::make_unique<IsolatedProcessor>();
        std::string error;
        if (!host->start(config, &error)) {
            if (!clamped && timedOut(error)) component.loadTimedOut.store(true, std::memory_order_relaxed);
            deactivate();
            return false;
        }
        // The description must still be the component registered (the host checked the file's hash too).
        if (!(host->descriptor() == component.described)) {
            host->stop();
            deactivate();
            return false;
        }
        {
            // The last state this instance kept (an earlier activate's), before the first block.
            std::lock_guard<std::mutex> lock(stateMutex_);
            if (haveState_) host->loadState(state_.data(), state_.size(), stateVersion_, &error);
        }
        // What the host holds now: the first block sends only what differs from it.
        for (uint32_t k = 0; k < lastSent_.size(); ++k) lastSent_[k] = host->parameterValue(k);
        takeLatency(*host);  // the latency at this rate with that state, before the compensation reads it
        offline_ = buildingOffline();
        std::lock_guard<std::mutex> lock(hostMutex_);
        host_ = std::move(host);
        return true;
    } catch (...) {
        host_.reset();
        deactivate();
        return false;
    }
}

void IsolatedModuleProcessor::deactivate() noexcept {
    std::unique_ptr<IsolatedProcessor> host;
    {
        std::lock_guard<std::mutex> lock(hostMutex_);
        host = std::move(host_);
    }
    if (host) host->stop();
    if (counted_) {
        (countedOffline_ ? gOfflineHosts : gLiveHosts).fetch_sub(1, std::memory_order_relaxed);
        counted_ = false;
    }
}

void IsolatedModuleProcessor::reset() noexcept {
    if (host_) host_->reset();
}

bool IsolatedModuleProcessor::process(const AudioProcessBlock& block) noexcept {
    if (!host_ || !audioProcessBlockValid(block) || block.frames > kMaxBlock ||
        block.output.channelCount != kChannels || (block.input.channelCount != 0 && block.input.channelCount != kChannels))
        return false;
    static constexpr float kZeros[kMaxBlock] = {};
    const float* silent[kChannels] = {kZeros, kZeros};
    const float* const* in = block.input.channelCount ? block.input.channels : silent;
    // Changed values in frame order: a constant at frame 0; a value that moves within the block (per-frame samples)
    // every kIsolatedEventSpacing frames (at most kEventsPerParameter a parameter: the events list's room).
    uint32_t n = 0;
    if (block.parameters) {
        const uint32_t count = std::min<uint32_t>(block.parameterCount, static_cast<uint32_t>(lastSent_.size()));
        for (uint32_t f = 0; f < block.frames; f += kIsolatedEventSpacing)
            for (uint32_t k = 0; k < count; ++k) {
                const ParameterValue& pv = block.parameters[k];
                if (f && !pv.samples) continue;
                const float v = static_cast<float>(pv.samples ? pv.samples[f] : pv.value);
                if (!std::isfinite(v) || v == lastSent_[k]) continue;
                events_[n++] = parameterEvent(f, k, v);
                lastSent_[k] = v;  // one the ring could not take is sent again by IsolatedProcessor
            }
    }
    if (offline_) host_->processWaiting(in, block.output.channels, kChannels, block.frames, kIsolatedOfflineWaitUs,
                                        events_.data(), n);
    else host_->process(in, block.output.channels, kChannels, block.frames, events_.data(), n);
    return true;
}

uint32_t IsolatedModuleProcessor::stateVersion() const noexcept {
    std::lock_guard<std::mutex> lock(stateMutex_);
    return stateVersion_;
}

bool IsolatedModuleProcessor::saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept {
    written = 0;
    try {
        std::lock_guard<std::mutex> lock(stateMutex_);
        if (host_ && host_->state() == HostState::Running) {
            std::vector<uint8_t> bytes;
            uint32_t version = 1;
            std::string error;
            if (!host_->saveState(&bytes, &version, &error)) return false;
            state_ = std::move(bytes);
            stateVersion_ = version;
            haveState_ = true;
        } else if (!haveState_) {
            return false;  // no host to ask, and nothing kept
        }
        if (state_.size() > capacity || (!state_.empty() && !destination)) return false;
        if (!state_.empty()) std::copy(state_.begin(), state_.end(), destination);
        written = static_cast<uint32_t>(state_.size());
        return true;
    } catch (...) {
        return false;
    }
}

bool IsolatedModuleProcessor::loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept {
    if (!host_ || (size && !source)) return false;
    try {
        std::string error;
        if (!host_->loadState(source, size, version, &error)) return false;
        takeLatency(*host_);  // a latency the state sets (a project's state, loaded right after activate)
        std::lock_guard<std::mutex> lock(stateMutex_);
        state_.assign(source, source + size);
        stateVersion_ = version;
        haveState_ = true;
        return true;
    } catch (...) {
        return false;
    }
}

void IsolatedModuleProcessor::takeLatency(IsolatedProcessor& host) noexcept {
    uint32_t frames = 0;
    std::string error;
    try {
        if (!host.latency(&frames, &error, kIsolatedLatencyPollMs)) return;
    } catch (...) {
        return;
    }
    const uint32_t total = frames + kIsolatedLatencyFrames;  // frames is at most kMaxDescribedLatency
    descriptor_.latencyFrames = total;
    applied_.store(total, std::memory_order_relaxed);
    reported_.store(total, std::memory_order_relaxed);
}

bool IsolatedModuleProcessor::pollLatencies(const std::vector<const void*>& owners) {
    bool changed = false;
    std::lock_guard<std::mutex> live(gLiveMutex);
    for (IsolatedModuleProcessor* p : gLive) {
        if (std::find(owners.begin(), owners.end(), p->owner_.get()) == owners.end()) continue;
        std::lock_guard<std::mutex> lock(p->hostMutex_);
        if (!p->host_ || p->host_->state() != HostState::Running) continue;
        uint32_t frames = 0;
        std::string error;
        if (!p->host_->latency(&frames, &error, kIsolatedLatencyPollMs)) continue;
        const uint32_t total = frames + kIsolatedLatencyFrames;
        p->reported_.store(total, std::memory_order_relaxed);
        if (total != p->applied_.load(std::memory_order_relaxed)) changed = true;
    }
    return changed;
}

uint32_t IsolatedModuleProcessor::refreshLatencies(const std::vector<const void*>& owners) {
    uint32_t changed = 0;
    std::lock_guard<std::mutex> live(gLiveMutex);
    for (IsolatedModuleProcessor* p : gLive) {
        if (std::find(owners.begin(), owners.end(), p->owner_.get()) == owners.end()) continue;
        const uint32_t total = p->reported_.load(std::memory_order_relaxed);
        if (total == p->applied_.load(std::memory_order_relaxed)) continue;
        p->descriptor_.latencyFrames = total;
        p->applied_.store(total, std::memory_order_relaxed);
        ++changed;
    }
    return changed;
}

void IsolatedModuleProcessor::allowTestFaultsForTest(bool on) noexcept { gTestFaults.store(on, std::memory_order_relaxed); }

std::vector<IsolatedModuleProcessor*> IsolatedModuleProcessor::liveForTest() {
    std::lock_guard<std::mutex> lock(gLiveMutex);
    return gLive;
}

bool IsolatedModuleProcessor::waitForHostsForTest(uint32_t timeoutMs) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    for (IsolatedModuleProcessor* p : liveForTest()) {
        IsolatedProcessor* h = p->host_.get();
        if (!h) continue;
        // Answered: the last block's answer waits in ring 1, or its own process() already took it (a quick host).
        // Not merely "an answer is waiting": a slow host (sanitizers, a busy machine) may have answered only older
        // blocks, and the test's next callback would then miss the rest.
        const AudioSide& x = h->exchange();
        while (h->state() == HostState::Running && x.lastBlockSent() && !x.lastBlockAnswered()) {
            if (std::chrono::steady_clock::now() > deadline) return false;
            std::this_thread::sleep_for(std::chrono::microseconds(20));
        }
    }
    return true;
}

}  // namespace caw::isolation

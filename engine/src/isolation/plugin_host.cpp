// The isolated plug-in host process's body: attach the ring, answer control requests, run the component's or plug-in's audio.
#include "isolation/plugin_host.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <system_error>
#include <thread>
#include <vector>

#include "caw/module.hpp"
#include "isolation/block_exchange.h"
#include "isolation/control_protocol.h"
#include "isolation/host_process.h"
#include "isolation/shm_region.h"
#include "isolation/wake.h"
#include "module_registry.h"
#include "isolation/host_parameters.h"
#include "thread_tuning.h"
#if CAW_PLUGIN_LOADER
#include "plugin_loader.h"
#endif

namespace caw::isolation {

namespace {

constexpr int kBadStart = 2;  // the exit code for bad arguments or a malformed control stream
// How often the main thread does a plug-in's idle work (its main-thread callbacks): on a deadline it checks after
// every request and between them, however many requests come.
constexpr auto kIdleEvery = std::chrono::milliseconds(50);

#if CAW_PLUGIN_LOADER
// The loader's format for a third-party file's LoadFormat (Clap, Vst3 or Lv2; the caller checked it is one).
PluginFormat pluginFormatOf(uint32_t format) {
    if (format == static_cast<uint32_t>(LoadFormat::Vst3)) return PluginFormat::Vst3;
    if (format == static_cast<uint32_t>(LoadFormat::Lv2)) return PluginFormat::Lv2;
    return PluginFormat::Clap;
}
#endif

constexpr const char* kNeedsSha256 = "a plug-in opens only with the engine's SHA-256 of the file (64 hex digits)";

// A SHA-256 as the engine's scan gives it: 64 hex digits.
bool isSha256(const std::string& s) {
    if (s.size() != kMaxControlSha256) return false;
    for (const char c : s)
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) return false;
    return true;
}

class PluginHost {
public:
    int run(int argc, char** argv);

private:
    bool parse(int argc, char** argv);
    bool reply(uint32_t requestId, ControlStatus status, uint64_t value, const std::string& text,
               const ControlWriter& body);
    ControlStatus handle(const ControlHeader& h, const std::vector<unsigned char>& payload, uint64_t* value,
                         std::string* text, ControlWriter* body, bool* quit);
    ControlStatus load(ControlReader& r, std::string* text);
    ControlStatus list(ControlReader& r, uint64_t* value, std::string* text, ControlWriter* body);
    // Load's plug-in half: the file opened (PluginFile), the instance made (an offline render's: runOffline),
    // activated once for its latency.
    ControlStatus loadPlugin(LoadFormat format, const std::string& path, const std::string& id,
                             const std::string& sha256, double rate, uint32_t frames, bool offline, std::string* text);
    // Main thread: a plug-in's idle work, then its latency read again (latency_). True when the latency changed.
    bool idle();
    bool isPlugin() const noexcept;
    ControlStatus prepare(ControlReader& r, std::string* text);
    ControlStatus describe(ControlReader& r, uint64_t* value, std::string* text, ControlWriter* body);
    ControlStatus stateSave(ControlReader& r, uint64_t* value, std::string* text, ControlWriter* body);
    ControlStatus stateRead(ControlReader& r, ControlWriter* body);
    ControlStatus stateLoad(ControlType type, ControlReader& r, std::string* text);
    ControlStatus setParameters(ControlReader& r);
    bool startAudio(std::string* text);
    void slowStateForTest() {
        if (testMode_ == "slow-state") std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    void stopAudio();
    void release();
    void audioLoop();
    uint32_t processBlock(const BlockView& in, const SlotWriter& out);

    NativeHandle regionHandle_ = invalidHandle();
    NativeHandle controlIn_ = invalidHandle();
    NativeHandle controlOut_ = invalidHandle();
    NativeHandle wakeHandle_ = invalidHandle();
    bool haveRegion_ = false, haveIn_ = false, haveOut_ = false, haveWake_ = false;
    bool allowFaults_ = false;
    // Tests only, with --allow-test-faults: --test-mode hang-load (Load never answers), nul-load-error (Load fails
    // with a reason holding a NUL byte and a cut UTF-8 character), scribble-header (a Crash fault first changes the
    // region's header, as a hostile host could), bad-describe (Describe gives a parameter a NaN default), huge-state
    // (StateSave claims a state over kMaxIsolatedStateBytes), slow-describe (200 more parameters, one a page, each
    // page 30 ms late), slow-state (each state request answered 100 ms late).
    std::string testMode_;

    ShmRegion region_;
    WakeEvent wake_;
    HostSide side_;
    ControlChannel channel_;
    ModuleRegistry registry_;  // before the processor: it outlives it (the library stays loaded)
#if CAW_PLUGIN_LOADER
    std::unique_ptr<PluginFile> pluginFile_;  // a plug-in's file, before the processor: it outlives it
#endif
    std::unique_ptr<ModuleProcessor> processor_;
    double sampleRate_ = 48000.0;
    uint32_t latency_ = 0;  // the loaded component's latency now (Latency): main thread
    uint32_t maxFrames_ = 0;
    uint32_t channels_ = 0;
    std::vector<float> zeros_;  // an input channel the engine did not send
    std::thread audio_;
    std::atomic<bool> stop_{false};
    std::atomic<uint32_t> fault_{0};
    std::atomic<uint32_t> faultArg_{0};
    uint32_t pendingFault_ = 0;  // the main thread's: a TestFault to arm once its reply is out
    uint32_t pendingArg_ = 0;

    // The loaded component's description (Describe), made at Load; describeError_ when it cannot be described.
    IsolatedDescriptor described_;
    std::string describeError_;
    // Parameters, in descriptor order (host_parameters.h): the main thread's before Prepare (SetParameters) and the
    // audio thread's while it runs. eventScratch_ holds a block's checked events (at most the ring's).
    HostParameters params_;
    std::vector<BlockEvent> eventScratch_;
    // State: the last StateSave's bytes (read by StateRead), a StateLoad being received, and one received before
    // Prepare (loaded right after activate).
    std::vector<uint8_t> saved_;
    std::vector<uint8_t> loading_;
    uint64_t loadSize_ = 0, loadReceived_ = 0;
    uint32_t loadVersion_ = 0;
    bool loadActive_ = false;
    std::vector<uint8_t> pendingState_;
    uint32_t pendingStateVersion_ = 0;
    bool havePendingState_ = false;
};

bool PluginHost::parse(int argc, char** argv) {
    for (int i = 1; i < argc; ++i) {
        const std::string a = argv[i];
        const char* v = i + 1 < argc ? argv[i + 1] : nullptr;
        auto take = [&](NativeHandle* out, bool* have) {
            if (!v || *have || !parseHandle(v, out)) return false;
            *have = true;
            ++i;
            return true;
        };
        bool ok;
        if (a == "--region") ok = take(&regionHandle_, &haveRegion_);
        else if (a == "--control-in") ok = take(&controlIn_, &haveIn_);
        else if (a == "--control-out") ok = take(&controlOut_, &haveOut_);
        else if (a == "--wake") ok = take(&wakeHandle_, &haveWake_);
        else if (a == "--allow-test-faults") ok = !allowFaults_ && (allowFaults_ = true);
        else if (a == "--test-mode" && v && testMode_.empty() &&
                 (std::strcmp(v, "hang-load") == 0 || std::strcmp(v, "nul-load-error") == 0 ||
                  std::strcmp(v, "scribble-header") == 0 || std::strcmp(v, "bad-describe") == 0 ||
                  std::strcmp(v, "huge-state") == 0 || std::strcmp(v, "slow-describe") == 0 ||
                  std::strcmp(v, "slow-state") == 0)) {
            testMode_ = v;
            ++i;
            ok = true;
        }
        else ok = false;
        if (!ok) {
            std::fprintf(stderr, "caw_plugin_host: bad argument '%s'\n", a.c_str());
            return false;
        }
    }
    if (!testMode_.empty() && !allowFaults_) {
        std::fprintf(stderr, "caw_plugin_host: --test-mode needs --allow-test-faults\n");
        return false;
    }
    if (!haveRegion_ || !haveIn_ || !haveOut_) {
        std::fprintf(stderr, "caw_plugin_host: needs --region, --control-in and --control-out\n");
        return false;
    }
    return true;
}

bool PluginHost::reply(uint32_t requestId, ControlStatus status, uint64_t value, const std::string& text,
                       const ControlWriter& body) {
    // A Reply with a body has no text (kMaxReplyBody counts on it); a refusal has no body.
    const bool withBody = status == ControlStatus::Ok && !body.bytes().empty();
    ControlWriter w;
    w.u32(static_cast<uint32_t>(status));
    w.u64(value);
    w.str(withBody ? std::string() : safeReplyText(text), kMaxReplyText);
    if (withBody) w.raw(body.bytes().data(), body.bytes().size());
    const auto frame = encodeFrame(ControlType::Reply, requestId, w);
    return !frame.empty() && channel_.writeAll(frame.data(), frame.size()) == ControlChannel::Io::Ok;
}

ControlStatus PluginHost::load(ControlReader& r, std::string* text) {
    const std::string path = r.str(kMaxControlPath);
    const std::string id = r.str(kMaxControlId);
    const std::string sha256 = r.str(kMaxControlSha256);
    const uint32_t format = r.u32();
    const double rate = r.f64();
    const uint32_t frames = r.u32();
    const uint32_t flags = r.u32();
    if (!r.done() || path.empty() || id.empty() || format > static_cast<uint32_t>(LoadFormat::Lv2) ||
        (flags & ~kLoadOffline) != 0)
        return ControlStatus::BadMessage;
    if (format == static_cast<uint32_t>(LoadFormat::Component)) {
        if (!sha256.empty() && sha256.size() != kMaxControlSha256) return ControlStatus::BadMessage;
    } else if (!isSha256(sha256)) {
        *text = kNeedsSha256;  // a plug-in is never opened without the check against the engine's scan
        return ControlStatus::LoadFailed;
    }
    if (processor_) return ControlStatus::WrongState;
    if (testMode_ == "hang-load")
        for (;;) std::this_thread::sleep_for(std::chrono::seconds(1));  // until the engine kills this process
    if (testMode_ == "nul-load-error") {
        *text = std::string("bad\0name ", 9) + std::string(kMaxReplyText, 'x') + "\xe2\x82\xac";
        return ControlStatus::LoadFailed;
    }
    uint32_t latency = 0;
    if (format != static_cast<uint32_t>(LoadFormat::Component)) {
        const ControlStatus status = loadPlugin(static_cast<LoadFormat>(format), path, id, sha256, rate, frames,
                                                (flags & kLoadOffline) != 0, text);
        if (status != ControlStatus::Ok) return status;
        latency = processor_->descriptor().latencyFrames;  // as the plug-in reported it, activated at the rate
    } else {
        // The file the engine scanned and the user trusted, or nothing: compared before the library is opened.
        const ModuleLoadResult result =
            registry_.loadSharedLibrary(path, id, NativeModuleTrust::Trusted, false, {}, sha256);
        if (!result.success) {
            *text = result.message;
            return ControlStatus::LoadFailed;
        }
        processor_ = registry_.create(id);
        if (!processor_) {
            *text = "the component did not create an instance";
            return ControlStatus::LoadFailed;
        }
        latency = processor_->descriptor().latencyFrames;
    }
    // The description the engine asks for (Describe), and a resolver per parameter.
    const ModuleDescriptor& d = processor_->descriptor();
    IsolatedDescriptor& out = described_;
    out = IsolatedDescriptor{};
    out.id = std::string(d.id);
    out.name = safeReplyText(std::string(d.name), kMaxDescribedName);
    out.role = static_cast<uint32_t>(d.role);
    out.version = d.version;
    for (uint32_t i = 0; i < d.portCount; ++i) {
        const PortDescriptor& port = d.ports[i];
        if (port.type != PortType::Audio) continue;
        (port.input ? out.inputChannels : out.outputChannels) += portChannelCount(port);
    }
    out.latencyFrames = latency;
    latency_ = latency;
    out.tailFrames = d.tailFrames;
    out.maxStateBytes = static_cast<uint32_t>(std::min<uint64_t>(d.maxStateBytes, kMaxIsolatedStateBytes));
    params_.configure(d.parameters, d.parameterCount);
    for (uint32_t i = 0; i < d.parameterCount; ++i) {
        const ParameterDescriptor& p = d.parameters[i];
        DescribedParameter q;
        q.id = std::string(p.id);
        if (q.id.size() > kMaxDescribedName && describeError_.empty())
            describeError_ = "a parameter id over " + std::to_string(kMaxDescribedName) + " bytes";
        q.name = safeReplyText(std::string(p.name), kMaxDescribedName);
        q.unit = safeReplyText(std::string(p.unit), kMaxDescribedUnit);
        q.minimum = p.minimum;
        q.maximum = p.maximum;
        q.defaultValue = p.defaultValue;
        q.step = p.step;
        q.curve = static_cast<uint32_t>(p.curve);
        q.smoothingFrames = p.smoothingFrames;
        q.flags = (p.automatable ? kDescribedAutomatable : 0u) | (p.modulatable ? kDescribedModulatable : 0u) |
                  (p.midiMappable ? kDescribedMidiMappable : 0u);
        q.choiceCount = p.choiceCount;
        out.parameters.push_back(std::move(q));
    }
    if (d.parameterCount > kMaxDescribedParameters && describeError_.empty()) describeError_ = "too many parameters";
    if (testMode_ == "slow-describe")
        for (uint32_t i = 0; i < 200; ++i) {
            DescribedParameter q;
            q.id = "pad" + std::to_string(i);
            out.parameters.push_back(q);
        }
    if (testMode_ == "bad-describe") {
        DescribedParameter q;
        q.id = "nan";
        q.defaultValue = std::nan("");
        out.parameters.push_back(q);
    }
    return ControlStatus::Ok;
}

ControlStatus PluginHost::loadPlugin(LoadFormat format, const std::string& path, const std::string& id,
                                     const std::string& sha256, double rate, uint32_t frames, bool offline,
                                     std::string* text) {
#if CAW_PLUGIN_LOADER
    if (!std::isfinite(rate) || rate < 1000.0 || rate > 1536000.0 || frames == 0 || frames > side_.params().frames)
        return ControlStatus::BadMessage;
    if (pluginFile_) return ControlStatus::WrongState;
    // Scanned, checked against the engine's SHA-256 and opened as the loader's Trusted path does (PluginFile).
    PluginLoadResult opened;
    pluginFile_ = PluginFile::open(path, pluginFormatOf(static_cast<uint32_t>(format)), sha256, opened);
    if (!pluginFile_) {
        *text = opened.message;
        return ControlStatus::LoadFailed;
    }
    std::string why;
    processor_ = pluginFile_->create(id, why);
    auto refuse = [&](std::string reason) {
        processor_.reset();
        pluginFile_.reset();
        *text = std::move(reason);
        return ControlStatus::LoadFailed;
    };
    if (!processor_) return refuse("the plug-in " + id + " could not be made: " + why);
    if (offline) PluginFile::runOffline(*processor_);  // an export's: worker jobs done at once, in the block
    // Notes and MIDI do not reach the host yet (no event kind carries them): an instrument or a note effect is refused.
    if (processor_->usesProcessPorts())
        return refuse("it takes notes or MIDI (an instrument or a note effect), which the isolated host does not pass "
                      "yet; choose Trusted to run it");
    // Activated once at the engine's rate for the latency it reports (the description's), as the Trusted path does.
    if (!processor_->activate(rate, frames)) return refuse("the plug-in refused to activate");
    processor_->deactivate();
    return ControlStatus::Ok;
#else
    (void)format, (void)path, (void)id, (void)sha256, (void)rate, (void)frames, (void)offline;
    *text = "this host was built without plug-in hosting";
    return ControlStatus::Unsupported;
#endif
}

ControlStatus PluginHost::list(ControlReader& r, uint64_t* value, std::string* text, ControlWriter* body) {
    const std::string path = r.str(kMaxControlPath);
    const std::string sha256 = r.str(kMaxControlSha256);
    const uint32_t format = r.u32();
    if (!r.done() || path.empty() ||
        format == static_cast<uint32_t>(LoadFormat::Component) || format > static_cast<uint32_t>(LoadFormat::Lv2))
        return ControlStatus::BadMessage;
    if (!isSha256(sha256)) {
        *text = kNeedsSha256;
        return ControlStatus::LoadFailed;
    }
    if (processor_) return ControlStatus::WrongState;
#if CAW_PLUGIN_LOADER
    // Opened as Load opens it, listed, and closed again.
    PluginLoadResult opened;
    std::unique_ptr<PluginFile> file = PluginFile::open(path, pluginFormatOf(format), sha256, opened);
    if (!file) {
        *text = opened.message;
        return ControlStatus::LoadFailed;
    }
    std::vector<ListedPlugin> plugins;
    std::vector<std::string> skipped;
    for (const LoadedPlugin& p : opened.plugins) {
        if (p.id.size() > kMaxControlId) skipped.push_back("a plug-in id over " + std::to_string(kMaxControlId) + " bytes");
        else plugins.push_back({p.id, p.name, p.vendor});
    }
    for (const std::string& why : opened.skipped) skipped.push_back(why);
    if (plugins.size() > kMaxListedPlugins) {
        *text = "the file holds more than " + std::to_string(kMaxListedPlugins) + " plug-ins";
        return ControlStatus::Unsupported;
    }
    if (skipped.size() > kMaxListedSkipped) skipped.resize(kMaxListedSkipped);
    if (!encodeList(plugins, skipped, body)) {
        *body = ControlWriter{};
        *text = "the file's listing does not fit a frame";
        return ControlStatus::Unsupported;
    }
    *value = plugins.size();
    return ControlStatus::Ok;
#else
    (void)value, (void)body;
    *text = "this host was built without plug-in hosting";
    return ControlStatus::Unsupported;
#endif
}

bool PluginHost::isPlugin() const noexcept {
#if CAW_PLUGIN_LOADER
    return pluginFile_ && processor_;
#else
    return false;
#endif
}

bool PluginHost::idle() {
#if CAW_PLUGIN_LOADER
    // A plug-in's main-thread callbacks (CLAP's request_callback, VST3's restarts), then the latency it reports now:
    // the engine asks for it (Latency) and compensates a change.
    if (!isPlugin()) return false;
    PluginFile::idle(*processor_);  // a restart the plug-in asked for is done there, its audio thread kept out
    if (const std::string problem = PluginFile::takeRestartProblem(*processor_); !problem.empty())
        std::fprintf(stderr, "caw_plugin_host: %s\n", problem.c_str());
    const uint32_t now = processor_->descriptor().latencyFrames;
    if (now == latency_) return false;
    latency_ = now;
    return true;
#else
    return false;
#endif
}

ControlStatus PluginHost::describe(ControlReader& r, uint64_t* value, std::string* text, ControlWriter* body) {
    const uint32_t first = r.u32();
    if (!r.done()) return ControlStatus::BadMessage;
    if (!processor_) return ControlStatus::WrongState;
    if (!describeError_.empty()) {
        *text = describeError_;
        return ControlStatus::Unsupported;
    }
    if (first > described_.parameters.size()) return ControlStatus::BadMessage;
    uint32_t count = 0;
    const bool slow = testMode_ == "slow-describe";
    if (slow) std::this_thread::sleep_for(std::chrono::milliseconds(30));
    if (!encodeDescribePage(described_, first, body, &count, slow ? 1u : 0xffffffffu)) {
        *text = "the description does not fit a frame";
        return ControlStatus::Unsupported;
    }
    *value = described_.parameters.size();
    return ControlStatus::Ok;
}

ControlStatus PluginHost::stateSave(ControlReader& r, uint64_t* value, std::string* text, ControlWriter* body) {
    if (!r.done()) return ControlStatus::BadMessage;
    if (!processor_) return ControlStatus::WrongState;
    // Safe while the audio runs (ModuleProcessor::saveState's contract).
    saved_.assign(described_.maxStateBytes, 0);
    uint32_t written = 0;
    if (!processor_->saveState(saved_.data(), static_cast<uint32_t>(saved_.size()), written) ||
        written > saved_.size()) {
        saved_.clear();
        *text = "the component did not save its state";
        return ControlStatus::StateFailed;
    }
    saved_.resize(written);
    *value = testMode_ == "huge-state" ? kMaxIsolatedStateBytes + 1 : written;
    body->u32(processor_->stateVersion());
    return ControlStatus::Ok;
}

ControlStatus PluginHost::stateRead(ControlReader& r, ControlWriter* body) {
    const uint64_t offset = r.u64();
    const uint32_t most = r.u32();
    if (!r.done() || most == 0 || most > kMaxStateChunk || offset > saved_.size()) return ControlStatus::BadMessage;
    const std::size_t n = std::min<std::size_t>(most, saved_.size() - offset);
    if (n) body->raw(saved_.data() + offset, n);
    return ControlStatus::Ok;
}

ControlStatus PluginHost::stateLoad(ControlType type, ControlReader& r, std::string* text) {
    if (type == ControlType::StateLoadBegin) {
        const uint64_t size = r.u64();
        const uint32_t version = r.u32();
        if (!r.done()) return ControlStatus::BadMessage;
        if (!processor_) return ControlStatus::WrongState;
        loadActive_ = false;
        if (size > described_.maxStateBytes) {
            *text = "a state over the component's maxStateBytes";
            return ControlStatus::StateFailed;
        }
        loading_.assign(size, 0);
        loadSize_ = size;
        loadReceived_ = 0;
        loadVersion_ = version;
        loadActive_ = true;
        return ControlStatus::Ok;
    }
    if (type == ControlType::StateLoadData) {
        const uint64_t offset = r.u64();
        const std::size_t n = r.remaining();
        if (!r.ok()) return ControlStatus::BadMessage;
        if (!loadActive_) return ControlStatus::WrongState;
        if (offset != loadReceived_ || n == 0 || n > kMaxStateChunk || n > loadSize_ - loadReceived_) {
            loadActive_ = false;
            return ControlStatus::BadMessage;
        }
        std::memcpy(loading_.data() + offset, r.rest(), n);
        loadReceived_ += n;
        return ControlStatus::Ok;
    }
    // StateLoadEnd
    if (!r.done()) return ControlStatus::BadMessage;
    if (!loadActive_ || loadReceived_ != loadSize_) {
        loadActive_ = false;
        *text = "the state's bytes did not all come";
        return ControlStatus::StateFailed;
    }
    loadActive_ = false;
    if (!audio_.joinable()) {  // before Prepare: loaded right after the component activates
        pendingState_ = std::move(loading_);
        pendingStateVersion_ = loadVersion_;
        havePendingState_ = true;
        loading_.clear();
        return ControlStatus::Ok;
    }
    bool ok;
    if (isPlugin()) {
        // A CLAP or VST3 plug-in loads state on its main thread while it processes (both formats allow it; the
        // adapters send every parameter value again after it, as the Trusted path relies on): the audio goes on.
        ok = processor_->loadState(loading_.data(), static_cast<uint32_t>(loading_.size()), loadVersion_);
        idle();  // a latency the state sets
    } else {
        // A component: the loop pauses for the load (its process never runs beside loadState).
        stopAudio();
        ok = processor_->loadState(loading_.data(), static_cast<uint32_t>(loading_.size()), loadVersion_);
        if (!startAudio(text)) {
            loading_.clear();
            return ControlStatus::StateFailed;  // no audio thread: the engine's heartbeat watch restarts
        }
    }
    loading_.clear();
    if (!ok) {
        *text = "the component refused the state";
        return ControlStatus::StateFailed;
    }
    return ControlStatus::Ok;
}

ControlStatus PluginHost::setParameters(ControlReader& r) {
    const uint32_t first = r.u32();
    const uint32_t count = r.u32();
    if (!r.ok() || count > r.remaining() / 4 || first > params_.count() || count > params_.count() - first)
        return ControlStatus::BadMessage;
    std::vector<float> v(count);
    for (float& x : v) x = r.f32();
    if (!r.done()) return ControlStatus::BadMessage;
    for (const float x : v)
        if (!std::isfinite(x)) return ControlStatus::BadMessage;
    if (!processor_ || audio_.joinable()) return ControlStatus::WrongState;
    for (uint32_t i = 0; i < count; ++i) params_.setInitial(first + i, v[i]);
    return ControlStatus::Ok;
}

ControlStatus PluginHost::prepare(ControlReader& r, std::string* text) {
    const double rate = r.f64();
    const uint32_t frames = r.u32();
    const uint32_t channels = r.u32();
    if (!r.done()) return ControlStatus::BadMessage;
    if (!processor_ || audio_.joinable()) return ControlStatus::WrongState;
    const RingParams& p = side_.params();
    if (!std::isfinite(rate) || rate < 1000.0 || rate > 1536000.0 || frames == 0 || frames > p.frames ||
        channels == 0 || channels > p.channels) {
        *text = "prepare: a value out of range or over the ring";
        return ControlStatus::PrepareFailed;
    }
    if (!processor_->activate(rate, frames)) {
        *text = "the component refused to activate";
        return ControlStatus::PrepareFailed;
    }
    if (havePendingState_) {
        havePendingState_ = false;
        const bool ok = processor_->loadState(pendingState_.data(), static_cast<uint32_t>(pendingState_.size()),
                                              pendingStateVersion_);
        pendingState_.clear();
        if (!ok) {
            processor_->deactivate();
            *text = "the component refused the saved state";
            return ControlStatus::StateFailed;
        }
    }
    idle();  // a plug-in's latency at this rate, with the state just loaded (Latency reports it)
    sampleRate_ = rate;
    maxFrames_ = frames;
    channels_ = channels;
    zeros_.assign(frames, 0.0f);
    params_.prepare(frames, p.events);
    eventScratch_.assign(p.events, BlockEvent{});
    // Blocks the engine queued before this host ran (a restart: the crashed host's backlog) are stale; their
    // parameter values are older than what SetParameters just gave, so they are skipped, not played.
    side_.skipPending();
    if (!startAudio(text)) {
        processor_->deactivate();
        return ControlStatus::PrepareFailed;
    }
    return ControlStatus::Ok;
}

bool PluginHost::startAudio(std::string* text) {
    stop_.store(false, std::memory_order_relaxed);
    try {
        audio_ = std::thread([this] { audioLoop(); });
    } catch (const std::system_error&) {
        *text = "the host could not start its audio thread";
        return false;
    }
    return true;
}

void PluginHost::stopAudio() {
    stop_.store(true, std::memory_order_release);
    audio_.join();
}

void PluginHost::release() {
    if (audio_.joinable()) {
        stopAudio();
        processor_->deactivate();
    }
}

ControlStatus PluginHost::handle(const ControlHeader& h, const std::vector<unsigned char>& payload, uint64_t* value,
                                 std::string* text, ControlWriter* body, bool* quit) {
    ControlReader r(payload.data(), payload.size());
    if (h.version != kControlVersion) {
        *value = kControlVersion;
        return ControlStatus::Unsupported;
    }
    switch (static_cast<ControlType>(h.type)) {
    case ControlType::Hello: {
        const uint16_t version = r.u16();
        if (!r.done()) return ControlStatus::BadMessage;
        if (version != kControlVersion) {
            *value = kControlVersion;
            return ControlStatus::Unsupported;
        }
        *value = static_cast<uint64_t>(currentProcessId());
        return ControlStatus::Ok;
    }
    case ControlType::Load:
        return load(r, text);
    case ControlType::Prepare:
        return prepare(r, text);
    case ControlType::Release:
        if (!r.done()) return ControlStatus::BadMessage;
        release();
        return ControlStatus::Ok;
    case ControlType::Shutdown:
        if (!r.done()) return ControlStatus::BadMessage;
        release();
        *quit = true;
        return ControlStatus::Ok;
    case ControlType::TestFault: {
        const uint32_t kind = r.u32();
        const uint32_t arg = r.u32();
        if (!r.done()) return ControlStatus::BadMessage;
        if (!allowFaults_) return ControlStatus::Unsupported;
        if (kind < static_cast<uint32_t>(ControlFault::Crash) || kind > static_cast<uint32_t>(ControlFault::Pause) ||
            (kind == static_cast<uint32_t>(ControlFault::Pause) && arg > kMaxTestPauseMs))
            return ControlStatus::BadMessage;
        if (!audio_.joinable()) return ControlStatus::WrongState;
        pendingFault_ = kind;  // armed after the reply is sent, so the reply always gets out
        pendingArg_ = arg;
        return ControlStatus::Ok;
    }
    case ControlType::Describe:
        return describe(r, value, text, body);
    case ControlType::StateSave:
        slowStateForTest();
        return stateSave(r, value, text, body);
    case ControlType::StateRead:
        slowStateForTest();
        return stateRead(r, body);
    case ControlType::StateLoadBegin:
    case ControlType::StateLoadData:
    case ControlType::StateLoadEnd:
        slowStateForTest();
        return stateLoad(static_cast<ControlType>(h.type), r, text);
    case ControlType::SetParameters:
        return setParameters(r);
    case ControlType::List:
        return list(r, value, text, body);
    case ControlType::Latency:
        if (!r.done()) return ControlStatus::BadMessage;
        if (!processor_) return ControlStatus::WrongState;
        *value = latency_;
        return ControlStatus::Ok;
    default:
        return ControlStatus::BadMessage;
    }
}

uint32_t PluginHost::processBlock(const BlockView& in, const SlotWriter& out) {
    const uint32_t frames = in.frames;
    // The slot holds the ring's channels, at least the prepared ones: the component always gets all it was prepared
    // for (an input channel the engine did not send is silence) and only those the engine sent are returned.
    const float* ins[kMaxRingChannels];
    float* outs[kMaxRingChannels];
    for (uint32_t c = 0; c < channels_; ++c) {
        ins[c] = c < in.channels ? in.channel(c) : zeros_.data();
        outs[c] = out.channel(c);
    }
    AudioProcessBlock block;
    block.input = ConstChannelBufferView{ins, channels_, frames};
    block.output = ChannelBufferView{outs, channels_, frames};
    block.frames = frames;
    block.sampleRate = sampleRate_;
    if (frames <= maxFrames_) {
        uint32_t n = 0;
        bool reset = false;
        for (uint32_t i = 0; i < in.eventCount && n < eventScratch_.size(); ++i)
            if (in.event(i, &eventScratch_[n])) {
                if (eventScratch_[n].kind == static_cast<uint16_t>(BlockEventKind::Reset)) reset = true;
                else ++n;
            }
        if (reset) processor_->reset();  // the engine's reset (back from a bypass): before this block
        block.parameters = params_.resolve(frames, eventScratch_.data(), n);
        block.parameterCount = params_.count();
    }
    // Over what the component was prepared for, or refused by it: silence.
    if (frames > maxFrames_ || !processor_->process(block))
        for (uint32_t c = 0; c < in.channels; ++c) std::memset(out.channel(c), 0, frames * sizeof(float));
    for (uint32_t c = channels_; c < in.channels; ++c) std::memset(out.channel(c), 0, frames * sizeof(float));
    return 0;
}

void PluginHost::audioLoop() {
    // The loop's naps: a high-resolution waitable timer on Windows, where a 100 µs sleep_for would last the system
    // timer's tick (about 15.6 ms) and miss blocks the engine plays 512 frames (10.7 ms) later; sleep_for elsewhere.
    struct Nap {
        tuning::Napper* napper = tuning::napOpen();
        ~Nap() { tuning::napClose(napper); }
    } nap;
    side_.waiter().setNapper(nap.napper);
    side_.waiter().setPolling(64, 100);
    // An idle host (no block for 50 ms: the engine is not calling) backs off to sleeps of up to 2 ms.
    side_.waiter().setIdleBackoff(50000, 2000);
    while (!stop_.load(std::memory_order_acquire)) {
        const uint32_t fault = fault_.load(std::memory_order_acquire);
        if (fault == static_cast<uint32_t>(ControlFault::Crash)) {
            if (testMode_ == "scribble-header") static_cast<RegionHeader*>(region_.data())->version = 0x0bad;
            crashForTest();
        }
        if (fault == static_cast<uint32_t>(ControlFault::Pause)) {
            // A stall: no beats for the argument's milliseconds, then the loop goes on.
            std::this_thread::sleep_for(std::chrono::milliseconds(faultArg_.load(std::memory_order_relaxed)));
            fault_.store(0, std::memory_order_relaxed);
            continue;
        }
        if (fault == static_cast<uint32_t>(ControlFault::Hang)) {
            // A hung component: no more beats, no more blocks, until the engine kills this process.
            while (!stop_.load(std::memory_order_acquire)) std::this_thread::sleep_for(std::chrono::milliseconds(5));
            break;
        }
        side_.beat();
        const uint32_t token = side_.waiter().prepare();
        const auto step = side_.step([this](const BlockView& in, const SlotWriter& out) {
            return processBlock(in, out);
        });
        if (step == HostSide::Step::Processed) side_.waiter().blockArrived();
        else if (step == HostSide::Step::Idle) side_.waiter().wait(token, 2000);
        else if (step == HostSide::Step::Busy) tuning::nap(nap.napper, 100000);
    }
    side_.waiter().setNapper(nullptr);
}

int PluginHost::run(int argc, char** argv) {
    prepareHostProcess();
    if (!parse(argc, argv)) return kBadStart;
    channel_ = ControlChannel::adopt(controlIn_, controlOut_);
    std::string error;
    region_ = ShmRegion::attach(regionHandle_, kMaxRegionBytes, &error);
    if (region_.valid() && haveWake_) wake_ = WakeEvent::attach(wakeHandle_, &error);
    if (!region_.valid() || (haveWake_ && !wake_.valid()) ||
        !side_.init(region_.data(), region_.size(), &wake_, &error)) {
        std::fprintf(stderr, "caw_plugin_host: %s\n", error.c_str());
        return kBadStart;
    }
    std::vector<unsigned char> payload;
    auto idleDue = std::chrono::steady_clock::now() + kIdleEvery;
    for (;;) {
        // The idle work's deadline, checked between requests and after each one.
        auto now = std::chrono::steady_clock::now();
        if (now >= idleDue) {
            idle();
            idleDue = now + kIdleEvery;
        }
        ControlHeader h;
        error.clear();
        const auto wait = std::chrono::duration_cast<std::chrono::milliseconds>(idleDue - now).count();
        const auto io = channel_.readFrameWithin(&h, &payload, static_cast<int>(std::max<long long>(wait, 1)), &error);
        if (io == ControlChannel::Io::Timeout) continue;  // no request: the idle work is due
        if (io == ControlChannel::Io::Closed) break;  // the engine is gone
        if (io != ControlChannel::Io::Ok) {
            std::fprintf(stderr, "caw_plugin_host: %s\n", error.empty() ? "control read failed" : error.c_str());
            release();
            return kBadStart;
        }
        uint64_t value = 0;
        std::string text;
        ControlWriter body;
        bool quit = false;
        const ControlStatus status = handle(h, payload, &value, &text, &body, &quit);
        if (!reply(h.requestId, status, value, text, body)) break;
        if (pendingFault_) {
            faultArg_.store(pendingArg_, std::memory_order_relaxed);
            fault_.store(pendingFault_, std::memory_order_release);
        }
        pendingFault_ = 0;
        if (quit) break;
    }
    release();
    return 0;
}

}  // namespace

int runPluginHost(int argc, char** argv) {
    PluginHost host;
    return host.run(argc, argv);
}

}  // namespace caw::isolation

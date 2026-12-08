// The isolated plug-in host process's body: attach the ring, answer control requests, run the component's audio.
#include "isolation/plugin_host.h"

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "caw/module.hpp"
#include "isolation/block_exchange.h"
#include "isolation/control_protocol.h"
#include "isolation/host_process.h"
#include "isolation/shm_region.h"
#include "isolation/wake.h"
#include "module_registry.h"

namespace caw::isolation {

namespace {

constexpr int kBadStart = 2;  // the exit code for bad arguments or a malformed control stream

class PluginHost {
public:
    int run(int argc, char** argv);

private:
    bool parse(int argc, char** argv);
    bool reply(uint32_t requestId, ControlStatus status, uint64_t value, const std::string& text);
    ControlStatus handle(const ControlHeader& h, const std::vector<unsigned char>& payload, uint64_t* value,
                         std::string* text, bool* quit);
    ControlStatus load(ControlReader& r, std::string* text);
    ControlStatus prepare(ControlReader& r, std::string* text);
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
    // region's header, as a hostile host could).
    std::string testMode_;

    ShmRegion region_;
    WakeEvent wake_;
    HostSide side_;
    ControlChannel channel_;
    ModuleRegistry registry_;  // before the processor: it outlives it (the library stays loaded)
    std::unique_ptr<ModuleProcessor> processor_;
    double sampleRate_ = 48000.0;
    uint32_t maxFrames_ = 0;
    uint32_t channels_ = 0;
    std::vector<float> zeros_;  // an input channel the engine did not send
    std::thread audio_;
    std::atomic<bool> stop_{false};
    std::atomic<uint32_t> fault_{0};
    std::atomic<uint32_t> faultArg_{0};
    uint32_t pendingFault_ = 0;  // the main thread's: a TestFault to arm once its reply is out
    uint32_t pendingArg_ = 0;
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
                  std::strcmp(v, "scribble-header") == 0)) {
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

bool PluginHost::reply(uint32_t requestId, ControlStatus status, uint64_t value, const std::string& text) {
    ControlWriter w;
    w.u32(static_cast<uint32_t>(status));
    w.u64(value);
    w.str(safeReplyText(text), kMaxReplyText);
    const auto frame = encodeFrame(ControlType::Reply, requestId, w);
    return !frame.empty() && channel_.writeAll(frame.data(), frame.size()) == ControlChannel::Io::Ok;
}

ControlStatus PluginHost::load(ControlReader& r, std::string* text) {
    const std::string path = r.str(kMaxControlPath);
    const std::string id = r.str(kMaxControlId);
    if (!r.done() || path.empty() || id.empty()) return ControlStatus::BadMessage;
    if (processor_) return ControlStatus::WrongState;
    if (testMode_ == "hang-load")
        for (;;) std::this_thread::sleep_for(std::chrono::seconds(1));  // until the engine kills this process
    if (testMode_ == "nul-load-error") {
        *text = std::string("bad\0name ", 9) + std::string(kMaxReplyText, 'x') + "\xe2\x82\xac";
        return ControlStatus::LoadFailed;
    }
    const ModuleLoadResult result = registry_.loadSharedLibrary(path, id, NativeModuleTrust::Trusted);
    if (!result.success) {
        *text = result.message;
        return ControlStatus::LoadFailed;
    }
    processor_ = registry_.create(id);
    if (!processor_) {
        *text = "the component did not create an instance";
        return ControlStatus::LoadFailed;
    }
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
    sampleRate_ = rate;
    maxFrames_ = frames;
    channels_ = channels;
    zeros_.assign(frames, 0.0f);
    stop_.store(false, std::memory_order_relaxed);
    audio_ = std::thread([this] { audioLoop(); });
    return ControlStatus::Ok;
}

void PluginHost::release() {
    if (audio_.joinable()) {
        stop_.store(true, std::memory_order_release);
        audio_.join();
        processor_->deactivate();
    }
}

ControlStatus PluginHost::handle(const ControlHeader& h, const std::vector<unsigned char>& payload, uint64_t* value,
                                 std::string* text, bool* quit) {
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
    // Over what the component was prepared for, or refused by it: silence.
    if (frames > maxFrames_ || !processor_->process(block))
        for (uint32_t c = 0; c < in.channels; ++c) std::memset(out.channel(c), 0, frames * sizeof(float));
    for (uint32_t c = channels_; c < in.channels; ++c) std::memset(out.channel(c), 0, frames * sizeof(float));
    return 0;
}

void PluginHost::audioLoop() {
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
        else if (step == HostSide::Step::Busy) std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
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
    for (;;) {
        ControlHeader h;
        error.clear();
        const auto io = channel_.readFrame(&h, &payload, -1, &error);
        if (io == ControlChannel::Io::Closed) break;  // the engine is gone
        if (io != ControlChannel::Io::Ok) {
            std::fprintf(stderr, "caw_plugin_host: %s\n", error.empty() ? "control read failed" : error.c_str());
            release();
            return kBadStart;
        }
        uint64_t value = 0;
        std::string text;
        bool quit = false;
        const ControlStatus status = handle(h, payload, &value, &text, &quit);
        if (!reply(h.requestId, status, value, text)) break;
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

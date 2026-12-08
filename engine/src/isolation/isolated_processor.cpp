// The isolated component's engine side: starting, watching, restarting and stopping caw_plugin_host.
#include "isolation/isolated_processor.h"

#include <algorithm>
#include <chrono>
#include <cstring>
#include <thread>
#include <utility>
#include <vector>

namespace caw::isolation {

namespace {

using Clock = std::chrono::steady_clock;
constexpr auto kTick = std::chrono::milliseconds(5);  // how often the supervisor looks at the host
constexpr uint32_t kMaxBackoffMs = 5000;
// A tick this much later than kTick means the supervisor was not running (a frozen or suspended process).
constexpr auto kFrozenGap = std::chrono::milliseconds(100);
// Ticks in a row past the heartbeat timeout before a host counts as hung.
constexpr uint32_t kStaleTicks = 3;
// What the shutdown request and the wait for the host's exit may take each, before the host is killed.
constexpr uint32_t kShutdownWaitMs = 50;

bool fail(std::string* error, std::string text) {
    if (error) *error = std::move(text);
    return false;
}

}  // namespace

IsolatedProcessor::~IsolatedProcessor() { stop(); }

bool IsolatedProcessor::start(const IsolatedConfig& config, std::string* error) {
    stop();
    config_ = config;
    if (config_.hostPath.empty() || config_.libraryPath.empty() || config_.componentId.empty())
        return fail(error, "isolated: no host, library or component id");
    if (config_.maxCrashes == 0) config_.maxCrashes = 1;
    RingParams params;
    params.channels = config_.channels;
    params.frames = config_.maxFrames;
    RingLayout layout;
    if (!computeLayout(params, &layout, error)) return false;
    std::string why;
    region_ = ShmRegion::createIsolated(layout.totalBytes, &why);
    if (!region_.valid()) return fail(error, "isolated: " + why);
    RegionView view;
    if (!formatRegion(region_.data(), region_.size(), params, &view, &why)) return fail(error, "isolated: " + why);
    std::memcpy(&savedHeader_, region_.data(), sizeof savedHeader_);
    wake_ = WakeEvent::create(&why);
    if (!audio_.init(region_.data(), region_.size(), config_.latencyFrames, &wake_, &why))
        return fail(error, "isolated: " + why);
    audio_.setMissPolicy(config_.missPolicy);
    {
        std::lock_guard<std::mutex> lock(statusMutex_);
        status_ = IsolatedStatus{};
        status_.state = HostState::Starting;
    }
    setState(HostState::Starting);
    cancel_.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(wakeMutex_);
        stopping_ = false;
        firstDone_ = false;
        firstOk_ = false;
        firstError_.clear();
    }
    supervisor_ = std::thread([this] { supervise(); });
    std::unique_lock<std::mutex> lock(wakeMutex_);
    wakeCv_.wait(lock, [this] { return firstDone_; });
    if (!firstOk_) {
        if (error) *error = firstError_;
        return false;
    }
    return true;
}

void IsolatedProcessor::stop() {
    if (!supervisor_.joinable()) return;
    cancel_.store(true, std::memory_order_release);  // cuts a control request short
    {
        std::lock_guard<std::mutex> lock(wakeMutex_);
        stopping_ = true;
    }
    wakeCv_.notify_all();
    supervisor_.join();
}

IsolatedStatus IsolatedProcessor::status() const {
    std::lock_guard<std::mutex> lock(statusMutex_);
    IsolatedStatus s = status_;
    s.state = state();
    return s;
}

bool IsolatedProcessor::request(ControlType type, const ControlWriter& payload, uint64_t* value, std::string* error,
                                uint32_t timeoutMs, bool cancellable) {
    if (cancellable && cancel_.load(std::memory_order_acquire)) return fail(error, "isolated: stopped");
    const uint32_t id = nextRequest_++;
    const auto frame = encodeFrame(type, id, payload);
    if (frame.empty()) return fail(error, "control: request over the limit");
    if (channel_.writeAll(frame.data(), frame.size()) != ControlChannel::Io::Ok) {
        channelBroken_ = true;
        return fail(error, "control: the host's channel is closed");
    }
    ControlHeader h;
    std::vector<unsigned char> body;
    std::string why;
    const auto io = channel_.readFrame(&h, &body, static_cast<int>(timeoutMs), &why, cancellable ? &cancel_ : nullptr);
    if (io != ControlChannel::Io::Ok) channelBroken_ = true;  // a reply may still come: the channel is out of step
    if (io == ControlChannel::Io::Cancelled) return fail(error, "isolated: stopped");
    if (io == ControlChannel::Io::Timeout) return fail(error, "control: no reply in time");
    if (io != ControlChannel::Io::Ok) return fail(error, why.empty() ? "control: the host's channel closed" : why);
    if (h.version != kControlVersion || h.type != static_cast<uint16_t>(ControlType::Reply) || h.requestId != id) {
        channelBroken_ = true;
        return fail(error, "control: an unexpected reply");
    }
    ControlReader r(body.data(), body.size());
    const auto status = static_cast<ControlStatus>(r.u32());
    const uint64_t v = r.u64();
    const std::string text = r.str(kMaxReplyText);
    if (!r.done()) {
        channelBroken_ = true;
        return fail(error, "control: a malformed reply");
    }
    if (status != ControlStatus::Ok) {
        const char* name = "refused";
        switch (status) {
        case ControlStatus::BadMessage: name = "bad message"; break;
        case ControlStatus::WrongState: name = "wrong state"; break;
        case ControlStatus::LoadFailed: name = "load failed"; break;
        case ControlStatus::PrepareFailed: name = "prepare failed"; break;
        case ControlStatus::Unsupported: name = "unsupported"; break;
        default: break;
        }
        return fail(error, std::string("control: ") + name + (text.empty() ? "" : ": " + text));
    }
    if (value) *value = v;
    return true;
}

bool IsolatedProcessor::launch(bool restart, std::string* error) {
    channel_.reset();
    channelBroken_ = false;
    host_ = std::make_unique<HostProcess>();
    NativeHandle childIn = invalidHandle(), childOut = invalidHandle();
    if (!ControlChannel::createPair(&channel_, &childIn, &childOut, error)) return false;
    std::vector<HostHandle> handles{{region_.handle(), HostHandle::Kind::Section}, {childIn, HostHandle::Kind::Plain}};
    if (childOut != childIn) handles.push_back({childOut, HostHandle::Kind::Plain});
    const bool passWake = wake_.valid() && wake_.handle() != invalidHandle();
    if (passWake) handles.push_back({wake_.handle(), HostHandle::Kind::Plain});
    std::vector<std::string> args{"--region", HostProcess::handleArg(0), "--control-in", HostProcess::handleArg(1),
                                  "--control-out", HostProcess::handleArg(childOut != childIn ? 2 : 1)};
    if (passWake) {
        args.push_back("--wake");
        args.push_back(HostProcess::handleArg(handles.size() - 1));
    }
    if (config_.allowTestFaults) {
        args.push_back("--allow-test-faults");
        if (!config_.testHostMode.empty() && (restart || !config_.testHostModeOnRestart)) {
            args.push_back("--test-mode");
            args.push_back(config_.testHostMode);
        }
    }
    std::string why;
    const bool started = host_->start(config_.hostPath, args, handles, &why);
    ControlChannel::closeHandle(childIn);
    if (childOut != childIn) ControlChannel::closeHandle(childOut);
    if (!started) return fail(error, "isolated: " + why);

    // Each request can be cut short by stop(); Load (which opens, scans and initialises the library) has its own,
    // longer timeout.
    ControlWriter hello;
    hello.u16(kControlVersion);
    uint64_t pid = 0;
    if (!request(ControlType::Hello, hello, &pid, error, config_.controlTimeoutMs, true)) return false;
    ControlWriter load;
    load.str(config_.libraryPath, kMaxControlPath);
    load.str(config_.componentId, kMaxControlId);
    if (!request(ControlType::Load, load, nullptr, error, config_.loadTimeoutMs, true)) return false;
    ControlWriter prepare;
    prepare.f64(config_.sampleRate);
    prepare.u32(config_.maxFrames);
    prepare.u32(config_.channels);
    if (!request(ControlType::Prepare, prepare, nullptr, error, config_.controlTimeoutMs, true)) return false;
    std::lock_guard<std::mutex> lock(statusMutex_);
    status_.hostPid = host_->pid();
    return true;
}

void IsolatedProcessor::killHost() {
    if (host_) {
        host_->kill();
        host_->wait(-1);
    }
    channel_.reset();
}

void IsolatedProcessor::crashed(const std::string& why) {
    killHost();
    std::lock_guard<std::mutex> lock(statusMutex_);
    ++status_.crashes;
    ++status_.totalCrashes;
    status_.lastError = why;
    status_.hostPid = 0;
    setState(status_.crashes >= config_.maxCrashes ? HostState::Failed : HostState::Restarting);
}

void IsolatedProcessor::failed(const std::string& why) {
    killHost();
    std::lock_guard<std::mutex> lock(statusMutex_);
    status_.lastError = why;
    status_.hostPid = 0;
    setState(HostState::Failed);
}

void IsolatedProcessor::shutdownHost() {
    std::lock_guard<std::mutex> lock(controlMutex_);
    // A host that answers shuts down by itself within a short wait; one whose channel is out of step (a request cut
    // short) or that does not answer is killed.
    if (host_ && host_->running() && channel_.valid() && !channelBroken_) {
        std::string ignored;
        request(ControlType::Shutdown, ControlWriter{}, nullptr, &ignored, kShutdownWaitMs, false);
        if (!host_->wait(static_cast<int>(kShutdownWaitMs))) host_->kill();
    }
    killHost();
    host_.reset();
    std::lock_guard<std::mutex> statusLock(statusMutex_);
    status_.hostPid = 0;
}

bool IsolatedProcessor::headerIntact(std::string* why) const {
    if (std::memcmp(region_.data(), &savedHeader_, sizeof savedHeader_) == 0) return true;
    if (why) *why = "the shared region's header changed: not starting another host on it";
    return false;
}

void IsolatedProcessor::supervise() {
    std::string error;
    bool ok;
    {
        std::lock_guard<std::mutex> lock(controlMutex_);
        ok = launch(false, &error);
        if (!ok) killHost();
    }
    {
        std::lock_guard<std::mutex> lock(statusMutex_);
        if (!ok) status_.lastError = error;
    }
    setState(ok ? HostState::Running : HostState::Failed);
    {
        std::lock_guard<std::mutex> lock(wakeMutex_);
        firstDone_ = true;
        firstOk_ = ok;
        firstError_ = error;
    }
    wakeCv_.notify_all();

    uint64_t lastBeat = audio_.hostHeartbeat();
    Clock::time_point lastBeatAt = Clock::now();
    Clock::time_point prevTick = lastBeatAt;
    Clock::time_point decayFrom = lastBeatAt;  // a crash is forgiven after crashDecayMs with none
    uint32_t staleTicks = 0;
    Clock::time_point restartAt{};
    // restartBackoffMs after the first crash, doubling with each one after it, at most kMaxBackoffMs.
    auto backoffFromNow = [this] {
        uint32_t crashes;
        {
            std::lock_guard<std::mutex> statusLock(statusMutex_);
            crashes = status_.crashes;
        }
        uint64_t backoff = config_.restartBackoffMs;
        for (uint32_t i = 1; i < crashes && backoff < kMaxBackoffMs; ++i) backoff *= 2;
        return Clock::now() + std::chrono::milliseconds(std::min<uint64_t>(backoff, kMaxBackoffMs));
    };
    for (;;) {
        {
            std::unique_lock<std::mutex> lock(wakeMutex_);
            if (wakeCv_.wait_for(lock, kTick, [this] { return stopping_; })) break;
        }
        if (const uint32_t ms = stallForTest_.exchange(0)) std::this_thread::sleep_for(std::chrono::milliseconds(ms));
        const auto now = Clock::now();
        // A tick far later than asked: this process (or the machine) was frozen, so the host's heartbeat could not be
        // watched meanwhile. Its timeout starts again from here instead of counting the freeze against it.
        const bool resumed = now - prevTick > kFrozenGap;
        prevTick = now;
        const HostState s = state();
        if (s == HostState::Running) {
            std::lock_guard<std::mutex> lock(controlMutex_);
            if (!host_ || !host_->running()) {
                crashed("the host exited (" + std::to_string(host_ ? host_->exitCode() : -1) + ")");
                decayFrom = now;
            } else {
                const uint64_t beat = audio_.hostHeartbeat();
                if (beat != lastBeat || resumed) {
                    lastBeat = beat;
                    lastBeatAt = now;
                    staleTicks = 0;
                } else if (now - lastBeatAt > std::chrono::milliseconds(config_.heartbeatTimeoutMs) &&
                           ++staleTicks >= kStaleTicks) {
                    crashed("the host's heartbeat stopped");
                    decayFrom = now;
                }
            }
            if (state() == HostState::Restarting) {
                restartAt = backoffFromNow();
            } else if (now - decayFrom >= std::chrono::milliseconds(config_.crashDecayMs)) {
                decayFrom = now;
                std::lock_guard<std::mutex> statusLock(statusMutex_);
                if (status_.crashes) --status_.crashes;
            }
        } else if (s == HostState::Restarting && Clock::now() >= restartAt) {
            std::lock_guard<std::mutex> lock(controlMutex_);
            std::string why;
            if (!headerIntact(&why)) {
                failed(why);  // a host rewrote what this side formatted: never trust the region to another
            } else if (launch(true, &error)) {
                {
                    std::lock_guard<std::mutex> statusLock(statusMutex_);
                    ++status_.restarts;
                }
                lastBeat = audio_.hostHeartbeat();
                lastBeatAt = prevTick = Clock::now();
                staleTicks = 0;
                setState(HostState::Running);
            } else if (cancel_.load(std::memory_order_acquire)) {
                killHost();  // stopped mid-launch: not a crash
            } else {
                crashed("restart failed: " + error);
                decayFrom = Clock::now();
                if (state() == HostState::Restarting) restartAt = backoffFromNow();
            }
        }
    }
    shutdownHost();
    if (state() != HostState::Failed) setState(HostState::Stopped);
}

bool IsolatedProcessor::sendTestFault(ControlFault kind, uint32_t arg, std::string* error) {
    std::lock_guard<std::mutex> lock(controlMutex_);
    if (state() != HostState::Running || !channel_.valid()) return fail(error, "isolated: no running host");
    ControlWriter w;
    w.u32(static_cast<uint32_t>(kind));
    w.u32(arg);
    return request(ControlType::TestFault, w, nullptr, error, config_.controlTimeoutMs, true);
}

}  // namespace caw::isolation

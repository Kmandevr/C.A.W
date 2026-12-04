// The isolated component's engine side: starting, watching, restarting and stopping caw_plugin_host.
#include "isolation/isolated_processor.h"

#include <algorithm>
#include <chrono>
#include <utility>
#include <vector>

namespace caw::isolation {

namespace {

using Clock = std::chrono::steady_clock;
constexpr auto kTick = std::chrono::milliseconds(5);  // how often the supervisor looks at the host
constexpr uint32_t kMaxBackoffMs = 5000;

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

bool IsolatedProcessor::request(ControlType type, const ControlWriter& payload, uint64_t* value, std::string* error) {
    const uint32_t id = nextRequest_++;
    const auto frame = encodeFrame(type, id, payload);
    if (frame.empty()) return fail(error, "control: request over the limit");
    if (channel_.writeAll(frame.data(), frame.size()) != ControlChannel::Io::Ok)
        return fail(error, "control: the host's channel is closed");
    ControlHeader h;
    std::vector<unsigned char> body;
    std::string why;
    const auto io = channel_.readFrame(&h, &body, static_cast<int>(config_.controlTimeoutMs), &why);
    if (io == ControlChannel::Io::Timeout) return fail(error, "control: no reply in time");
    if (io != ControlChannel::Io::Ok) return fail(error, why.empty() ? "control: the host's channel closed" : why);
    if (h.version != kControlVersion || h.type != static_cast<uint16_t>(ControlType::Reply) || h.requestId != id)
        return fail(error, "control: an unexpected reply");
    ControlReader r(body.data(), body.size());
    const auto status = static_cast<ControlStatus>(r.u32());
    const uint64_t v = r.u64();
    const std::string text = r.str(1024);
    if (!r.done()) return fail(error, "control: a malformed reply");
    if (status != ControlStatus::Ok)
        return fail(error, "control: refused (" + std::to_string(static_cast<uint32_t>(status)) + ")" +
                               (text.empty() ? "" : ": " + text));
    if (value) *value = v;
    return true;
}

bool IsolatedProcessor::launch(std::string* error) {
    channel_.reset();
    host_ = std::make_unique<HostProcess>();
    NativeHandle childIn = invalidHandle(), childOut = invalidHandle();
    if (!ControlChannel::createPair(&channel_, &childIn, &childOut, error)) return false;
    std::vector<NativeHandle> handles{region_.handle(), childIn};
    if (childOut != childIn) handles.push_back(childOut);
    const bool passWake = wake_.valid() && wake_.handle() != invalidHandle();
    if (passWake) handles.push_back(wake_.handle());
    std::vector<std::string> args{"--region", HostProcess::childHandleText(0, handles[0]), "--control-in",
                                  HostProcess::childHandleText(1, handles[1]), "--control-out",
                                  HostProcess::childHandleText(childOut != childIn ? 2 : 1, childOut)};
    if (passWake) {
        args.push_back("--wake");
        args.push_back(HostProcess::childHandleText(handles.size() - 1, handles.back()));
    }
    if (config_.allowTestFaults) args.push_back("--allow-test-faults");
    std::string why;
    const bool started = host_->start(config_.hostPath, args, handles, &why);
    ControlChannel::closeHandle(childIn);
    if (childOut != childIn) ControlChannel::closeHandle(childOut);
    if (!started) return fail(error, "isolated: " + why);

    ControlWriter hello;
    hello.u16(kControlVersion);
    uint64_t pid = 0;
    if (!request(ControlType::Hello, hello, &pid, error)) return false;
    ControlWriter load;
    load.str(config_.libraryPath, kMaxControlPath);
    load.str(config_.componentId, kMaxControlId);
    if (!request(ControlType::Load, load, nullptr, error)) return false;
    ControlWriter prepare;
    prepare.f64(config_.sampleRate);
    prepare.u32(config_.maxFrames);
    prepare.u32(config_.channels);
    if (!request(ControlType::Prepare, prepare, nullptr, error)) return false;
    std::lock_guard<std::mutex> lock(statusMutex_);
    status_.hostPid = host_->pid();
    return true;
}

void IsolatedProcessor::crashed(const std::string& why) {
    if (host_) {
        host_->kill();
        host_->wait(-1);
    }
    channel_.reset();
    std::lock_guard<std::mutex> lock(statusMutex_);
    ++status_.crashes;
    status_.lastError = why;
    status_.hostPid = 0;
    setState(status_.crashes >= config_.maxCrashes ? HostState::Failed : HostState::Restarting);
}

void IsolatedProcessor::shutdownHost() {
    std::lock_guard<std::mutex> lock(controlMutex_);
    if (host_ && host_->running() && channel_.valid()) {
        const uint32_t saved = config_.controlTimeoutMs;
        config_.controlTimeoutMs = std::min<uint32_t>(saved, 1000);
        std::string ignored;
        request(ControlType::Shutdown, ControlWriter{}, nullptr, &ignored);
        config_.controlTimeoutMs = saved;
        if (!host_->wait(1000)) host_->kill();
    }
    if (host_) host_->wait(-1);
    host_.reset();
    channel_.reset();
    std::lock_guard<std::mutex> statusLock(statusMutex_);
    status_.hostPid = 0;
}

void IsolatedProcessor::supervise() {
    std::string error;
    bool ok;
    {
        std::lock_guard<std::mutex> lock(controlMutex_);
        ok = launch(&error);
        if (!ok && host_) {
            host_->kill();
            host_->wait(-1);
        }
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
        const HostState s = state();
        if (s == HostState::Running) {
            std::lock_guard<std::mutex> lock(controlMutex_);
            if (!host_ || !host_->running()) {
                crashed("the host exited (" + std::to_string(host_ ? host_->exitCode() : -1) + ")");
            } else {
                const uint64_t beat = audio_.hostHeartbeat();
                const auto now = Clock::now();
                if (beat != lastBeat) {
                    lastBeat = beat;
                    lastBeatAt = now;
                } else if (now - lastBeatAt > std::chrono::milliseconds(config_.heartbeatTimeoutMs)) {
                    crashed("the host's heartbeat stopped");
                }
            }
            if (state() == HostState::Restarting) restartAt = backoffFromNow();
        } else if (s == HostState::Restarting && Clock::now() >= restartAt) {
            std::lock_guard<std::mutex> lock(controlMutex_);
            if (launch(&error)) {
                {
                    std::lock_guard<std::mutex> statusLock(statusMutex_);
                    ++status_.restarts;
                }
                lastBeat = audio_.hostHeartbeat();
                lastBeatAt = Clock::now();
                setState(HostState::Running);
            } else {
                crashed("restart failed: " + error);
                if (state() == HostState::Restarting) restartAt = backoffFromNow();
            }
        }
    }
    shutdownHost();
    if (state() != HostState::Failed) setState(HostState::Stopped);
}

bool IsolatedProcessor::sendTestFault(ControlFault kind, std::string* error) {
    std::lock_guard<std::mutex> lock(controlMutex_);
    if (state() != HostState::Running || !channel_.valid()) return fail(error, "isolated: no running host");
    ControlWriter w;
    w.u32(static_cast<uint32_t>(kind));
    return request(ControlType::TestFault, w, nullptr, error);
}

}  // namespace caw::isolation

// The isolated component's engine side: starting, watching, restarting and stopping caw_plugin_host.
#include "isolation/isolated_processor.h"

#include <algorithm>
#include <chrono>
#include <cmath>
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

// Milliseconds left until `deadline`, 0 once it has passed.
uint32_t msUntil(Clock::time_point deadline) {
    const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count();
    return left <= 0 ? 0u : static_cast<uint32_t>(std::min<int64_t>(left, 0x7fffffff));
}

// A state transfer's deadline: the control timeout plus the size at kMinStateBytesPerSecond.
Clock::time_point stateDeadline(Clock::time_point from, uint32_t controlTimeoutMs, uint64_t bytes) {
    return from + std::chrono::milliseconds(controlTimeoutMs + bytes * 1000 / kMinStateBytesPerSecond);
}

}  // namespace

IsolatedProcessor::~IsolatedProcessor() { stop(); }

bool IsolatedProcessor::start(const IsolatedConfig& config, std::string* error) {
    stop();
    config_ = config;
    if (config_.hostPath.empty() || config_.libraryPath.empty() || config_.componentId.empty())
        return fail(error, "isolated: no host, library or component id");
    if (config_.maxCrashes == 0) config_.maxCrashes = 1;
    if (!makeRegion(error)) return false;
    descriptor_ = IsolatedDescriptor{};
    savedState_.clear();
    savedVersion_ = 0;
    haveSavedState_ = false;
    paramValues_.reset();
    paramCount_ = 0;
    pendingList_.reset();
    isPending_.reset();
    pendingHead_ = pendingCount_ = 0;
    resetPending_ = false;
    sendScratch_.assign(audio_.maxEvents(), BlockEvent{});
    resendAll_.store(false, std::memory_order_relaxed);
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

bool IsolatedProcessor::makeRegion(std::string* error) {
    RingParams params;
    params.channels = config_.channels;
    params.frames = config_.maxFrames;
    params.slots = config_.ringSlots;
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
    return true;
}

bool IsolatedProcessor::list(const IsolatedConfig& config, std::vector<ListedPlugin>* plugins,
                             std::vector<std::string>* skipped, std::string* error) {
    stop();
    config_ = config;
    plugins->clear();
    skipped->clear();
    if (config_.hostPath.empty() || config_.libraryPath.empty() ||
        (config_.format != LoadFormat::Clap && config_.format != LoadFormat::Vst3 && config_.format != LoadFormat::Lv2))
        return fail(error, "isolated: no host or plug-in file to list");
    if (!makeRegion(error)) return false;
    cancel_.store(false, std::memory_order_release);
    bool ok;
    {
        std::lock_guard<std::mutex> lock(controlMutex_);
        ok = spawn(false, error);
        if (ok) {
            ControlWriter w;
            w.str(config_.libraryPath, kMaxControlPath);
            w.str(config_.librarySha256, kMaxControlSha256);
            w.u32(static_cast<uint32_t>(config_.format));
            uint64_t count = 0;
            std::vector<unsigned char> body;
            ok = request(ControlType::List, w, &count, error, config_.loadTimeoutMs, true, &body);
            if (ok) {
                ControlReader r(body.data(), body.size());
                std::string why;
                if (!decodeList(r, plugins, skipped, &why)) ok = fail(error, "isolated: " + why);
                else if (count != plugins->size()) ok = fail(error, "isolated: list: the plug-in counts disagree");
            }
        }
    }
    shutdownHost();
    if (!ok) {
        plugins->clear();
        skipped->clear();
    }
    return ok;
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
                                uint32_t timeoutMs, bool cancellable, std::vector<unsigned char>* body) {
    if (cancellable && cancel_.load(std::memory_order_acquire)) return fail(error, "isolated: stopped");
    const uint32_t id = nextRequest_++;
    const auto frame = encodeFrame(type, id, payload);
    if (frame.empty()) return fail(error, "control: request over the limit");
    if (channel_.writeAll(frame.data(), frame.size()) != ControlChannel::Io::Ok) {
        channelBroken_ = true;
        return fail(error, "control: the host's channel is closed");
    }
    ControlHeader h;
    std::vector<unsigned char> frameBody;
    std::string why;
    const auto io =
        channel_.readFrame(&h, &frameBody, static_cast<int>(timeoutMs), &why, cancellable ? &cancel_ : nullptr);
    if (io != ControlChannel::Io::Ok) channelBroken_ = true;  // a reply may still come: the channel is out of step
    if (io == ControlChannel::Io::Cancelled) return fail(error, "isolated: stopped");
    if (io == ControlChannel::Io::Timeout) return fail(error, "control: no reply in time");
    if (io != ControlChannel::Io::Ok) return fail(error, why.empty() ? "control: the host's channel closed" : why);
    if (h.version != kControlVersion || h.type != static_cast<uint16_t>(ControlType::Reply) || h.requestId != id) {
        channelBroken_ = true;
        return fail(error, "control: an unexpected reply");
    }
    ControlReader r(frameBody.data(), frameBody.size());
    const auto status = static_cast<ControlStatus>(r.u32());
    const uint64_t v = r.u64();
    const std::string text = r.str(kMaxReplyText);
    if (!r.ok() || (!body && !r.done())) {
        channelBroken_ = true;
        return fail(error, "control: a malformed reply");
    }
    if (body) {
        const std::size_t n = r.remaining();
        const unsigned char* rest = r.rest();
        body->assign(rest, rest + n);
    }
    if (status != ControlStatus::Ok) {
        const char* name = "refused";
        switch (status) {
        case ControlStatus::BadMessage: name = "bad message"; break;
        case ControlStatus::WrongState: name = "wrong state"; break;
        case ControlStatus::LoadFailed: name = "load failed"; break;
        case ControlStatus::PrepareFailed: name = "prepare failed"; break;
        case ControlStatus::Unsupported: name = "unsupported"; break;
        case ControlStatus::StateFailed: name = "state failed"; break;
        default: break;
        }
        return fail(error, std::string("control: ") + name + (text.empty() ? "" : ": " + text));
    }
    if (value) *value = v;
    return true;
}

bool IsolatedProcessor::spawn(bool restart, std::string* error) {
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
    return request(ControlType::Hello, hello, &pid, error, config_.controlTimeoutMs, true);
}

bool IsolatedProcessor::launch(bool restart, std::string* error) {
    if (!spawn(restart, error)) return false;
    ControlWriter load;
    load.str(config_.libraryPath, kMaxControlPath);
    load.str(config_.componentId, kMaxControlId);
    load.str(config_.librarySha256, kMaxControlSha256);
    load.u32(static_cast<uint32_t>(config_.format));
    load.f64(config_.sampleRate);
    load.u32(config_.processFrames ? config_.processFrames : config_.maxFrames);
    load.u32(config_.offline ? kLoadOffline : 0u);
    if (!request(ControlType::Load, load, nullptr, error, config_.loadTimeoutMs, true)) return false;
    IsolatedDescriptor described;
    if (!describe(&described, error)) return false;
    if (!restart) {
        descriptor_ = std::move(described);
        paramCount_ = static_cast<uint32_t>(descriptor_.parameters.size());
        paramValues_ = std::make_unique<std::atomic<float>[]>(paramCount_);
        pendingList_ = std::make_unique<uint32_t[]>(paramCount_);
        isPending_ = std::make_unique<uint8_t[]>(paramCount_);
        for (uint32_t i = 0; i < paramCount_; ++i)
            paramValues_[i].store(static_cast<float>(descriptor_.parameters[i].defaultValue), std::memory_order_relaxed);
        // The project's values, before the first block: no ramp from the defaults.
        if (!applyInitialParameters(error) || !sendParameters(error)) return false;
    } else {
        if (!(described == descriptor_)) return fail(error, "isolated: the restarted host describes another component");
        // What the crashed host had: the last state kept here, then the parameters' last values.
        if (haveSavedState_ && !sendState(savedState_.data(), savedState_.size(), savedVersion_, error)) return false;
        if (!sendParameters(error)) return false;
    }
    ControlWriter prepare;
    prepare.f64(config_.sampleRate);
    prepare.u32(config_.processFrames ? config_.processFrames : config_.maxFrames);
    prepare.u32(config_.channels);
    if (!request(ControlType::Prepare, prepare, nullptr, error, config_.controlTimeoutMs, true)) return false;
    std::lock_guard<std::mutex> lock(statusMutex_);
    status_.hostPid = host_->pid();
    return true;
}

bool IsolatedProcessor::describe(IsolatedDescriptor* out, std::string* error) {
    IsolatedDescriptor d, head;
    uint32_t total = 0;
    // One deadline for every page together: a host cannot stretch a description over thousands of slow pages.
    const auto deadline = Clock::now() + std::chrono::milliseconds(config_.controlTimeoutMs);
    for (uint32_t first = 0;;) {
        ControlWriter w;
        w.u32(first);
        uint64_t value = 0;
        std::vector<unsigned char> body;
        const uint32_t left = msUntil(deadline);
        if (left == 0) {
            channelBroken_ = true;  // the host is still talking: not to be trusted with another request
            return fail(error, "isolated: describe: not done in time");
        }
        if (!request(ControlType::Describe, w, &value, error, left, true, &body)) return false;
        ControlReader r(body.data(), body.size());
        IsolatedDescriptor page;
        uint32_t pageTotal = 0;
        std::string why;
        if (!decodeDescribePage(r, first, &page, &pageTotal, &d.parameters, &why)) return fail(error, "isolated: " + why);
        if (value != pageTotal) return fail(error, "isolated: describe: the parameter counts disagree");
        if (first == 0) {
            head = page;
            total = pageTotal;
        } else if (!(page == head) || pageTotal != total) {
            return fail(error, "isolated: describe: the pages disagree");
        }
        // Each page holds at least one parameter while any are left (decodeDescribePage), so this ends.
        first = static_cast<uint32_t>(d.parameters.size());
        if (first >= total) break;
    }
    std::string why;
    if (!checkDescribed(d, &why)) return fail(error, "isolated: " + why);
    if (head.id != config_.componentId) return fail(error, "isolated: the host describes another component id");
    const std::vector<DescribedParameter> params = std::move(d.parameters);
    d = std::move(head);
    d.parameters = params;
    *out = std::move(d);
    return true;
}

uint32_t IsolatedProcessor::stateChunk() const noexcept {
    return config_.stateChunkBytes ? std::min(config_.stateChunkBytes, kMaxStateChunk) : kMaxStateChunk;
}

bool IsolatedProcessor::sendState(const uint8_t* data, std::size_t size, uint32_t version, std::string* error) {
    const auto deadline = stateDeadline(Clock::now(), config_.controlTimeoutMs, size);
    // Each request gets what is left of the transfer's deadline (at most controlTimeoutMs); none left is a stuck host.
    auto timeout = [&](uint32_t* ms) {
        *ms = std::min(config_.controlTimeoutMs, msUntil(deadline));
        if (*ms) return true;
        channelBroken_ = true;
        return fail(error, "isolated: the state transfer was not done in time");
    };
    uint32_t ms = 0;
    ControlWriter begin;
    begin.u64(size);
    begin.u32(version);
    if (!timeout(&ms) || !request(ControlType::StateLoadBegin, begin, nullptr, error, ms, true)) return false;
    for (std::size_t at = 0; at < size;) {
        const std::size_t n = std::min<std::size_t>(stateChunk(), size - at);
        ControlWriter chunk;
        chunk.u64(at);
        chunk.raw(data + at, n);
        if (!timeout(&ms) || !request(ControlType::StateLoadData, chunk, nullptr, error, ms, true)) return false;
        at += n;
    }
    return timeout(&ms) && request(ControlType::StateLoadEnd, ControlWriter{}, nullptr, error, ms, true);
}

bool IsolatedProcessor::applyInitialParameters(std::string* error) {
    for (const auto& [id, value] : config_.initialParameters) {
        uint32_t i = 0;
        while (i < paramCount_ && descriptor_.parameters[i].id != id) ++i;
        if (i == paramCount_) return fail(error, "isolated: an initial value for an unknown parameter '" + id + "'");
        if (!std::isfinite(value)) return fail(error, "isolated: an initial value that is not finite for '" + id + "'");
        const DescribedParameter& p = descriptor_.parameters[i];
        const double v = std::min(std::max(value, p.minimum), p.maximum);  // within the float range (checked)
        paramValues_[i].store(static_cast<float>(v), std::memory_order_relaxed);
    }
    return true;
}

void IsolatedProcessor::markPending(uint32_t index) noexcept {
    if (isPending_[index]) return;
    isPending_[index] = 1;
    pendingList_[(pendingHead_ + pendingCount_) % paramCount_] = index;
    ++pendingCount_;
}

void IsolatedProcessor::step(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                             const BlockEvent* events, uint32_t eventCount, uint32_t waitUs) noexcept {
    if (!events) eventCount = 0;
    if (paramCount_ && resendAll_.exchange(false, std::memory_order_acquire))
        for (uint32_t p = 0; p < paramCount_; ++p) markPending(p);
    // 1. The caller's parameter values, latest first, so a re-send below carries them.
    for (uint32_t i = 0; i < eventCount; ++i) {
        uint32_t index = 0;
        float v = 0.0f;
        if (readParameterEvent(events[i], &index, &v) && index < paramCount_ && std::isfinite(v))
            paramValues_[index].store(v, std::memory_order_relaxed);
    }
    // 2. The block's events: a pending Reset first, re-sends at frame 0 in the room the caller's events leave, then
    // the caller's.
    uint32_t n = 0;
    if (resetPending_ && !sendScratch_.empty()) sendScratch_[n++] = resetEvent();
    const auto cap = static_cast<uint32_t>(sendScratch_.size());
    const uint32_t resend = std::min(pendingCount_, cap - std::min(eventCount + n, cap));
    for (uint32_t i = 0; i < resend; ++i) {
        const uint32_t p = pendingList_[(pendingHead_ + i) % paramCount_];
        sendScratch_[n++] = parameterEvent(0, p, paramValues_[p].load(std::memory_order_relaxed));
    }
    uint32_t dropped = 0;
    for (uint32_t i = 0; i < eventCount; ++i) {
        uint32_t index = 0;
        float v = 0.0f;
        const bool param = readParameterEvent(events[i], &index, &v) && index < paramCount_ && std::isfinite(v);
        if (n < cap) sendScratch_[n++] = events[i];
        else if (param) markPending(index);  // goes in a later block
        else ++dropped;
    }
    if (dropped) audio_.countDroppedEvents(dropped);
    if (waitUs) audio_.processWaiting(in, out, channels, frames, sendScratch_.data(), n, waitUs);
    else audio_.process(in, out, channels, frames, sendScratch_.data(), n);
    // 3. Sent: the re-sends are done. Not sent (ring 0 full, a configuration error): the caller's changes wait too.
    if (audio_.lastBlockSent()) {
        resetPending_ = false;
        for (uint32_t i = 0; i < resend; ++i) isPending_[pendingList_[(pendingHead_ + i) % paramCount_]] = 0;
        if (resend) pendingHead_ = (pendingHead_ + resend) % paramCount_;
        pendingCount_ -= resend;
    } else {
        for (uint32_t i = 0; i < n; ++i) {  // the caller's changes (a Reset or a re-send stays pending anyway)
            uint32_t index = 0;
            float v = 0.0f;
            if (readParameterEvent(sendScratch_[i], &index, &v) && index < paramCount_ && std::isfinite(v))
                markPending(index);
        }
    }
}

bool IsolatedProcessor::sendParameters(std::string* error) {
    constexpr uint32_t kPerFrame = (kMaxControlPayload - 8) / 4;
    for (uint32_t first = 0; first < paramCount_;) {
        const uint32_t n = std::min(kPerFrame, paramCount_ - first);
        ControlWriter w;
        w.u32(first);
        w.u32(n);
        for (uint32_t i = 0; i < n; ++i) w.f32(paramValues_[first + i].load(std::memory_order_relaxed));
        if (!request(ControlType::SetParameters, w, nullptr, error, config_.controlTimeoutMs, true)) return false;
        first += n;
    }
    return true;
}

void IsolatedProcessor::dropOutOfStepHost() {
    // The supervisor sees the host exit at its next tick and restarts it as after a crash (the state kept here and
    // the parameters go to the new one).
    if (channelBroken_ && host_) host_->kill();
}

bool IsolatedProcessor::latency(uint32_t* frames, std::string* error, uint32_t timeoutMs) {
    std::lock_guard<std::mutex> lock(controlMutex_);
    if (state() != HostState::Running || !channel_.valid() || channelBroken_)
        return fail(error, "isolated: no running host");
    uint64_t value = 0;
    if (!request(ControlType::Latency, ControlWriter{}, &value, error, timeoutMs, true)) {
        dropOutOfStepHost();
        return false;
    }
    if (value > kMaxDescribedLatency) return fail(error, "isolated: a latency over the limit");
    *frames = static_cast<uint32_t>(value);
    return true;
}

bool IsolatedProcessor::saveState(std::vector<uint8_t>* out, uint32_t* version, std::string* error) {
    std::lock_guard<std::mutex> lock(controlMutex_);
    if (state() != HostState::Running || !channel_.valid() || channelBroken_)
        return fail(error, "isolated: no running host");
    const auto started = Clock::now();
    uint64_t size = 0;
    std::vector<unsigned char> body;
    if (!request(ControlType::StateSave, ControlWriter{}, &size, error, config_.controlTimeoutMs, true, &body)) {
        dropOutOfStepHost();
        return false;
    }
    ControlReader r(body.data(), body.size());
    const uint32_t v = r.u32();
    if (!r.done()) return fail(error, "isolated: a malformed state reply");
    if (size > descriptor_.maxStateBytes || size > kMaxIsolatedStateBytes)
        return fail(error, "isolated: a state over the component's maxStateBytes");
    const auto deadline = stateDeadline(started, config_.controlTimeoutMs, size);
    std::vector<uint8_t> bytes;
    bytes.reserve(static_cast<std::size_t>(size));
    while (bytes.size() < size) {
        const auto n = static_cast<uint32_t>(std::min<uint64_t>(stateChunk(), size - bytes.size()));
        ControlWriter w;
        w.u64(bytes.size());
        w.u32(n);
        const uint32_t left = std::min(config_.controlTimeoutMs, msUntil(deadline));
        if (left == 0) {  // a host this slow holds the control lock for too long: it is replaced
            channelBroken_ = true;
            dropOutOfStepHost();
            return fail(error, "isolated: the state transfer was not done in time");
        }
        if (!request(ControlType::StateRead, w, nullptr, error, left, true, &body)) {
            dropOutOfStepHost();
            return false;
        }
        if (body.size() != n) return fail(error, "isolated: a state chunk of the wrong size");
        bytes.insert(bytes.end(), body.begin(), body.end());
    }
    savedState_ = bytes;
    savedVersion_ = v;
    haveSavedState_ = true;
    if (version) *version = v;
    if (out) *out = std::move(bytes);
    return true;
}

bool IsolatedProcessor::loadState(const uint8_t* data, std::size_t size, uint32_t version, std::string* error,
                                  bool* pending) {
    std::lock_guard<std::mutex> lock(controlMutex_);
    if (pending) *pending = false;
    if (size > descriptor_.maxStateBytes || (size && !data))
        return fail(error, "isolated: a state over the component's maxStateBytes");
    if (state() == HostState::Restarting) {  // the next host gets it before its first block
        savedState_.assign(data, data + size);
        savedVersion_ = version;
        haveSavedState_ = true;
        if (pending) *pending = true;
        return true;
    }
    if (state() != HostState::Running || !channel_.valid() || channelBroken_)
        return fail(error, "isolated: no running host");
    if (!sendState(data, size, version, error)) {
        dropOutOfStepHost();
        return false;
    }
    savedState_.assign(data, data + size);
    savedVersion_ = version;
    haveSavedState_ = true;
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
                // Changes made after SetParameters' snapshot went into blocks the new host skipped: send them all
                // again (the audio thread does, at its next blocks).
                resendAll_.store(true, std::memory_order_release);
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

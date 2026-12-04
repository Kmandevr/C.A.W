// A component run in the isolated host process: the engine's side, with crash and hang recovery off the audio thread.
#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

#include "isolation/block_exchange.h"
#include "isolation/control_protocol.h"
#include "isolation/host_process.h"
#include "isolation/shm_region.h"
#include "isolation/wake.h"

// Built, not wired (CAW_ISOLATED_HOST): nothing in the loader, the C API or the app uses it yet.
//
// start() makes the shared region (ShmRegion::createIsolated) and the audio side once, for the processor's lifetime,
// and a supervisor thread that starts caw_plugin_host (HostProcess), says Hello, loads the component and prepares it.
// process() is the audio callback's call: AudioSide::process alone, so it never waits on the host; while the host is
// dead, hung or restarting, its blocks miss and play the dry delay (or silence), faded in and out (block_exchange.h).
// The supervisor checks every few milliseconds whether the host has exited and whether its heartbeat (counted by the
// host's audio loop in ring 1's control) has stood still for heartbeatTimeoutMs; either way it kills and reaps the
// host, counts a crash and, after a backoff (restartBackoffMs, doubling, at most 5 s), starts a new one on the same
// region, which carries on from the rings' counters. At maxCrashes crashes it gives up (Failed): the audio keeps
// bypassing until stop(). status() is for a later UI. Restarts do not restore the component's state (none is kept yet).
// The supervisor starts every host itself, so Linux's PR_SET_PDEATHSIG (tied to the starting thread) lasts as long
// as the processor.
namespace caw::isolation {

struct IsolatedConfig {
    std::string hostPath;     // caw_plugin_host
    std::string libraryPath;  // the component's file
    std::string componentId;
    double sampleRate = 48000.0;
    uint32_t maxFrames = 512;      // the most frames a process() call carries (the ring's block size)
    uint32_t channels = 2;         // in and out
    uint32_t latencyFrames = 0;    // 0: maxFrames (one block late)
    MissPolicy missPolicy = MissPolicy::Dry;
    uint32_t heartbeatTimeoutMs = 500;
    uint32_t controlTimeoutMs = 5000;  // each control request's reply
    uint32_t restartBackoffMs = 100;
    uint32_t maxCrashes = 3;
    bool allowTestFaults = false;  // tests: the host honours TestFault
};

enum class HostState : uint8_t { Stopped, Starting, Running, Restarting, Failed };

struct IsolatedStatus {
    HostState state = HostState::Stopped;
    uint32_t crashes = 0;   // host exits, hangs and failed restarts since start()
    uint32_t restarts = 0;  // hosts started after the first
    int64_t hostPid = 0;    // the running host's, else 0
    std::string lastError;
};

class IsolatedProcessor {
public:
    IsolatedProcessor() = default;
    ~IsolatedProcessor();  // stop()
    IsolatedProcessor(const IsolatedProcessor&) = delete;
    IsolatedProcessor& operator=(const IsolatedProcessor&) = delete;

    // Off the audio thread. Returns once the first host runs the component (true) or did not start (false, Failed:
    // a load or prepare failure is not retried). Not while process() may run.
    bool start(const IsolatedConfig& config, std::string* error);
    // Asks the host to shut down (killing it when it does not), then joins the supervisor. Not while process() runs.
    void stop();

    // The audio callback's step (AudioSide::process): never allocates, locks, waits, logs or does I/O.
    void process(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                 const BlockEvent* events = nullptr, uint32_t eventCount = 0) noexcept {
        audio_.process(in, out, channels, frames, events, eventCount);
    }

    HostState state() const noexcept { return state_.load(std::memory_order_acquire); }
    IsolatedStatus status() const;
    const AudioSide& exchange() const noexcept { return audio_; }
    // Tests: asks a host started with allowTestFaults to crash or hang (ControlFault).
    bool sendTestFault(ControlFault kind, std::string* error);

private:
    void supervise();
    bool launch(std::string* error);    // the supervisor's: a new host, Hello, Load, Prepare
    void crashed(const std::string& why);
    void shutdownHost();
    bool request(ControlType type, const ControlWriter& payload, uint64_t* value, std::string* error);
    void setState(HostState s) noexcept { state_.store(s, std::memory_order_release); }

    IsolatedConfig config_;
    ShmRegion region_;
    WakeEvent wake_;
    AudioSide audio_;

    // The host and its channel: the supervisor's, and sendTestFault's under controlMutex_.
    std::mutex controlMutex_;
    std::unique_ptr<HostProcess> host_;
    ControlChannel channel_;
    uint32_t nextRequest_ = 1;

    mutable std::mutex statusMutex_;
    IsolatedStatus status_;
    std::atomic<HostState> state_{HostState::Stopped};

    std::thread supervisor_;
    std::mutex wakeMutex_;
    std::condition_variable wakeCv_;
    bool stopping_ = false;      // under wakeMutex_
    bool firstDone_ = false;     // under wakeMutex_: the first launch has finished
    bool firstOk_ = false;
    std::string firstError_;
};

}  // namespace caw::isolation

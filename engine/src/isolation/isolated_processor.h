// A component run in the isolated host process: the engine's side, with crash and hang recovery off the audio thread.
#pragma once

#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "isolation/block_exchange.h"
#include "isolation/control_protocol.h"
#include "isolation/host_process.h"
#include "isolation/shm_region.h"
#include "isolation/wake.h"

// CAW_ISOLATED_HOST: the loader's Isolated path runs each instance through one (isolated_module.h); the C API reaches it
// only through caw_engine_load_component, and the app offers no Isolated choice yet.
//
// start() makes the shared region (ShmRegion::createIsolated) and the audio side once, for the processor's lifetime,
// and a supervisor thread that starts caw_plugin_host (HostProcess), says Hello, loads the component, asks for its
// description (Describe, page by page, every field checked: descriptor()) and prepares it.
// process() is the audio callback's call: AudioSide::process alone, so it never waits on the host; while the host is
// dead, hung or restarting, its blocks miss and play the dry delay (or silence), faded in and out (block_exchange.h).
// The supervisor checks every 5 ms whether the host has exited and whether its heartbeat (counted by the host's audio
// loop in ring 1's control) has stood still for heartbeatTimeoutMs and three ticks after it; either way it kills and
// reaps the host, counts a crash and, after a backoff (restartBackoffMs, doubling, at most 5 s), starts a new one on
// the same region, which carries on from the rings' counters. A tick that comes far late (this process or the machine
// was frozen) restarts the heartbeat's timeout instead of counting the freeze. Each crash is forgiven after
// crashDecayMs with no other; at maxCrashes unforgiven crashes it gives up (Failed): the audio keeps bypassing until
// stop(). Before each restart the region's header must still be what this side wrote; a host that changed it leaves
// the processor Failed. stop() cuts a control request short (Load included). status() is for a later UI.
// A restarted host must describe the same component; before its Prepare it is given the last state saved or loaded
// here (saveState, loadState: kept in this process) and the last parameter values the audio thread sent, so a crash
// loses only what changed since. Parameters change from the audio thread, as ring events (parameterEvent,
// spsc_ring.h) in the descriptor's order; process() keeps each one's last value in a preallocated array of atomics.
// The supervisor starts every host itself, so Linux's PR_SET_PDEATHSIG (tied to the starting thread) lasts as long
// as the processor.
namespace caw::isolation {

struct IsolatedConfig {
    std::string hostPath;     // caw_plugin_host
    std::string libraryPath;  // the component's file
    std::string componentId;  // a plug-in's: its CLAP id, or "vst3." and its class id
    LoadFormat format = LoadFormat::Component;  // what libraryPath is (Load, List)
    // The SHA-256 (64 lowercase hex digits) of the file the engine scanned: the host refuses to load a file whose own
    // scan gives another (Load). Empty: not checked (tests that start a host directly).
    std::string librarySha256;
    // Started by an offline render (export, stems: buildingOffline): a plug-in's work a format would hand to another
    // thread is done at once in its process() (HostedInstance::runOffline), so the render does not depend on timing.
    bool offline = false;
    double sampleRate = 48000.0;
    uint32_t maxFrames = 512;      // the most frames a process() call carries (the ring's block size)
    // The most frames the component is activated for (Load's latency probe and Prepare): the engine's block, as the
    // in-process path activates with; 0: maxFrames.
    uint32_t processFrames = 0;
    uint32_t channels = 2;         // in and out
    uint32_t latencyFrames = 0;    // 0: maxFrames (one block late)
    uint32_t ringSlots = 4;        // blocks each ring holds (a power of two, 2 to 16): blocks in flight within the latency
    MissPolicy missPolicy = MissPolicy::Dry;
    uint32_t heartbeatTimeoutMs = 500;
    // Each control request's reply but Load's, and the whole description's (all its pages together). A state
    // transfer gets this plus a second for each kMinStateBytesPerSecond of its size, in all.
    uint32_t controlTimeoutMs = 5000;
    uint32_t loadTimeoutMs = 30000;    // Load's reply (the host opens, scans and initialises the library)
    uint32_t restartBackoffMs = 100;
    uint32_t maxCrashes = 3;           // unforgiven crashes before giving up
    uint32_t crashDecayMs = 60000;     // a crash is forgiven after this long with no other
    bool allowTestFaults = false;      // tests: the host honours TestFault
    std::string testHostMode;          // tests, with allowTestFaults: the host's --test-mode (plugin_host.h)
    bool testHostModeOnRestart = false;  // tests: give testHostMode to restarted hosts only
    uint32_t stateChunkBytes = 0;        // tests: a state's chunk size (0: kMaxStateChunk; at most it)
    // The parameters' values the component starts with (a project's), by id, in place of the defaults: they reach
    // the host before its first block (SetParameters, no ramp), as in-process setInitial. An unknown id or a value
    // that is not finite fails start(); a value outside the range is clamped to it.
    std::vector<std::pair<std::string, double>> initialParameters;
};

// The slowest a state transfer may go before the host counts as stuck (killed, and restarted as after a crash).
inline constexpr uint64_t kMinStateBytesPerSecond = 4ull << 20;

enum class HostState : uint8_t { Stopped, Starting, Running, Restarting, Failed };

struct IsolatedStatus {
    HostState state = HostState::Stopped;
    uint32_t crashes = 0;       // host exits, hangs and failed restarts not yet forgiven (crashDecayMs)
    uint32_t totalCrashes = 0;  // all of them since start()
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
    // Off the audio thread, on a processor not started: a host lists the plug-ins of the plug-in file `config` names
    // (List: libraryPath, librarySha256, format Clap, Vst3 or Lv2; loadTimeoutMs bounds it), then is shut down. The listing
    // is checked (decodeList). False (lists empty) when the host could not start or refused the file.
    bool list(const IsolatedConfig& config, std::vector<ListedPlugin>* plugins, std::vector<std::string>* skipped,
              std::string* error);

    // The audio callback's step (AudioSide::process): never allocates, locks, waits, logs or does I/O. Parameter
    // events among `events` also set the values a restarted host is given. A parameter change that did not reach
    // the host (ring 0 full: the host behind, paused or dead; or past the block's events) is sent again, at frame 0
    // with its latest value, in the next block that goes; so is every parameter once after a restart.
    void process(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                 const BlockEvent* events = nullptr, uint32_t eventCount = 0) noexcept {
        step(in, out, channels, frames, events, eventCount, 0);
    }
    // The audio callback's (between blocks): the exchange forgets everything from before (AudioSide::reset) and the
    // host resets the component before the next block that goes (a Reset event at its frame 0). Never waits.
    void reset() noexcept {
        audio_.reset();
        resetPending_ = true;
    }
    // A worker thread's step (play-ahead, export; never the audio callback): AudioSide::processWaiting, which waits up
    // to `timeoutUs` for the host's output before bypassing; it does not wait while no host runs (restarting,
    // failed or stopped), so a worker is not slowed by a timeout a block.
    void processWaiting(const float* const* in, float* const* out, uint32_t channels, uint32_t frames,
                        uint32_t timeoutUs, const BlockEvent* events = nullptr, uint32_t eventCount = 0) noexcept {
        step(in, out, channels, frames, events, eventCount, state() == HostState::Running ? timeoutUs : 0);
    }

    // After a start() that succeeded: the component as its host described it, checked; the same for the processor's
    // lifetime. Its parameters' order is the Parameter events' index.
    const IsolatedDescriptor& descriptor() const noexcept { return descriptor_; }
    // Off the audio thread, while the host runs: the component's state (at most the description's maxStateBytes,
    // itself at most kMaxIsolatedStateBytes), read in chunks and checked; kept here for a restart.
    bool saveState(std::vector<uint8_t>* out, uint32_t* version, std::string* error);
    // Off the audio thread: sends a state for the component to load (the host pauses its audio for it); once it is
    // loaded it is kept here for a restart. A refused state changes nothing kept. While the host is restarting the
    // state is kept and given to the new host before its first block (`pending` true; the host's verdict comes then:
    // a refusal is a failed restart). False with no host to give it to (stopped, failed).
    bool loadState(const uint8_t* data, std::size_t size, uint32_t version, std::string* error,
                   bool* pending = nullptr);
    // Off the audio thread, while the host runs: the component's latency now (Latency), within `timeoutMs`. A host
    // whose channel went out of step is killed (and restarted as after a crash).
    bool latency(uint32_t* frames, std::string* error, uint32_t timeoutMs);
    // The last parameter value process() sent for parameter `index` (the default before any), for tests and a UI.
    float parameterValue(uint32_t index) const noexcept {
        return index < paramCount_ ? paramValues_[index].load(std::memory_order_relaxed) : 0.0f;
    }

    HostState state() const noexcept { return state_.load(std::memory_order_acquire); }
    IsolatedStatus status() const;
    const AudioSide& exchange() const noexcept { return audio_; }
    // Tests: asks a host started with allowTestFaults to crash, hang or pause (ControlFault, with its argument).
    bool sendTestFault(ControlFault kind, uint32_t arg, std::string* error);
    // Tests: the supervisor sleeps this long at its next tick, as a frozen process would.
    void stallSupervisorForTest(uint32_t ms) noexcept { stallForTest_.store(ms, std::memory_order_relaxed); }

private:
    void supervise();
    bool makeRegion(std::string* error);            // start's and list's: the region, the wake and the audio side
    bool spawn(bool restart, std::string* error);   // a new host, and Hello
    bool launch(bool restart, std::string* error);  // the supervisor's: spawn, then Load, Describe, Prepare
    void killHost();
    void crashed(const std::string& why);
    void failed(const std::string& why);  // gives up at once, not a crash
    void shutdownHost();
    bool headerIntact(std::string* why) const;
    // One request and its Reply; `body` gets the Reply's body (without it, a body is malformed).
    bool request(ControlType type, const ControlWriter& payload, uint64_t* value, std::string* error,
                 uint32_t timeoutMs, bool cancellable, std::vector<unsigned char>* body = nullptr);
    bool describe(IsolatedDescriptor* out, std::string* error);         // the supervisor's (launch)
    bool applyInitialParameters(std::string* error);                    // the first launch's
    // A state transfer: within one deadline in all (controlTimeoutMs plus the size at kMinStateBytesPerSecond).
    bool sendState(const uint8_t* data, std::size_t size, uint32_t version, std::string* error);
    uint32_t stateChunk() const noexcept;
    bool sendParameters(std::string* error);
    // saveState / loadState: a host whose channel went out of step is killed, so the supervisor restarts it.
    void dropOutOfStepHost();
    // The audio side's step with the parameter bookkeeping; the audio thread's (or one worker's) only.
    void step(const float* const* in, float* const* out, uint32_t channels, uint32_t frames, const BlockEvent* events,
              uint32_t eventCount, uint32_t waitUs) noexcept;
    void markPending(uint32_t index) noexcept;
    void setState(HostState s) noexcept { state_.store(s, std::memory_order_release); }

    IsolatedConfig config_;
    ShmRegion region_;
    RegionHeader savedHeader_{};  // the header as formatted, checked before each restart
    WakeEvent wake_;
    AudioSide audio_;

    // The host and its channel: the supervisor's, and sendTestFault's under controlMutex_.
    std::mutex controlMutex_;
    std::unique_ptr<HostProcess> host_;
    ControlChannel channel_;
    uint32_t nextRequest_ = 1;
    bool channelBroken_ = false;  // a request was cut short or answered wrongly: the channel is out of step
    // The description (set by the first launch; a restart must match it) and the state kept for a restart.
    IsolatedDescriptor descriptor_;
    std::vector<uint8_t> savedState_;
    uint32_t savedVersion_ = 0;
    bool haveSavedState_ = false;
    // The last value of each parameter process() sent (allocated by the first launch, before process may run).
    std::unique_ptr<std::atomic<float>[]> paramValues_;
    uint32_t paramCount_ = 0;
    // The audio thread's: parameters whose latest value has not gone into ring 0 yet (a FIFO of indices, each at most
    // once), and the block's events (re-sends first, then the caller's). All sized by the first launch.
    std::unique_ptr<uint32_t[]> pendingList_;
    std::unique_ptr<uint8_t[]> isPending_;
    uint32_t pendingHead_ = 0, pendingCount_ = 0;
    std::vector<BlockEvent> sendScratch_;
    std::atomic<bool> resendAll_{false};  // the supervisor sets it once a restarted host runs
    bool resetPending_ = false;           // the audio thread's: a Reset event goes with the next block sent
    std::atomic<bool> cancel_{false};  // stop() has begun
    std::atomic<uint32_t> stallForTest_{0};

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

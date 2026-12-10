// A C.A.W component run in the isolated host process as an engine component: the loader's Isolated trust level.
#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

#include "isolation/isolated_processor.h"
#include "module_registry.h"

// CAW_ISOLATED_HOST only. ModuleRegistry::loadSharedLibrary with NativeModuleTrust::Isolated scans the file as a
// Trusted load does, then describeIsolatedComponent starts the host once (a probe) to learn the component's
// description, and the registry keeps a foreign entry (module_registry.h) whose owner is an IsolatedComponent and
// whose instances are IsolatedModuleProcessors. Each instance runs its own host process, started at activate.
//
// The descriptor the engine sees is built from the host's description (control_protocol.h): the id, name, role,
// version, tail and state size as described; a stereo audio input "in" (when the component has an audio input) and a
// stereo audio output "out"; whole domain only, no capabilities; every parameter with its range, default, step,
// curve, unit, name and flags, but with no smoothing (the host smooths with the component's own) and no choice labels
// (a choice parameter reads as a stepped number: the labels are not described). latencyFrames is the component's own
// plus kIsolatedLatencyFrames, the exchange's delay, so the engine compensates it like any latency.
// Only components with a stereo output and a stereo input or none load (the host passes no notes, MIDI or other
// ports yet): instruments and event processors are refused. The same holds for CLAP and VST3 plug-ins, which the
// plug-in loader runs here too (format; the host opens them through src/hosting/ as the Trusted path does).
//
// The host is the caw_plugin_host program beside the engine's own binary (libcaw, or the executable it is linked
// into: engineBinaryPath): a host path that resolves (links followed) outside that directory is refused. The host
// re-opens the library by its path, so it is given the SHA-256 the engine's scan computed and refuses (LoadFailed) a
// file whose own scan differs. Hosts are limited: at most kMaxLiveIsolatedHosts at once for playback and
// kMaxOfflineIsolatedHosts for offline renders; each start waits at most
// kIsolatedLoadTimeoutMs for the load; a library whose start timed out once fails its other instances at once; and a
// project build (IsolatedStartBudget) spends at most kIsolatedStartBudgetMs starting hosts in all.
namespace caw::isolation {

// The exchange's delay: a whole device callback. The device hands Engine::process at most DeviceRender::kChunk frames
// at once and the engine runs them as 64-frame blocks back to back, so a block's answer is due one callback later:
// the host has a callback period to answer every block of a callback (a delay of one 64-frame block would leave the
// later blocks of a callback none).
inline constexpr uint32_t kIsolatedLatencyFrames = 512;
// A parameter that moves within a block (automation, modulation) reaches the host every this many frames.
inline constexpr uint32_t kIsolatedEventSpacing = 8;
inline constexpr uint32_t kMaxLiveIsolatedHosts = 32;
// Hosts that offline renders (exports, stems, freeze: buildingOffline) start, counted apart from playback's, so an
// export never takes playback's places (and playback never an export's).
inline constexpr uint32_t kMaxOfflineIsolatedHosts = 8;  // a phone's memory: each host is a process
inline constexpr uint32_t kIsolatedLoadTimeoutMs = 10000;
inline constexpr uint32_t kIsolatedStartBudgetMs = 30000;
// An offline render's (export, stems) wait for a block's answer before it plays dry (processWaiting).
inline constexpr uint32_t kIsolatedOfflineWaitUs = 2000000;
// The pump's wait for one host's latency (a host that does not answer in time is killed and restarted as hung).
inline constexpr uint32_t kIsolatedLatencyPollMs = 500;

// The host program new isolated instances start: caw_plugin_host beside the engine's binary (or the test override);
// empty when there is none there or it resolves outside that directory.
std::string isolatedHostPath();
// The host program beside `binaryPath` (a file), or empty when its directory is unknown or the host's path, links
// followed, is not in that directory. A host that does not exist yet is returned (the caller checks it is a file).
std::string hostPathBeside(const std::string& binaryPath);
// Tests: the host program to use in place of the one beside the engine ("" to go back to it). Control thread.
void setIsolatedHostPathForTest(const std::string& path);

// Tests: the limits above, and a --test-mode for new hosts (with allowTestFaultsForTest).
struct IsolatedLimits {
    uint32_t maxLiveHosts = kMaxLiveIsolatedHosts;
    uint32_t maxOfflineHosts = kMaxOfflineIsolatedHosts;
    uint32_t loadTimeoutMs = kIsolatedLoadTimeoutMs;
    uint32_t startBudgetMs = kIsolatedStartBudgetMs;
};
void setIsolatedLimitsForTest(const IsolatedLimits& limits);
void setIsolatedHostModeForTest(const std::string& mode);
// Hosts started by playback's instances, and by offline renders' (buildingOffline), not yet stopped.
uint32_t liveIsolatedHosts() noexcept;
uint32_t offlineIsolatedHosts() noexcept;
// Whether an activate on this thread was refused for the offline renders' cap since the last call (an export's
// error names it); clears it.
bool takeOfflineHostCapRefusal() noexcept;

// Around a project build (engine_project.cpp), on its thread: the hosts its instances start share one deadline
// (startBudgetMs from here); an instance activated once it has passed fails at once. Nested: the outer one counts.
class IsolatedStartBudget {
public:
    IsolatedStartBudget() noexcept;
    ~IsolatedStartBudget();
    IsolatedStartBudget(const IsolatedStartBudget&) = delete;
    IsolatedStartBudget& operator=(const IsolatedStartBudget&) = delete;

private:
    bool outer_ = false;
};

// A registered isolated component: what every instance needs, and the descriptor they share (the registry's).
struct IsolatedComponent {
    std::string libraryPath;
    std::string hostPath;
    std::string sha256;  // the engine's scan of the library: the host checks its own against it
    LoadFormat format = LoadFormat::Component;  // a C.A.W component, or a plug-in of a CLAP or VST3 file
    std::atomic<bool> loadTimedOut{false};  // a start timed out: the other instances fail at once
    IsolatedDescriptor described;  // the probe host's description; each instance's host must describe the same
    ModuleDescriptor descriptor;
    std::vector<PortDescriptor> ports;
    std::vector<ParameterDescriptor> parameters;
};

// Starts the host on the library (after the caller's pre-load scan) and makes the registration. On failure `code`
// says why: IsolationUnavailable (no host program, or the platform cannot seal the shared region), LoadFailed (the
// host could not load, describe or prepare it, the file is not the one scanned (`sha256`), or its ports are not ones
// the host runs), ComponentIdMismatch.
// A plug-in (`format` Clap or Vst3: the plug-in loader's Isolated path, plugin_loader.h) is probed at `sampleRate`,
// the rate its latency is described at; an instance whose host describes another latency at its own rate fails to
// activate. `timeoutMs` (0: the limits') bounds the probe's waits (the plug-in loader's deadline for a whole file).
std::shared_ptr<IsolatedComponent> describeIsolatedComponent(const std::string& path, std::string_view expectedId,
                                                             const std::string& sha256, ModuleLoadError* code,
                                                             std::string* error,
                                                             LoadFormat format = LoadFormat::Component,
                                                             double sampleRate = 48000.0, uint32_t timeoutMs = 0);
// A description of its own for an offline render's registry (ModuleRegistry::lend): the same library, file hash and
// description, and loadTimedOut as `from` has it now (a library that timed out live fails the render's instances at
// once), set apart from then on, so a host that times out in an export never stops playback's instances, and the
// render never holds the live registration's owner. Null if it can't be made.
std::shared_ptr<IsolatedComponent> copyIsolatedComponent(const IsolatedComponent& from);
// The plug-in loader's Isolated path: a host lists the plug-ins of the CLAP or VST3 file at `path` (after the
// caller's pre-load scan, whose SHA-256 the host checks its own against). On failure `code` says why, as for
// describeIsolatedComponent (IsolationUnavailable, LoadFailed).
bool listIsolatedPlugins(const std::string& path, LoadFormat format, const std::string& sha256,
                         std::vector<ListedPlugin>* plugins, std::vector<std::string>* skipped, ModuleLoadError* code,
                         std::string* error);
// The registration's ForeignCreate: an instance holding a copy of `owner` (an IsolatedComponent).
std::unique_ptr<ModuleProcessor> createIsolatedModule(const std::shared_ptr<void>& owner) noexcept;

// An isolated component's instance. activate (control thread) starts its host with the project's values
// (setInitialParameters, given by the chain before activate) and the last state loaded or saved here; deactivate and
// the destructor stop it. process (audio thread) only steps the exchange: it never waits, allocates, locks, logs or
// does I/O; a block the host has not answered in time plays the input delayed (dry), faded. An instance activated
// by an offline build (buildingOffline: export, stems) runs on the render's thread and waits for each answer instead
// (processWaiting, up to kIsolatedOfflineWaitUs), so an export is the same each time. Parameter values that changed
// go to the host as Parameter events: a constant at frame 0, a value that moves within the block (per-frame samples)
// every kIsolatedEventSpacing frames, then the component's own smoothing. reset (the chain's, back from a bypass)
// clears the exchange and has the host reset the component before the next block (a Reset event): never waits.
// State save and load go over the control channel (control thread); a save while the host is restarting or failed
// gives the last state kept here.
class IsolatedModuleProcessor final : public ModuleProcessor, public InitialParameters, public HeldForeignOwner {
public:
    explicit IsolatedModuleProcessor(std::shared_ptr<void> owner);
    ~IsolatedModuleProcessor() override;
    const std::shared_ptr<void>& heldForeignOwner() const noexcept override { return owner_; }

    // The registered descriptor, with this instance's latency: the plug-in's as its host reports it now (after a
    // state loads, or a change the host's idle work found; refreshLatency) plus kIsolatedLatencyFrames.
    const ModuleDescriptor& descriptor() const noexcept override { return descriptor_; }
    bool activate(double sampleRate, uint32_t maxFrames) noexcept override;
    void deactivate() noexcept override;
    using ModuleProcessor::process;
    bool process(const AudioProcessBlock& block) noexcept override;
    void reset() noexcept override;
    uint32_t stateVersion() const noexcept override;
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override;
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override;
    void setInitialParameters(const double* values, uint32_t count) noexcept override;

    // The plug-in loader's pump (PluginLoader::idle), for the live instances of the components `owners` names (each an
    // IsolatedComponent, as the registry's owner pointer): pollLatencies, without the engine's control lock, asks each
    // running host for its latency (at most kIsolatedLatencyPollMs each) and says whether any differs from its
    // descriptor's; refreshLatencies, under the control lock (Engine::idleForeignComponents), sets the descriptors'
    // and counts the changed ones.
    static bool pollLatencies(const std::vector<const void*>& owners);
    static uint32_t refreshLatencies(const std::vector<const void*>& owners);

    // The running host's processor (null before activate); tests and a later status UI.
    IsolatedProcessor* host() noexcept { return host_.get(); }

    // Tests: whether new instances start their host with test faults allowed (IsolatedConfig::allowTestFaults).
    static void allowTestFaultsForTest(bool on) noexcept;
    // Tests: the live instances, in creation order (control thread, or the thread that drives the engine).
    static std::vector<IsolatedModuleProcessor*> liveForTest();
    // Tests driving the engine on one thread as its callback: waits until every live instance whose host runs has
    // answered the last block it sent (so the next block plays the host's output), up to `timeoutMs`. False on timeout.
    static bool waitForHostsForTest(uint32_t timeoutMs);

private:
    // The host's latency now, plus the exchange's (descriptor_ takes it, off the audio thread).
    void takeLatency(IsolatedProcessor& host) noexcept;

    std::shared_ptr<void> owner_;  // first: destroyed last, so the registry entry outlives everything below
    const IsolatedComponent* component_ = nullptr;
    ModuleDescriptor descriptor_;  // the component's, with this instance's latency
    std::atomic<uint32_t> applied_{0};   // descriptor_.latencyFrames, for the pump's comparison
    std::atomic<uint32_t> reported_{0};  // the latency the pump last read (plus the exchange's)
    std::mutex hostMutex_;  // host_ replaced (activate, deactivate) or asked by the pump
    std::unique_ptr<IsolatedProcessor> host_;
    std::vector<float> lastSent_;           // the value the host was last sent, per parameter (audio thread)
    std::vector<BlockEvent> events_;        // a block's Parameter events, kEventsPerParameter per parameter at most
    bool offline_ = false;                  // activated by an offline build: process waits for the host
    bool counted_ = false;                  // holds one of the hosts' places (liveIsolatedHosts, offlineIsolatedHosts)
    bool countedOffline_ = false;           // that place is an offline render's
    std::vector<std::pair<std::string, double>> initial_;  // setInitialParameters
    // The last state loaded or saved (control thread): given to a new host at activate, and saved while none runs.
    mutable std::mutex stateMutex_;
    mutable std::vector<uint8_t> state_;
    mutable uint32_t stateVersion_ = 1;
    mutable bool haveState_ = false;
};

}  // namespace caw::isolation

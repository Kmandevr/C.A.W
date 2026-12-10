// A CLAP plug-in instance as an engine component (caw::ModuleProcessor), the seam a later batch wires into the registry.
#pragma once

// The same boundary the registry puts around a loaded C.A.W component (ComponentProcessor, module_registry.cpp):
// a ModuleDescriptor the engine owns, activate/deactivate on the control thread, process on the audio thread with
// views sized at activate, state through saveState/loadState. Not wired: nothing in the registry, the C API or the
// app creates one yet (docs/engine.md, "CLAP, VST3 and LV2 plug-in hosting").
//
// The descriptor: the plug-in's id and name; role Instrument ("instrument" feature), Effect ("audio-effect"),
// Analyzer ("analyzer"), else Utility; a stereo audio input when the plug-in has an audio input, always a stereo
// audio output, and an event input "notes" when its note port takes CLAP notes or MIDI (then it runs through
// processPorts). Each CLAP parameter becomes a parameter whose id is the CLAP id in decimal, in the plug-in's
// order. latencyFrames is the plug-in's latency, filled in at activate.
//
// Parameters: the engine's resolved value for each parameter is sent to the plug-in as a CLAP_EVENT_PARAM_VALUE at
// frame 0 of the block when it differs from the last value the plug-in received (block rate; ClapPlugin::process
// takes sample-accurate changes for a host that has them). The event list always has room for one per parameter,
// and after loadState every value is sent again. Notes: MIDI 2.0 (UMP type 4) and MIDI 1.0 (type 2) note on and
// off become CLAP note events at their frames (note id n > 0 becomes CLAP note id n - 1, the reverse of the CLAP
// export); MIDI 2.0 poly pressure, control change, program change, channel pressure and pitch bend become MIDI 1.0
// bytes (values scaled down by dropping low bits), other MIDI 1.0 channel messages pass as they are; anything else,
// and notes past the list's capacity, are dropped and counted (droppedNotes()).
//
// Restarts (clap_host.request_restart): idle() and serviceRestart() act on one on the main thread. A ProcessGate keeps
// the audio thread out (a block that comes meanwhile is refused: the engine plays it dry), the instance is deactivated,
// its audio ports read again and, if the engine had it active, activated again at the same rate and block size; its
// own state and parameter values stay (CLAP keeps them across activations) and every engine value is sent again. The
// new latency is not written to the descriptor there: refreshLatency() takes it (under the engine's lock in process).
// A request the plug-in raises during the restart's own activation is dropped (it would restart it forever), and
// at most RestartBudget::kMaxRestarts restarts are done in a window. Out of the chain (inactive, every block refused,
// the reason for takeRestartProblem()): ports it can't run (no main output of 1 or 2 channels, or, for an effect, no
// main input of 1 or 2 channels), a refused activation, one restart too many, or a block still running when the gate
// times out (then nothing is deactivated under it). The engine's next activate() tries again; ports it can't run are
// read and checked again there too, and keep it out (activate() still succeeds: the project plays it dry; a later restart the plug-in asks for may bring it back).

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include <caw/module.hpp>

#include "clap_plugin.h"
#include "hosted_instance.h"
#include "process_gate.h"

namespace caw::hosting {

class ClapProcessor final : public HostedInstance {
public:
    explicit ClapProcessor(std::unique_ptr<ClapPlugin> plugin);
    ~ClapProcessor() override;

    const ModuleDescriptor& descriptor() const noexcept override { return descriptor_; }
    bool usesProcessPorts() const noexcept override { return notes_; }

    bool activate(double sampleRate, uint32_t maxFrames) noexcept override;
    void deactivate() noexcept override;
    void reset() noexcept override;

    using ModuleProcessor::process;
    bool process(const AudioProcessBlock& block) noexcept override;
    bool processPorts(const ProcessBlock& block) noexcept override;

    // The plug-in's own state bytes (version 1), at most descriptor().maxStateBytes.
    uint32_t stateVersion() const noexcept override { return 1; }
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override;
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override;

    // Main thread: descriptor().latencyFrames set from the latency the adapter last read (no call into the
    // plug-in). True when it changed.
    bool refreshLatency() noexcept override;
    // Main thread: a restart the plug-in asked for, done (see the top of this file). True when one was.
    bool serviceRestart() noexcept override;
    // Main thread: why the last restart left the instance out of the chain (cleared); empty when it did not.
    std::string takeRestartProblem() override;
    // HostedInstance: the plug-in's own idle work, the latency it holds, and whether it asked for more.
    void pluginIdle() noexcept override;
    uint32_t currentLatency() const noexcept override;
    bool askedForMore() noexcept override;

    ClapPlugin& plugin() noexcept { return *plugin_; }
    // Events from the engine that did not reach the plug-in: past the list's capacity, or of a kind not passed on.
    uint64_t droppedNotes() const noexcept { return droppedNotes_.load(std::memory_order_relaxed); }

private:
    bool start(double sampleRate, uint32_t maxFrames) noexcept;  // activate() but the descriptor's latency
    bool runnable(std::string& why) const;
    void takeOut(const std::string& why) noexcept;  // out of the chain until the next activate(), with the reason
    bool run(const float* const* in, float* const* out, uint32_t frames, const ParameterValue* parameters,
             uint32_t parameterCount, const EventInput* notes, const Transport* transport) noexcept;

    std::unique_ptr<ClapPlugin> plugin_;
    ModuleDescriptor descriptor_;
    std::deque<std::string> strings_;  // the parameters' ids (decimal CLAP ids) and names, stable for descriptor_
    std::vector<PortDescriptor> ports_;
    std::vector<ParameterDescriptor> parameters_;
    std::vector<uint32_t> paramIds_;   // CLAP ids, in descriptor order
    std::vector<double> lastSent_;     // the value last sent per parameter (NaN: none yet; audio thread)
    std::vector<uint32_t> sentIndex_;  // per parameter event in a block, its parameter's index
    std::atomic<bool> resend_{false};  // loadState: send every engine value again
    std::atomic<uint64_t> droppedNotes_{0};
    std::vector<ClapInputEvent> events_;  // preallocated at activate
    bool notes_ = false;
    bool active_ = false;
    uint32_t maxFrames_ = 0;
    // Main thread: what the engine asked for last (activate's rate and block size until deactivate), and a
    // restart's problem not yet taken.
    bool wanted_ = false;
    double sampleRate_ = 0.0;
    uint32_t wantedFrames_ = 0;
    std::string problem_;
    bool restartFailed_ = false;  // out of the chain: requests are dropped until the next activate()
    bool layoutRefused_ = false;  // a restart found ports it can't run: activate() checks them again
    RestartBudget budget_;
    ProcessGate gate_;
};

}  // namespace caw::hosting

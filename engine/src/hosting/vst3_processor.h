// A VST3 plug-in instance as an engine component (caw::ModuleProcessor), the seam a later batch wires into the registry.
#pragma once

// The sibling of ClapProcessor, the same boundary the registry puts around a loaded C.A.W component
// (ComponentProcessor, module_registry.cpp). Not wired: nothing in the registry, the C API or the app creates one
// yet (docs/engine.md, "CLAP and VST3 plug-in hosting").
//
// The descriptor: id "vst3." and the class id in hex, the class name; role Instrument (sub-category
// "Instrument"), Analyzer ("Analyzer"), Utility ("Tools"), Effect ("Fx"), else Utility; a stereo audio input when
// the plug-in has an audio input bus, always a stereo audio output, and an event input "notes" when it has an event
// input bus (then it runs through processPorts). Each parameter that is not read-only becomes a parameter whose id
// is the VST3 id in decimal and whose range is VST3's normalized 0..1 (default its defaultNormalizedValue, step
// 1/stepCount for a stepped one, automatable from kCanAutomate). latencyFrames is filled in at activate.
//
// Parameters: the engine's value for each parameter goes to the plug-in at frame 0 of the block when it differs from
// the last value it received (block rate); at activate the last values are the controller's (getParamNormalized),
// so an unchanged default is not sent, and after loadState every value is sent again. A value counts as received only
// when the plug-in took that event and its process returned kResultOk; otherwise it is sent again next block.
//
// Main thread: idle() (the owner calls it regularly, as for a CLAP plug-in's main-thread callbacks) runs
// Vst3Plugin::idle(): restarts are acted on (a latency change updates descriptor().latencyFrames, which the caller
// then re-reads), and the plug-in's reported values reach its controller and Vst3Plugin::outputValue() (meters). Notes: MIDI 2.0 (UMP type 4)
// and MIDI 1.0 (type 2) note on and off become VST3 note events at their frames (note id n > 0 becomes VST3 note id
// n - 1, the reverse of the VST3 export), poly pressure a PolyPressureEvent. VST3 has no MIDI events: control
// change, channel pressure (Vst::kAfterTouch) and pitch bend (Vst::kPitchBend) reach the plug-in only as the
// parameters its controller assigns them through Vst::IMidiMapping (pluginterfaces/vst/ivsteditcontroller.h,
// ivstmidicontrollers.h), at full MIDI 2.0 resolution; without an assignment, and for program change and anything
// else, the event is dropped and counted (droppedNotes()), as are notes past the list's capacity.
//
// Restarts: idle() and serviceRestart() act on kIoChanged (needsReactivate: the instance deactivated and activated
// again, which reads the buses again) and kReloadComponent (needsRecreate: a new instance of the class takes the old
// one's state, component and controller, which carries the plug-in's own parameter
// values, then is activated if the engine had the old one active and is sent every engine value again in its first
// block; the descriptor stays as it was, so a parameter the new instance lacks is dropped). A ProcessGate keeps the
// audio thread out meanwhile (a block that comes is refused: the engine plays it dry). The new latency is not written
// to the descriptor there: refreshLatency() takes it. Buses it can't run (a main output of other than 1 or 2
// channels, or an effect's main input likewise), a refused activation or a new instance that can't be made leave it
// inactive, out of the chain (every block refused) until the engine activates it again, with the reason for
// takeRestartProblem().
//
// State: version 1, the component's bytes and the controller's: a 4-byte little-endian length of the component's,
// its bytes, then the controller's to the end.

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include <caw/module.hpp>

#include "process_gate.h"
#include "vst3_plugin.h"

namespace caw::hosting {

class Vst3Processor final : public ModuleProcessor {
public:
    explicit Vst3Processor(std::unique_ptr<Vst3Plugin> plugin);
    ~Vst3Processor() override;

    const ModuleDescriptor& descriptor() const noexcept override { return descriptor_; }
    bool usesProcessPorts() const noexcept override { return notes_; }

    bool activate(double sampleRate, uint32_t maxFrames) noexcept override;
    void deactivate() noexcept override;
    void reset() noexcept override;

    using ModuleProcessor::process;
    bool process(const AudioProcessBlock& block) noexcept override;
    bool processPorts(const ProcessBlock& block) noexcept override;

    uint32_t stateVersion() const noexcept override { return 1; }
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override;
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override;

    // Main thread: the plug-in's idle work (see the top of this file). True when descriptor().latencyFrames changed.
    bool idle() noexcept;
    // Main thread: descriptor().latencyFrames set from the latency the adapter last read (no call into the
    // plug-in). True when it changed.
    bool refreshLatency() noexcept;
    // Main thread: a restart the plug-in asked for, done (see the top of this file). True when one was.
    bool serviceRestart() noexcept;
    // Main thread: why the last restart left the instance out of the chain (cleared); empty when it did not.
    std::string takeRestartProblem();

    Vst3Plugin& plugin() noexcept { return *plugin_; }
    uint64_t droppedNotes() const noexcept { return droppedNotes_.load(std::memory_order_relaxed); }

private:
    bool start(double sampleRate, uint32_t maxFrames) noexcept;  // activate() but the descriptor's latency
    bool runnable(std::string& why) const;
    bool recreate(std::string& why);
    bool run(const float* const* in, float* const* out, uint32_t frames, const ParameterValue* parameters,
             uint32_t parameterCount, const EventInput* notes, const Transport* transport) noexcept;

    std::unique_ptr<Vst3Plugin> plugin_;
    ModuleDescriptor descriptor_;
    std::string id_;
    std::deque<std::string> strings_;  // the parameters' ids (decimal VST3 ids) and names, stable for descriptor_
    std::vector<PortDescriptor> ports_;
    std::vector<ParameterDescriptor> parameters_;
    std::vector<uint32_t> paramIds_;   // VST3 ids, in descriptor order
    std::vector<double> lastSent_;     // the value last sent per parameter (NaN: none yet; audio thread)
    std::vector<uint32_t> sentIndex_;  // per parameter event in a block, its parameter's index
    std::atomic<bool> resend_{false};
    std::atomic<uint64_t> droppedNotes_{0};
    std::vector<Vst3InputEvent> events_;  // preallocated at activate
    std::vector<uint8_t> accepted_;       // per event of a block, whether the plug-in took it
    bool notes_ = false;
    bool active_ = false;
    uint32_t maxFrames_ = 0;
    // Main thread: what the engine asked for last (activate's rate and block size until deactivate), a restart that
    // failed (not tried again until the next activate) and its problem not yet taken.
    bool wanted_ = false;
    double sampleRate_ = 0.0;
    uint32_t wantedFrames_ = 0;
    bool restartFailed_ = false;
    std::string problem_;
    ProcessGate gate_;
};

}  // namespace caw::hosting

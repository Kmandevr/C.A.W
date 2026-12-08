// A CLAP plug-in instance as an engine component (caw::ModuleProcessor), the seam a later batch wires into the registry.
#pragma once

// The same boundary the registry puts around a loaded C.A.W component (ComponentProcessor, module_registry.cpp):
// a ModuleDescriptor the engine owns, activate/deactivate on the control thread, process on the audio thread with
// views sized at activate, state through saveState/loadState. Not wired: nothing in the registry, the C API or the
// app creates one yet (docs/engine.md, "CLAP plug-in hosting").
//
// The descriptor: the plug-in's id and name; role Instrument ("instrument" feature), Effect ("audio-effect"),
// Analyzer ("analyzer"), else Utility; a stereo audio input when the plug-in has an audio input, always a stereo
// audio output, and an event input "notes" when its note port takes CLAP notes or MIDI (then it runs through
// processPorts). Each CLAP parameter becomes a parameter whose id is the CLAP id in decimal, in the plug-in's
// order. latencyFrames is the plug-in's latency, filled in at activate.
//
// Parameters: the engine's resolved value for each parameter is sent to the plug-in as a CLAP_EVENT_PARAM_VALUE at
// frame 0 of the block when it differs from the last value sent (block rate; ClapPlugin::process takes
// sample-accurate changes for a host that has them). Notes: MIDI 2.0 (UMP type 4) and MIDI 1.0 (type 2) note on
// and off become CLAP note events at their frames (note id n > 0 becomes CLAP note id n - 1, the reverse of the
// CLAP export); other MIDI 1.0 channel messages pass as MIDI; anything else is dropped.

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include <caw/module.hpp>

#include "clap_plugin.h"

namespace caw::hosting {

class ClapProcessor final : public ModuleProcessor {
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

    ClapPlugin& plugin() noexcept { return *plugin_; }

private:
    bool run(const float* const* in, float* const* out, uint32_t frames, const ParameterValue* parameters,
             uint32_t parameterCount, const EventInput* notes, const Transport* transport) noexcept;

    std::unique_ptr<ClapPlugin> plugin_;
    ModuleDescriptor descriptor_;
    std::vector<std::string> strings_;  // the parameters' ids (decimal CLAP ids), stable for descriptor_
    std::vector<PortDescriptor> ports_;
    std::vector<ParameterDescriptor> parameters_;
    std::vector<uint32_t> paramIds_;   // CLAP ids, in descriptor order
    std::vector<double> lastSent_;     // the value last sent per parameter (NaN: none yet)
    std::vector<ClapInputEvent> events_;  // preallocated at activate
    bool notes_ = false;
    bool active_ = false;
    uint32_t maxFrames_ = 0;
};

}  // namespace caw::hosting

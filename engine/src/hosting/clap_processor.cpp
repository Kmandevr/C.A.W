// A CLAP plug-in instance as an engine component: its descriptor, process blocks, events, parameters and state.
#include "clap_processor.h"

#include <clap/clap.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>

namespace caw::hosting {

ClapProcessor::ClapProcessor(std::unique_ptr<ClapPlugin> plugin) : plugin_(std::move(plugin)) {
    const ClapPluginInfo& info = plugin_->info();
    notes_ = plugin_->acceptsNotes();
    if (!plugin_->audioInputs().empty()) ports_.push_back(stereoInput("in"));
    ports_.push_back(stereoOutput("out"));
    if (notes_) ports_.push_back({"notes", PortType::Event, ChannelLayout::None, true, 0, false, 0.0f});

    // The parameter list is held fixed from here: a rescan the plug-in asks for is recorded, not done
    // (ClapPlugin::parameterRescanNeeded), and the descriptor's ids and names are this processor's own copies.
    plugin_->lockParameterInfo();
    const std::vector<ClapParamInfo>& params = plugin_->parameters();
    for (const ClapParamInfo& p : params) {
        ParameterDescriptor d;
        d.id = strings_.emplace_back(std::to_string(p.id));
        d.name = strings_.emplace_back(p.name);
        d.minimum = p.minimum;
        d.maximum = p.maximum;
        d.defaultValue = p.defaultValue;
        // clap/ext/params.h: a stepped parameter takes integer values; with integer bounds it snaps in steps of 1.
        if ((p.flags & CLAP_PARAM_IS_STEPPED) && std::floor(p.minimum) == p.minimum && std::floor(p.maximum) == p.maximum)
            d.step = 1.0;
        d.automatable = (p.flags & CLAP_PARAM_IS_AUTOMATABLE) != 0;
        d.modulatable = (p.flags & CLAP_PARAM_IS_MODULATABLE) != 0;
        parameters_.push_back(d);
        paramIds_.push_back(p.id);
    }
    lastSent_.assign(parameters_.size(), std::numeric_limits<double>::quiet_NaN());
    sentIndex_.assign(parameters_.size(), 0);

    descriptor_.id = info.id;
    descriptor_.name = info.name;
    descriptor_.apiVersion = 1;
    descriptor_.version = 1;
    descriptor_.role = info.hasFeature("instrument")     ? ModuleRole::Instrument
                       : info.hasFeature("audio-effect") ? ModuleRole::Effect
                       : info.hasFeature("analyzer")     ? ModuleRole::Analyzer
                                                         : ModuleRole::Utility;
    descriptor_.ports = ports_.data();
    descriptor_.portCount = static_cast<uint32_t>(ports_.size());
    descriptor_.parameters = parameters_.empty() ? nullptr : parameters_.data();
    descriptor_.parameterCount = static_cast<uint32_t>(parameters_.size());
    descriptor_.maxStateBytes = static_cast<uint32_t>(kMaxClapStateBytes);
    descriptor_.capabilities = notes_ ? kCapabilityNotesIn : 0u;
}

ClapProcessor::~ClapProcessor() = default;  // ClapPlugin's destructor stops, deactivates and destroys

bool ClapProcessor::activate(double sampleRate, uint32_t maxFrames) noexcept {
    wanted_ = true;
    sampleRate_ = sampleRate;
    wantedFrames_ = maxFrames;
    problem_.clear();
    restartFailed_ = false;
    budget_.clear();
    gate_.open();  // the engine activates only an instance no block runs (a gate left shut by a stuck block)
    if (layoutRefused_) {
        // A restart found ports it can't run: read them again; still so, it stays out of the chain (not a failure
        // of the project, which plays it dry).
        plugin_->deactivate();
        active_ = false;
        maxFrames_ = 0;
        std::string why;
        try {
            if (const ClapResult r = plugin_->rescanAudioPorts(); !r.ok) why = r.message;
            else runnable(why);
        } catch (...) {
            why = "its ports could not be read";
        }
        if (!why.empty()) {
            problem_ = plugin_->info().name + " is out of the chain: " + why;
            descriptor_.latencyFrames = 0;
            return true;
        }
        layoutRefused_ = false;
    }
    start(sampleRate, maxFrames);
    plugin_->takeRestartRequest();  // one raised during its own activation is not a new one
    descriptor_.latencyFrames = active_ ? plugin_->latency() : 0;
    return active_;
}

bool ClapProcessor::start(double sampleRate, uint32_t maxFrames) noexcept {
    try {
        plugin_->deactivate();
        active_ = false;
        // One value per parameter, then up to kClapEventCapacity notes: the plug-in's list holds as many.
        events_.assign(paramIds_.size() + kClapEventCapacity, ClapInputEvent{});
        resend_.store(false, std::memory_order_relaxed);
        std::fill(lastSent_.begin(), lastSent_.end(), std::numeric_limits<double>::quiet_NaN());
        active_ = maxFrames > 0 && plugin_->activate(sampleRate, 1, maxFrames).ok;
    } catch (...) {
        active_ = false;
    }
    maxFrames_ = active_ ? maxFrames : 0;
    return active_;
}

void ClapProcessor::pluginIdle() noexcept {
    try {
        plugin_->idle();
    } catch (...) {  // the plug-in's on_main_thread is C; nothing of the adapter throws past here
    }
}

uint32_t ClapProcessor::currentLatency() const noexcept { return plugin_->active() ? plugin_->latency() : 0; }

bool ClapProcessor::askedForMore() noexcept {
    const ClapHostRequests r = plugin_->takeRequests();
    return r.callback || r.latencyChanged || r.restart || r.paramsRescan || r.audioPortsRescan;
}

bool ClapProcessor::runnable(std::string& why) const {
    const auto& outs = plugin_->audioOutputs();
    if (outs.empty() || outs[0].channels < 1 || outs[0].channels > 2) {
        why = "its main audio output is now " + (outs.empty() ? std::string("gone") : std::to_string(outs[0].channels) + " channels") +
              " (C.A.W runs a stereo or mono one)";
        return false;
    }
    const bool hasInput = std::any_of(ports_.begin(), ports_.end(), [](const PortDescriptor& p) {
        return p.type == PortType::Audio && p.input;
    });
    const auto& ins = plugin_->audioInputs();
    if (hasInput && (ins.empty() || ins[0].channels < 1 || ins[0].channels > 2)) {
        why = "its main audio input is now " + (ins.empty() ? std::string("gone") : std::to_string(ins[0].channels) + " channels") +
              " (C.A.W runs a stereo or mono one)";
        return false;
    }
    return true;
}

void ClapProcessor::takeOut(const std::string& why) noexcept {
    try {
        restartFailed_ = true;
        if (gate_.close()) {
            plugin_->deactivate();
            active_ = false;
            maxFrames_ = 0;
            gate_.open();
        }  // else a block still runs: the gate stays shut (out of the chain) and nothing is deactivated under it
        problem_ = plugin_->info().name + " is out of the chain until it is made again: " + why;
    } catch (...) {
    }
}

bool ClapProcessor::serviceRestart() noexcept {
    if (!plugin_->takeRestartRequest() || restartFailed_) return false;
    if (!budget_.take()) {
        takeOut("it asked for more than " + std::to_string(RestartBudget::kMaxRestarts) + " restarts in " +
                std::to_string(RestartBudget::kWindow.count()) + " s");
        return true;
    }
    if (!gate_.close()) {  // a block still runs after the limit: fail closed, touch nothing
        takeOut("a block did not finish while it restarted");
        return true;
    }
    plugin_->deactivate();
    active_ = false;
    maxFrames_ = 0;
    try {
        std::string why;
        if (const ClapResult r = plugin_->rescanAudioPorts(); !r.ok) why = r.message;
        else if (!runnable(why)) layoutRefused_ = true;
        else if (wanted_ && !start(sampleRate_, wantedFrames_)) why = "it refused to activate again";
        plugin_->takeRestartRequest();  // one raised during the restart's own activation is not a new one
        if (!why.empty()) {
            restartFailed_ = true;
            problem_ = plugin_->info().name + " restarted and is out of the chain until it is made again: " + why;
        }
    } catch (...) {
        active_ = false;
        maxFrames_ = 0;
        restartFailed_ = true;
        problem_ = plugin_->info().name + " failed while it restarted and is out of the chain";
    }
    gate_.open();
    return true;
}

std::string ClapProcessor::takeRestartProblem() {
    std::string p;
    p.swap(problem_);
    return p;
}

bool ClapProcessor::refreshLatency() noexcept {
    const uint32_t latency = active_ ? plugin_->latency() : 0;
    const bool changed = latency != descriptor_.latencyFrames;
    descriptor_.latencyFrames = latency;
    return changed;
}

void ClapProcessor::deactivate() noexcept {
    wanted_ = false;
    plugin_->deactivate();
    active_ = false;
}

void ClapProcessor::reset() noexcept {
    const ProcessGate::Pass pass(gate_);
    if (pass && active_) plugin_->reset();
}

namespace {

// One engine event as a CLAP input event; false for one this adapter does not pass.
bool convert(const Event& e, ClapInputEvent& out) noexcept {
    const uint32_t type = e.data[0] >> 28;
    out = ClapInputEvent{};
    out.frame = e.frame;
    out.noteId = e.noteId >= 1 && e.noteId <= 0x80000000u ? static_cast<int32_t>(e.noteId - 1) : -1;
    if (type == 0x4) {  // MIDI 2.0 channel voice (what the engine and midi_device.cpp send)
        const uint32_t status = (e.data[0] >> 20) & 0xF;
        const uint8_t channel = static_cast<uint8_t>((e.data[0] >> 16) & 0xF);
        const uint8_t index = static_cast<uint8_t>((e.data[0] >> 8) & 0x7F);
        const uint32_t value = e.data[1];
        if (status == 0x9 || status == 0x8) {  // note on/off, 16-bit velocity
            out.type = status == 0x9 ? ClapInputEvent::Type::NoteOn : ClapInputEvent::Type::NoteOff;
            out.channel = channel;
            out.key = index;
            out.velocity = (value >> 16) / 65535.0;
            return true;
        }
        // The rest as MIDI 1.0 bytes, scaled down by dropping the low bits (the MIDI 2.0 specification's
        // down-scaling, the inverse of midi_device.cpp's midi1ToUmp2): 32-bit values to 7 bits, pitch bend to 14.
        out.type = ClapInputEvent::Type::Midi;
        switch (status) {
            case 0xA:  // poly pressure: key, pressure
            case 0xB:  // control change: index, value
                out.midi[0] = static_cast<uint8_t>((status << 4) | channel);
                out.midi[1] = index;
                out.midi[2] = static_cast<uint8_t>(value >> 25);
                return true;
            case 0xC:  // program change: the program in the top byte (a bank, if flagged, is not passed on)
                out.midi[0] = static_cast<uint8_t>(0xC0 | channel);
                out.midi[1] = static_cast<uint8_t>((value >> 24) & 0x7F);
                return true;
            case 0xD:  // channel pressure
                out.midi[0] = static_cast<uint8_t>(0xD0 | channel);
                out.midi[1] = static_cast<uint8_t>(value >> 25);
                return true;
            case 0xE: {  // pitch bend: 14 bits, LSB first
                const uint32_t bend = value >> 18;
                out.midi[0] = static_cast<uint8_t>(0xE0 | channel);
                out.midi[1] = static_cast<uint8_t>(bend & 0x7F);
                out.midi[2] = static_cast<uint8_t>(bend >> 7);
                return true;
            }
            default: return false;  // per-note controllers, registered and assignable controllers
        }
    }
    if (type == 0x2) {  // MIDI 1.0 channel voice
        const uint8_t status = static_cast<uint8_t>((e.data[0] >> 16) & 0xFF);
        const uint8_t a = static_cast<uint8_t>((e.data[0] >> 8) & 0x7F), b = static_cast<uint8_t>(e.data[0] & 0x7F);
        if ((status & 0xF0) == 0x90 || (status & 0xF0) == 0x80) {
            const bool on = (status & 0xF0) == 0x90 && b > 0;
            out.type = on ? ClapInputEvent::Type::NoteOn : ClapInputEvent::Type::NoteOff;
            out.channel = static_cast<int16_t>(status & 0xF);
            out.key = a;
            out.velocity = b / 127.0;
            return true;
        }
        if (status < 0x80) return false;
        out.type = ClapInputEvent::Type::Midi;
        out.midi[0] = status;
        out.midi[1] = a;
        out.midi[2] = b;
        return true;
    }
    return false;
}

}  // namespace

bool ClapProcessor::run(const float* const* in, float* const* out, uint32_t frames, const ParameterValue* parameters,
                        uint32_t parameterCount, const EventInput* notes, const Transport* transport) noexcept {
    // After a state load the plug-in holds the loaded values: the engine's are sent again.
    if (resend_.exchange(false, std::memory_order_acq_rel))
        std::fill(lastSent_.begin(), lastSent_.end(), std::numeric_limits<double>::quiet_NaN());
    uint32_t count = 0;
    // The engine's parameter values, at frame 0 when they change; the list always has room for one per parameter.
    const uint32_t resolved = parameters ? (parameterCount < paramIds_.size() ? parameterCount
                                                                               : static_cast<uint32_t>(paramIds_.size()))
                                         : 0;
    for (uint32_t k = 0; k < resolved; ++k) {
        const double v = parameters[k].value;
        if (!std::isfinite(v) || v == lastSent_[k]) continue;
        ClapInputEvent& e = events_[count];
        e = ClapInputEvent{};
        e.type = ClapInputEvent::Type::ParamValue;
        e.paramId = paramIds_[k];
        e.value = v;
        sentIndex_[count++] = k;
    }
    const uint32_t paramEvents = count;
    if (notes && notes->events) {
        const uint32_t capacity = static_cast<uint32_t>(events_.size());
        for (uint32_t k = 0; k < notes->count; ++k) {
            if (count >= capacity) {
                droppedNotes_.fetch_add(notes->count - k, std::memory_order_relaxed);
                break;
            }
            if (convert(notes->events[k], events_[count])) ++count;
            else droppedNotes_.fetch_add(1, std::memory_order_relaxed);
        }
    }
    ClapTransport t;
    if (transport) {
        t.tempo = transport->tempo;
        t.beat = transport->beat;
        t.beatsPerBar = static_cast<uint16_t>(transport->beatsPerBar > 0 && transport->beatsPerBar < 65536 ? transport->beatsPerBar : 4);
        t.playing = transport->playing;
    }
    const bool ok = plugin_->process(in, out, frames, events_.data(), count, transport ? &t : nullptr);
    // A value counts as sent only once it was in the plug-in's list (the parameter events come first in it).
    const uint32_t delivered = plugin_->deliveredEvents();
    for (uint32_t k = 0; k < paramEvents && k < delivered; ++k) lastSent_[sentIndex_[k]] = events_[k].value;
    return ok;
}

bool ClapProcessor::process(const AudioProcessBlock& block) noexcept {
    const ProcessGate::Pass pass(gate_);
    if (!pass || !active_ || notes_ || !audioProcessBlockValid(block) || block.frames > maxFrames_ || block.output.channelCount != 2 ||
        (block.input.channelCount != 0 && block.input.channelCount != 2))
        return false;
    return run(block.input.channelCount ? block.input.channels : nullptr, block.output.channels, block.frames,
               block.parameters, block.parameterCount, nullptr, block.transport);
}

bool ClapProcessor::processPorts(const ProcessBlock& block) noexcept {
    const ProcessGate::Pass pass(gate_);
    if (!pass || !active_ || block.frames == 0 || block.frames > maxFrames_ || block.audioOutCount != 1 || !block.audioOut ||
        block.audioOut[0].channelCount != 2 || !block.audioOut[0].valid() || block.audioOut[0].frames < block.frames ||
        block.audioInCount > 1 || block.eventInCount > 1)
        return false;
    const float* const* in = nullptr;
    if (block.audioInCount == 1) {
        const ConstChannelBufferView& view = block.audioIn[0];
        if (view.channelCount != 0 && (view.channelCount != 2 || !view.valid() || view.frames < block.frames)) return false;
        if (view.channelCount == 2) in = view.channels;
    }
    for (uint32_t k = 0; k < block.eventOutCount; ++k) block.eventOut[k].count = 0;
    return run(in, block.audioOut[0].channels, block.frames, block.parameters, block.parameterCount,
               block.eventInCount ? block.eventIn : nullptr, block.transport);
}

bool ClapProcessor::saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept {
    written = 0;
    try {
        std::vector<uint8_t> bytes;
        if (!plugin_->saveState(bytes).ok || bytes.size() > capacity || (!bytes.empty() && !destination)) return false;
        if (!bytes.empty()) std::memcpy(destination, bytes.data(), bytes.size());
        written = static_cast<uint32_t>(bytes.size());
        return true;
    } catch (...) {
        return false;
    }
}

bool ClapProcessor::loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept {
    if (version != 1) return false;
    try {
        const bool ok = plugin_->loadState(source, size).ok;
        if (ok) resend_.store(true, std::memory_order_release);
        return ok;
    } catch (...) {
        return false;
    }
}

}  // namespace caw::hosting

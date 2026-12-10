// A VST3 plug-in instance as an engine component: its descriptor, process blocks, events, parameters and state.
#include "vst3_processor.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>

namespace caw::hosting {

namespace {
constexpr int32_t kVst3CanAutomate = 1 << 0;  // Vst::ParameterInfo::kCanAutomate
constexpr int32_t kVst3IsReadOnly = 1 << 1;   // Vst::ParameterInfo::kIsReadOnly
constexpr uint16_t kVst3AfterTouch = 128;     // Vst::kAfterTouch (ivstmidicontrollers.h)
constexpr uint16_t kVst3PitchBend = 129;      // Vst::kPitchBend
constexpr size_t kStateHeader = 4;
}  // namespace

Vst3Processor::Vst3Processor(std::unique_ptr<Vst3Plugin> plugin) : plugin_(std::move(plugin)) {
    const Vst3ClassInfo& info = plugin_->info();
    notes_ = plugin_->acceptsNotes();
    if (!plugin_->audioInputs().empty()) ports_.push_back(stereoInput("in"));
    ports_.push_back(stereoOutput("out"));
    if (notes_) ports_.push_back({"notes", PortType::Event, ChannelLayout::None, true, 0, false, 0.0f});

    for (const Vst3ParamInfo& p : plugin_->parameters()) {
        if (p.flags & kVst3IsReadOnly) continue;  // a meter: the engine cannot set it
        ParameterDescriptor d;
        d.id = strings_.emplace_back(std::to_string(p.id));
        d.name = strings_.emplace_back(p.title);
        d.minimum = 0.0;
        d.maximum = 1.0;
        d.defaultValue = p.defaultNormalized;
        d.step = p.stepCount > 0 ? 1.0 / p.stepCount : 0.0;
        d.automatable = (p.flags & kVst3CanAutomate) != 0;
        d.modulatable = false;  // VST3 has no per-parameter modulation flag
        parameters_.push_back(d);
        paramIds_.push_back(p.id);
    }
    lastSent_.assign(parameters_.size(), std::numeric_limits<double>::quiet_NaN());
    sentIndex_.assign(parameters_.size(), 0);

    id_ = "vst3." + info.idText();
    descriptor_.id = id_;
    descriptor_.name = info.name;
    descriptor_.apiVersion = 1;
    descriptor_.version = 1;
    descriptor_.role = info.hasSubCategory("Instrument") ? ModuleRole::Instrument
                       : info.hasSubCategory("Analyzer") ? ModuleRole::Analyzer
                       : info.hasSubCategory("Tools")    ? ModuleRole::Utility
                       : info.hasSubCategory("Fx")       ? ModuleRole::Effect
                                                         : ModuleRole::Utility;
    descriptor_.ports = ports_.data();
    descriptor_.portCount = static_cast<uint32_t>(ports_.size());
    descriptor_.parameters = parameters_.empty() ? nullptr : parameters_.data();
    descriptor_.parameterCount = static_cast<uint32_t>(parameters_.size());
    descriptor_.maxStateBytes = static_cast<uint32_t>(kMaxVst3StateBytes + kStateHeader);
    descriptor_.capabilities = notes_ ? kCapabilityNotesIn : 0u;
}

Vst3Processor::~Vst3Processor() = default;  // Vst3Plugin's destructor stops, deactivates and releases

bool Vst3Processor::activate(double sampleRate, uint32_t maxFrames) noexcept {
    wanted_ = true;
    sampleRate_ = sampleRate;
    wantedFrames_ = maxFrames;
    restartFailed_ = false;
    budget_.clear();
    problem_.clear();
    gate_.open();  // the engine activates only an instance no block runs (a gate left shut by a stuck block)
    start(sampleRate, maxFrames);
    if (layoutRefused_) {
        // A restart found buses it can't run (read again by the activation): still so, it stays out of the chain
        // (not a failure of the project, which plays it dry).
        std::string why;
        if (active_ && !runnable(*plugin_, why)) {
            plugin_->deactivate();
            active_ = false;
            maxFrames_ = 0;
            problem_ = plugin_->info().name + " is out of the chain: " + why;
            descriptor_.latencyFrames = 0;
            return true;
        }
        if (active_) layoutRefused_ = false;
    }
    descriptor_.latencyFrames = active_ ? plugin_->latency() : 0;
    return active_;
}

bool Vst3Processor::start(double sampleRate, uint32_t maxFrames) noexcept {
    try {
        plugin_->deactivate();
        active_ = false;
        events_.assign(paramIds_.size() + kVst3EventCapacity, Vst3InputEvent{});
        accepted_.assign(events_.size(), 0);
        resend_.store(false, std::memory_order_relaxed);
        // What the plug-in holds now (the controller's view): an engine value equal to it is not sent.
        for (size_t k = 0; k < paramIds_.size(); ++k) {
            double v = 0.0;
            lastSent_[k] = plugin_->parameterValue(paramIds_[k], v) ? v : std::numeric_limits<double>::quiet_NaN();
        }
        active_ = maxFrames > 0 && plugin_->activate(sampleRate, maxFrames).ok;
    } catch (...) {
        active_ = false;
    }
    maxFrames_ = active_ ? maxFrames : 0;
    return active_;
}

void Vst3Processor::pluginIdle() noexcept {
    try {
        plugin_->idle();
    } catch (...) {
    }
}

uint32_t Vst3Processor::currentLatency() const noexcept { return plugin_->active() ? plugin_->latency() : 0; }

bool Vst3Processor::askedForMore() noexcept { return plugin_->takeRequests().restartFlags != 0; }

bool Vst3Processor::runnable(const Vst3Plugin& plugin, std::string& why) const {
    const auto& outs = plugin.audioOutputs();
    if (outs.empty() || outs[0].channels < 1 || outs[0].channels > 2) {
        why = "its main audio output is now " +
              (outs.empty() ? std::string("gone") : std::to_string(outs[0].channels) + " channels") +
              " (C.A.W runs a stereo or mono one)";
        return false;
    }
    const bool hasInput = std::any_of(ports_.begin(), ports_.end(),
                                      [](const PortDescriptor& p) { return p.type == PortType::Audio && p.input; });
    const auto& ins = plugin.audioInputs();
    if (hasInput && (ins.empty() || ins[0].channels < 1 || ins[0].channels > 2)) {
        why = "its main audio input is now " +
              (ins.empty() ? std::string("gone") : std::to_string(ins[0].channels) + " channels") +
              " (C.A.W runs a stereo or mono one)";
        return false;
    }
    return true;
}

void Vst3Processor::takeOut(const std::string& why) noexcept {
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

// kReloadComponent: a new instance with the old one's state (component and controller: the plug-in's own parameter
// values with it; the controller's view is not copied value by value, it may lag what the processor holds), made,
// loaded and activated while the old one keeps playing. The state is read while blocks still run, so it may miss
// the last few blocks' changes (a value the plug-in itself moved then); the engine's values are all sent again. The
// gate is shut only for the swap; the old instance is stopped and destroyed after it, which no block reaches any more.
void Vst3Processor::replace() noexcept {
    try {
        std::vector<uint8_t> component, controller;
        const bool saved = plugin_->saveState(component, controller).ok;
        Vst3Result made;
        std::unique_ptr<Vst3Plugin> fresh = plugin_->createAnother(made);
        if (!fresh) {
            takeOut("a new instance could not be made (" + made.message + ")");
            return;
        }
        if (saved) {
            if (const Vst3Result r =
                    fresh->loadState(component.data(), component.size(), controller.data(), controller.size());
                !r.ok) {
                takeOut("the new instance refused the old one's state (" + r.message + ")");
                return;
            }
        }
        std::string why;
        bool freshActive = false;
        if (wanted_) {
            freshActive = wantedFrames_ > 0 && fresh->activate(sampleRate_, wantedFrames_).ok;
            if (!freshActive) why = "the new instance refused to activate";
            else if (!runnable(*fresh, why)) {
                fresh->deactivate();
                freshActive = false;
                layoutRefused_ = true;
            }
        } else if (std::string unused; !runnable(*fresh, unused)) {
            layoutRefused_ = true;  // inactive: the engine's next activate() checks and reports it
        }
        // What the audio thread reads with the new instance, made here; every engine value sent in its first block.
        std::vector<Vst3InputEvent> events(paramIds_.size() + kVst3EventCapacity, Vst3InputEvent{});
        std::vector<uint8_t> accepted(events.size(), 0);
        std::vector<double> sent(paramIds_.size(), std::numeric_limits<double>::quiet_NaN());
        if (!gate_.close()) {  // a block still runs after the limit: fail closed, touch nothing of the old one
            fresh->deactivate();
            restartFailed_ = true;
            problem_ = plugin_->info().name + " is out of the chain until it is made again: a block did not finish while it was replaced";
            return;
        }
        std::unique_ptr<Vst3Plugin> old = std::move(plugin_);
        plugin_ = std::move(fresh);
        events_.swap(events);
        accepted_.swap(accepted);
        lastSent_.swap(sent);
        resend_.store(false, std::memory_order_relaxed);
        active_ = freshActive;
        maxFrames_ = freshActive ? wantedFrames_ : 0;
        gate_.open();
        old->deactivate();
        old.reset();  // on the main thread, no block reaching it
        if (!why.empty()) {
            restartFailed_ = true;
            problem_ = plugin_->info().name + " restarted and is out of the chain until it is made again: " + why;
        }
    } catch (...) {
        takeOut("it failed while it was replaced");
    }
}

bool Vst3Processor::serviceRestart() noexcept {
    const bool recreating = plugin_->needsRecreate();
    // Buses changed while inactive are read at the next activate; only an active instance needs one now.
    if (restartFailed_ || !(recreating || (wanted_ && plugin_->needsReactivate()))) return false;
    if (!budget_.take()) {
        takeOut("it asked for more than " + std::to_string(RestartBudget::kMaxRestarts) + " restarts in " +
                std::to_string(RestartBudget::kWindow.count()) + " s");
        return true;
    }
    if (recreating) {
        replace();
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
        if (!start(sampleRate_, wantedFrames_)) {
            why = "it refused to activate again";
        } else if (!runnable(*plugin_, why)) {
            plugin_->deactivate();
            active_ = false;
            maxFrames_ = 0;
            layoutRefused_ = true;
        }
        if (!why.empty()) {
            restartFailed_ = true;
            problem_ = plugin_->info().name + " restarted and is out of the chain until it is made again: " + why;
        }
    } catch (...) {
        plugin_->deactivate();
        active_ = false;
        maxFrames_ = 0;
        restartFailed_ = true;
        problem_ = plugin_->info().name + " failed while it restarted and is out of the chain";
    }
    gate_.open();
    return true;
}

std::string Vst3Processor::takeRestartProblem() {
    std::string p;
    p.swap(problem_);
    return p;
}

bool Vst3Processor::refreshLatency() noexcept {
    const uint32_t latency = active_ ? plugin_->latency() : 0;
    const bool changed = latency != descriptor_.latencyFrames;
    descriptor_.latencyFrames = latency;
    return changed;
}

void Vst3Processor::deactivate() noexcept {
    wanted_ = false;
    plugin_->deactivate();
    active_ = false;
}

void Vst3Processor::reset() noexcept {
    const ProcessGate::Pass pass(gate_);
    if (pass && active_) plugin_->reset();
}

namespace {

// One engine event as a VST3 input event; false for one this adapter does not pass.
bool convert(const Event& e, Vst3InputEvent& out) noexcept {
    const uint32_t type = e.data[0] >> 28;
    out = Vst3InputEvent{};
    out.frame = e.frame;
    out.noteId = e.noteId >= 1 && e.noteId <= 0x80000000u ? static_cast<int32_t>(e.noteId - 1) : -1;
    if (type == 0x4) {  // MIDI 2.0 channel voice (what the engine and midi_device.cpp send)
        const uint32_t status = (e.data[0] >> 20) & 0xF;
        const int16_t channel = static_cast<int16_t>((e.data[0] >> 16) & 0xF);
        const int16_t index = static_cast<int16_t>((e.data[0] >> 8) & 0x7F);
        const uint32_t value = e.data[1];
        out.channel = channel;
        switch (status) {
            case 0x9:
            case 0x8:  // note on/off, 16-bit velocity
                out.type = status == 0x9 ? Vst3InputEvent::Type::NoteOn : Vst3InputEvent::Type::NoteOff;
                out.key = index;
                out.velocity = (value >> 16) / 65535.0;
                return true;
            case 0xA:  // poly pressure, 32 bits
                out.type = Vst3InputEvent::Type::PolyPressure;
                out.key = index;
                out.velocity = value / 4294967295.0;
                return true;
            case 0xB:  // control change, 32 bits
                out.type = Vst3InputEvent::Type::Controller;
                out.controller = static_cast<uint16_t>(index);
                out.value = value / 4294967295.0;
                return true;
            case 0xD:  // channel pressure
                out.type = Vst3InputEvent::Type::Controller;
                out.controller = kVst3AfterTouch;
                out.value = value / 4294967295.0;
                return true;
            case 0xE:  // pitch bend, 32 bits, centre 0x80000000
                out.type = Vst3InputEvent::Type::Controller;
                out.controller = kVst3PitchBend;
                out.value = value / 4294967295.0;
                return true;
            default: return false;  // program change, per-note and assignable controllers
        }
    }
    if (type == 0x2) {  // MIDI 1.0 channel voice: converted inside Vst3Plugin::process
        const uint8_t status = static_cast<uint8_t>((e.data[0] >> 16) & 0xFF);
        if (status < 0x80) return false;
        out.type = Vst3InputEvent::Type::Midi;
        out.midi[0] = status;
        out.midi[1] = static_cast<uint8_t>((e.data[0] >> 8) & 0x7F);
        out.midi[2] = static_cast<uint8_t>(e.data[0] & 0x7F);
        return true;
    }
    return false;
}

}  // namespace

bool Vst3Processor::run(const float* const* in, float* const* out, uint32_t frames, const ParameterValue* parameters,
                        uint32_t parameterCount, const EventInput* notes, const Transport* transport) noexcept {
    if (resend_.exchange(false, std::memory_order_acq_rel))
        std::fill(lastSent_.begin(), lastSent_.end(), std::numeric_limits<double>::quiet_NaN());
    uint32_t count = 0;
    const uint32_t resolved =
        parameters ? std::min(parameterCount, static_cast<uint32_t>(paramIds_.size())) : 0u;
    for (uint32_t k = 0; k < resolved; ++k) {
        const double v = parameters[k].value;
        if (!std::isfinite(v) || v == lastSent_[k]) continue;
        Vst3InputEvent& e = events_[count];
        e = Vst3InputEvent{};
        e.type = Vst3InputEvent::Type::ParamValue;
        e.paramId = paramIds_[k];
        e.value = std::clamp(v, 0.0, 1.0);
        sentIndex_[count++] = k;
    }
    const uint32_t paramEvents = count;
    if (notes && notes->events) {
        const uint32_t capacity = static_cast<uint32_t>(std::min<size_t>(events_.size(), paramEvents + kVst3EventCapacity));
        for (uint32_t k = 0; k < notes->count; ++k) {
            if (count >= capacity) {
                droppedNotes_.fetch_add(notes->count - k, std::memory_order_relaxed);
                break;
            }
            if (convert(notes->events[k], events_[count])) ++count;
            else droppedNotes_.fetch_add(1, std::memory_order_relaxed);
        }
    }
    Vst3Transport t;
    if (transport) {
        t.tempo = transport->tempo;
        t.beat = transport->beat;
        t.beatsPerBar = static_cast<uint16_t>(transport->beatsPerBar > 0 && transport->beatsPerBar < 65536 ? transport->beatsPerBar : 4);
        t.playing = transport->playing;
    }
    const bool ok =
        plugin_->process(in, out, frames, events_.data(), count, transport ? &t : nullptr, accepted_.data());
    if (!ok) return false;  // nothing counts as received: every changed value is sent again next block
    // The engine's events the plug-in could not take (no event bus, an unmapped controller, a full list) are
    // dropped notes; a parameter value is received only if its own event was taken.
    for (uint32_t k = 0; k < paramEvents; ++k)
        if (accepted_[k]) lastSent_[sentIndex_[k]] = events_[k].value;
    for (uint32_t k = paramEvents; k < count; ++k)
        if (!accepted_[k]) droppedNotes_.fetch_add(1, std::memory_order_relaxed);
    return true;
}

bool Vst3Processor::process(const AudioProcessBlock& block) noexcept {
    const ProcessGate::Pass pass(gate_);
    if (!pass || !active_ || notes_ || !audioProcessBlockValid(block) || block.frames > maxFrames_ ||
        block.output.channelCount != 2 || (block.input.channelCount != 0 && block.input.channelCount != 2))
        return false;
    return run(block.input.channelCount ? block.input.channels : nullptr, block.output.channels, block.frames,
               block.parameters, block.parameterCount, nullptr, block.transport);
}

bool Vst3Processor::processPorts(const ProcessBlock& block) noexcept {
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

bool Vst3Processor::saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept {
    written = 0;
    try {
        std::vector<uint8_t> component, controller;
        if (!plugin_->saveState(component, controller).ok) return false;
        const size_t total = kStateHeader + component.size() + controller.size();
        if (total > capacity || !destination) return false;
        const auto n = static_cast<uint32_t>(component.size());
        for (int k = 0; k < 4; ++k) destination[k] = static_cast<uint8_t>(n >> (8 * k));
        if (!component.empty()) std::memcpy(destination + kStateHeader, component.data(), component.size());
        if (!controller.empty())
            std::memcpy(destination + kStateHeader + component.size(), controller.data(), controller.size());
        written = static_cast<uint32_t>(total);
        return true;
    } catch (...) {
        return false;
    }
}

bool Vst3Processor::loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept {
    if (version != 1 || size < kStateHeader || !source) return false;
    uint32_t n = 0;
    for (int k = 0; k < 4; ++k) n |= uint32_t(source[k]) << (8 * k);
    if (n > size - kStateHeader) return false;
    try {
        const uint8_t* component = source + kStateHeader;
        const bool ok = plugin_->loadState(component, n, component + n, size - kStateHeader - n).ok;
        if (ok) resend_.store(true, std::memory_order_release);
        return ok;
    } catch (...) {
        return false;
    }
}

}  // namespace caw::hosting

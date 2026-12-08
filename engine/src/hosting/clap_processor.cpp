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

    const std::vector<ClapParamInfo>& params = plugin_->parameters();
    strings_.reserve(params.size());  // never reallocates below: the descriptors keep views into it
    for (const ClapParamInfo& p : params) {
        strings_.push_back(std::to_string(p.id));
        ParameterDescriptor d;
        d.id = strings_.back();
        d.name = p.name;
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
    try {
        deactivate();
        events_.assign(kClapEventCapacity, ClapInputEvent{});
        std::fill(lastSent_.begin(), lastSent_.end(), std::numeric_limits<double>::quiet_NaN());
        active_ = maxFrames > 0 && plugin_->activate(sampleRate, 1, maxFrames).ok;
    } catch (...) {
        active_ = false;
    }
    maxFrames_ = active_ ? maxFrames : 0;
    descriptor_.latencyFrames = active_ ? plugin_->latency() : 0;
    return active_;
}

void ClapProcessor::deactivate() noexcept {
    plugin_->deactivate();
    active_ = false;
}

void ClapProcessor::reset() noexcept {
    if (active_) plugin_->reset();
}

namespace {

// One engine event as a CLAP input event; false for one this adapter does not pass.
bool convert(const Event& e, ClapInputEvent& out) noexcept {
    const uint32_t type = e.data[0] >> 28;
    out = ClapInputEvent{};
    out.frame = e.frame;
    out.noteId = e.noteId >= 1 && e.noteId <= 0x80000000u ? static_cast<int32_t>(e.noteId - 1) : -1;
    if (type == 0x4) {  // MIDI 2.0 channel voice: note on/off with 16-bit velocity
        const uint32_t status = (e.data[0] >> 20) & 0xF;
        if (status != 0x9 && status != 0x8) return false;
        out.type = status == 0x9 ? ClapInputEvent::Type::NoteOn : ClapInputEvent::Type::NoteOff;
        out.channel = static_cast<int16_t>((e.data[0] >> 16) & 0xF);
        out.key = static_cast<int16_t>((e.data[0] >> 8) & 0x7F);
        out.velocity = (e.data[1] >> 16) / 65535.0;
        return true;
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
    uint32_t count = 0;
    const uint32_t capacity = static_cast<uint32_t>(events_.size());
    // The engine's parameter values, at frame 0 when they change.
    const uint32_t resolved = parameters ? (parameterCount < paramIds_.size() ? parameterCount
                                                                               : static_cast<uint32_t>(paramIds_.size()))
                                         : 0;
    for (uint32_t k = 0; k < resolved && count < capacity; ++k) {
        const double v = parameters[k].value;
        if (!std::isfinite(v) || v == lastSent_[k]) continue;
        ClapInputEvent& e = events_[count++];
        e = ClapInputEvent{};
        e.type = ClapInputEvent::Type::ParamValue;
        e.paramId = paramIds_[k];
        e.value = v;
        lastSent_[k] = v;
    }
    if (notes && notes->events)
        for (uint32_t k = 0; k < notes->count && count < capacity; ++k)
            if (convert(notes->events[k], events_[count])) ++count;
    ClapTransport t;
    if (transport) {
        t.tempo = transport->tempo;
        t.beat = transport->beat;
        t.beatsPerBar = static_cast<uint16_t>(transport->beatsPerBar > 0 && transport->beatsPerBar < 65536 ? transport->beatsPerBar : 4);
        t.playing = transport->playing;
    }
    return plugin_->process(in, out, frames, events_.data(), count, transport ? &t : nullptr);
}

bool ClapProcessor::process(const AudioProcessBlock& block) noexcept {
    if (!active_ || notes_ || !audioProcessBlockValid(block) || block.frames > maxFrames_ || block.output.channelCount != 2 ||
        (block.input.channelCount != 0 && block.input.channelCount != 2))
        return false;
    return run(block.input.channelCount ? block.input.channels : nullptr, block.output.channels, block.frames,
               block.parameters, block.parameterCount, nullptr, block.transport);
}

bool ClapProcessor::processPorts(const ProcessBlock& block) noexcept {
    if (!active_ || block.frames == 0 || block.frames > maxFrames_ || block.audioOutCount != 1 || !block.audioOut ||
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
        return plugin_->loadState(source, size).ok;
    } catch (...) {
        return false;
    }
}

}  // namespace caw::hosting

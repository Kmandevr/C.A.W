// A chain of native stereo components (a track's inserts or the master's), with their parameters.
#include "component_chain.h"

#include <algorithm>
#include <bit>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstring>

#include "audio_clips.h"
#include "audio_input.h"
#include "builtin_fx_racks.h"
#include "fx_merged.h"
#include "json.h"
#include "midi_fx.h"
#include "mod_route.h"
#include "route_math.h"

namespace caw {

namespace {

constexpr double kBypassSeconds = 0.005;

// What setValues hands a component besides its values (its samples, a saved state for a sampler or Flock, an audio
// track's clips), as one FNV-1a hash: a kept chain whose signature is the same gets nothing new.
uint64_t hostSignature(const ComponentSpec& spec) noexcept {
    uint64_t h = 1469598103934665603ull;
    auto mix = [&](const void* data, std::size_t n) {
        const auto* b = static_cast<const unsigned char*>(data);
        for (std::size_t i = 0; i < n; ++i) h = (h ^ b[i]) * 1099511628211ull;
    };
    for (const SampleRefSpec& r : spec.samples) {
        mix(&r.slot, sizeof r.slot);
        mix(r.path.data(), r.path.size() + 1);
        mix(r.builtin.data(), r.builtin.size() + 1);
    }
    mix(&spec.hasState, sizeof spec.hasState);
    if (spec.hasState) {
        mix(&spec.stateVersion, sizeof spec.stateVersion);
        mix(spec.state.data(), spec.state.size());
    }
    // An audio track's clips and input by content (each parse makes a new object). [Open] a sample or clip file
    // overwritten at the same path is not seen as a change.
    if (spec.audioTrack) {
        const std::string sig = spec.audioTrack->signature();
        mix(sig.data(), sig.size());
    }
    return h;
}

uint64_t toBits(double v) noexcept {
    uint64_t b = 0;
    std::memcpy(&b, &v, sizeof b);
    return b;
}
double fromBits(uint64_t b) noexcept {
    double v = 0;
    std::memcpy(&v, &b, sizeof v);
    return v;
}

bool isStereoEffect(const ModuleDescriptor& d) noexcept {
    if (d.portCount != 2 || !d.ports) return false;
    const PortDescriptor& in = d.ports[0];
    const PortDescriptor& out = d.ports[1];
    return in.type == PortType::Audio && in.input && in.layout == ChannelLayout::Stereo &&
           portChannelCount(in) == 2 && out.type == PortType::Audio && !out.input &&
           out.layout == ChannelLayout::Stereo && portChannelCount(out) == 2;
}

std::string quoted(const std::string& s) { return "'" + jsonEscape(s) + "'"; }

bool stereoAudio(const PortDescriptor& p) noexcept {
    return p.type == PortType::Audio && p.layout == ChannelLayout::Stereo && portChannelCount(p) == 2;
}


uint64_t nowNs() noexcept {
    return static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count());
}

// Times one entry's block into its profile slot (no slot: nothing), less the time of chains nested inside it (a
// per-note FX slot inside its instrument, a rack's own chain), so each slot holds its own time. The profile keeps
// the running nested total (a profiling engine's mix is serial).
struct ProfileScope {
    ChainProfile* profile;
    ChainProfile::Slot* slot;
    uint64_t t0, outer = 0;
    bool ran = false;
    ProfileScope(ChainProfile* p, const void* processor, const std::string* id) noexcept
        : profile(p), slot(p ? p->slot(processor, id) : nullptr), t0(slot ? nowNs() : 0) {
        if (!slot) return;
        outer = profile->nestedNs;
        profile->nestedNs = 0;
    }
    ~ProfileScope() {
        if (!slot) return;
        const uint64_t took = nowNs() - t0;
        slot->ns += took - std::min(took, profile->nestedNs);
        ++slot->calls;
        slot->ran += ran ? 1 : 0;
        profile->nestedNs = outer + took;
    }
};

// Adds one slot's time for a block to its cost counter (readSlotCost; null: not timed). Single writer.
struct CostScope {
    std::atomic<uint64_t>* acc;
    uint64_t t0;
    explicit CostScope(std::atomic<uint64_t>* a) noexcept : acc(a), t0(a ? nowNs() : 0) {}
    ~CostScope() {
        if (acc) acc->store(acc->load(std::memory_order_relaxed) + (nowNs() - t0), std::memory_order_relaxed);
    }
    CostScope(const CostScope&) = delete;
    CostScope& operator=(const CostScope&) = delete;
};

}  // namespace

uint64_t PartProfile::now() noexcept { return nowNs(); }

ChainProfile::Slot* ChainProfile::slot(const void* processor, const std::string* id) noexcept {
    for (uint32_t k = 0; k < used; ++k)
        if (slots[k].processor == processor) return &slots[k];
    if (used == kSlots) return nullptr;
    Slot& s = slots[used++];
    s.processor = processor;
    s.id = id;
    return &s;
}

bool ComponentChain::isKeyedEffect(const ModuleDescriptor& d) noexcept {
    if (!d.ports || d.portCount < 3 || d.portCount > 4) return false;
    int mainIn = 0, keyIn = 0, events = 0, out = 0;
    bool first = true, keyFirst = false;
    for (uint32_t k = 0; k < d.portCount; ++k) {
        const PortDescriptor& p = d.ports[k];
        if (p.type == PortType::Event && p.input) {
            ++events;
        } else if (stereoAudio(p) && !p.input) {
            ++out;
        } else if (stereoAudio(p) && p.input) {
            const bool key = p.id == "sidechain";
            if (first) keyFirst = key;
            first = false;
            ++(key ? keyIn : mainIn);
        } else {
            return false;
        }
    }
    return mainIn == 1 && keyIn == 1 && !keyFirst && events <= 1 && out == 1;
}

bool ComponentChain::isInstrument(const ModuleDescriptor& d) noexcept {
    if (d.portCount != 2 || !d.ports) return false;
    bool events = false, out = false;
    for (uint32_t k = 0; k < 2; ++k) {
        const PortDescriptor& p = d.ports[k];
        if (p.type == PortType::Event && p.input) events = true;
        else if (p.type == PortType::Audio && !p.input && p.layout == ChannelLayout::Stereo && portChannelCount(p) == 2) out = true;
    }
    return events && out;
}

bool ComponentChain::runsPerNote(const ModuleDescriptor& d, std::string* why) noexcept {
    uint32_t in = 0, out = 0, events = 0;
    for (uint32_t k = 0; d.ports && k < d.portCount; ++k) {
        const PortDescriptor& p = d.ports[k];
        if (stereoAudio(p) && p.input) ++in;
        else if (stereoAudio(p) && !p.input) ++out;
        else if (p.type == PortType::Event && p.input) ++events;
        else in = 99;
    }
    if (in != 1 || out != 1 || events > 1 || isKeyedEffect(d)) {
        if (why) *why = "only an effect with one stereo input and one stereo output runs per note";
        return false;
    }
    if (!(d.domains & (kDomainPerNote | kDomainPerVoice))) {
        if (why) *why = "it doesn't say it can run per note (its descriptor's domains)";
        return false;
    }
    return true;
}

std::unique_ptr<ComponentChain> ComponentChain::buildNoteEffects(const ModuleRegistry& registry,
                                                                 const std::vector<ComponentSpec>& specs,
                                                                 double sampleRate, std::string& error) {
    return make(registry, specs, sampleRate, Kind::NoteEffects, error);
}

bool ComponentChain::quiet() const noexcept {
    const std::size_t audio = entries_.size() - midiCount_;
    for (std::size_t i = 0; i < entries_.size(); ++i) {
        const Entry& e = *entries_[i];
        const bool bypassed = e.bypass.load(std::memory_order_relaxed);
        if (i >= audio) {  // a MIDI effect: quiet while it holds and schedules nothing
            if (!bypassed && !e.processor->quiet()) return false;
        } else if (!(e.asleep || (e.mix == 0.0 && bypassed))) {
            return false;
        }
    }
    return true;
}

std::unique_ptr<ComponentChain> ComponentChain::buildInstrument(const ModuleRegistry& registry, const ComponentSpec& spec,
                                                                double sampleRate, std::string& error,
                                                                const std::vector<ComponentSpec>& midi) {
    if (midi.size() > midifx::kMaxPerTrack) {
        error = "a track takes at most " + std::to_string(midifx::kMaxPerTrack) + " MIDI effects";
        return nullptr;
    }
    std::vector<ComponentSpec> specs;
    specs.reserve(1 + midi.size());
    specs.push_back(spec);
    specs.insert(specs.end(), midi.begin(), midi.end());
    auto chain = make(registry, specs, sampleRate, Kind::Instrument, error);
    if (chain && !midi.empty()) {
        chain->midiCount_ = midi.size();
        chain->midiScratch_.resize(NoteEvents::kCapacity);
    }
    return chain;
}

bool ComponentChain::isModulator(const ModuleDescriptor& d) noexcept {
    if (!d.ports || d.portCount == 0) return false;
    uint32_t outs = 0, events = 0, audio = 0;
    for (uint32_t k = 0; k < d.portCount; ++k) {
        const PortDescriptor& p = d.ports[k];
        if (p.type == PortType::Modulation && !p.input) ++outs;
        else if (p.type == PortType::Event && p.input) ++events;
        else if (p.type == PortType::Audio && p.input && (portChannelCount(p) == 1 || portChannelCount(p) == 2)) ++audio;
        else return false;
    }
    return outs >= 1 && outs <= kMaxModulatorOutputs && events <= 1 && audio <= 1;
}

std::unique_ptr<ComponentChain> ComponentChain::buildModulators(const ModuleRegistry& registry,
                                                                const std::vector<ComponentSpec>& specs,
                                                                double sampleRate, std::string& error) {
    return make(registry, specs, sampleRate, Kind::Modulators, error);
}

uint32_t ComponentChain::modulatorOutputs(std::size_t index) const noexcept {
    const ModuleDescriptor* d = descriptorOf(index);
    uint32_t n = 0;
    for (uint32_t k = 0; d && k < d->portCount; ++k) n += d->ports[k].type == PortType::Modulation && !d->ports[k].input;
    return n;
}

bool ComponentChain::modulatorTakesNotes(std::size_t index) const noexcept {
    const ModuleDescriptor* d = descriptorOf(index);
    for (uint32_t k = 0; d && k < d->portCount; ++k)
        if (d->ports[k].type == PortType::Event && d->ports[k].input) return true;
    return false;
}

bool ComponentChain::modulatorTakesAudio(std::size_t index) const noexcept {
    const ModuleDescriptor* d = descriptorOf(index);
    for (uint32_t k = 0; d && k < d->portCount; ++k)
        if (d->ports[k].type == PortType::Audio && d->ports[k].input) return true;
    return false;
}

int ComponentChain::parameterIndexOf(std::size_t index, std::string_view id) const noexcept {
    return index < entries_.size() ? parameterIndex(*entries_[index], id) : -1;
}

ComponentChain::~ComponentChain() {
    for (auto& e : entries_)
        if (e->processor) e->processor->deactivate();
    delete automation_;
}

uint64_t ComponentChain::estimateBytes(std::size_t components, std::size_t parameters) noexcept {
    const uint64_t perParameter = sizeof(ParameterResolver) + sizeof(std::atomic<uint64_t>) +
                                  sizeof(std::atomic<uint32_t>) + sizeof(uint64_t) + sizeof(uint32_t) +
                                  sizeof(std::array<double, kMaxFrames>) + sizeof(ParameterValue);
    return sizeof(ComponentChain) + static_cast<uint64_t>(components) * (sizeof(Entry) + sizeof(void*)) +
           static_cast<uint64_t>(parameters) * perParameter;
}

int ComponentChain::parameterIndex(const Entry& e, std::string_view id) const noexcept {
    if (!e.index.empty()) {
        const auto it = e.index.find(id);
        return it == e.index.end() ? -1 : it->second;
    }
    const ModuleDescriptor& d = e.processor->descriptor();
    for (uint32_t k = 0; k < d.parameterCount; ++k)
        if (d.parameters[k].id == id) return static_cast<int>(k);
    return -1;
}

std::unique_ptr<ComponentChain> ComponentChain::build(const ModuleRegistry& registry,
                                                      const std::vector<ComponentSpec>& specs, double sampleRate,
                                                      std::string& error) {
    return make(registry, specs, sampleRate, Kind::Effects, error);
}

std::unique_ptr<ComponentChain> ComponentChain::make(const ModuleRegistry& registry, const std::vector<ComponentSpec>& specs,
                                                     double sampleRate, Kind kind, std::string& error) {
    const bool instrument = kind == Kind::Instrument;
    std::unique_ptr<ComponentChain> chain(new ComponentChain());
    chain->modulators_ = kind == Kind::Modulators;
    chain->noteFx_ = kind == Kind::NoteEffects;
    chain->sampleRate_ = sampleRate;
    if (instrument) chain->notes_ = std::make_unique<NoteEvents>();
    chain->entries_.reserve(specs.size());
    bool foreign = false;  // a loaded library's component (Trusted native code), not a built-in
    for (const ComponentSpec& spec : specs) {
        foreign = foreign || !registry.isBuiltin(spec.id);
        const ModuleDescriptor* d = registry.find(spec.id);
        if (!d) {
            error = "native component " + quoted(spec.id) + " is not loaded; load it with an explicit trust choice first";
            return nullptr;
        }
        // A merged device's port shape is its chosen variant's (a ducker's key notes, a plain variant's lack of a
        // sidechain, per-note use), as a rack slot's is its child's own: not the first variant's the registry lists.
        if (const fx::MergedDevice* m = registry.isBuiltin(spec.id) ? fx::findMergedDevice(spec.id) : nullptr;
            m && !m->variants.empty())
            d = &m->variants[fx::variantIndex(*m, spec.params)].descriptor();
        const bool midiEffect = instrument && !chain->entries_.empty();  // an instrument's entries 1..: its MIDI effects
        if (instrument && !midiEffect && !isInstrument(*d)) {
            error = "native component " + quoted(spec.id) +
                    " can't be an instrument: an instrument has one event input and one stereo audio output";
            return nullptr;
        }
        if (midiEffect && !midifx::isMidiEffect(*d)) {
            error = "native component " + quoted(spec.id) +
                    " is not a MIDI effect: a MIDI effect has one event input and one event output and nothing else";
            return nullptr;
        }
        if (!instrument && midifx::isMidiEffect(*d)) {
            error = "native component " + quoted(spec.id) + " is a MIDI effect: add it to the track's midiComponents";
            return nullptr;
        }
        if (kind == Kind::Modulators) {
            if (!isModulator(*d)) {
                error = "native component " + quoted(spec.id) +
                        " is not a modulator: a modulator has 1 to 8 modulation outputs, at most one event input and"
                        " at most one audio input";
                return nullptr;
            }
        } else if (isModulator(*d)) {
            error = "native component " + quoted(spec.id) + " is a modulator: add it to the project's modulators";
            return nullptr;
        }
        if ((!instrument || midiEffect) && isInstrument(*d)) {
            error = "native component " + quoted(spec.id) + " is an instrument: choose it as the track's instrument";
            return nullptr;
        }
        if (kind == Kind::NoteEffects) {
            std::string why;
            if (!runsPerNote(*d, &why)) {
                error = "native component " + quoted(spec.id) + " can't run per note: " + why;
                return nullptr;
            }
        }
        const bool keyed = kind == Kind::Effects && isKeyedEffect(*d);
        if (kind == Kind::Effects && !isStereoEffect(*d) && !keyed) {
            error = "native component " + quoted(spec.id) +
                    " must expose one stereo audio input and one stereo audio output (and, keyed, a stereo"
                    " \"sidechain\" input and at most one event input)";
            return nullptr;
        }
        auto e = std::make_unique<Entry>();
        e->id = spec.id;
        e->samplePlayer = spec.id == kAudioTrackId || spec.id == "org.caw.sampler";
        if (keyed) {
            e->key = std::make_unique<KeyInput>();
            for (uint32_t k = 0; k < d->portCount; ++k)
                e->keyEvents = e->keyEvents || (d->ports[k].type == PortType::Event && d->ports[k].input);
        }
        if (kind == Kind::NoteEffects)
            for (uint32_t k = 0; k < d->portCount; ++k)
                e->noteEvents = e->noteEvents || (d->ports[k].type == PortType::Event && d->ports[k].input);
        e->processor = createComponent(registry, spec.id, spec.params);  // a merged device: its variant's class
        chain->foreign_ = chain->foreign_ || registry.isLoadedComponent(spec.id);
        if (!e->processor) {
            error = "native component " + quoted(spec.id) + " could not create a processor instance";
            return nullptr;
        }
        e->inputUser = dynamic_cast<LiveInputUser*>(e->processor.get());
        chain->liveInput_ = chain->liveInput_ || e->inputUser != nullptr;
        if (midiEffect) {
            if (!e->processor->usesProcessPorts()) {
                error = "native component " + quoted(spec.id) + " has event ports but does not process ports";
                return nullptr;
            }
            // Its own note ids: 0x80000000 + its place << 24 (the Engine's ids count up from 1).
            midifx::setNoteIdBase(*e->processor, 0x80000000u + (static_cast<uint32_t>(chain->entries_.size() - 1) << 24));
        }
        if (kind == Kind::Modulators && !e->processor->usesProcessPorts()) {
            error = "native component " + quoted(spec.id) + " has modulation outputs but does not process ports";
            return nullptr;
        }
        // A rack (fx-racks) makes its children from its slot values first: its descriptor then lists their parameters.
        if (auto* rack = dynamic_cast<RackContainer*>(e->processor.get())) {
            std::string why;
            if (!rack->configure(registry, spec.params, spec.lenient, why)) {
                error = "native component " + quoted(spec.id) + ": " + why;
                return nullptr;
            }
        }
        e->structure = componentStructure(spec);  // a rack's children, a merged device's variant
        e->hostSig = hostSignature(spec);
        if (kind == Kind::Effects) e->armedIf = dynamic_cast<ArmedVersion*>(e->processor.get());  // the armed signal
        const ModuleDescriptor& own = e->processor->descriptor();  // lives as long as the processor
        const uint32_t count = own.parameterCount;
        e->resolvers.resize(count);
        e->held = std::make_unique<std::atomic<uint64_t>[]>(count);
        e->touches = std::make_unique<std::atomic<uint32_t>[]>(count);
        e->seenBits.resize(count);
        e->seenTouch.assign(count, 0);
        e->samples.resize(count);
        e->values.resize(count);
        if (count > 64) {  // a long list (org.caw.drums): looked up by id, not walked
            e->index.reserve(count);
            for (uint32_t k = 0; k < count; ++k) e->index.emplace(own.parameters[k].id, static_cast<int>(k));
        }
        std::vector<double> values(count);
        for (uint32_t k = 0; k < count; ++k) {
            if (!e->resolvers[k].configure(own.parameters[k])) {
                error = "native component " + quoted(spec.id) + " has an invalid parameter " +
                        quoted(std::string(own.parameters[k].id));
                return nullptr;
            }
            values[k] = own.parameters[k].defaultValue;
        }
        for (const auto& [name, value] : spec.params) {
            const int k = chain->parameterIndex(*e, name);
            if (k < 0 && spec.lenient) continue;  // a rebuild dropped the parameter
            // A rack's value for a child its slot no longer holds (`s2.cutoff` after s2 changed): left over, ignored.
            if (k < 0 && !e->structure.empty() && name.find('.') != std::string::npos) continue;
            // A merged device's value for another variant (`semitones` after Pitch became Frequency): left over too.
            if (k < 0 && isOtherVariantParameter(spec.id, name)) continue;
            if (k < 0) {
                error = "native component " + quoted(spec.id) + " has no parameter " + quoted(name);
                return nullptr;
            }
            values[static_cast<size_t>(k)] = value;
        }
        for (uint32_t k = 0; k < count; ++k) {
            const double v = constrainParameter(own.parameters[k], values[k]);
            e->resolvers[k].setInitial(v);  // a restored value: no ramp
            e->held[k].store(toBits(v), std::memory_order_relaxed);
            e->seenBits[k] = toBits(v);
        }
        const bool bypass = spec.bypass;
        e->bypass.store(bypass, std::memory_order_relaxed);
        e->mix = bypass ? 0.0 : 1.0;
        // Auto gain is a track's or the master's effect chain's: an instrument, per-note FX and modulators ignore it.
        e->autoGain.store(spec.autoGain && kind == Kind::Effects, std::memory_order_relaxed);
        e->matcher.prepare(sampleRate);
        // An isolated component's host takes the values before its first block (module_registry.h).
        if (auto* initial = dynamic_cast<InitialParameters*>(e->processor.get())) {
            for (uint32_t k = 0; k < count; ++k) values[k] = fromBits(e->held[k].load(std::memory_order_relaxed));
            initial->setInitialParameters(values.data(), count);
        }
        // Prepared here, on the control thread: the audio thread only processes.
        if (!e->processor->activate(sampleRate, kMaxFrames)) {
            error = "native component " + quoted(spec.id) + " could not prepare for playback";
            return nullptr;
        }
        if (spec.hasState) {
            const bool fits = spec.state.size() <= own.maxStateBytes;
            const bool loaded = fits && e->processor->loadState(spec.state.data(), static_cast<uint32_t>(spec.state.size()),
                                                               spec.stateVersion);
            if (!loaded && !spec.lenient) {
                error = "native component " + quoted(spec.id) +
                        (fits ? " refused its saved state" : " saved state is larger than it allows");
                return nullptr;
            }
            if (!loaded) e->processor->reset();  // a rebuild that can't take the old state starts clean
        }
        if (!applyComponentSamples(*e->processor, spec.samples, sampleRate, error)) {
            error = "native component " + quoted(spec.id) + ": " + error;
            return nullptr;
        }
        applyComponentHostData(*e->processor, spec, sampleRate);  // audio clips, a sampler's zones
        // Its values resolved once here, on the control thread, as the audio thread's first block would (stopped,
        // no lanes yet): a Play then only finds the play state changed, which costs nothing for a component no lane
        // drives (resolveEntry), so the first callback after Play does not resolve every parameter (A3).
        chain->resolveEntry(*e, chain->entries_.size(), kMaxFrames, nullptr, false, false);
        chain->entries_.push_back(std::move(e));
    }
    // An instrument is reset before it first plays (Play, or its first run after it was idle). Done here, on
    // the control thread, the audio thread's reset finds the chain clean and skips it, so the first callback
    // after Play does not clear every voice and delay line (A3, docs/engine-performance.md). A component's
    // reset puts it back as activate left it (ModuleProcessor), so this changes nothing heard. Built-ins only:
    // the native component ABI says nothing about which thread may call reset, and another instance of a loaded
    // library may be running on the audio thread, so a chain with one keeps clean_ false and is reset there.
    if (instrument && !foreign) chain->reset();
    return chain;
}

bool ComponentChain::sameComponents(const std::vector<ComponentSpec>& specs, double sampleRate) const noexcept {
    if (specs.size() != entries_.size() || sampleRate != sampleRate_) return false;
    for (std::size_t i = 0; i < specs.size(); ++i)
        if (specs[i].id != entries_[i]->id || componentStructure(specs[i]) != entries_[i]->structure) return false;
    return true;
}

ComponentChain::ValuesPlan ComponentChain::planValues(const std::vector<ComponentSpec>& specs) const noexcept {
    ValuesPlan plan;
    try {
        const std::size_t n = std::min(specs.size(), entries_.size());
        plan.bits.resize(n);
        plan.hostSigs.resize(n);
        plan.first = -1;
        std::vector<double> values;
        for (std::size_t i = 0; i < n; ++i) {
            const Entry& e = *entries_[i];
            const ModuleDescriptor& d = e.processor->descriptor();
            values.assign(d.parameterCount, 0.0);
            for (uint32_t k = 0; k < d.parameterCount; ++k) values[k] = d.parameters[k].defaultValue;
            for (const auto& [name, v] : specs[i].params) {  // the last one named wins
                if (!e.index.empty()) {
                    const auto it = e.index.find(std::string_view(name));
                    if (it != e.index.end()) values[static_cast<size_t>(it->second)] = v;
                } else {
                    for (uint32_t k = 0; k < d.parameterCount; ++k)
                        if (d.parameters[k].id == name) values[k] = v;
                }
            }
            std::vector<uint64_t>& bits = plan.bits[i];
            bits.resize(d.parameterCount);
            bool differs = false;
            for (uint32_t k = 0; k < d.parameterCount; ++k) {
                bits[k] = toBits(constrainParameter(d.parameters[k], values[k]));
                differs = differs || e.held[k].load(std::memory_order_relaxed) != bits[k];
            }
            plan.hostSigs[i] = hostSignature(specs[i]);
            if (plan.hostSigs[i] != e.hostSig) plan.first = -2;  // samples or host data: the whole chain
            else if (plan.first == -1 && (differs || e.bypass.load(std::memory_order_relaxed) != specs[i].bypass ||
                                          e.autoGain.load(std::memory_order_relaxed) != (specs[i].autoGain && effectChain())))
                plan.first = static_cast<int>(i);
        }
        plan.ok = true;
    } catch (...) {
        plan = ValuesPlan{};
    }
    return plan;
}

void ComponentChain::storeValues(Entry& e, const ComponentSpec& spec) noexcept {
    const ModuleDescriptor& d = e.processor->descriptor();
    for (uint32_t k = 0; k < d.parameterCount; ++k) {
        double value = d.parameters[k].defaultValue;
        for (const auto& [name, v] : spec.params)
            if (d.parameters[k].id == name) value = v;
        e.held[k].store(toBits(constrainParameter(d.parameters[k], value)), std::memory_order_relaxed);
    }
}

void ComponentChain::setValues(const std::vector<ComponentSpec>& specs, const ValuesPlan& plan) noexcept {
    for (std::size_t i = 0; i < specs.size() && i < entries_.size(); ++i) {
        Entry& e = *entries_[i];
        const uint32_t count = e.processor->descriptor().parameterCount;
        const bool planned = plan.ok && i < plan.bits.size() && plan.bits[i].size() == count && i < plan.hostSigs.size();
        bool changed = !planned;
        if (planned) {
            // Against what is held now, not when the plan was made: a knob moved since is restored too.
            const std::vector<uint64_t>& bits = plan.bits[i];
            for (uint32_t k = 0; k < count && !changed; ++k) changed = e.held[k].load(std::memory_order_relaxed) != bits[k];
            if (changed)
                for (uint32_t k = 0; k < count; ++k) e.held[k].store(bits[k], std::memory_order_relaxed);
        } else {
            storeValues(e, specs[i]);
        }
        const uint64_t sig = planned ? plan.hostSigs[i] : hostSignature(specs[i]);
        changed = changed || sig != e.hostSig;
        e.hostSig = sig;
        try {  // samples named or no longer named (loading off the audio thread; a file that fails empties its slot)
            std::string ignored;
            applyComponentSamples(*e.processor, specs[i].samples, sampleRate_, ignored);
            applyComponentHostData(*e.processor, specs[i], sampleRate_);
        } catch (...) {
        }
        // After the values; nothing new, nothing marked: the audio thread keeps last block's values (resolveEntry),
        // which are what resolving the same values again would give.
        if (changed) e.generation.fetch_add(1, std::memory_order_release);
        e.bypass.store(specs[i].bypass, std::memory_order_relaxed);
        e.autoGain.store(specs[i].autoGain && effectChain(), std::memory_order_relaxed);
    }
    changes_.fetch_add(1, std::memory_order_release);  // after them all: a sleeping chain looks again (sleepsThrough)
}

bool ComponentChain::setValue(std::size_t index, const std::string& parameterId, double value) noexcept {
    if (index >= entries_.size() || !std::isfinite(value)) return false;
    Entry& e = *entries_[index];
    const int k = parameterIndex(e, parameterId);
    if (k < 0) return false;
    const double v = constrainParameter(e.processor->descriptor().parameters[k], value);
    // A merged device's `variant` is structural: another one is a rebuild (a project update), never a value.
    if (parameterId == fx::kVariantParam && !e.structure.empty() && fromBits(e.held[k].load(std::memory_order_relaxed)) != v)
        return false;
    e.held[k].store(toBits(v), std::memory_order_relaxed);
    e.touches[k].fetch_add(1, std::memory_order_release);  // after the value: the audio thread reads it after this
    e.generation.fetch_add(1, std::memory_order_release);
    changes_.fetch_add(1, std::memory_order_release);  // a sleeping chain looks again (sleepsThrough)
    return true;
}

bool ComponentChain::setValueAt(std::size_t index, int parameter, double value) noexcept {
    if (index >= entries_.size() || !std::isfinite(value)) return false;
    Entry& e = *entries_[index];
    if (parameter < 0 || static_cast<std::size_t>(parameter) >= e.processor->descriptor().parameterCount) return false;
    const double v = constrainParameter(e.processor->descriptor().parameters[parameter], value);
    e.held[parameter].store(toBits(v), std::memory_order_relaxed);
    e.touches[parameter].fetch_add(1, std::memory_order_release);
    e.generation.fetch_add(1, std::memory_order_release);
    changes_.fetch_add(1, std::memory_order_release);  // a sleeping chain looks again (sleepsThrough)
    return true;
}

bool ComponentChain::setBypass(std::size_t index, bool bypass) noexcept {
    if (index >= entries_.size()) return false;
    entries_[index]->bypass.store(bypass, std::memory_order_relaxed);
    changes_.fetch_add(1, std::memory_order_release);  // a sleeping chain looks again (sleepsThrough)
    return true;
}

bool ComponentChain::setAutoGain(std::size_t index, bool on) noexcept {
    if (index >= entries_.size() || !effectChain()) return false;
    entries_[index]->autoGain.store(on, std::memory_order_relaxed);
    changes_.fetch_add(1, std::memory_order_release);  // a sleeping chain looks again (sleepsThrough)
    return true;
}

bool ComponentChain::autoGainDb(std::size_t index, float& db) const noexcept {
    if (index >= entries_.size()) return false;
    db = entries_[index]->autoGain.load(std::memory_order_relaxed)
             ? entries_[index]->autoGainDb.load(std::memory_order_relaxed)
             : 0.0f;
    return true;
}

bool ComponentChain::readSlotMeter(std::size_t index, float& peakL, float& peakR, bool& clipped) const noexcept {
    if (index >= entries_.size()) return false;
    const Entry& e = *entries_[index];
    peakL = e.peakL.exchange(0.0f, std::memory_order_relaxed);
    peakR = e.peakR.exchange(0.0f, std::memory_order_relaxed);
    clipped = e.clipped.exchange(false, std::memory_order_relaxed);
    return true;
}

std::vector<ComponentChain::SavedState> ComponentChain::saveStates() const {
    std::vector<SavedState> out(entries_.size());
    for (std::size_t i = 0; i < entries_.size(); ++i) {
        const ModuleProcessor& p = *entries_[i]->processor;
        out[i].data.resize(p.descriptor().maxStateBytes);
        uint32_t written = 0;
        out[i].ok = p.saveState(out[i].data.data(), static_cast<uint32_t>(out[i].data.size()), written);
        out[i].data.resize(out[i].ok ? written : 0);
        out[i].version = p.stateVersion();
    }
    return out;
}

std::vector<ComponentSpec> ComponentChain::currentSpecs() const {
    const std::vector<SavedState> states = saveStates();
    std::vector<ComponentSpec> specs(entries_.size());
    for (std::size_t i = 0; i < entries_.size(); ++i) {
        const Entry& e = *entries_[i];
        const ModuleDescriptor& d = e.processor->descriptor();
        specs[i].id = e.id;
        specs[i].lenient = true;
        for (uint32_t k = 0; k < d.parameterCount; ++k)
            specs[i].params.emplace_back(std::string(d.parameters[k].id), fromBits(e.held[k].load(std::memory_order_relaxed)));
        specs[i].bypass = e.bypass.load(std::memory_order_relaxed);
        specs[i].autoGain = e.autoGain.load(std::memory_order_relaxed);
        if (states[i].ok && !states[i].data.empty()) {
            specs[i].hasState = true;
            
            specs[i].stateVersion = states[i].version;
            specs[i].state = states[i].data;
        }
    }
    return specs;
}

bool ComponentChain::uses(const std::string& id) const noexcept {
    for (const auto& e : entries_)
        if (e->id == id) return true;
    return false;
}

std::string ComponentChain::automationKey(const std::vector<ProjectAutomationLaneSpec>& lanes, const std::string& layer,
                                          const char* targetType) {
    std::string key;
    for (const ProjectAutomationLaneSpec& lane : lanes) {
        if (lane.targetType != targetType || lane.moduleId != layer) continue;
        key += std::to_string(lane.component) + "|" + lane.target + "|";
        for (const AutomationPointSpec& p : lane.points) {
            // Exact: the bits, so the smallest edit gives a new key.
            key += std::to_string(std::bit_cast<uint64_t>(p.step)) + ":" + std::to_string(std::bit_cast<uint64_t>(p.value)) + ":" +
                   std::to_string(p.curve) + ":" + std::to_string(std::bit_cast<uint64_t>(p.tension)) + ";";
        }
    }
    return key;
}

std::unique_ptr<ComponentAutomation> ComponentChain::automationFor(
    const std::shared_ptr<const std::vector<ProjectAutomationLaneSpec>>& lanes, const std::string& layer) const {
    if (!lanes) return nullptr;
    auto table = std::make_unique<ComponentAutomation>();
    table->lanes = lanes;
    table->byParam.resize(entries_.size());
    table->anyLane.assign(entries_.size(), 0);
    bool any = false;
    const char* targetType = instrument() ? "instrument" : noteFx_ ? "noteComponent" : "component";
    for (std::size_t i = 0; i < entries_.size(); ++i) {
        const ModuleDescriptor& d = entries_[i]->processor->descriptor();
        table->byParam[i].assign(d.parameterCount, nullptr);
        for (uint32_t k = 0; k < d.parameterCount; ++k) {
            if (!d.parameters[k].automatable) continue;  // the descriptor's flag: lanes never drive it
            for (const ProjectAutomationLaneSpec& lane : *lanes)
                if (lane.targetType == targetType && lane.moduleId == layer &&
                    lane.component == static_cast<int>(i) && lane.target == d.parameters[k].id && !lane.points.empty()) {
                    table->byParam[i][k] = &lane;
                    table->anyLane[i] = 1;
                    any = true;
                    break;
                }
        }
    }
    if (!any) return nullptr;
    return table;
}

uint32_t ComponentChain::tailFrames() const noexcept {
    uint32_t tail = 0;
    for (const auto& e : entries_)
        if (!e->bypass.load(std::memory_order_relaxed)) tail = std::max(tail, e->processor->descriptor().tailFrames);
    return tail;
}

uint32_t ComponentChain::slotLatency(std::size_t index) const noexcept {
    if (index >= entries_.size()) return 0;
    const Entry& e = *entries_[index];
    if (e.bypass.load(std::memory_order_relaxed)) return 0;  // a bypassed effect passes its input on undelayed
    if (const auto* v = dynamic_cast<const VariableLatency*>(e.processor.get())) {
        // Control thread: as many values as it has (a rack has hundreds).
        std::vector<double> values(e.resolvers.size());
        const uint32_t n = static_cast<uint32_t>(values.size());
        for (uint32_t k = 0; k < n; ++k) values[k] = fromBits(e.held[k].load(std::memory_order_relaxed));
        return v->latencyFor(values.data(), n);
    }
    return e.processor->descriptor().latencyFrames;
}

uint64_t ComponentChain::latencyFrames() const noexcept {
    uint64_t latency = 0;
    for (std::size_t i = 0; i < entries_.size(); ++i) latency += slotLatency(i);
    return latency;
}

void ComponentChain::setArmed(bool armed) noexcept {
    armed_.store(armed, std::memory_order_relaxed);
    for (const auto& e : entries_)
        if (e->armedIf) e->armedIf->setArmed(armed);
}

bool ComponentChain::slotArmed(std::size_t index) const noexcept {
    if (index >= entries_.size() || !armed()) return false;
    const Entry& e = *entries_[index];
    if (!e.armedIf || e.bypass.load(std::memory_order_relaxed)) return false;
    std::vector<double> values(e.resolvers.size());
    const uint32_t n = static_cast<uint32_t>(values.size());
    for (uint32_t k = 0; k < n; ++k) values[k] = fromBits(e.held[k].load(std::memory_order_relaxed));
    return e.armedIf->armedDiffers(values.data(), n);
}

bool ComponentChain::readSlotCost(std::size_t index, double& share, uint32_t& latency) const noexcept {
    if (index >= entries_.size()) return false;
    cpuAsked_.fetch_add(1, std::memory_order_relaxed);  // keep (or start) timing
    const Entry& e = *entries_[index];
    const uint64_t ns = e.cpuNs.load(std::memory_order_relaxed);
    const uint64_t frames = index < audioEntries() ? e.cpuFrames.load(std::memory_order_relaxed)
                                                   : cpuFrames_.load(std::memory_order_relaxed);
    const uint64_t dn = ns - e.cpuNsSeen, df = frames - e.cpuFramesSeen;
    if (df > 0 && sampleRate_ > 0) {
        const double now = static_cast<double>(dn) * 1e-9 / (static_cast<double>(df) / sampleRate_);
        // Smoothed across reads: a quarter of the way each time (a UI reading 4-10 times a second sees about a second).
        e.cpuShare = e.cpuShare < 0 ? now : e.cpuShare + (now - e.cpuShare) * 0.25;
        e.cpuNsSeen = ns, e.cpuFramesSeen = frames;
    }
    share = e.cpuShare;
    latency = slotLatency(index);
    return true;
}

// clean_ lets reset() skip a reset that would change nothing. It is only right while every path that runs a
// processor (process(), runModulator(), and any added later: a call into processPorts, process, a note or state
// call made on the audio thread) clears clean_ before it calls in; each does, and a debug assert at the call
// sites checks it.
void ComponentChain::reset() noexcept {
    if (clean_) return;  // nothing has run since the last reset: its state is already the reset state
    for (auto& e : entries_) {
        e->processor->reset();
        e->asleep = false;
    }
    sleep_.valid = false;
    clean_ = true;
}

namespace {
// Non-finite samples become 0. Tested on the bits (exponent all ones: inf or NaN) and written as a select,
// so the loop vectorizes.
void sanitize(float* x, uint32_t m) noexcept {
    for (uint32_t i = 0; i < m; ++i) {
        const uint32_t bits = std::bit_cast<uint32_t>(x[i]);
        x[i] = (bits & 0x7f800000u) == 0x7f800000u ? 0.0f : x[i];
    }
}
}  // namespace

void ComponentChain::resolveEntry(Entry& e, std::size_t index, uint32_t m, const ChainTime* time, bool playing,
                                  bool newPlay) noexcept {
    const std::size_t count = e.resolvers.size();
    // Parameters move on even while bypassed, so a component comes back at its current values. Nothing new
    // since the last block (no value, touch, lane or play change, no ramp): last block's values stand.
    const uint32_t generation = e.generation.load(std::memory_order_acquire);
    const bool unchanged = generation == e.seenGeneration && valuesStand(e);
    const bool steady = unchanged && !newPlay && playing == e.seenPlaying;
    e.seenGeneration = generation;
    e.seenPlaying = playing;
    e.seenLanes = automationSwaps_;
    if (steady) return;
    if (unchanged && !(automation_ && index < automation_->anyLane.size() && automation_->anyLane[index])) {
        // Only the play state moved, and no lane drives this component: each parameter would resolve to the value
        // it has (no new value or touch, no ramp, no lane), so the values stand. A Play still ends knob overrides.
        // The first callback after Play costs no more than the next (A3, docs/engine-performance.md).
        if (newPlay && e.anyTouched) {
            for (ParameterResolver& r : e.resolvers) r.clearTouch();
            e.anyTouched = false;
        }
        return;
    }
    e.dynamic = false;
    if (newPlay) e.anyTouched = false;
    // A lane's song step at each frame: with a tempo map, worked out once for the block (one segment lookup), not
    // per parameter and sample.
    double steps[kMaxFrames];
    bool stepsReady = false;
    auto stepAt = [&](uint32_t i) noexcept {
        if (!time->song || time->song->tempo.constant()) return time->stepAt(time->start + i);
        if (time->steps) return time->steps[i];
        if (!stepsReady) {
            time->song->tempo.stepsAt(time->start, static_cast<int>(m), steps);
            stepsReady = true;
        }
        return steps[i];
    };
    for (std::size_t k = 0; k < count; ++k) {
        if (newPlay) e.resolvers[k].clearTouch();  // a Play ends knob overrides: the lanes rule again
        const uint32_t touch = e.touches[k].load(std::memory_order_acquire);
        const uint64_t bits = e.held[k].load(std::memory_order_relaxed);
        if (touch != e.seenTouch[k]) {  // a knob move: ramps, and overrides a lane
            e.seenTouch[k] = touch;
            e.seenBits[k] = bits;
            e.resolvers[k].setBase(fromBits(bits));
            e.anyTouched = true;
        } else if (bits != e.seenBits[k]) {  // a project update: ramps, not a touch
            e.seenBits[k] = bits;
            const bool touched = e.resolvers[k].touched();
            e.resolvers[k].setBase(fromBits(bits));
            if (!touched) e.resolvers[k].clearTouch();
            e.anyTouched = e.anyTouched || touched;
        }
        const double* automation = nullptr;
        const ProjectAutomationLaneSpec* lane =
            playing && automation_ && index < automation_->byParam.size() && k < automation_->byParam[index].size()
                ? automation_->byParam[index][k] : nullptr;
        if (lane) {
            for (uint32_t i = 0; i < m; ++i)
                lane_[i] = automationLaneValue(lane->points.data(), lane->points.size(),
                                               stepAt(i),
                                               lane->points.front().value);
            automation = lane_.data();
        }
        e.values[k] = e.resolvers[k].resolve(m, automation, nullptr, e.samples[k].data());
        e.dynamic = e.dynamic || e.values[k].samples != nullptr || e.resolvers[k].ramping();
    }
}

const ParameterValue* ComponentChain::modulated(const Entry& e, std::size_t index, uint32_t m,
                                                const ChainTime* time) noexcept {
    const ChainModulation* mod = time ? time->modulation : nullptr;
    const uint32_t count = static_cast<uint32_t>(e.values.size());
    if (!mod || mod->count == 0 || count > mod->valueCapacity || !mod->values) return e.values.data();
    bool any = false;
    uint32_t buffer = 0;
    const ModuleDescriptor& d = e.processor->descriptor();
    for (uint32_t b = 0; b < mod->count; ++b) {
        const ChainModulation::Binding& x = mod->bindings[b];
        if (x.entry != index || x.param >= count || !x.offset || !d.parameters[x.param].modulatable) continue;
        if (!any) {
            std::copy_n(e.values.data(), count, mod->values);
            any = true;
        }
        const ParameterDescriptor& p = d.parameters[x.param];
        const ParameterValue base = e.values[x.param];
        const float* off = x.offset;
        bool flat = !base.samples;
        for (uint32_t i = 1; i < m && flat; ++i) flat = off[i] == off[0];
        if (flat) {
            mod->values[x.param] = ParameterValue{nullptr, modulatedValue(p, base.value, off[0])};
        } else if (buffer < mod->sampleBuffers && mod->samples) {
            double* out = mod->samples + static_cast<std::size_t>(buffer++) * kMaxFrames;
            if (base.samples) {
                for (uint32_t i = 0; i < m; ++i) out[i] = modulatedValue(p, base.samples[i], off[i]);
            } else {  // a held base: its normalized value and the curve's log once (modulatedValue's bits)
                denormalizeOffsets(p, normalizeParameter(p, base.value), off, m, out);
            }
            mod->values[x.param] = ParameterValue{out, out[0]};
        }
    }
    return any ? mod->values : e.values.data();
}

void ComponentChain::beginModulators(const ChainTime* time) noexcept {
    const bool playing = time && time->playing;
    modNewPlay_ = playing && time->playEpoch != playEpoch_;
    if (playing) playEpoch_ = time->playEpoch;
}

bool ComponentChain::runModulator(std::size_t index, uint32_t m, double sampleRate, const ChainTime* time,
                                  const Event* events, uint32_t eventCount, const float* inL, const float* inR,
                                  float* const* outs, uint32_t outCount) noexcept {
    if (!modulators_ || index >= entries_.size() || m == 0 || m > kMaxFrames) return false;
    clean_ = false;  // a processor runs below (see reset())
    Entry& e = *entries_[index];
    ProfileScope scope(time ? time->profile : nullptr, e.processor.get(), &e.id);
    if (scope.slot) scope.slot->modulator = true;
    scope.ran = true;
    const bool playing = time && time->playing;
    resolveEntry(e, index, m, time, playing, modNewPlay_);
    for (uint32_t k = 0; k < outCount; ++k) std::fill_n(outs[k], m, 0.0f);
    if (e.bypass.load(std::memory_order_relaxed)) return true;  // bypassed: its outputs hold 0
    Transport transport;
    if (time) transport = time->transportAt(playing);
    static const float silence[kMaxFrames] = {};
    const float* ch[2] = {inL ? inL : silence, inR ? inR : (inL ? inL : silence)};
    const ModuleDescriptor& d = e.processor->descriptor();
    uint32_t audioChannels = 0;
    for (uint32_t k = 0; k < d.portCount; ++k)
        if (d.ports[k].type == PortType::Audio && d.ports[k].input) audioChannels = portChannelCount(d.ports[k]);
    const ConstChannelBufferView audioIn{ch, audioChannels, m};
    const EventInput notes{events, events ? eventCount : 0};
    ProcessBlock ports;
    ports.frames = m;
    ports.sampleRate = sampleRate;
    ports.audioIn = audioChannels ? &audioIn : nullptr;
    ports.audioInCount = audioChannels ? 1 : 0;
    ports.eventIn = modulatorTakesNotes(index) ? &notes : nullptr;
    ports.eventInCount = ports.eventIn ? 1 : 0;
    ports.modulationOut = outs;
    ports.modulationOutCount = outCount;
    ports.parameters = e.values.empty() ? nullptr : modulated(e, index, m, time);
    ports.parameterCount = static_cast<uint32_t>(e.values.size());
    ports.transport = time ? &transport : nullptr;
    assert(!clean_ && "a path that runs a processor must clear clean_ first (reset() would skip a needed reset)");
    const bool ok = e.processor->processPorts(ports);
    for (uint32_t k = 0; k < outCount; ++k) {
        float* o = outs[k];
        for (uint32_t i = 0; i < m; ++i) o[i] = ok && std::isfinite(o[i]) ? std::clamp(o[i], 0.0f, 1.0f) : 0.0f;
    }
    return ok;
}

void ComponentChain::runMidiEffects(uint32_t m, double sampleRate, const ChainTime* time) noexcept {
    if (!notes_ || midiCount_ == 0 || m == 0 || m > kMaxFrames) return;
    clean_ = false;  // processors run below (see reset())
    midiRan_ = true;
    notes_->sort();
    const bool playing = time && time->playing;
    const bool newPlay = playing && time->playEpoch != playEpoch_;  // process() records the Play
    Transport transport;
    if (time) transport = time->transportAt(playing);
    ChainProfile* const profile = time ? time->profile : nullptr;
    // Ping-pong between the notes' own storage and one scratch list, so nothing is copied unless it ends in scratch.
    Event* bufs[2] = {notes_->storage(), midiScratch_.data()};
    int cur = 0;
    uint32_t count = notes_->count();
    for (std::size_t index = entries_.size() - midiCount_; index < entries_.size(); ++index) {
        Entry& e = *entries_[index];
        ProfileScope scope(profile, e.processor.get(), &e.id);
        resolveEntry(e, index, m, time, playing, newPlay);
        e.mix = e.bypass.load(std::memory_order_relaxed) ? 0.0 : 1.0;  // events don't crossfade
        if (e.mix == 0.0) continue;
        scope.ran = true;
        const EventInput in{bufs[cur], count};
        EventOutput out{bufs[1 - cur], NoteEvents::kCapacity, 0};
        ProcessBlock ports;
        ports.frames = m;
        ports.sampleRate = sampleRate;
        ports.eventIn = &in;
        ports.eventInCount = 1;
        ports.eventOut = &out;
        ports.eventOutCount = 1;
        ports.parameters = e.values.empty() ? nullptr : modulated(e, index, m, time);
        ports.parameterCount = static_cast<uint32_t>(e.values.size());
        ports.transport = time ? &transport : nullptr;
        assert(!clean_ && "a path that runs a processor must clear clean_ first (reset() would skip a needed reset)");
        bool ok = e.processor->processPorts(ports) && out.count <= NoteEvents::kCapacity;
        for (uint32_t i = 0; ok && i < out.count; ++i)
            ok = out.events[i].frame < m && (i == 0 || out.events[i - 1].frame <= out.events[i].frame);
        if (!ok) continue;  // its input passes on
        cur = 1 - cur;
        count = out.count;
    }
    if (cur == 1) std::copy_n(midiScratch_.data(), count, notes_->storage());
    notes_->setCount(count);
}

// Audio thread: raises a slot's output meter by this block (one writer; a reader's exchange may lose at most this
// block's raise, never a later one).
void ComponentChain::meterSlot(Entry& e, const float* left, const float* right, uint32_t m) noexcept {
    const float l = peakAbs(left, m), r = peakAbs(right, m);
    if (l > e.peakL.load(std::memory_order_relaxed)) e.peakL.store(l, std::memory_order_relaxed);
    if (r > e.peakR.load(std::memory_order_relaxed)) e.peakR.store(r, std::memory_order_relaxed);
    if (l > 1.0f || r > 1.0f) e.clipped.store(true, std::memory_order_relaxed);
}

void ComponentChain::processRange(float* left, float* right, uint32_t m, double sampleRate, const ChainTime* time,
                                  std::size_t first, std::size_t last) noexcept {
    if (m == 0 || m > kMaxFrames) return;
    assert((!notes_ || first == 0) && "an instrument runs whole");
    clean_ = false;  // processors run below (see reset())
    if (notes_) {  // an instrument makes its sound from silence: bypassed, it crossfades to silence
        std::fill_n(left, m, 0.0f);
        std::fill_n(right, m, 0.0f);
        if (midiCount_ && !midiRan_) runMidiEffects(m, sampleRate, time);
        midiRan_ = false;
        notes_->sort();
    }
    const bool playing = time && time->playing;
    if (playing) playEpoch_ = time->playEpoch;
    ChainProfile* const profile = time ? time->profile : nullptr;
    const std::size_t audioEntries = entries_.size() - midiCount_;  // an instrument's MIDI effects ran before
    // Per-slot cost: timed only for kCpuWatchSeconds after a read (readSlotCost), else one relaxed load a block.
    if (const uint32_t asked = cpuAsked_.load(std::memory_order_relaxed); asked != cpuAskedSeen_) {
        cpuAskedSeen_ = asked;
        cpuWatchLeft_ = kCpuWatchSeconds * sampleRate;
    }
    // One block in four is timed (a clock read costs about 30 ns here): the share is their time over their frames.
    bool timing = false;
    if (cpuWatchLeft_ > 0) {
        cpuWatchLeft_ -= m;
        timing = (++cpuPhase_ & 3u) == 0;
        if (timing) cpuFrames_.store(cpuFrames_.load(std::memory_order_relaxed) + m, std::memory_order_relaxed);
    }
    if (sleepsThrough(left, right, m, time, playing, first, last)) {
        // Asleep through this block: left/right already hold the silence the loop would leave (an instrument's
        // cleared above; an effect chain's input, all zero, passes on). Only the cost counters see the block.
        slept_ = true;
        for (std::size_t index = first; (timing || profile) && index < audioEntries && index < last; ++index) {
            Entry& e = *entries_[index];
            const ProfileScope scope(profile, e.processor.get(), &e.id);
            if (timing) e.cpuFrames.store(e.cpuFrames.load(std::memory_order_relaxed) + m, std::memory_order_relaxed);
            const CostScope cost(timing ? &e.cpuNs : nullptr);  // (what its sleep costs, as the loop times it)
        }
        if (notes_) notes_->clearEvents();
        noteEvents_ = nullptr;
        noteEventCount_ = 0;
        return;
    }
    slept_ = false;
    // What the loop sees of the control thread's changes from here: a sleep worked out below holds until it moves.
    const uint32_t changes = changes_.load(std::memory_order_acquire);
    Transport transport;  // what each component sees of the song: the tempo always, the position while playing
    if (time) transport = time->transportAt(playing);
    InputUserTime inputTime;  // an audio track's place in the song (LiveInputUser::setBlockTime)
    if (time) {
        inputTime.song = time->song;
        inputTime.loopKnown = time->loopKnown;
        inputTime.wrapAt = time->wrapAt;
        inputTime.landsAt = time->landsAt;
        inputTime.ahead = time->ahead;
    }
    const double bypassStep = 1.0 / std::max(1.0, kBypassSeconds * sampleRate);
    for (std::size_t index = first; index < audioEntries && index < last; ++index) {
        Entry& e = *entries_[index];
        // Each entry's own Play: a range run later than the one before it still sees the Play once (processRange).
        const bool newPlay = playing && time->playEpoch != e.playEpoch;
        if (playing) e.playEpoch = time->playEpoch;
        ProfileScope scope(profile, e.processor.get(), &e.id);
        if (timing) e.cpuFrames.store(e.cpuFrames.load(std::memory_order_relaxed) + m, std::memory_order_relaxed);
        const CostScope cost(timing ? &e.cpuNs : nullptr);
        // The Benchmark's parts: a sample player's time is Samples (the rest stays the caller's part, Devices or
        // Master), and resolving its values (lanes, ramps, modulation) is Automation.
        PartProfile* const parts = profile ? &profile->parts : nullptr;
        const PartScope player(e.samplePlayer ? parts : nullptr, Part::Samples);
        const std::size_t count = e.resolvers.size();
        {
            const PartScope automation(parts, Part::Automation);
            resolveEntry(e, index, m, time, playing, newPlay);
        }
        // Auto gain: turned on, or a new Play, starts its matcher's analysis from 0 dB (a render from Play repeats);
        // turned off, its trim ramps to unity. Either way the gain heard fades over 10 ms (AutoGainMatcher), and the
        // matcher runs while it does.
        const bool autoGain = e.autoGain.load(std::memory_order_relaxed);
        if (autoGain && (!e.autoGainWas || newPlay)) {
            e.matcher.restart();
            e.autoGainDb.store(0.0f, std::memory_order_relaxed);
        } else if (!autoGain && e.autoGainWas) {
            e.matcher.release();
            e.autoGainDb.store(0.0f, std::memory_order_relaxed);
        }
        e.autoGainWas = autoGain;
        const bool matching = !notes_ && e.matcher.active();
        const double target = e.bypass.load(std::memory_order_relaxed) ? 0.0 : 1.0;
        if (e.mix == 0.0 && target == 0.0) {  // bypassed: not run, input passes on untouched
            meterSlot(e, left, right, m);
            continue;
        }
        assert(!clean_ && "a path that runs a processor must clear clean_ first (reset() would skip a needed reset)");
        if (e.mix == 0.0) e.processor->reset();  // back from a bypass: no audio from before it
        // Asleep (fallen silent) and still nothing coming in: not run. Its output is silence, which is already
        // in left/right (an instrument's are cleared above; an effect's input is silent and passes on).
        const bool on = e.mix == 1.0 && target == 1.0;
        // A keyed effect hears its key only in the chunk the sources wrote it (else silence and no notes).
        const KeyInput* key = keyThisChunk(e, time);
        if (e.asleep && on && !eventsWake(e, key) && !keySounds(key, m) && !inputWakes(left, right, m)) {
            // Its matcher hears these frames' silence as if the effect had run, so the trim doesn't depend on the
            // host's block size.
            if (matching) {
                e.matcher.advanceSilence(m);
                if (autoGain) e.autoGainDb.store(static_cast<float>(e.matcher.trimDb()), std::memory_order_relaxed);
            }
            continue;
        }
        e.asleep = false;
        scope.ran = true;
        std::copy_n(left, m, stageL_.data());
        std::copy_n(right, m, stageR_.data());
        const float* in[2] = {stageL_.data(), stageR_.data()};
        float* out[2] = {left, right};
        AudioProcessBlock block;
        block.input = {in, 2, m};
        block.output = {out, 2, m};
        block.frames = m;
        block.sampleRate = sampleRate;
        if (count) {
            const PartScope automation(parts, Part::Automation);
            block.parameters = modulated(e, index, m, time);
        }
        block.parameterCount = static_cast<uint32_t>(count);
        block.transport = time ? &transport : nullptr;
        if (e.inputUser) e.inputUser->setBlockTime(inputTime);
        bool processed;
        if (e.key) {
            static const float silence[kMaxFrames] = {};
            const float* keyCh[2] = {key ? key->l : silence, key ? key->r : silence};
            const ConstChannelBufferView audioIn[2] = {{in, 2, m}, {keyCh, 2, m}};
            const ChannelBufferView audioOut{out, 2, m};
            const EventInput keyEvents{key ? key->events : nullptr, key ? key->count : 0};
            ProcessBlock ports;
            ports.frames = m;
            ports.sampleRate = sampleRate;
            ports.audioIn = audioIn;
            ports.audioInCount = 2;
            ports.audioOut = &audioOut;
            ports.audioOutCount = 1;
            ports.eventIn = e.keyEvents ? &keyEvents : nullptr;
            ports.eventInCount = e.keyEvents ? 1 : 0;
            ports.parameters = block.parameters;
            ports.parameterCount = block.parameterCount;
            ports.transport = block.transport;
            processed = e.processor->usesProcessPorts() && e.processor->processPorts(ports);
        } else if (notes_) {
            const ChannelBufferView audioOut{out, 2, m};
            const EventInput events{notes_->events(), notes_->count()};
            ProcessBlock ports;
            ports.frames = m;
            ports.sampleRate = sampleRate;
            ports.audioOut = &audioOut;
            ports.audioOutCount = 1;
            ports.eventIn = &events;
            ports.eventInCount = 1;
            ports.parameters = block.parameters;
            ports.parameterCount = block.parameterCount;
            ports.transport = block.transport;
            ports.voices = voices_;  // per-note FX lanes (#127), or null
            processed = e.processor->usesProcessPorts() && e.processor->processPorts(ports);
        } else if (e.noteEvents) {  // a per-note effect with an event input: its note's events (#127)
            const ConstChannelBufferView audioIn{in, 2, m};
            const ChannelBufferView audioOut{out, 2, m};
            const EventInput events{noteEvents_, noteEventCount_};
            ProcessBlock ports;
            ports.frames = m;
            ports.sampleRate = sampleRate;
            ports.audioIn = &audioIn;
            ports.audioInCount = 1;
            ports.audioOut = &audioOut;
            ports.audioOutCount = 1;
            ports.eventIn = &events;
            ports.eventInCount = 1;
            ports.parameters = block.parameters;
            ports.parameterCount = block.parameterCount;
            ports.transport = block.transport;
            processed = e.processor->usesProcessPorts() ? e.processor->processPorts(ports) : e.processor->process(block);
        } else {
            processed = e.processor->process(block);
        }
        if (!processed) {
            std::copy_n(stageL_.data(), m, left);
            std::copy_n(stageR_.data(), m, right);
        }
        sanitize(left, m);
        sanitize(right, m);
        if (matching) {  // after the effect, before its bypass crossfade
            e.matcher.process(stageL_.data(), stageR_.data(), left, right, m);
            if (autoGain) e.autoGainDb.store(static_cast<float>(e.matcher.trimDb()), std::memory_order_relaxed);
        }
        // Only a component that says so sleeps: one put to sleep by its declared tail alone would fall asleep on a
        // block boundary with its timed state (an LFO, a control grid) frozen there, and wake differently for
        // each device buffer size than in an export.
        if (on && processed) e.asleep = e.processor->quiet();
        if (e.mix != target || target != 1.0) {
            for (uint32_t i = 0; i < m; ++i) {
                e.mix = target > e.mix ? std::min(target, e.mix + bypassStep) : std::max(target, e.mix - bypassStep);
                const float w = static_cast<float>(e.mix);
                left[i] = stageL_[i] + (left[i] - stageL_[i]) * w;
                right[i] = stageR_[i] + (right[i] - stageR_[i]) * w;
            }
        }
        meterSlot(e, left, right, m);
    }
    if (notes_) notes_->clearEvents();  // delivered (or dropped while bypassed): the next block starts empty
    noteEvents_ = nullptr;  // per-note FX: set again before each call
    noteEventCount_ = 0;
    // Whether the next blocks may sleep through (sleepsThrough): only after a run of the whole chain, every entry
    // asleep (or bypassed and faded out), its values resolved and standing, no auto gain matching.
    sleep_.valid = first == 0 && last >= audioEntries;
    sleep_.keys = false;
    for (std::size_t index = 0; sleep_.valid && index < audioEntries; ++index) {
        const Entry& e = *entries_[index];
        const bool bypassed = e.bypass.load(std::memory_order_relaxed);
        sleep_.valid = (bypassed ? e.mix == 0.0 : e.asleep && e.mix == 1.0) && valuesStand(e) &&
                       e.seenPlaying == playing && e.autoGainWas == e.autoGain.load(std::memory_order_relaxed) &&
                       !e.matcher.active() && (!playing || e.playEpoch == time->playEpoch);
        sleep_.keys = sleep_.keys || e.key != nullptr;
    }
    sleep_.changes = changes;
    sleep_.lanes = automationSwaps_;
    sleep_.playing = playing;
    sleep_.playEpoch = playing ? time->playEpoch : 0;
}

bool ComponentChain::valuesStand(const Entry& e) const noexcept { return !e.dynamic && e.seenLanes == automationSwaps_; }

bool ComponentChain::eventsWake(const Entry& e, const KeyInput* key) const noexcept {
    return (notes_ && notes_->count() > 0) || (key && key->count > 0) || (e.noteEvents && noteEventCount_ > 0);
}

bool ComponentChain::keySounds(const KeyInput* key, uint32_t m) noexcept {
    return key && (peakAbs(key->l, static_cast<int>(m)) != 0.0f || peakAbs(key->r, static_cast<int>(m)) != 0.0f);
}

bool ComponentChain::inputWakes(const float* left, const float* right, uint32_t m) const noexcept {
    return !notes_ && (peakAbs(left, static_cast<int>(m)) != 0.0f || peakAbs(right, static_cast<int>(m)) != 0.0f);
}

const ComponentChain::KeyInput* ComponentChain::keyThisChunk(const Entry& e, const ChainTime* time) noexcept {
    return e.key && time && time->chunk >= 0 && e.key->chunk == time->chunk ? e.key.get() : nullptr;
}

bool ComponentChain::sleepsThrough(const float* left, const float* right, uint32_t m, const ChainTime* time,
                                   bool playing, std::size_t first, std::size_t last) const noexcept {
    if (!idleSkips()) return false;
    const bool sleeps = sleepsThroughCheck(left, right, m, time, playing, first, last);
    if (sleeps) countIdleSkip(idleSkipCountsForTest.chains);
    return sleeps;
}

bool ComponentChain::sleepsThroughCheck(const float* left, const float* right, uint32_t m, const ChainTime* time,
                                        bool playing, std::size_t first, std::size_t last) const noexcept {
    // The loop's checks, per entry, as one: each entry was asleep (or bypassed and faded out) after the last run of
    // the whole chain, with its values standing; nothing the control thread changes (a value, a touch, a bypass or
    // auto gain: changes_), no lane swap, Play or play-state change since; then nothing this block that wakes one.
    const std::size_t audioEntries = entries_.size() - midiCount_;
    if (!sleep_.valid || first >= audioEntries || first >= last) return false;
    if (changes_.load(std::memory_order_acquire) != sleep_.changes || automationSwaps_ != sleep_.lanes ||
        playing != sleep_.playing || (playing && time->playEpoch != sleep_.playEpoch))
        return false;
    // Then the loop's own wake-up tests (eventsWake, keySounds, inputWakes), per entry; per-note voices too, more
    // than the loop asks (a per-note host's lanes always run its chain).
    if (voices_) return false;
    for (std::size_t index = first; index < audioEntries && index < last; ++index) {
        const Entry& e = *entries_[index];
        const KeyInput* key = sleep_.keys ? keyThisChunk(e, time) : nullptr;
        if (eventsWake(e, key)) return false;
        // A key its host keeps track of (tracked) and that heard no source this chunk still holds begin()'s +0.
        if (key && (!key->tracked || key->heard) && keySounds(key, m)) return false;
    }
    // The input is checked once for the chain (the loop checks it per entry, but every entry sleeps, so each passes
    // it on unchanged); a caller that knows it is +0 says so (inputSilent).
    return !(time && time->inputSilent) ? !inputWakes(left, right, m) : true;
}

bool ComponentChain::liveInput() const noexcept {
    if (!liveInput_) return false;
    for (const auto& e : entries_)
        if (e->inputUser && e->inputUser->usesInput()) return true;
    return false;
}

bool ComponentChain::monitorsStopped() const noexcept {
    for (const auto& e : entries_)
        if (e->processor && caw::monitorsStopped(*e->processor)) return true;
    return false;
}

int32_t ComponentChain::readDisplay(std::size_t index, float* out, uint32_t max) const noexcept {
    // A rack's child (fx-racks): index + (child + 1) * 65536.
    if (const std::size_t child = index >> 16; child > 0) {
        index &= 0xFFFFu;
        if (index >= entries_.size() || !entries_[index]->processor) return -1;
        const auto* rack = dynamic_cast<const RackContainer*>(entries_[index]->processor.get());
        if (!rack) return -1;
        const uint32_t n = rack->readChildDisplay(static_cast<uint32_t>(child - 1), out, max);
        return static_cast<int32_t>(n > max ? max : n);
    }
    if (index >= entries_.size() || !entries_[index]->processor) return -1;
    const uint32_t n = entries_[index]->processor->readDisplay(out, max);
    return static_cast<int32_t>(n > max ? max : n);
}

}  // namespace caw

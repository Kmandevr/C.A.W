// Project description shared by the app, the CLI and exports: tempo, pattern modules, layers and their components.
#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#include "component_samples.h"

#include "dependency.h"
#include "swing.h"
#include "tempo_map.h"

namespace caw {

struct AudioTrackSpec;  // audio_clips.h

// A project module: a pattern (note clip, `kind: pattern`) by id; its source is the pattern text.
struct ModuleSpec {
    std::string id;
    std::string source;
    SwingSetting swing;  // "swing": the pattern's own swing (wherever it plays, unless its clip has one)
};

// Where a component with a sidechain input (a ducker, a compressor or gate keyed by another track) hears its
// key: another layer's signal after its effects, before its fader (pre) or after volume and pan (post), times
// level. Notes the source layer plays also reach a component that takes key notes (the ducker's Notes mode).
struct KeySpec {
    std::string layer;   // the source layer's id (a track or a bus folder, never the component's own layer)
    bool pre = true;     // pre-fader (after the source's effects) or post-fader (after its volume and pan)
    double level = 1.0;  // linear gain, 0..kMaxMixGain
};

// One native component in a chain (a track's inserts or the master's): its id and the parameter
// values the project sets (the rest keep their defaults).
struct ComponentSpec {
    std::string id;
    std::vector<std::pair<std::string, double>> params;
    bool bypass = false;            // passes its input through (crossfaded) and stops processing
    bool autoGain = false;          // "auto_gain": a loudness-matching trim after it (auto_gain.h; 1.0.8)
    bool hasState = false;          // `state` holds what the component's save_state wrote
    bool lenient = false;           // a rebuild: values the new build lacks and a state it refuses are dropped
    uint32_t stateVersion = 1;
    std::vector<uint8_t> state;
    bool hasKey = false;  // `key` names its sidechain source (a component with a sidechain input only)
    KeySpec key;
    // Audio for the component's sample slots (org.caw.drums: one per pad), decoded at build (component_samples.h).
    std::vector<SampleRefSpec> samples;
    // org.caw.audio-track only: the layer's audio clips and input (audio_clips.h), set from "audio_clips"/"input".
    std::shared_ptr<const AudioTrackSpec> audioTrack;
};

struct ClipSpec {
    std::string id;
    std::string pattern;
    int startSteps = 0;
    int lengthSteps = 64;
    int sourceOffsetSteps = 0;
    bool loop = true;
    bool mute = false;  // kept on the timeline (the layer stays arranged) but plays nothing
    int loopSteps = 0;  // where the clip's own loop repeats (REAPER-like loop point); 0: at its pattern's length
    SwingSetting swing;  // "swing": the clip's own (nearest first: clip, pattern, track, song; docs/engine.md "Swing")
};

// curve: the AutomationCurve (params.h) to the next point, tension -1..1 (JSON "curve" and "tension", #230).
struct AutomationPointSpec { double step = 0, value = 0; uint8_t curve = 0; double tension = 0; };
struct AutomationLaneSpec { std::string target; std::vector<AutomationPointSpec> points; };

struct ProjectAutomationLaneSpec {
    std::string targetType;  // component or instrument (other types are kept but drive nothing)
    std::string moduleId;    // component: the layer (empty for the master chain); instrument: the layer
    int component = -1;      // component: its index in that chain
    std::string target;      // parameter name
    std::vector<AutomationPointSpec> points;
};

// The most a track or the master fader gains: +12 dB (owner, 2026-11-10: faders like REAPER's), 10^(12/20).
constexpr double kMaxMixGain = 3.9810717055349722;

// A send: a copy of a layer's signal into a bus folder's input or a track's (summed after its instrument, before
// its inserts), beside its normal route to its output. Pre-fader sends tap after the layer's effects, before volume
// and pan; post-fader sends after them. A muted or soloed-out layer sends nothing either way. A "return" is just a
// bus (or a track) fed by sends. Only a feedback send may close a routing loop: it hears its source one chunk
// (kBlock frames) late, through a soft clip and DC block unless `limiter` is off.
struct SendSpec {
    std::string to;      // an enabled bus folder's or a track's layer id
    double level = 1.0;  // linear gain, 0..kMaxMixGain
    bool pre = false;
    bool mute = false;
    bool feedback = false;  // "feedback": the source's output from kBlock frames before (may close a loop)
    bool limiter = true;    // "limiter": a feedback send's soft clip and DC block on the return
};
constexpr int kMaxSends = 8;  // sends per layer

// A layer's "output" straight to the master (layer ids never start with '@').
inline constexpr const char* kMasterOutput = "@master";

// A MIDI-out layer (API 47, midi_out.h): its notes go to external hardware or an app as MIDI 1.0 on `port` (0..15)
// and `channel` (1..16), with an optional `program` (0..127, -1 none) sent at each Play, and `bendRange` the
// receiver's pitch-bend range in semitones (1..48) a note's own pitch is sent over.
struct MidiOutSpec {
    int port = 0;
    int channel = 1;
    int program = -1;
    double bendRange = 2.0;
    bool operator==(const MidiOutSpec& o) const noexcept {
        return port == o.port && channel == o.channel && program == o.program && bendRange == o.bendRange;
    }
    bool operator!=(const MidiOutSpec& o) const noexcept { return !(*this == o); }
};

struct LayerSpec {
    std::string id, name;
    int lengthSteps = 0;             // 16th notes per loop; 0 loops with the project (a pattern sets its own)
    std::string pattern;             // the pattern module a layer without clips loops
    std::vector<ClipSpec> clips;      // arrangement instances, compiled before playback
    std::string parentId;            // the folder it shows in (and, without `outputId`, the bus it plays into)
    // "output": the enabled bus folder its audio goes to; kMasterOutput: the master, even inside a bus folder; "":
    // parentId's bus, or the master.
    std::string outputId;
    bool folder = false, busEnabled = true;
    std::vector<AutomationLaneSpec> automation;
    std::vector<ComponentSpec> components;  // native stereo effects after the instrument, before volume and pan
    std::vector<SendSpec> sends;            // at most kMaxSends; each to a bus folder or a track
    // The native instrument (one event input, one stereo output) that plays the layer's notes; `components`
    // follow it. A track without one plays nothing and takes no slot.
    bool hasInstrument = false;
    ComponentSpec instrument;
    // "midiOut" (API 47): instead of an instrument, the layer's notes go out as MIDI (v1: no instrument, components,
    // noteComponents, midiComponents or sends with it). It keeps a slot, as a track does.
    bool hasMidiOut = false;
    MidiOutSpec midiOut;
    // Per-note FX (#127, note_fx_host.h): effects run once per note between the instrument's voices and its shared
    // stage, in up to `noteVoices` slots (1..16), before `components`. The instrument must expose a voice bus.
    std::vector<ComponentSpec> noteComponents;
    int noteVoices = 8;
    // MIDI effects (1.1.0, midi_fx.h): event processors run on the layer's notes, in order, before its instrument hears
    // them (at most 16). Automation lanes on them: "target_type":"midiComponent" with "component" (stored as the
    // instrument's lanes on entry component + 1).
    std::vector<ComponentSpec> midiComponents;
    double volume = 0.8, pan = 0.0;
    bool mute = false, solo = false;
    SwingSetting swing;  // "swing": the track's own ("off": straight, as a hi-hat) or absent: the song's
};

// A VCA group (REAPER-style; vca.h, docs/engine.md "VCA groups"): one fader that scales its members' levels, and a
// mute and solo that act on them, without summing their audio (no shared bus). Project "vca_groups".
struct VcaGroupSpec {
    std::string id, name;
    double volume = 1.0;  // linear gain, 0..kMaxMixGain
    bool mute = false, solo = false;
    std::vector<std::string> members;             // layer ids (tracks or folder buses), each once
    std::vector<AutomationPointSpec> volumeLane;  // sorted; empty: the fader
};
constexpr int kMaxVcaGroups = 32;    // groups per project (a slot's groups are a 32-bit mask)
constexpr int kMaxVcaMembers = 256;  // members per group

// Project modulation (#161; docs/engine.md, Modulation). A modulator is a component with modulation outputs (one
// float per frame, 0..1) and at most one event input (notes) and one audio input: an LFO, an envelope, a follower, a
// step sequencer, random, macros, MIDI to CV, or a user's C++ modulator. It hears the notes or audio of `input`.
struct ModulatorSpec {
    std::string id;     // project-unique; links name it
    std::string name;
    std::string layer;  // where the app shows it (a track, a bus; "" the project)
    std::string input;  // the layer whose notes or audio it hears ("" none)
    bool hearsNotes = true, hearsAudio = false;  // "hears": "notes" (default), "audio" or "both"
    bool inputPost = false;  // audio after the layer's volume and pan (default: after its effects, before the fader)
    ComponentSpec component;
};
// What a link moves: a parameter of a layer's component ("component": `layer` "" is the master chain, `index` the
// component), of its instrument ("instrument"), of another modulator ("modulator": `layer` is its id), or a layer's
// "volume", "pan" or "send" level (`index` the send).
struct ModTargetSpec {
    std::string type, layer, param;
    int index = -1;
};
// One link: the same route record as a device's `modN_*` slots (mod_route.h), at project level.
struct ModLinkSpec {
    uint32_t id = 0;     // stable identity (the app's); links into one target add up in id order
    std::string source;  // a modulator id
    uint32_t output = 0;  // which of its modulation outputs
    ModTargetSpec target;
    double amount = 0.0;  // -1..1 of the target's normalized travel
    bool bipolar = false;
    double curve = 0.0;   // -1..1, 0 straight (modCurve)
};

// A song position is a 32-bit step count, so a song holds whole bars up to 2^31 - 1 steps (F7.2: no other
// length limit). beatsPerBar is 1..16, so a bar is 4..64 steps.
constexpr int maxLoopBars(int beatsPerBar) noexcept { return 2147483647 / (beatsPerBar * 4); }
constexpr int maxArrangementSteps(int beatsPerBar) noexcept { return maxLoopBars(beatsPerBar) * beatsPerBar * 4; }

struct ProjectSpec {
    std::string name;
    double bpm = 120.0;  // the tempo at beat 0 (tempoMap's first point)
    int beatsPerBar = 4;
    // The tempo map and time signatures (1.0.3, tempo_map.h): "tempo_map" and "time_signatures", checked. Without
    // them (empty), one point at `bpm` and one signature of beatsPerBar/4, so an older project plays as it did.
    std::vector<TempoPointSpec> tempoMap;
    std::vector<TimeSigSpec> timeSigs;
    int loopBars = 4;
    // A loop range inside the song (REAPER's loop points): while on, playback that reaches loopEndSteps goes back to
    // loopStartSteps, and the song end goes back there too. Off (the default), the whole song loops.
    bool loopRange = false;
    int loopStartSteps = 0, loopEndSteps = 0;
    uint32_t seed = 0;
    double master = 0.7;
    SwingSetting swing;  // "swing": the song's, which every pattern clip plays with unless a part has its own
    std::vector<DependencyRef> dependencies;
    std::vector<ModuleSpec> modules;
    std::vector<ComponentSpec> masterComponents;  // explicitly loaded native stereo effects, in master-chain order
    std::vector<LayerSpec> layers;
    std::vector<ProjectAutomationLaneSpec> automation;
    std::vector<ModulatorSpec> modulators;  // #161: project modulation (modulation_links.h)
    std::vector<ModLinkSpec> modulation;
    std::vector<VcaGroupSpec> vcaGroups;  // VCA groups (vca.h); absent: none
    // The Builder's preview, if any: a C++ instrument (with its values) and native effects, as a track plays them
    // ("audition": {"instrument": ..., "components": [...]}).
    bool hasAuditionInstrument = false;
    ComponentSpec auditionInstrument;
    std::vector<ComponentSpec> auditionComponents;
    int auditionSteps = 0;
    std::string auditionPattern;
    bool auditionOnly = false;  // only the preview sounds; needs an instrument

    int loopSteps() const { return loopBars * beatsPerBar * 4; }
    const ModuleSpec* module(const std::string& id) const;
};

// Parses the project JSON format (docs/architecture.md, "Project file").
// The bus folder a layer's audio goes to: its "output" if it names one, else its nearest ancestor folder with a bus
// ("" for the master).
std::string routeTarget(const ProjectSpec& p, const LayerSpec& layer);
// Outputs name enabled bus folders, sends go to bus folders or tracks, keys come from playing layers, and nothing
// hears itself through any mix of outputs, folder buses, sends and keys except through a feedback send: false and a
// message naming the problem or the loop otherwise. parseProject calls it.
bool validateRouting(const ProjectSpec& p, std::string& error);
bool parseProject(std::string_view json, ProjectSpec& out, std::string& error);

struct Json;
// A "tempo_map" array ([{"beat", "bpm", "ramp"}]) or "time_signatures" array ([{"bar", "beat", "num", "den"}]) from
// untrusted JSON, checked (checkTempoPoints, checkTimeSigs). False with an error naming the problem.
bool readTempoMap(const Json& array, std::vector<TempoPointSpec>& out, std::string& error);
bool readTimeSigs(const Json& array, std::vector<TimeSigSpec>& out, std::string& error);
// The project's tempo map and signatures at a sample rate (allocates: control thread); empty lists: `bpm` and
// beatsPerBar/4.
std::vector<TempoPointSpec> tempoPointsOf(const ProjectSpec& p);
std::vector<TimeSigSpec> timeSigsOf(const ProjectSpec& p);
SongTime songTimeOf(const ProjectSpec& p, double sampleRate);

}  // namespace caw

// Host-side VST3 adapter tests (src/hosting/): loads C.A.W's own exported .vst3 bundles and a raw fixture module, and checks them against the same components run natively.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#endif

#if CAW_HOSTING_COUNT_ALLOCATIONS
#include "alloc_counter.h"
#endif
#include "fp_environment.h"
#include "module_registry.h"
#include "scan/plugin_scan.h"
#include "test.h"
#include "vst3_plugin.h"
#include "vst3_processor.h"

using namespace caw;
using namespace caw::hosting;

namespace {

constexpr const char* kDrive = "org.caw.tests.clap.drive";
constexpr double kRate = 48000.0;
constexpr double kTwoPi = 6.283185307179586;
constexpr uint32_t kLatencyChanged = 1u << 3;  // Vst::kLatencyChanged
constexpr int kIoChanged = 1 << 1;             // Vst::kIoChanged
constexpr int kReloadComponent = 1 << 0;       // Vst::kReloadComponent

// The fixture module's parameters (tests/vst3_hosting_fixture.cpp).
constexpr uint32_t kGain = 100, kMod = 101, kBend = 102, kPressure = 103, kMeter = 104;

struct Stereo {
    std::vector<float> l, r;
    explicit Stereo(uint32_t n) : l(n, 0.0f), r(n, 0.0f) {}
    const float* in[2];
    float* out[2];
    const float* const* ins() { in[0] = l.data(); in[1] = r.data(); return in; }
    float* const* outs() { out[0] = l.data(); out[1] = r.data(); return out; }
};

Stereo sine(uint32_t frames, uint32_t offset) {
    Stereo s(frames);
    for (uint32_t i = 0; i < frames; ++i) {
        const double t = double(offset + i) / kRate;
        s.l[i] = static_cast<float>(0.8 * std::sin(kTwoPi * 440.0 * t));
        s.r[i] = static_cast<float>(0.6 * std::cos(kTwoPi * 330.0 * t));
    }
    return s;
}

// The binary a bundle holds for this platform, as the loader will find it.
std::string binaryOf(const char* bundle) {
    const scan::ResolvedBinary r = scan::resolvePluginBinary(bundle, scan::Kind::Vst3);
    CHECK(r.ok);
    return r.binary;
}

std::shared_ptr<Vst3Module> openBundle(const char* bundle) {
    Vst3Result r;
    auto module = Vst3Module::open(binaryOf(bundle), r);
    CHECK(r.ok && module);
    return module;
}

std::unique_ptr<Vst3Plugin> make(const std::shared_ptr<Vst3Module>& module, const char* name) {
    const Vst3ClassInfo* c = module ? module->findByName(name) : nullptr;
    CHECK(c != nullptr);
    if (!c) return nullptr;
    Vst3Result r;
    auto p = Vst3Plugin::create(module, c->cid, r);
    CHECK(r.ok && p);
    return p;
}

uint32_t paramId(const Vst3Plugin& p, const char* title) {
    for (const Vst3ParamInfo& q : p.parameters())
        if (q.title == title) return q.id;
    CHECK(false);
    return 0;
}

// The fixture's test controls (caw_vst3_fixture_control), through the test's own handle on the same library.
struct FixtureControls {
    void* handle = nullptr;
    int (*control)(int, int) = nullptr;
    explicit FixtureControls(const std::string& binary) {
#if defined(_WIN32)
        HMODULE m = LoadLibraryA(binary.c_str());
        handle = m;
        if (m) control = reinterpret_cast<int (*)(int, int)>(GetProcAddress(m, "caw_vst3_fixture_control"));
#else
        handle = dlopen(binary.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (handle) control = reinterpret_cast<int (*)(int, int)>(dlsym(handle, "caw_vst3_fixture_control"));
#endif
        CHECK(control != nullptr);
    }
    ~FixtureControls() {
#if defined(_WIN32)
        if (handle) FreeLibrary(static_cast<HMODULE>(handle));
#else
        if (handle) dlclose(handle);
#endif
    }
    int operator()(int what, int value = 0) const { return control ? control(what, value) : -1; }
};

// A MIDI 2.0 channel voice message (UMP type 4), as the engine sends them.
Event ump(uint32_t frame, uint32_t status, uint32_t index, uint32_t value, uint32_t noteId = 0) {
    Event e;
    e.frame = frame;
    e.kind = EventKind::Note;
    e.noteId = noteId;
    e.data[0] = (0x4u << 28) | (status << 20) | (index << 8);
    e.data[1] = value;
    return e;
}
Event note(uint32_t frame, bool on, uint32_t key, double velocity, uint32_t noteId) {
    return ump(frame, on ? 0x9u : 0x8u, key, static_cast<uint32_t>(std::lround(velocity * 65535.0)) << 16, noteId);
}

bool runEffect(ModuleProcessor& p, Stereo& in, Stereo& out, uint32_t frames, const ParameterValue* values, uint32_t count) {
    AudioProcessBlock b;
    b.input = {in.ins(), 2, frames};
    b.output = {out.outs(), 2, frames};
    b.frames = frames;
    b.sampleRate = kRate;
    b.parameters = values;
    b.parameterCount = values ? count : 0;
    return p.process(b);
}

bool runNotes(ModuleProcessor& p, Stereo& out, uint32_t frames, const Event* events, uint32_t count,
              const ParameterValue* values = nullptr, uint32_t valueCount = 0) {
    EventInput notes{events, count};
    ChannelBufferView view{out.outs(), 2, frames};
    ProcessBlock b;
    b.frames = frames;
    b.sampleRate = kRate;
    b.audioOut = &view;
    b.audioOutCount = 1;
    b.eventIn = &notes;
    b.eventInCount = 1;
    b.parameters = values;
    b.parameterCount = valueCount;
    return p.processPorts(b);
}

// The fixture synth's component state: "FXS1", gain, mod, bend, pressure (doubles), the hello messages (int32).
struct FixtureState {
    double values[4] = {};
    int32_t messages = -1;
};
FixtureState fixtureState(Vst3Plugin& p) {
    std::vector<uint8_t> component, controller;
    FixtureState s;
    CHECK(p.saveState(component, controller).ok);
    CHECK_EQ(component.size(), size_t(4 + 32 + 4));
    if (component.size() != 40) return s;
    std::memcpy(s.values, component.data() + 4, 32);
    std::memcpy(&s.messages, component.data() + 36, 4);
    return s;
}

}  // namespace

TEST(vst3_host_loads_a_bundle_and_lists_its_audio_classes) {
    const std::string binary = binaryOf(CAW_VST3_BUNDLE);
    CHECK(binary.find("caw-test-bundle.vst3") != std::string::npos);
    auto module = openBundle(CAW_VST3_BUNDLE);
    if (!module) return;
    CHECK_EQ(module->classes().size(), size_t(3));
    CHECK(module->skipped().empty());
    CHECK_EQ(module->factoryVersion(), 2u);
    const Vst3ClassInfo* drive = module->findByName("Test drive");
    const Vst3ClassInfo* synth = module->findByName("Test synth");
    CHECK(drive && drive->category == "Audio Module Class" && drive->hasSubCategory("Fx"));
    CHECK(drive && drive->vendor == "C.A.W tests" && drive->idText().size() == 32);
    CHECK(synth && synth->hasSubCategory("Instrument") && !synth->hasSubCategory("Fx"));
    CHECK(drive && module->find(drive->cid) == drive);

    // The raw fixture: IPluginFactory3 (Unicode class info); the controller class is not listed.
    auto fixture = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!fixture) return;
    CHECK_EQ(fixture->factoryVersion(), 3u);
    CHECK_EQ(fixture->classes().size(), size_t(3));
    CHECK(fixture->findByName("Fixture synth") != nullptr && fixture->findByName("Fixture thrower") != nullptr);
    CHECK(fixture->findByName("Fixture controller") == nullptr);
    CHECK(fixture->findByName("Fixture thrower controller") == nullptr);
}

TEST(vst3_host_refuses_bad_paths_missing_entries_no_factory_and_wrong_classes_with_reasons) {
    Vst3Result r;
    CHECK(!Vst3Module::open("", r) && r.error == Vst3Error::InvalidArgument);
    CHECK(!Vst3Module::open("/no/such/dir/missing.vst3", r) && r.error == Vst3Error::LoadFailed);
    CHECK(r.message.find("missing.vst3") != std::string::npos);
    CHECK(!Vst3Module::open(CAW_VST3_BUNDLE, r) && r.error == Vst3Error::LoadFailed);  // the folder, not its binary
#if !defined(_WIN32)
    // A plain C.A.W component library loads but exports no ModuleEntry (required on Linux).
    CHECK(!Vst3Module::open(CAW_VST3_FIXTURE_COMPONENT, r) && r.error == Vst3Error::MissingEntry);
    CHECK(r.message.find("ModuleEntry") != std::string::npos);
#endif
    const std::string fixtureBinary = binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    {
        FixtureControls fixture(fixtureBinary);
        fixture(0, 1);  // the entry fails
        CHECK(!Vst3Module::open(fixtureBinary, r) && r.error == Vst3Error::EntryFailed);
        CHECK_EQ(fixture(4), 0);  // and its exit is not called
        fixture(0, 0);
        fixture(1, 1);  // GetPluginFactory returns null
        CHECK(!Vst3Module::open(fixtureBinary, r) && r.error == Vst3Error::MissingFactory);
        CHECK(r.message.find("GetPluginFactory") != std::string::npos);
        CHECK_EQ(fixture(4), 0);  // entered, then exited when the module closed
        fixture(1, 0);
    }

    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    Vst3ClassId wrong{};
    wrong[0] = 0x42;
    CHECK(!Vst3Plugin::create(module, wrong, r) && r.error == Vst3Error::UnknownClass);
    CHECK(r.message.find("42000000") != std::string::npos);
    const Vst3ClassInfo* refuser = module->findByName("Fixture refuser");
    CHECK(refuser && !Vst3Plugin::create(module, refuser->cid, r) && r.error == Vst3Error::InitializeFailed);
    CHECK(!Vst3Plugin::create(nullptr, wrong, r) && r.error == Vst3Error::InvalidArgument);
    std::thread other([&] {
        Vst3Result t;
        CHECK(!Vst3Plugin::create(module, module->classes()[0].cid, t) && t.error == Vst3Error::WrongState);
    });
    other.join();
}

TEST(vst3_host_enumerates_parameters_buses_and_latency) {
    auto module = openBundle(CAW_VST3_BUNDLE);
    if (!module) return;
    auto p = make(module, "Test drive");
    if (!p) return;
    CHECK(!p->separateController() && p->hasController() && !p->hasMidiMapping());
    CHECK_EQ(p->parameters().size(), size_t(3));
    CHECK_EQ(p->audioInputs().size(), size_t(1));
    CHECK(p->audioInputs().size() == 1 && p->audioInputs()[0].channels == 2);
    CHECK(p->audioOutputs().size() == 1 && p->audioOutputs()[0].channels == 2);
    CHECK(!p->acceptsNotes());
    CHECK_EQ(p->latency(), 0u);  // read at activate
    CHECK(p->activate(kRate, 256).ok);
    CHECK_EQ(p->latency(), 3u);
    CHECK(!p->activate(kRate, 256).ok);  // already active
    p->deactivate();
    CHECK_EQ(p->latency(), 0u);
    CHECK(!p->activate(0.0, 256).ok && !p->activate(kRate, 0).ok);

    auto fixture = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!fixture) return;
    auto f = make(fixture, "Fixture synth");
    if (!f) return;
    CHECK(f->separateController() && f->hasMidiMapping() && f->acceptsNotes());
    CHECK(f->audioInputs().empty());
    CHECK_EQ(f->parameters().size(), size_t(5));
    CHECK(f->parameter(kGain) && f->parameter(kGain)->title == "Gain" && f->parameter(kGain)->units == "%");
    double plain = 0.0;
    CHECK(f->plainValue(kGain, 0.25, plain) && plain == 25.0);
    CHECK(f->activate(kRate, 64).ok);
    CHECK_EQ(f->latency(), 7u);
    // A latency restart is recorded and re-read in idle().
    const std::string binary = binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    FixtureControls controls(binary);
    controls(5);
    CHECK(f->takeRequests().restartFlags & kLatencyChanged);
    CHECK(!f->idle());  // re-read, unchanged
    CHECK_EQ(f->latency(), 7u);
}

TEST(vst3_host_controller_and_component_connect_and_exchange_messages) {
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto p = make(module, "Fixture synth");
    if (!p) return;
    // The controller said hello on connect, through an IMessage the host made (with an int, a string and bytes).
    CHECK_EQ(fixtureState(*p).messages, 1);
}

TEST(vst3_host_effect_matches_the_component_run_natively_bit_exact) {
    constexpr uint32_t kFrames = 256;
    auto module = openBundle(CAW_VST3_BUNDLE);
    if (!module) return;
    auto plugin = make(module, "Test drive");
    if (!plugin) return;
    Vst3Processor hosted(std::move(plugin));
    CHECK(validateModuleDescriptor(hosted.descriptor()) == ModuleValidation::Ok);
    CHECK(hosted.descriptor().role == ModuleRole::Effect);
    CHECK_EQ(hosted.descriptor().parameterCount, 3u);
    CHECK(hosted.descriptor().id.substr(0, 5) == "vst3.");
    CHECK(!hosted.usesProcessPorts());
    CHECK(hosted.activate(kRate, kFrames));
    CHECK_EQ(hosted.descriptor().latencyFrames, 3u);

    ModuleRegistry registry;
    CHECK(registry.loadSharedLibrary(CAW_VST3_FIXTURE_COMPONENT, kDrive, NativeModuleTrust::Trusted).success);
    std::unique_ptr<ModuleProcessor> native = registry.create(kDrive);
    CHECK(native && native->activate(kRate, kFrames));
    if (!native) return;
    // The engine's values: the hosted plug-in's normalized defaults, the native component's plain defaults.
    ParameterValue normalized[3], plain[3] = {{nullptr, 2.0}, {nullptr, 0.0}, {nullptr, 1.0}};
    for (uint32_t k = 0; k < 3; ++k) normalized[k] = {nullptr, hosted.descriptor().parameters[k].defaultValue};
    uint32_t mismatches = 0, silent = 0;
    for (uint32_t block = 0; block < 4; ++block) {
        Stereo in = sine(kFrames, block * kFrames), out(kFrames), expected(kFrames);
        CHECK(runEffect(hosted, in, out, kFrames, normalized, 3));
        CHECK(runEffect(*native, in, expected, kFrames, plain, 3));
        for (uint32_t i = 0; i < kFrames; ++i) {
            mismatches += (out.l[i] != expected.l[i]) + (out.r[i] != expected.r[i]);
            silent += out.l[i] == 0.0f;
        }
    }
    CHECK_EQ(mismatches, 0u);
    CHECK(silent < 10);  // 3 frames of latency, then sound
}

TEST(vst3_host_minimal_example_passes_audio_through) {
    auto module = openBundle(CAW_VST3_MINIMAL_BUNDLE);
    if (!module) return;
    CHECK_EQ(module->classes().size(), size_t(1));
    if (module->classes().empty()) return;
    Vst3Result r;
    auto p = Vst3Plugin::create(module, module->classes()[0].cid, r);
    CHECK(r.ok && p);
    if (!p) return;
    CHECK(p->activate(kRate, 512).ok);
    Stereo in = sine(512, 0), out(512);
    CHECK(p->process(in.ins(), out.outs(), 512, nullptr, 0));
    uint32_t mismatches = 0;
    for (uint32_t i = 0; i < 512; ++i) mismatches += (out.l[i] != in.l[i]) + (out.r[i] != in.r[i]);
    CHECK_EQ(mismatches, 0u);
}

TEST(vst3_host_note_events_produce_sound) {
    constexpr uint32_t kFrames = 128;
    auto module = openBundle(CAW_VST3_BUNDLE);
    if (!module) return;
    auto plugin = make(module, "Test synth");
    if (!plugin) return;
    CHECK(plugin->acceptsNotes());
    Vst3Processor hosted(std::move(plugin));
    CHECK(validateModuleDescriptor(hosted.descriptor()) == ModuleValidation::Ok);
    CHECK(hosted.descriptor().role == ModuleRole::Instrument);
    CHECK(hosted.usesProcessPorts());
    CHECK(hosted.activate(kRate, kFrames));

    // The test synth: left = the sounding notes' velocities / 10, right = their keys / 1280.
    const Event events[2] = {note(10, true, 64, 1.0, 7), note(100, false, 64, 0.0, 7)};
    Stereo out(kFrames);
    CHECK(runNotes(hosted, out, kFrames, events, 2));
    CHECK_EQ(out.l[9], 0.0f);
    CHECK_NEAR(out.l[10], 0.1, 1e-6);
    CHECK_NEAR(out.r[50], 64.0 / 1280.0, 1e-6);
    CHECK_EQ(out.l[100], 0.0f);  // note off, by its note id
    CHECK_EQ(hosted.droppedNotes(), 0u);

    // The plug-in directly, with a VST3 note and a MIDI 1.0 note on.
    Vst3InputEvent on[2];
    on[0].type = Vst3InputEvent::Type::NoteOn;
    on[0].key = 60;
    on[0].velocity = 0.5;
    on[1].type = Vst3InputEvent::Type::Midi;
    on[1].frame = 64;
    on[1].midi[0] = 0x90;
    on[1].midi[1] = 62;
    on[1].midi[2] = 127;
    CHECK(hosted.plugin().process(nullptr, out.outs(), kFrames, on, 2));
    CHECK_EQ(hosted.plugin().deliveredEvents(), 2u);
    CHECK_NEAR(out.l[0], 0.05, 1e-6);
    CHECK_NEAR(out.l[kFrames - 1], 0.15, 1e-6);
    CHECK_NEAR(out.r[kFrames - 1], (60.0 + 62.0) / 1280.0, 1e-6);
    // The export sends its notes back out.
    CHECK(hosted.plugin().outputEventCount() >= 1u);
}

TEST(vst3_host_parameter_changes_take_effect) {
    constexpr uint32_t kFrames = 256;
    auto module = openBundle(CAW_VST3_BUNDLE);
    if (!module) return;
    auto p = make(module, "Test drive");
    if (!p) return;
    const uint32_t mix = paramId(*p, "mix");
    CHECK(p->activate(kRate, kFrames).ok);
    // mix 0 makes the output the input 3 frames late (the drive's latency): queued for the next block.
    CHECK(p->setParameter(mix, 0.0).ok);
    double v = 1.0;
    CHECK(p->parameterValue(mix, v) && v == 0.0);  // the controller is told too
    Stereo in = sine(kFrames, 0), out(kFrames);
    CHECK(p->process(in.ins(), out.outs(), kFrames, nullptr, 0));
    CHECK(p->process(in.ins(), out.outs(), kFrames, nullptr, 0));
    uint32_t dry = 0;
    for (uint32_t i = 3; i < kFrames; ++i) dry += out.l[i] == in.l[i - 3] && out.r[i] == in.r[i - 3];
    CHECK_EQ(dry, kFrames - 3);
    CHECK(!p->setParameter(12345, 0.5).ok);
    CHECK(p->setParameter(12345, 0.5).error == Vst3Error::UnknownParameter);
    CHECK(p->setParameter(mix, std::nan("")).error == Vst3Error::InvalidArgument);

    // A sample-accurate change (a ParamValue event): wet again from frame 100 on.
    Vst3InputEvent wet;
    wet.type = Vst3InputEvent::Type::ParamValue;
    wet.frame = 100;
    wet.paramId = mix;
    wet.value = 1.0;
    CHECK(p->process(in.ins(), out.outs(), kFrames, &wet, 1));
    CHECK_EQ(p->deliveredEvents(), 1u);
    CHECK(out.l[50] == in.l[47]);
    uint32_t wetFrames = 0;
    for (uint32_t i = 200; i < kFrames; ++i) wetFrames += out.l[i] != in.l[i - 3];
    CHECK(wetFrames > 40);

    // The engine's values through the processor: block rate, sent only when they change.
    auto q = make(module, "Test drive");
    if (!q) return;
    Vst3Processor hosted(std::move(q));
    CHECK(hosted.activate(kRate, kFrames));
    ParameterValue values[3];
    for (uint32_t k = 0; k < 3; ++k) values[k] = {nullptr, hosted.descriptor().parameters[k].defaultValue};
    values[2].value = 0.0;  // mix
    CHECK(runEffect(hosted, in, out, kFrames, values, 3));
    CHECK(runEffect(hosted, in, out, kFrames, values, 3));
    dry = 0;
    for (uint32_t i = 3; i < kFrames; ++i) dry += out.l[i] == in.l[i - 3];
    CHECK_EQ(dry, kFrames - 3);

    // An edit from the controller (IComponentHandler::performEdit) reaches the processor at the next block.
    auto fixture = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!fixture) return;
    auto f = make(fixture, "Fixture synth");
    if (!f) return;
    CHECK(f->activate(kRate, 64).ok);
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    CHECK_EQ(controls(3, 250), 0);  // kResultOk
    Stereo o(64);
    CHECK(f->process(nullptr, o.outs(), 64, nullptr, 0));
    CHECK_NEAR(o.r[0], 0.25, 1e-6);  // the fixture's right channel is mod
    Vst3HostRequests requests = f->takeRequests();
    CHECK_EQ(requests.edits, 1u);
    // From another thread (not the UI thread) it is refused.
    int other = 0;
    std::thread t([&] { other = controls(3, 500); });
    t.join();
    CHECK(other != 0);
    CHECK_EQ(f->takeRequests().refusedEdits, 1u);
    CHECK(f->process(nullptr, o.outs(), 64, nullptr, 0));
    CHECK_NEAR(o.r[0], 0.25, 1e-6);
}

TEST(vst3_host_takes_parameter_changes_while_another_thread_processes) {
    constexpr uint32_t kFrames = 64;
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto p = make(module, "Fixture synth");
    if (!p) return;
    CHECK(p->activate(kRate, kFrames).ok);
    std::atomic<bool> done{false};
    std::thread audio([&] {
        Stereo out(kFrames);
        while (!done.load()) p->process(nullptr, out.outs(), kFrames, nullptr, 0);
    });
    uint32_t refused = 0;
    std::thread producer([&] {
        for (int k = 0; k < 20000; ++k)
            if (!p->setParameter(kMod, (k % 100) / 100.0).ok) ++refused;
    });
    producer.join();
    while (!p->setParameter(kMod, 0.75).ok) std::this_thread::yield();
    done = true;
    audio.join();
    Stereo out(kFrames);
    CHECK(p->process(nullptr, out.outs(), kFrames, nullptr, 0));
    CHECK_NEAR(out.r[0], 0.75, 1e-6);
    CHECK(refused < 20000u);
}

TEST(vst3_host_maps_controllers_pitch_bend_and_pressure_through_midi_mapping) {
    constexpr uint32_t kFrames = 64;
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto plugin = make(module, "Fixture synth");
    if (!plugin) return;
    Vst3Processor hosted(std::move(plugin));
    CHECK(validateModuleDescriptor(hosted.descriptor()) == ModuleValidation::Ok);
    CHECK_EQ(hosted.descriptor().parameterCount, 4u);  // the read-only meter is left out
    CHECK(hosted.descriptor().role == ModuleRole::Instrument);
    CHECK(hosted.activate(kRate, kFrames));
    // MIDI 2.0: mod wheel (CC 1) = a quarter, pitch bend up, channel pressure; CC 7 has no assignment and program
    // change has no VST3 equivalent; poly pressure is an event.
    const Event events[6] = {ump(0, 0xB, 1, 0x40000000u),   ump(1, 0xE, 0, 0xC0000000u), ump(2, 0xD, 0, 0x80000000u),
                             ump(3, 0xB, 7, 0x7FFFFFFFu),   ump(4, 0xC, 0, 0x05000000u), ump(5, 0xA, 60, 0xFFFFFFFFu)};
    Stereo out(kFrames);
    CHECK(runNotes(hosted, out, kFrames, events, 6));
    CHECK_NEAR(out.r[0], 0x40000000u / 4294967295.0, 1e-6);  // mod reached the processor
    CHECK_EQ(hosted.droppedNotes(), 2u);                        // CC 7 and the program change
    const FixtureState s = fixtureState(hosted.plugin());
    CHECK_NEAR(s.values[1], 0x40000000u / 4294967295.0, 1e-9);
    CHECK_NEAR(s.values[2], 0xC0000000u / 4294967295.0, 1e-9);  // bend
    CHECK_NEAR(s.values[3], 1.0, 1e-6);                         // poly pressure came after channel pressure

    // MIDI 1.0 bytes: CC 1, pitch bend, channel pressure; a program change is dropped and counted.
    Vst3InputEvent midi[4];
    const uint8_t bytes[4][3] = {{0xB0, 1, 127}, {0xE0, 0x7F, 0x7F}, {0xD0, 64, 0}, {0xC0, 3, 0}};
    for (int k = 0; k < 4; ++k) {
        midi[k].type = Vst3InputEvent::Type::Midi;
        midi[k].frame = static_cast<uint32_t>(k);
        std::memcpy(midi[k].midi, bytes[k], 3);
    }
    const uint64_t before = hosted.plugin().droppedEvents();
    CHECK(hosted.plugin().process(nullptr, out.outs(), kFrames, midi, 4));
    CHECK_EQ(hosted.plugin().deliveredEvents(), 3u);
    CHECK_EQ(hosted.plugin().droppedEvents(), before + 1);
    CHECK_NEAR(out.r[0], 1.0, 1e-6);
    const FixtureState t = fixtureState(hosted.plugin());
    CHECK_NEAR(t.values[2], 1.0, 1e-9);
    CHECK_NEAR(t.values[3], 64.0 / 127.0, 1e-9);

    // The export has no IMidiMapping: its controllers are dropped and counted.
    auto exported = openBundle(CAW_VST3_BUNDLE);
    if (!exported) return;
    auto synth = make(exported, "Test synth");
    if (!synth) return;
    Vst3Processor plain(std::move(synth));
    CHECK(plain.activate(kRate, kFrames));
    CHECK(runNotes(plain, out, kFrames, events, 3));
    CHECK_EQ(plain.droppedNotes(), 3u);
}

TEST(vst3_host_output_events_are_kept) {
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto p = make(module, "Fixture synth");
    if (!p) return;
    CHECK(p->activate(kRate, 64).ok);
    Vst3InputEvent on;
    on.type = Vst3InputEvent::Type::NoteOn;
    on.frame = 5;
    on.key = 60;
    on.noteId = 9;
    on.velocity = 0.5;
    Stereo out(64);
    CHECK(p->process(nullptr, out.outs(), 64, &on, 1));
    CHECK_NEAR(out.l[0], 0.25, 1e-6);  // gain 0.5 * velocity 0.5
    CHECK_EQ(p->outputEventCount(), 1u);
    Vst3OutputEvent e;
    CHECK(p->outputEvent(0, e) && e.key == 72 && e.frame == 5 && e.noteId == 9 && e.type == 0);
    CHECK(!p->outputEvent(1, e));
    // A plug-in's offset outside the block is clamped into it.
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    controls(14, 1000);
    CHECK(p->process(nullptr, out.outs(), 64, &on, 1));
    CHECK(p->outputEvent(0, e) && e.frame == 63);
    controls(14, -100);
    CHECK(p->process(nullptr, out.outs(), 32, &on, 1));
    CHECK(p->outputEvent(0, e) && e.frame == 0);
    controls(14, 0);
}

TEST(vst3_host_state_round_trips_for_component_and_controller) {
    constexpr uint32_t kFrames = 64;
    auto module = openBundle(CAW_VST3_BUNDLE);
    if (!module) return;
    auto a = make(module, "Test drive"), b = make(module, "Test drive");
    if (!a || !b) return;
    const uint32_t mix = paramId(*a, "mix");
    CHECK(a->setParameter(mix, 0.3).ok);
    CHECK(a->activate(kRate, kFrames).ok);
    Stereo in = sine(kFrames, 0), out(kFrames);
    for (int k = 0; k < 5; ++k) CHECK(a->process(in.ins(), out.outs(), kFrames, nullptr, 0));
    std::vector<uint8_t> component, controller;
    CHECK(a->saveState(component, controller).ok);
    CHECK(!component.empty() && !controller.empty());  // the export answers both (one object)
    CHECK(b->loadState(component.data(), component.size(), controller.data(), controller.size()).ok);
    double v = 0.0;
    CHECK(b->parameterValue(mix, v) && std::fabs(v - 0.3) < 1e-12);
    std::vector<uint8_t> again, againController;
    CHECK(b->saveState(again, againController).ok);
    CHECK(again == component);
    CHECK(againController == controller);

    // The fixture: a component state and a separate controller state.
    auto fixture = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!fixture) return;
    auto f = make(fixture, "Fixture synth"), g = make(fixture, "Fixture synth");
    if (!f || !g) return;
    CHECK(f->setParameter(kGain, 0.8).ok);
    CHECK(f->activate(kRate, kFrames).ok);
    CHECK(f->process(nullptr, out.outs(), kFrames, nullptr, 0));
    std::vector<uint8_t> fc, fk;
    CHECK(f->saveState(fc, fk).ok);
    CHECK_EQ(fk.size(), size_t(12));  // "FXC1" and a double
    fk[4 + 7] ^= 0x01;                // the controller's own value changes
    CHECK(g->loadState(fc.data(), fc.size(), fk.data(), fk.size()).ok);
    CHECK(g->parameterValue(kGain, v) && std::fabs(v - 0.8) < 1e-12);  // the controller took the component's state
    std::vector<uint8_t> gc, gk;
    CHECK(g->saveState(gc, gk).ok);
    CHECK(gk == fk);
    CHECK_NEAR(fixtureState(*g).values[0], 0.8, 1e-12);

    // Through the processor (version 1, the two parts in one blob).
    auto c = make(module, "Test drive");
    if (!c) return;
    Vst3Processor hosted(std::move(c));
    std::vector<uint8_t> blob(4 + component.size() + controller.size());
    for (int k = 0; k < 4; ++k) blob[size_t(k)] = static_cast<uint8_t>(component.size() >> (8 * k));
    std::memcpy(blob.data() + 4, component.data(), component.size());
    std::memcpy(blob.data() + 4 + component.size(), controller.data(), controller.size());
    CHECK(hosted.loadState(blob.data(), static_cast<uint32_t>(blob.size()), 1));
    std::vector<uint8_t> bytes(blob.size());
    uint32_t written = 0;
    CHECK(hosted.saveState(bytes.data(), static_cast<uint32_t>(bytes.size()), written) && written == blob.size());
    CHECK(bytes == blob);
    CHECK(!hosted.saveState(bytes.data(), 4, written) && written == 0);  // too small a buffer
    CHECK(!hosted.loadState(blob.data(), static_cast<uint32_t>(blob.size()), 2));
    blob[3] = 0x7F;  // a component length past the end
    CHECK(!hosted.loadState(blob.data(), static_cast<uint32_t>(blob.size()), 1));

    // Damaged or oversized state is refused.
    std::vector<uint8_t> damaged(component.begin(), component.begin() + component.size() / 2);
    Vst3Result r = b->loadState(damaged.data(), damaged.size(), nullptr, 0);
    CHECK(!r.ok && r.error == Vst3Error::StateFailed);
    const uint8_t one = 0;
    r = b->loadState(&one, kMaxVst3StateBytes + 1, nullptr, 0);  // refused before a byte is read
    CHECK(!r.ok && r.error == Vst3Error::StateTooLarge);
    r = b->loadState(&one, kMaxVst3StateBytes, &one, 1);
    CHECK(!r.ok && r.error == Vst3Error::StateTooLarge);
    r = b->loadState(nullptr, 4, nullptr, 0);
    CHECK(!r.ok && r.error == Vst3Error::InvalidArgument);
    std::thread other([&] {
        std::vector<uint8_t> x, y;
        CHECK(b->saveState(x, y).error == Vst3Error::WrongState);
    });
    other.join();
}

TEST(vst3_host_restores_the_fp_control_register) {
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto p = make(module, "Fixture synth");
    if (!p) return;
    CHECK(p->activate(kRate, 64).ok);
    const uint64_t control = readFpControl() & ~kFpFlushToZeroBits;
    writeFpControl(control);
    Stereo out(64);
    CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
    const uint64_t afterProcess = readFpControl();
    p->reset();
    const uint64_t afterReset = readFpControl();
    writeFpControl(control);
    CHECK_EQ(afterProcess, control);  // the fixture turns flush-to-zero on in process
    CHECK_EQ(afterReset, control);
}

TEST(vst3_host_balances_reference_counts) {
    const int64_t before = vst3HostObjectsAlive();
    const std::string binary = binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    {
        FixtureControls controls(binary);
        {
            auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
            if (!module) return;
            CHECK_EQ(controls(2), 1);  // the factory
            {
                auto p = make(module, "Fixture synth");
                if (!p) return;
                CHECK_EQ(controls(2), 3);  // the factory, the component, the controller
                CHECK(p->activate(kRate, 64).ok);
                Stereo out(64);
                CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
                // One release too many on every list and on the handler: the host's own reference keeps them.
                controls(13);
                CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
                CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
                CHECK_EQ(controls(3, 250), 0);  // the handler still takes edits
                CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
                CHECK_NEAR(out.r[0], 0.25, 1e-6);
                std::vector<uint8_t> a, b;
                CHECK(p->saveState(a, b).ok);
                CHECK(p->loadState(a.data(), a.size(), b.data(), b.size()).ok);
                CHECK(vst3HostObjectsAlive() > before);
            }
            CHECK_EQ(controls(2), 1);  // the plug-in released every object of its own
            Vst3Result r;
            const Vst3ClassInfo* refuser = module->findByName("Fixture refuser");
            CHECK(refuser && !Vst3Plugin::create(module, refuser->cid, r));
            CHECK_EQ(controls(2), 1);
            CHECK_EQ(controls(4), 1);  // entered once
        }
        CHECK_EQ(controls(4), 0);  // exited at close
        CHECK_EQ(controls(2), 0);  // the factory went, releasing the host context it held
    }
    CHECK_EQ(vst3HostObjectsAlive(), before);

    // The export (a single object: component and controller) too.
    {
        auto module = openBundle(CAW_VST3_BUNDLE);
        if (!module) return;
        auto p = make(module, "Test synth");
        if (!p) return;
        Vst3Processor hosted(std::move(p));
        CHECK(hosted.activate(kRate, 64));
        Stereo out(64);
        const Event on = note(0, true, 60, 1.0, 1);
        CHECK(runNotes(hosted, out, 64, &on, 1));
    }
    CHECK_EQ(vst3HostObjectsAlive(), before);
}

TEST(vst3_host_fails_closed_when_the_plugin_throws) {
    const int64_t before = vst3HostObjectsAlive();
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    {
        auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
        if (!module) return;
        {
            auto p = make(module, "Fixture thrower");
            if (!p) return;
            CHECK(p->separateController());
            CHECK(p->activate(kRate, 64).ok);
            Stereo out(64);
            auto fill = [&] {
                std::fill(out.l.begin(), out.l.end(), 1.0f);
                std::fill(out.r.begin(), out.r.end(), 1.0f);
            };
            // The controller throws: refused, nothing escapes.
            double v = 0.0;
            controls(6, 4);
            CHECK(!p->parameterValue(kGain, v));
            controls(6, 8);
            CHECK(p->setParameter(kGain, 0.3).error == Vst3Error::WrongState);
            controls(6, 0);
            CHECK(p->parameterValue(kGain, v));
            // process throws: silence, and silence until activated again.
            controls(6, 1);
            fill();
            CHECK(!p->process(nullptr, out.outs(), 64, nullptr, 0));
            CHECK(p->faulted() && out.l[0] == 0.0f && out.r[63] == 0.0f);
            controls(6, 0);
            fill();
            CHECK(!p->process(nullptr, out.outs(), 64, nullptr, 0));
            CHECK_EQ(out.l[0], 0.0f);
            p->deactivate();
            CHECK(p->activate(kRate, 64).ok);
            CHECK(!p->faulted());
            CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
            // reset throws (setProcessing): faulted too.
            controls(6, 2);
            p->reset();
            CHECK(p->faulted());
            CHECK(!p->process(nullptr, out.outs(), 64, nullptr, 0));
            // Deactivating while setProcessing and setActive throw still deactivates; activating fails closed.
            controls(6, 2 | 32);
            p->deactivate();
            CHECK(!p->active());
            const Vst3Result r = p->activate(kRate, 64);
            CHECK(!r.ok && r.error == Vst3Error::ActivateFailed);
            controls(6, 0);
            CHECK(p->activate(kRate, 64).ok);
            CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
            // Destroyed while terminate, setProcessing and setActive throw: every step is still taken.
            controls(6, 2 | 16 | 32);
        }
        controls(6, 0);
        CHECK_EQ(controls(2), 1);  // only the factory is left
    }
    CHECK_EQ(vst3HostObjectsAlive(), before);
}

TEST(vst3_host_refuses_bus_buffers_past_the_cap) {
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    controls(7, 1);  // 16 output buses of 64 channels
    auto p = make(module, "Fixture synth");
    controls(7, 0);
    if (!p) return;
    CHECK_EQ(p->audioOutputs().size(), size_t(16));
    // 1024 channels of 2^20 frames would be 4 GiB.
    const Vst3Result r = p->activate(kRate, 1u << 20);
    CHECK(!r.ok && r.error == Vst3Error::UnsupportedBuses);
    CHECK(r.message.find("MiB") != std::string::npos);
    CHECK(!p->active());
    CHECK(p->activate(kRate, 64).ok);  // 256 KiB
}

TEST(vst3_host_keeps_messages_and_allocation_off_the_audio_thread) {
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto p = make(module, "Fixture synth");
    if (!p) return;
    CHECK(p->activate(kRate, 64).ok);
    const int pings = controls(9);
    // From an audio thread: making a message and setting an attribute are refused, and the plug-in's message is
    // dropped by the host's proxy (counted), never reaching the controller.
    controls(8);
    bool processed = false;
    std::thread audio([&] {
        Stereo out(64);
        processed = p->process(nullptr, out.outs(), 64, nullptr, 0);
    });
    audio.join();
    CHECK(processed);
    CHECK_EQ(p->droppedMessages(), 1u);
    CHECK_EQ(controls(9), pings);
    CHECK(controls(10) != 0);  // createInstance: not kResultOk
    CHECK(controls(11) != 0);  // setInt: not kResultOk
    // On the main thread the same calls pass.
    controls(8);
    Stereo out(64);
    CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
    CHECK_EQ(controls(9), pings + 1);
    CHECK_EQ(controls(10), 0);
    CHECK_EQ(controls(11), 0);
    CHECK_EQ(p->droppedMessages(), 1u);
}

TEST(vst3_host_acts_on_restarts_and_forwards_reported_values_in_idle) {
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto plugin = make(module, "Fixture synth");
    if (!plugin) return;
    Vst3Processor hosted(std::move(plugin));
    Vst3Plugin& p = hosted.plugin();
    CHECK(hosted.activate(kRate, 64));
    CHECK_EQ(hosted.descriptor().latencyFrames, 7u);

    // A latency change reaches the descriptor through the processor's idle().
    controls(12, 12);
    controls(5);
    CHECK(hosted.idle());
    CHECK_EQ(hosted.descriptor().latencyFrames, 12u);
    CHECK(!hosted.idle());
    controls(12, 7);

    // The plug-in's reported value (the meter, from poly pressure) reaches outputValue() and the controller at idle.
    Vst3InputEvent pressure;
    pressure.type = Vst3InputEvent::Type::PolyPressure;
    pressure.key = 60;
    pressure.velocity = 0.6;
    Stereo out(64);
    CHECK(p.process(nullptr, out.outs(), 64, &pressure, 1));
    double v = 0.0;
    hosted.idle();
    CHECK(p.outputValue(kMeter, v));
    CHECK_NEAR(v, 0.6, 1e-6);
    v = 0.0;
    CHECK(p.parameterValue(kMeter, v));
    CHECK_NEAR(v, 0.6, 1e-6);
    CHECK(!p.outputValue(kGain, v));  // never reported

    // Buses changed while active: the processor's idle() deactivates and activates it again, which reads them. A main
    // output of 64 channels is not one C.A.W runs: the instance is left out of the chain (every block refused),
    // with the reason, until the engine activates it again.
    controls(7, 1);
    controls(5, kIoChanged);
    CHECK(p.needsReactivate() == false);  // recorded only once the plug-in's idle work runs
    hosted.idle();
    CHECK(!p.needsReactivate() && !p.needsRecreate());
    CHECK_EQ(p.audioOutputs().size(), size_t(16));
    CHECK(!p.active());
    const std::string problem = hosted.takeRestartProblem();
    CHECK(problem.find("64 channels") != std::string::npos);
    CHECK(hosted.takeRestartProblem().empty());
    CHECK(!runNotes(hosted, out, 64, nullptr, 0));
    hosted.deactivate();
    // The engine's next activation reads the buses again and, still 64 channels, keeps it out (it succeeds: the
    // project plays it dry), with the reason.
    CHECK(hosted.activate(kRate, 64));
    CHECK(!p.needsReactivate());
    CHECK_EQ(p.audioOutputs().size(), size_t(16));
    CHECK(!p.active());
    CHECK(hosted.takeRestartProblem().find("64 channels") != std::string::npos);
    CHECK(!runNotes(hosted, out, 64, nullptr, 0));
    // While inactive: re-read at once. A reload asks for a new instance (its parameters), made at once: the old
    // one's reload is reported, the new one asks for nothing.
    hosted.deactivate();
    controls(7, 0);
    controls(5, kReloadComponent);
    CHECK(p.takeRequests().restartFlags & uint32_t(kReloadComponent));
    const Vst3Plugin* before = &p;
    hosted.idle();
    CHECK(&hosted.plugin() != before);
    CHECK(!hosted.plugin().needsReactivate() && !hosted.plugin().needsRecreate());
    CHECK(!hosted.plugin().active());  // the engine had it inactive
    CHECK_EQ(hosted.plugin().audioOutputs().size(), size_t(1));
    CHECK(hosted.takeRestartProblem().empty());
}

// A kReloadComponent restart while active: a new instance takes the old one's state and parameter values, is
// activated at the same rate and block size, and reports its own latency (for the owner to compensate).
TEST(vst3_host_reload_component_makes_a_new_instance_with_the_old_state) {
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto plugin = make(module, "Fixture synth");
    if (!plugin) return;
    Vst3Processor hosted(std::move(plugin));
    CHECK(hosted.activate(kRate, 64));
    CHECK_EQ(hosted.descriptor().latencyFrames, 7u);
    Stereo out(64);
    const ParameterValue values[4] = {{nullptr, 0.5}, {nullptr, 0.3}, {nullptr, 0.5}, {nullptr, 0.0}};  // mod 0.3
    CHECK(runNotes(hosted, out, 64, nullptr, 0, values, 4));
    CHECK_NEAR(out.r[0], 0.3, 1e-6);
    hosted.idle();  // the plug-in's reported values reach its controller
    // A value only the plug-in holds (no engine value sends it again): set from the main thread.
    CHECK(hosted.plugin().setParameter(kGain, 0.8).ok);
    CHECK(runNotes(hosted, out, 64, nullptr, 0, values, 4));
    const Vst3Plugin* before = &hosted.plugin();
    controls(12, 20);
    controls(5, kReloadComponent);
    CHECK(hosted.idle());  // the new instance's latency reached the descriptor
    controls(12, 7);
    CHECK(&hosted.plugin() != before);
    CHECK(hosted.plugin().active());
    CHECK_EQ(hosted.descriptor().latencyFrames, 20u);
    CHECK(hosted.takeRestartProblem().empty());
    double v = 0.0;
    CHECK(hosted.plugin().parameterValue(kMod, v));
    CHECK_NEAR(v, 0.3, 1e-6);
    CHECK(hosted.plugin().parameterValue(kGain, v));
    CHECK_NEAR(v, 0.8, 1e-6);
    // Every engine value is sent again in the new instance's first block, and it plays.
    CHECK(runNotes(hosted, out, 64, nullptr, 0, values, 4));
    CHECK_NEAR(out.r[0], 0.3, 1e-6);
}

// A plug-in that keeps asking for a restart is restarted at most RestartBudget's count in its window, then left out
// of the chain with the reason; the engine's next activate gives it another budget.
TEST(vst3_host_bounds_a_plugin_that_restarts_forever) {
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto plugin = make(module, "Fixture synth");
    if (!plugin) return;
    Vst3Processor hosted(std::move(plugin));
    CHECK(hosted.activate(kRate, 64));
    Stereo out(64);
    int restarts = 0;
    for (int k = 0; k < 20; ++k) {
        controls(5, kIoChanged);
        hosted.idle();
        if (hosted.plugin().active()) ++restarts;
    }
    CHECK_EQ(restarts, int(RestartBudget::kMaxRestarts));
    CHECK(hosted.takeRestartProblem().find("restarts in") != std::string::npos);
    CHECK(!runNotes(hosted, out, 64, nullptr, 0));
    hosted.deactivate();
    CHECK(hosted.activate(kRate, 64));
    CHECK(runNotes(hosted, out, 64, nullptr, 0));
}

TEST(vst3_host_resends_parameter_values_a_refused_block_did_not_take) {
    FixtureControls controls(binaryOf(CAW_VST3_HOSTING_FIXTURE_BUNDLE));
    auto module = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module) return;
    auto plugin = make(module, "Fixture synth");
    if (!plugin) return;
    Vst3Processor hosted(std::move(plugin));
    CHECK(hosted.activate(kRate, 64));
    const ParameterValue values[4] = {{nullptr, 0.5}, {nullptr, 0.3}, {nullptr, 0.5}, {nullptr, 0.0}};  // mod 0.3
    Stereo out(64);
    controls(15);  // the next process refuses before reading its changes
    CHECK(!runNotes(hosted, out, 64, nullptr, 0, values, 4));
    CHECK(runNotes(hosted, out, 64, nullptr, 0, values, 4));
    CHECK_NEAR(out.r[0], 0.3, 1e-6);  // sent again, so it arrived
}

#if CAW_HOSTING_COUNT_ALLOCATIONS

TEST(vst3_host_process_never_allocates) {
    constexpr uint32_t kFrames = 256;
    auto module = openBundle(CAW_VST3_BUNDLE);
    auto fixture = openBundle(CAW_VST3_HOSTING_FIXTURE_BUNDLE);
    if (!module || !fixture) return;
    auto d = make(module, "Test drive"), s = make(module, "Test synth"), f = make(fixture, "Fixture synth");
    if (!d || !s || !f) return;
    Vst3Processor drive(std::move(d)), synth(std::move(s)), mapped(std::move(f));
    CHECK(drive.activate(kRate, kFrames) && synth.activate(kRate, kFrames) && mapped.activate(kRate, kFrames));
    Stereo in = sine(kFrames, 0), out(kFrames);
    const Event events[5] = {note(0, true, 60, 0.9, 1), note(5, true, 62, 0.5, 2), note(200, false, 60, 0.0, 1),
                             ump(10, 0xB, 1, 0x12345678u), ump(20, 0xE, 0, 0x90000000u)};
    const ParameterValue moving[2][3] = {{{nullptr, 0.4}, {nullptr, 1.0}, {nullptr, 0.5}},
                                         {{nullptr, 0.3}, {nullptr, 0.0}, {nullptr, 0.7}}};
    Vst3InputEvent change;
    change.type = Vst3InputEvent::Type::ParamValue;
    change.frame = 17;
    change.paramId = drive.descriptor().parameters[0].id.empty() ? 0u : static_cast<uint32_t>(std::stoul(std::string(drive.descriptor().parameters[0].id)));
    change.value = 0.6;
    Transport transport;
    transport.playing = true;
    cawtest::AllocationScope scope;
    for (int k = 0; k < 4; ++k) {
        runEffect(drive, in, out, kFrames, moving[k % 2], 3);
        drive.plugin().setParameter(change.paramId, 0.1 * k);
        drive.plugin().process(in.ins(), out.outs(), kFrames, &change, 1, nullptr);
        runNotes(synth, out, kFrames, events, 5);
        runNotes(mapped, out, kFrames, events, 5);
    }
    drive.reset();
    mapped.reset();
    CHECK_EQ(scope.count(), 0u);
}

#endif

TEST(vst3_host_deactivates_reactivates_and_destroys_cleanly) {
    auto module = openBundle(CAW_VST3_BUNDLE);
    if (!module) return;
    auto p = make(module, "Test drive");
    if (!p) return;
    Stereo in = sine(64, 0), out(64);
    CHECK(!p->process(in.ins(), out.outs(), 64, nullptr, 0));  // inactive: silence
    CHECK_EQ(out.l[0], 0.0f);
    CHECK(p->activate(kRate, 64).ok);
    Stereo wide = sine(128, 0), wideOut(128);
    CHECK(!p->process(wide.ins(), wideOut.outs(), 65, nullptr, 0));  // more frames than activated: refused
    CHECK(p->process(in.ins(), out.outs(), 64, nullptr, 0));
    p->deactivate();
    p->deactivate();  // twice is fine
    CHECK(p->activate(kRate, 32).ok);
    CHECK(p->process(in.ins(), out.outs(), 32, nullptr, 0));
    p.reset();  // destroyed while active: stops, deactivates, terminates
    CHECK(module.use_count() == 1);
}

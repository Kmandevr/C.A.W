// Host-side CLAP adapter tests (src/hosting/): loads C.A.W's own exported .clap files and checks them against the same components run natively.
#include <clap/clap.h>

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#if CAW_HOSTING_COUNT_ALLOCATIONS
#include "alloc_counter.h"
#endif
#include "clap_plugin.h"
#include "clap_processor.h"
#include "fp_environment.h"
#include "module_registry.h"
#include "test.h"

using namespace caw;
using namespace caw::hosting;

namespace {

constexpr const char* kDrive = "org.caw.tests.clap.drive";
constexpr const char* kSynth = "org.caw.tests.clap.synth";
constexpr double kRate = 48000.0;
constexpr double kTwoPi = 6.283185307179586;

// The CLAP export's parameter ids (caw_clap_entry.cpp): FNV-1a of the component's parameter id.
uint32_t fnv(const char* s) {
    uint32_t h = 2166136261u;
    for (; *s; ++s) h = (h ^ static_cast<unsigned char>(*s)) * 16777619u;
    return h;
}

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

std::shared_ptr<ClapBundle> openFixture() {
    ClapResult r;
    auto bundle = ClapBundle::open(CAW_CLAP_FIXTURE, r);
    CHECK(r.ok && bundle);
    return bundle;
}

std::unique_ptr<ClapPlugin> make(const std::shared_ptr<ClapBundle>& bundle, const char* id) {
    ClapResult r;
    auto p = ClapPlugin::create(bundle, id, r);
    CHECK(r.ok && p);
    return p;
}

// A MIDI 2.0 note on or off (UMP type 4), as the engine sends them.
Event note(uint32_t frame, bool on, uint32_t key, double velocity, uint32_t noteId) {
    Event e;
    e.frame = frame;
    e.kind = EventKind::Note;
    e.noteId = noteId;
    e.data[0] = (0x4u << 28) | ((on ? 0x9u : 0x8u) << 20) | (key << 8);
    e.data[1] = static_cast<uint32_t>(std::lround(velocity * 65535.0)) << 16;
    return e;
}

// The drive's three parameters at their defaults, as the engine resolves them.
const ParameterValue kDriveDefaults[3] = {{nullptr, 2.0}, {nullptr, 0.0}, {nullptr, 1.0}};

bool runEffect(ModuleProcessor& p, Stereo& in, Stereo& out, uint32_t frames, const ParameterValue* values) {
    AudioProcessBlock b;
    b.input = {in.ins(), 2, frames};
    b.output = {out.outs(), 2, frames};
    b.frames = frames;
    b.sampleRate = kRate;
    b.parameters = values;
    b.parameterCount = values ? 3 : 0;
    return p.process(b);
}

}  // namespace

TEST(clap_host_opens_a_bundle_and_lists_its_plugins) {
    auto bundle = openFixture();
    if (!bundle) return;
    CHECK_EQ(bundle->plugins().size(), size_t(3));
    CHECK(bundle->skipped().empty());
    CHECK(bundle->find(kDrive) && bundle->find(kDrive)->name == "Test drive");
    CHECK(bundle->find(kDrive) && bundle->find(kDrive)->hasFeature("audio-effect"));
    CHECK(bundle->find(kSynth) && bundle->find(kSynth)->hasFeature("instrument"));
    CHECK(bundle->find("org.caw.tests.clap.transport") != nullptr);
}

TEST(clap_host_refuses_bad_paths_missing_entries_and_wrong_ids_with_reasons) {
    ClapResult r;
    CHECK(!ClapBundle::open("", r) && r.error == ClapError::InvalidArgument);
    CHECK(!ClapBundle::open("/no/such/dir/missing.clap", r) && r.error == ClapError::LoadFailed);
    CHECK(r.message.find("missing.clap") != std::string::npos);
    // A plain C.A.W component library loads but exports no clap_entry.
    CHECK(!ClapBundle::open(CAW_CLAP_FIXTURE_COMPONENT, r) && r.error == ClapError::MissingEntry);
    CHECK(!r.message.empty());
    auto bundle = openFixture();
    if (!bundle) return;
    CHECK(!ClapPlugin::create(bundle, "org.caw.nothing", r) && r.error == ClapError::UnknownId);
    CHECK(r.message.find("org.caw.nothing") != std::string::npos);
    CHECK(!ClapPlugin::create(bundle, "", r) && r.error == ClapError::InvalidArgument);
    CHECK(!ClapPlugin::create(nullptr, kDrive, r) && r.error == ClapError::InvalidArgument);
}

TEST(clap_host_enumerates_parameters_ports_and_latency) {
    auto bundle = openFixture();
    if (!bundle) return;
    auto p = make(bundle, kDrive);
    if (!p) return;
    const std::vector<ClapParamInfo>& params = p->parameters();
    CHECK_EQ(params.size(), size_t(3));
    if (params.size() != 3) return;
    CHECK_EQ(params[0].id, fnv("drive"));
    CHECK_EQ(params[0].name, std::string("Drive"));
    CHECK_EQ(params[0].minimum, 1.0);
    CHECK_EQ(params[0].maximum, 8.0);
    CHECK_EQ(params[0].defaultValue, 2.0);
    CHECK_EQ(params[2].name, std::string("mix"));
    double v = 0.0;
    CHECK(p->parameterValue(fnv("mix"), v) && v == 1.0);
    CHECK(!p->parameterValue(12345, v));
    CHECK_EQ(p->audioInputs().size(), size_t(1));
    CHECK_EQ(p->audioOutputs().size(), size_t(1));
    CHECK_EQ(p->audioOutputs()[0].channels, 2u);
    CHECK(!p->acceptsNotes());
    CHECK_EQ(p->latency(), 0u);  // read while active only
    CHECK(p->activate(kRate, 1, 256).ok);
    CHECK_EQ(p->latency(), 3u);
    CHECK(!p->activate(kRate, 1, 256).ok);  // already active
    p->deactivate();
    CHECK_EQ(p->latency(), 0u);
    CHECK(!p->activate(kRate, 0, 256).ok && !p->activate(-1.0, 1, 256).ok);
}

TEST(clap_host_effect_matches_the_component_run_natively_bit_exact) {
    constexpr uint32_t kFrames = 256;
    auto bundle = openFixture();
    if (!bundle) return;
    auto plugin = make(bundle, kDrive);
    if (!plugin) return;
    ClapProcessor hosted(std::move(plugin));
    CHECK(validateModuleDescriptor(hosted.descriptor()) == ModuleValidation::Ok);
    CHECK(hosted.descriptor().role == ModuleRole::Effect);
    CHECK_EQ(hosted.descriptor().parameterCount, 3u);
    CHECK(hosted.descriptor().parameters[0].id == std::to_string(fnv("drive")));
    CHECK(!hosted.usesProcessPorts());
    CHECK(hosted.activate(kRate, kFrames));
    CHECK_EQ(hosted.descriptor().latencyFrames, 3u);

    ModuleRegistry registry;
    CHECK(registry.loadSharedLibrary(CAW_CLAP_FIXTURE_COMPONENT, kDrive, NativeModuleTrust::Trusted).success);
    std::unique_ptr<ModuleProcessor> native = registry.create(kDrive);
    CHECK(native && native->activate(kRate, kFrames));
    if (!native) return;
    uint32_t mismatches = 0, silent = 0;
    for (uint32_t block = 0; block < 4; ++block) {
        Stereo in = sine(kFrames, block * kFrames), out(kFrames), expected(kFrames);
        CHECK(runEffect(hosted, in, out, kFrames, kDriveDefaults));
        CHECK(runEffect(*native, in, expected, kFrames, kDriveDefaults));
        for (uint32_t i = 0; i < kFrames; ++i) {
            mismatches += (out.l[i] != expected.l[i]) + (out.r[i] != expected.r[i]);
            silent += out.l[i] == 0.0f;
        }
    }
    CHECK_EQ(mismatches, 0u);
    CHECK(silent < 10);  // 3 frames of latency, then sound
}

TEST(clap_host_minimal_example_passes_audio_through) {
    ClapResult r;
    auto bundle = ClapBundle::open(CAW_CLAP_MINIMAL, r);
    CHECK(r.ok && bundle);
    if (!bundle) return;
    auto p = make(bundle, "org.caw.examples.minimal");
    if (!p) return;
    CHECK(p->activate(kRate, 64, 512).ok);
    Stereo in = sine(512, 0), out(512);
    CHECK(p->process(in.ins(), out.outs(), 512, nullptr, 0));
    uint32_t mismatches = 0;
    for (uint32_t i = 0; i < 512; ++i) mismatches += (out.l[i] != in.l[i]) + (out.r[i] != in.r[i]);
    CHECK_EQ(mismatches, 0u);
}

TEST(clap_host_note_events_produce_sound) {
    constexpr uint32_t kFrames = 128;
    auto bundle = openFixture();
    if (!bundle) return;
    auto plugin = make(bundle, kSynth);
    if (!plugin) return;
    CHECK(plugin->acceptsNotes());
    ClapProcessor hosted(std::move(plugin));
    CHECK(validateModuleDescriptor(hosted.descriptor()) == ModuleValidation::Ok);
    CHECK(hosted.descriptor().role == ModuleRole::Instrument);
    CHECK(hosted.usesProcessPorts());
    CHECK(hosted.activate(kRate, kFrames));

    // The fixture synth: left = the sounding notes' velocities / 10, right = their keys / 1280.
    const Event events[2] = {note(10, true, 64, 1.0, 7), note(100, false, 64, 0.0, 7)};
    EventInput notes{events, 2};
    Stereo out(kFrames);
    ChannelBufferView view{out.outs(), 2, kFrames};
    ProcessBlock b;
    b.frames = kFrames;
    b.sampleRate = kRate;
    b.audioOut = &view;
    b.audioOutCount = 1;
    b.eventIn = &notes;
    b.eventInCount = 1;
    CHECK(hosted.processPorts(b));
    CHECK_EQ(out.l[9], 0.0f);
    CHECK_NEAR(out.l[10], 0.1, 1e-6);
    CHECK_NEAR(out.r[50], 64.0 / 1280.0, 1e-6);
    CHECK_EQ(out.l[100], 0.0f);  // note off, by its note id

    // The plug-in directly, with CLAP note tuples.
    ClapInputEvent on;
    on.type = ClapInputEvent::Type::NoteOn;
    on.frame = 0;
    on.channel = 0;
    on.key = 60;
    on.velocity = 0.5;
    b.eventInCount = 0;
    CHECK(hosted.plugin().process(nullptr, out.outs(), kFrames, &on, 1));
    CHECK_NEAR(out.l[0], 0.05, 1e-6);
    CHECK_NEAR(out.r[kFrames - 1], 60.0 / 1280.0, 1e-6);
}

TEST(clap_host_parameter_changes_through_events_change_the_output) {
    constexpr uint32_t kFrames = 256;
    auto bundle = openFixture();
    if (!bundle) return;
    auto a = make(bundle, kDrive), b = make(bundle, kDrive);
    if (!a || !b) return;
    // Inactive: flushed at once (main thread).
    CHECK(b->setParameter(fnv("mix"), 0.25).ok);
    double v = 0.0;
    CHECK(b->parameterValue(fnv("mix"), v) && v == 0.25);
    CHECK(b->setParameter(fnv("mix"), 1.0).ok);
    CHECK(!b->setParameter(424242, 1.0).ok && b->setParameter(424242, 1.0).error == ClapError::UnknownParameter);
    CHECK(a->activate(kRate, 1, kFrames).ok && b->activate(kRate, 1, kFrames).ok);
    // Active: queued, applied at frame 0 of the next block (clamped: 9 is past the range).
    CHECK(b->setParameter(fnv("drive"), 9.0).ok);
    Stereo in = sine(kFrames, 0), outA(kFrames), outB(kFrames);
    CHECK(a->process(in.ins(), outA.outs(), kFrames, nullptr, 0));
    CHECK(b->process(in.ins(), outB.outs(), kFrames, nullptr, 0));
    uint32_t differ = 0;
    for (uint32_t i = 0; i < kFrames; ++i) differ += outA.l[i] != outB.l[i];
    CHECK(differ > kFrames / 2);
    b->deactivate();
    CHECK(b->parameterValue(fnv("drive"), v) && v == 8.0);

    // A sample-accurate change in the event list: the output differs only from there (plus the 3 frames' latency).
    auto c = make(bundle, kDrive), d = make(bundle, kDrive);
    if (!c || !d) return;
    CHECK(c->activate(kRate, 1, kFrames).ok && d->activate(kRate, 1, kFrames).ok);
    ClapInputEvent change;
    change.type = ClapInputEvent::Type::ParamValue;
    change.frame = 100;
    change.paramId = fnv("mix");
    change.value = 0.0;
    Stereo outC(kFrames), outD(kFrames);
    CHECK(c->process(in.ins(), outC.outs(), kFrames, nullptr, 0));
    CHECK(d->process(in.ins(), outD.outs(), kFrames, &change, 1));
    uint32_t before = 0, after = 0;
    for (uint32_t i = 0; i < kFrames; ++i) (i < 103 ? before : after) += outC.l[i] != outD.l[i];
    CHECK_EQ(before, 0u);
    CHECK(after > 100);

    // Through the component: an engine parameter value reaches the plug-in.
    auto e = make(bundle, kDrive);
    if (!e) return;
    ClapProcessor hosted(std::move(e));
    CHECK(hosted.activate(kRate, kFrames));
    const ParameterValue loud[3] = {{nullptr, 8.0}, {nullptr, 1.0}, {nullptr, 1.0}};
    Stereo outE(kFrames);
    CHECK(runEffect(hosted, in, outE, kFrames, loud));
    differ = 0;
    for (uint32_t i = 0; i < kFrames; ++i) differ += outA.l[i] != outE.l[i];
    CHECK(differ > kFrames / 2);
}

TEST(clap_host_state_round_trips) {
    constexpr uint32_t kFrames = 64;
    auto bundle = openFixture();
    if (!bundle) return;
    auto a = make(bundle, kDrive), b = make(bundle, kDrive);
    if (!a || !b) return;
    CHECK(a->setParameter(fnv("mix"), 0.3).ok);
    CHECK(a->activate(kRate, 1, kFrames).ok);
    Stereo in = sine(kFrames, 0), out(kFrames);
    for (int k = 0; k < 5; ++k) CHECK(a->process(in.ins(), out.outs(), kFrames, nullptr, 0));
    std::vector<uint8_t> saved;
    CHECK(a->saveState(saved).ok);
    CHECK(!saved.empty());
    CHECK(b->loadState(saved.data(), saved.size()).ok);
    double v = 0.0;
    CHECK(b->parameterValue(fnv("mix"), v) && std::fabs(v - 0.3) < 1e-12);
    std::vector<uint8_t> again;
    CHECK(b->saveState(again).ok);
    CHECK(again == saved);  // the drive's state is its block count (5) and the values
    // The export asks for a value rescan after a load (host params extension).
    CHECK(b->takeRequests().paramsRescan & CLAP_PARAM_RESCAN_VALUES);

    // Through the component's saveState/loadState.
    auto c = make(bundle, kDrive);
    if (!c) return;
    ClapProcessor hosted(std::move(c));
    CHECK(hosted.loadState(saved.data(), static_cast<uint32_t>(saved.size()), 1));
    std::vector<uint8_t> bytes(saved.size());
    uint32_t written = 0;
    CHECK(hosted.saveState(bytes.data(), static_cast<uint32_t>(bytes.size()), written) && written == saved.size());
    CHECK(bytes == saved);
    CHECK(!hosted.saveState(bytes.data(), 4, written) && written == 0);  // too small a buffer
    CHECK(!hosted.loadState(saved.data(), static_cast<uint32_t>(saved.size()), 2));  // another version

    // Damaged or oversized state is refused.
    std::vector<uint8_t> damaged(saved.begin(), saved.begin() + saved.size() / 2);
    ClapResult r = b->loadState(damaged.data(), damaged.size());
    CHECK(!r.ok && r.error == ClapError::StateFailed);
    const uint8_t one = 0;
    r = b->loadState(&one, kMaxClapStateBytes + 1);  // refused before a byte is read
    CHECK(!r.ok && r.error == ClapError::StateTooLarge);
    r = b->loadState(nullptr, 4);
    CHECK(!r.ok && r.error == ClapError::InvalidArgument);
}

TEST(clap_host_answers_thread_checks_from_recorded_threads) {
    auto bundle = openFixture();
    if (!bundle) return;
    auto p = make(bundle, kDrive);
    if (!p) return;
    CHECK(p->isMainThread());
    CHECK(!p->isAudioThread());
    CHECK(p->activate(kRate, 1, 64).ok);
    std::atomic<bool> mainThere{true}, audioThere{false}, processed{false};
    std::thread audio([&] {
        Stereo in = sine(64, 0), out(64);
        processed = p->process(in.ins(), out.outs(), 64, nullptr, 0);
        mainThere = p->isMainThread();
        audioThere = p->isAudioThread();
    });
    audio.join();
    CHECK(processed.load());
    CHECK(!mainThere.load());
    CHECK(audioThere.load());
    CHECK(!p->isAudioThread());
    // Main-thread calls from elsewhere are refused.
    std::thread other([&] {
        std::vector<uint8_t> bytes;
        CHECK(p->saveState(bytes).error == ClapError::WrongState);
    });
    other.join();
    p->deactivate();  // stop_processing then deactivate, here (this thread is the audio thread for that call only)
    CHECK(!p->isAudioThread());  // afterwards no thread is

    // Another thread takes over as the main thread (with the bundle), then hands it back.
    std::atomic<bool> savedThere{false}, mainHere{true};
    std::thread owner([&] {
        p->bindMainThread();
        std::vector<uint8_t> bytes;
        savedThere = p->saveState(bytes).ok;
        p->bindMainThread();  // no-op here; the hand-back is below
    });
    owner.join();
    CHECK(savedThere.load());
    std::vector<uint8_t> bytes;
    CHECK(p->saveState(bytes).error == ClapError::WrongState);  // not this thread's any more
    p->bindMainThread();
    CHECK(p->saveState(bytes).ok);
    CHECK(bundle->onMainThread());
    // A plug-in is created only on its bundle's main thread.
    std::thread stranger([&] {
        ClapResult r;
        mainHere = ClapPlugin::create(bundle, kDrive, r) != nullptr || r.error != ClapError::WrongState;
    });
    stranger.join();
    CHECK(!mainHere.load());
}

TEST(clap_host_takes_parameter_changes_while_another_thread_processes) {
    constexpr uint32_t kFrames = 64;
    auto bundle = openFixture();
    if (!bundle) return;
    auto p = make(bundle, kDrive);
    if (!p) return;
    CHECK(p->activate(kRate, 1, kFrames).ok);
    std::atomic<bool> done{false};
    std::atomic<uint32_t> failed{0};
    std::thread audio([&] {
        Stereo in = sine(kFrames, 0), out(kFrames);
        while (!done.load(std::memory_order_acquire))
            if (!p->process(in.ins(), out.outs(), kFrames, nullptr, 0)) failed.fetch_add(1);
        p->process(in.ins(), out.outs(), kFrames, nullptr, 0);  // takes the last change
    });
    uint32_t refused = 0;
    for (int k = 0; k < 2000; ++k)
        if (!p->setParameter(fnv("drive"), 1.0 + (k % 7)).ok) ++refused;  // a full queue refuses, never blocks
    while (!p->setParameter(fnv("drive"), 7.5).ok) std::this_thread::yield();
    done.store(true, std::memory_order_release);
    audio.join();
    CHECK_EQ(failed.load(), 0u);
    p->deactivate();
    double v = 0.0;
    CHECK(p->parameterValue(fnv("drive"), v) && v == 7.5);
    (void)refused;
}

#if CAW_HOSTING_COUNT_ALLOCATIONS  // not under ThreadSanitizer (CMakeLists.txt)
TEST(clap_host_process_never_allocates) {
    constexpr uint32_t kFrames = 256;
    auto bundle = openFixture();
    if (!bundle) return;
    auto d = make(bundle, kDrive), s = make(bundle, kSynth);
    if (!d || !s) return;
    ClapProcessor drive(std::move(d)), synth(std::move(s));
    CHECK(drive.activate(kRate, kFrames) && synth.activate(kRate, kFrames));
    Stereo in = sine(kFrames, 0), out(kFrames);
    const Event events[3] = {note(0, true, 60, 0.9, 1), note(5, true, 62, 0.5, 2), note(200, false, 60, 0.0, 1)};
    EventInput notes{events, 3};
    ChannelBufferView view{out.outs(), 2, kFrames};
    ProcessBlock b;
    b.frames = kFrames;
    b.sampleRate = kRate;
    b.audioOut = &view;
    b.audioOutCount = 1;
    b.eventIn = &notes;
    b.eventInCount = 1;
    const ParameterValue moving[2][3] = {{{nullptr, 4.0}, {nullptr, 1.0}, {nullptr, 0.5}},
                                         {{nullptr, 3.0}, {nullptr, 2.0}, {nullptr, 0.7}}};
    ClapInputEvent change;
    change.type = ClapInputEvent::Type::ParamValue;
    change.frame = 17;
    change.paramId = fnv("drive");
    change.value = 5.0;
    Transport transport;
    transport.playing = true;
    cawtest::AllocationScope scope;
    for (int k = 0; k < 4; ++k) {
        runEffect(drive, in, out, kFrames, moving[k % 2]);
        drive.plugin().setParameter(fnv("mix"), 0.1 * k);
        drive.plugin().process(in.ins(), out.outs(), kFrames, &change, 1);
        b.transport = &transport;
        synth.processPorts(b);
    }
    drive.reset();
    CHECK_EQ(scope.count(), 0u);
}

#endif

TEST(clap_host_passes_controllers_pitch_bend_and_program_changes_as_midi) {
    constexpr uint32_t kFrames = 64;
    auto bundle = openFixture();
    if (!bundle) return;
    auto plugin = make(bundle, kSynth);
    if (!plugin) return;
    ClapProcessor hosted(std::move(plugin));
    CHECK(hosted.activate(kRate, kFrames));
    // What midi_device.cpp makes of MIDI 1.0 (midi1ToUmp2): UMP type 4 with 32-bit values.
    auto ump = [](uint32_t frame, uint32_t status, uint32_t index, uint32_t value) {
        Event e;
        e.frame = frame;
        e.kind = EventKind::Midi;
        e.data[0] = (0x4u << 28) | (status << 20) | (2u << 16) | (index << 8);  // channel 3
        e.data[1] = value;
        return e;
    };
    const uint32_t bend = 8192 + 100;
    const Event events[5] = {ump(1, 0xB, 64, 127u << 25), ump(2, 0xE, 0, bend << 18), ump(3, 0xC, 0, 5u << 24),
                             ump(4, 0xD, 0, 90u << 25), ump(5, 0xA, 61, 33u << 25)};
    EventInput in{events, 5};
    Stereo out(kFrames);
    ChannelBufferView view{out.outs(), 2, kFrames};
    ProcessBlock b;
    b.frames = kFrames;
    b.sampleRate = kRate;
    b.audioOut = &view;
    b.audioOutCount = 1;
    b.eventIn = &in;
    b.eventInCount = 1;
    CHECK(hosted.processPorts(b));
    CHECK_EQ(hosted.droppedNotes(), uint64_t(0));
    // The fixture synth echoes every event it gets; the CLAP export sends MIDI 1.0 back as CLAP MIDI.
    const uint8_t expected[5][3] = {{0xB2, 64, 127}, {0xE2, 100, 64}, {0xC2, 5, 0}, {0xD2, 90, 0}, {0xA2, 61, 33}};
    uint32_t found = 0;
    ClapOutputEvent e;
    for (uint32_t k = 0; hosted.plugin().outputEvent(k, e); ++k)
        for (const auto& want : expected)
            if (e.type == CLAP_EVENT_MIDI && std::memcmp(e.midi, want, 3) == 0) ++found;
    CHECK_EQ(found, 5u);
}

TEST(clap_host_values_queued_before_a_deactivate_do_not_override_later_ones) {
    auto bundle = openFixture();
    if (!bundle) return;
    auto p = make(bundle, kDrive);
    if (!p) return;
    CHECK(p->activate(kRate, 1, 64).ok);
    CHECK(p->setParameter(fnv("mix"), 0.2).ok);  // queued: no block takes it
    p->deactivate();                              // flushed here, in order
    CHECK(p->setParameter(fnv("mix"), 0.6).ok);  // inactive: flushed at once
    CHECK(p->activate(kRate, 1, 64).ok);
    Stereo in = sine(64, 0), out(64);
    CHECK(p->process(in.ins(), out.outs(), 64, nullptr, 0));
    p->deactivate();
    double v = 0.0;
    CHECK(p->parameterValue(fnv("mix"), v) && std::fabs(v - 0.6) < 1e-12);
}

TEST(clap_host_component_resends_engine_values_after_a_state_load_and_counts_dropped_notes) {
    constexpr uint32_t kFrames = 64;
    auto bundle = openFixture();
    if (!bundle) return;
    auto source = make(bundle, kDrive);
    if (!source) return;
    CHECK(source->setParameter(fnv("mix"), 0.3).ok);
    std::vector<uint8_t> saved;
    CHECK(source->saveState(saved).ok);

    auto plugin = make(bundle, kDrive);
    if (!plugin) return;
    ClapProcessor hosted(std::move(plugin));
    CHECK(hosted.activate(kRate, kFrames));
    const ParameterValue values[3] = {{nullptr, 2.0}, {nullptr, 0.0}, {nullptr, 0.5}};
    Stereo in = sine(kFrames, 0), out(kFrames);
    CHECK(runEffect(hosted, in, out, kFrames, values));
    CHECK(hosted.loadState(saved.data(), static_cast<uint32_t>(saved.size()), 1));  // the plug-in now holds 0.3
    CHECK(runEffect(hosted, in, out, kFrames, values));  // the engine's 0.5 again, though unchanged
    hosted.deactivate();
    double v = 0.0;
    CHECK(hosted.plugin().parameterValue(fnv("mix"), v) && std::fabs(v - 0.5) < 1e-12);

    // More notes than the list holds: the rest are counted, the parameters still go.
    auto synthPlugin = make(bundle, kSynth);
    if (!synthPlugin) return;
    ClapProcessor synth(std::move(synthPlugin));
    CHECK(synth.activate(kRate, kFrames));
    std::vector<Event> many(kClapEventCapacity + 10, note(0, true, 60, 0.5, 0));
    many.push_back(Event{});  // an empty word: not a message, dropped and counted
    EventInput in2{many.data(), static_cast<uint32_t>(many.size())};
    ChannelBufferView view{out.outs(), 2, kFrames};
    ProcessBlock b;
    b.frames = kFrames;
    b.sampleRate = kRate;
    b.audioOut = &view;
    b.audioOutCount = 1;
    b.eventIn = &in2;
    b.eventInCount = 1;
    CHECK(synth.processPorts(b));
    CHECK_EQ(synth.droppedNotes(), uint64_t(11));
}

TEST(clap_host_opens_a_relative_name_from_the_current_folder_not_the_search_path) {
    namespace fs = std::filesystem;
    const fs::path dir = fs::temp_directory_path() / ("caw-clap-relative-" + std::to_string(fnv(CAW_CLAP_MINIMAL)));
    std::error_code ec;
    fs::create_directories(dir, ec);
    fs::copy_file(CAW_CLAP_MINIMAL, dir / "relative.clap", fs::copy_options::overwrite_existing, ec);
    CHECK(!ec);
    const fs::path before = fs::current_path();
    fs::current_path(dir);
    ClapResult r;
    auto bundle = ClapBundle::open("relative.clap", r);  // a bare name dlopen would look up on its search path
    fs::current_path(before);
    CHECK(r.ok && bundle);
    CHECK(bundle && fs::path(bundle->path()).is_absolute());
    CHECK(bundle && bundle->find("org.caw.examples.minimal") != nullptr);
    bundle.reset();
    fs::remove_all(dir, ec);
}

TEST(clap_host_restores_the_fp_control_register_and_drops_audio_thread_logs) {
    ClapResult r;
    auto bundle = ClapBundle::open(CAW_HOSTING_FIXTURE, r);
    CHECK(r.ok && bundle);
    if (!bundle) return;
    CHECK_EQ(bundle->plugins().size(), size_t(2));
    CHECK_EQ(bundle->skipped().size(), size_t(1));  // the descriptor without an id
    CHECK(!ClapPlugin::create(bundle, "org.caw.tests.hosting.broken", r) && r.error == ClapError::CreateFailed);
    auto p = ClapPlugin::create(bundle, "org.caw.tests.hosting.fpflip", r);
    CHECK(r.ok && p);
    if (!p) return;
    std::vector<std::string> messages;
    p->setLogSink([&](int32_t, std::string_view m) { messages.emplace_back(m); });
    CHECK(p->activate(kRate, 1, 64).ok);
    CHECK(messages.size() == 1 && messages[0] == "activate");
    // A sink that throws: the message is dropped, nothing reaches the plug-in's C frames.
    p->deactivate();
    p->setLogSink([](int32_t, std::string_view) { throw 1; });
    const uint64_t droppedBefore = p->droppedLogMessages();
    CHECK(p->activate(kRate, 1, 64).ok);
    CHECK_EQ(p->droppedLogMessages(), droppedBefore + 1);

    const uint64_t control = readFpControl() & ~kFpFlushToZeroBits;
    writeFpControl(control);
    Stereo out(64);
    CHECK(p->process(nullptr, out.outs(), 64, nullptr, 0));
    const uint64_t after = readFpControl();
    writeFpControl(control);
    CHECK_EQ(after, control);                              // restored after the call
    if (kHasFpControlGuard) CHECK_EQ(out.l[0], 1.0f);     // the plug-in ran with flush-to-zero on
    CHECK_EQ(out.r[0], 1.0f);                             // and was told it is on the audio thread
    CHECK_EQ(p->droppedLogMessages(), droppedBefore + 2);  // its log from process was dropped
}

TEST(clap_host_deactivates_reactivates_and_destroys_cleanly) {
    std::unique_ptr<ClapPlugin> p;
    {
        auto bundle = openFixture();
        if (!bundle) return;
        p = make(bundle, kDrive);
    }  // the plug-in keeps its bundle open
    if (!p) return;
    Stereo in = sine(128, 0), out(128);
    CHECK(!p->process(in.ins(), out.outs(), 128, nullptr, 0));  // inactive: refused, silence
    CHECK_EQ(out.l[5], 0.0f);
    CHECK(p->activate(kRate, 1, 128).ok);
    Stereo longIn = sine(129, 0), longOut(129);
    CHECK(!p->process(longIn.ins(), longOut.outs(), 129, nullptr, 0));  // past maxFrames: refused, silence
    CHECK_EQ(longOut.l[128], 0.0f);
    CHECK(p->process(in.ins(), out.outs(), 128, nullptr, 0));
    p->deactivate();
    p->deactivate();  // twice is harmless
    CHECK(!p->active());
    CHECK(p->activate(kRate, 1, 64).ok);
    CHECK(p->process(in.ins(), out.outs(), 64, nullptr, 0));
    p.reset();  // destroyed while active and processing: stop, deactivate, destroy, then the bundle closes
    CHECK(true);
}

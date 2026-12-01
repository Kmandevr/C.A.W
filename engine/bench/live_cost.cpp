// caw_bench's cost of moving knobs and of the transforms the 2026-12-01 live pass made cheaper (`caw_bench SECONDS 325`), against ceilings.
#include <cmath>
#include <cstdio>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "reference_cost.h"
#include "builtin_components.h"
#include "caw/instrument.hpp"
#include "fx_merged.h"
#include "module_registry.h"
#include "quality.h"

using namespace caw;
using Values = std::vector<std::pair<std::string, double>>;

namespace {

constexpr double kRate = 48000.0;
constexpr uint32_t kBlock = 64;

const ModuleRegistry& registry() {
    static const ModuleRegistry r = [] {
        ModuleRegistry x;
        registerBuiltinComponents(x);
        return x;
    }();
    return r;
}

// A knob moving as automation does: a triangle from `from` to `to` and back every two seconds, every sample.
struct Lane {
    const char* id;
    double from, to;
};

// The parameters at their defaults with `values` set, and the lanes' sample buffers bound (`moving`).
struct Knobs {
    std::vector<ParameterValue> params;
    std::vector<std::pair<uint32_t, Lane>> lanes;
    std::vector<std::vector<double>> buffers;
    Knobs(const ModuleDescriptor& d, const Values& values, const std::vector<Lane>& moving) : params(d.parameterCount) {
        for (uint32_t k = 0; k < d.parameterCount; ++k) {
            params[k].value = d.parameters[k].defaultValue;
            for (const auto& [id, v] : values)
                if (d.parameters[k].id == id) params[k].value = v;
            for (const Lane& l : moving)
                if (d.parameters[k].id == l.id) lanes.push_back({k, l});
        }
        buffers.assign(lanes.size(), std::vector<double>(kBlock));
    }
    // The lanes' values for the block starting at frame `at`.
    void block(uint64_t at) noexcept {
        for (size_t q = 0; q < lanes.size(); ++q) {
            const Lane& l = lanes[q].second;
            for (uint32_t i = 0; i < kBlock; ++i) {
                const double t = std::fmod(static_cast<double>(at + i) / (2.0 * kRate), 1.0), tri = t < 0.5 ? 2.0 * t : 2.0 - 2.0 * t;
                buffers[q][i] = l.from + (l.to - l.from) * tri;
            }
            params[lanes[q].first] = ParameterValue{buffers[q].data(), buffers[q][0]};
        }
    }
};

// Kestrel with eight notes held, in 64-frame blocks, the lanes moving; against the reference (µs per second).
double kestrel(const Values& values, const std::vector<Lane>& moving, double seconds) {
    std::unique_ptr<ModuleProcessor> p;
    {
        const BuildingOffline offline(true);
        p = createComponent(registry(), "org.caw.synth.flagship", values);
        if (!p || !p->activate(kRate, kBlock)) return -1.0;
    }
    Knobs knobs(p->descriptor(), values, moving);
    std::vector<float> l(kBlock), r(kBlock);
    float* channels[2] = {l.data(), r.data()};
    const ChannelBufferView audio{channels, 2, kBlock};
    std::vector<Event> on;
    for (int i = 0; i < 8; ++i) on.push_back(notes::noteOn(0, static_cast<uint32_t>(i + 1), 48 + 3 * i, 0.9));
    bench::RelativeCost rel;
    for (int run = 0; run < bench::kRuns; ++run) {
        p->reset();
        const int blocks = static_cast<int>(seconds * kRate / kBlock);
        rel.begin();
        for (int b = 0; b < blocks; ++b) {
            rel.tick(b);
            knobs.block(static_cast<uint64_t>(b) * kBlock);
            const EventInput in{b == 0 ? on.data() : nullptr, b == 0 ? static_cast<uint32_t>(on.size()) : 0u};
            ProcessBlock pb;
            pb.frames = kBlock;
            pb.sampleRate = kRate;
            pb.audioOut = &audio;
            pb.audioOutCount = 1;
            pb.eventIn = &in;
            pb.eventInCount = 1;
            pb.parameters = knobs.params.data();
            pb.parameterCount = static_cast<uint32_t>(knobs.params.size());
            p->processPorts(pb);
        }
        rel.end();
    }
    return rel.us();
}

// An effect on a busy stereo signal (noise bursts and tones, never silent), the lanes moving; as kestrel().
double effect(const char* id, const Values& values, const std::vector<Lane>& moving, double seconds) {
    std::unique_ptr<ModuleProcessor> p = createComponent(registry(), id, values);
    if (!p || !p->activate(kRate, kBlock)) return -1.0;
    Knobs knobs(p->descriptor(), values, moving);
    const int frames = static_cast<int>(kRate);  // a second of input, looped
    std::vector<float> inL(frames), inR(frames), outL(kBlock), outR(kBlock);
    uint32_t seed = 1;
    for (int i = 0; i < frames; ++i) {
        seed = seed * 1664525u + 1013904223u;
        const double noise = (static_cast<double>(seed >> 8) / 8388608.0 - 1.0) * (0.05 + 0.3 * ((i / 6000) % 2));
        inL[i] = static_cast<float>(noise + 0.3 * std::sin(2 * 3.14159265358979 * 220 * i / kRate));
        inR[i] = static_cast<float>(0.8 * noise + 0.3 * std::sin(2 * 3.14159265358979 * 330 * i / kRate));
    }
    bench::RelativeCost rel;
    for (int run = 0; run < bench::kRuns; ++run) {
        p->reset();
        const int blocks = static_cast<int>(seconds * kRate / kBlock);
        rel.begin();
        for (int b = 0; b < blocks; ++b) {
            rel.tick(b);
            knobs.block(static_cast<uint64_t>(b) * kBlock);
            const int at = (b * static_cast<int>(kBlock)) % (frames - static_cast<int>(kBlock));
            const float* in[2] = {inL.data() + at, inR.data() + at};
            float* out[2] = {outL.data(), outR.data()};
            AudioProcessBlock block;
            block.input = {in, 2, kBlock};
            block.output = {out, 2, kBlock};
            block.frames = kBlock;
            block.sampleRate = kRate;
            block.parameters = knobs.params.data();
            block.parameterCount = static_cast<uint32_t>(knobs.params.size());
            p->process(block);
        }
        rel.end();
    }
    return rel.us();
}

// Linux x64's ceilings are measured; Arm64's and Windows clang-cl's are provisional until a CI run on that runner
// measures them (docs/engine-performance.md, A11).
#if defined(__aarch64__) || defined(_M_ARM64) || defined(_MSC_VER)
constexpr bool kProvisional = true;
#else
constexpr bool kProvisional = false;
#endif

}  // namespace

// `caw_bench SECONDS 325`: what the 2026-12-01 live pass made cheaper, each against a ceiling about 1.4 times its
// figure after the pass (x86-64, this machine's runs, µs per second of audio against the reference workload), so a
// regression of the pass fails CI: knobs moving (automation; a hand-turned knob takes the same path) on Kestrel and
// on the effects whose moved knob recomputed more than its own part, and the transforms (lib::Fft) of the
// Convolver and Preen. The number of cases over their ceiling.
int liveKnobsCost(double seconds) {
    struct Case {
        const char* name;
        const char* id;  // null: Kestrel
        Values values;
        std::vector<Lane> moving;
        double measured;     // Linux x64: about 1.4 times its figure
        double provisional;  // Arm64 and Windows clang-cl, until CI measures them: about 2.5 times
        double ceiling() const noexcept { return kProvisional ? provisional : measured; }
    };
    const Values slots = {{"mod2_src", 16}, {"mod2_dst", 60}, {"mod2_amt", 0.4}, {"fx_reverb_on", 1}, {"fx_chorus_on", 1}};
    const Case cases[] = {
        {"Kestrel, 8 voices: macro, reverb mix, volume moving", nullptr, slots,
         {{"macro1", 0.0, 1.0}, {"fx_reverb_mix", 0.1, 0.6}, {"volume", 0.3, 0.8}}, 26500, 47000},
        {"Kestrel, 8 voices: a slot's amount, an LFO's rate moving", nullptr, slots,
         {{"mod2_amt", 0.2, 0.8}, {"lfo1_rate", 0.5, 6.0}}, 27500, 49500},
        {"Kestrel, 8 voices: osc 1's detune and level moving", nullptr, {}, {{"osc1_detune", 5.0, 60.0}, {"osc1_level", 0.4, 1.0}}, 26500, 47000},
        {"Resonator: mix moving", "org.caw.resonator", {}, {{"mix", 0.2, 0.9}}, 4000, 6500},
        {"EQ Graphic: a band moving", "org.caw.eq", {{"variant", 1}}, {{"g10", -6.0, 6.0}}, 8500, 15000},
        {"Reverb Hall: width moving", "org.caw.reverb", {}, {{"width", 0.3, 1.5}}, 10000, 18000},
        {"Convolver (4,096-frame tail transforms)", "org.caw.convolver", {}, {}, 13500, 24500},
        {"Preen: Denoise", "org.caw.clean", {}, {}, 10000, 17500},
    };
    int over = 0;
    std::printf("2026-12-01 live pass (µs of CPU per second of audio; ceiling µs/s):\n");
    for (const Case& c : cases) {
        const double us = c.id ? effect(c.id, c.values, c.moving, seconds) : kestrel(c.values, c.moving, seconds);
        const bool bad = us <= 0.0 || us > c.ceiling();
        over += bad;
        std::printf("  %-58s %8.0f  %6.0f%s%s\n", c.name, us, c.ceiling(), kProvisional ? " (provisional)" : "", bad ? "  OVER" : "");
    }
    return over;
}

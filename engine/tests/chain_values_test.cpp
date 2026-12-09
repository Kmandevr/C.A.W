// A kept chain's project update (ComponentChain::setValues): only components whose values changed are marked, a resend changes no sample, and a changed knob ramps as it did.
#include <cmath>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "builtin_components.h"
#include "component_chain.h"
#include "engine.h"
#include "module_registry.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;

namespace {

constexpr double kRate = 48000;
constexpr uint32_t kFrames = ComponentChain::kMaxFrames;

ComponentSpec effect(const std::string& id, std::vector<std::pair<std::string, double>> params) {
    ComponentSpec c;
    c.id = id;
    c.params = std::move(params);
    return c;
}

// A Utility (gain in dB, smoothed over 480 frames) then an EQ.
std::vector<ComponentSpec> twoEffects(double gainDb, double eqDb) {
    return {effect("org.caw.utility", {{"gain", gainDb}}), effect("org.caw.eq", {{"b2_gain", eqDb}})};
}

struct Rig {
    ModuleRegistry reg;
    std::unique_ptr<ComponentChain> chain;
    explicit Rig(const std::vector<ComponentSpec>& specs) {
        registerBuiltinComponents(reg);
        std::string error;
        chain = ComponentChain::build(reg, specs, kRate, error);
    }
    // `blocks` blocks of a steady stereo input (0.5, -0.25), appended to out.
    void run(int blocks, std::vector<float>& out) {
        float l[kFrames], r[kFrames];
        for (int b = 0; b < blocks; ++b) {
            for (uint32_t i = 0; i < kFrames; ++i) {
                l[i] = 0.5f;
                r[i] = -0.25f;
            }
            chain->process(l, r, kFrames, kRate, nullptr);
            out.insert(out.end(), l, l + kFrames);
            out.insert(out.end(), r, r + kFrames);
        }
    }
};

bool same(const std::vector<float>& a, const std::vector<float>& b) {
    return a.size() == b.size() && std::memcmp(a.data(), b.data(), a.size() * sizeof(float)) == 0;
}

}  // namespace

// A resend of the same values (each project update sends the whole project) marks no component, so the next block
// re-resolves no parameter; a change marks only the component it is in.
TEST(chain_resend_of_unchanged_values_marks_nothing) {
    Rig rig(twoEffects(-6, 2));
    CHECK(rig.chain != nullptr);
    if (!rig.chain) return;
    std::vector<float> out;
    rig.run(2, out);
    const uint32_t g0 = rig.chain->valuesGeneration(0), g1 = rig.chain->valuesGeneration(1);
    rig.chain->setValues(twoEffects(-6, 2));  // a new copy of the same specs
    CHECK_EQ(rig.chain->valuesGeneration(0), g0);
    CHECK_EQ(rig.chain->valuesGeneration(1), g1);
    rig.chain->setValues(twoEffects(-6, 3));  // the EQ's band changes, the Utility does not
    CHECK_EQ(rig.chain->valuesGeneration(0), g0);
    CHECK_EQ(rig.chain->valuesGeneration(1), g1 + 1);
    // A value named twice: the last one wins, as before (so this is the same as the EQ at 3 dB: nothing new).
    std::vector<ComponentSpec> twice = twoEffects(-6, 1);
    twice[1].params.push_back({"b2_gain", 3});
    rig.chain->setValues(twice);
    CHECK_EQ(rig.chain->valuesGeneration(1), g1 + 1);
    // A value left out goes back to its default: a change when the default differs.
    rig.chain->setValues({effect("org.caw.utility", {}), effect("org.caw.eq", {{"b2_gain", 3}})});
    CHECK_EQ(rig.chain->valuesGeneration(0), g0 + 1);
    CHECK_EQ(rig.chain->valuesGeneration(1), g1 + 1);
    // Bypass and auto gain are not values: they take effect without marking anything.
    std::vector<ComponentSpec> bypassed = {effect("org.caw.utility", {}), effect("org.caw.eq", {{"b2_gain", 3}})};
    bypassed[1].bypass = true;
    CHECK_EQ(rig.chain->firstValueChange(bypassed), 1);
    rig.chain->setValues(bypassed);
    CHECK_EQ(rig.chain->valuesGeneration(1), g1 + 1);
    CHECK_EQ(rig.chain->firstValueChange(bypassed), -1);
}

// A changed value ramps (the Utility's gain, smoothed over 480 frames) with no step to the new value; resends of the same
// values, before the change or in the middle of its ramp, change no sample and never restart the ramp.
TEST(chain_changed_value_ramps_and_resends_change_no_sample) {
    Rig plain(twoEffects(-6, 2)), resent(twoEffects(-6, 2));
    CHECK(plain.chain != nullptr && resent.chain != nullptr);
    if (!plain.chain || !resent.chain) return;
    std::vector<float> a, b;
    plain.run(4, a);
    for (int k = 0; k < 4; ++k) {
        resent.chain->setValues(twoEffects(-6, 2));
        resent.run(1, b);
    }
    CHECK(same(a, b));
    const size_t before = a.size();
    plain.chain->setValues(twoEffects(0, 2));
    resent.chain->setValues(twoEffects(0, 2));
    plain.run(3, a);  // 192 of the ramp's 480 frames
    resent.run(3, b);
    resent.chain->setValues(twoEffects(0, 2));  // the same values again, mid-ramp
    plain.run(9, a);
    resent.run(9, b);
    CHECK(same(a, b));
    // The ramp: the left channel's first sample after the change is near the old gain, the samples rise over the
    // ramp, and nothing steps.
    std::vector<float> left;
    for (size_t blk = before; blk < a.size(); blk += 2 * kFrames) left.insert(left.end(), a.begin() + blk, a.begin() + blk + kFrames);
    const float oldOut = a[before - 2 * kFrames];  // the left channel of the last block before the change
    CHECK(std::fabs(left[0] - oldOut) < 0.01f);
    bool rising = true, smooth = true;
    for (size_t i = 1; i < 480; ++i) rising = rising && left[i] > left[i - 1];
    for (size_t i = 1; i < left.size(); ++i) smooth = smooth && std::fabs(left[i] - left[i - 1]) < 0.01f;
    CHECK(rising);
    CHECK(smooth);
    // -6 dB to 0 dB: it settles at about twice the level (the Utility smooths its gain a little more inside).
    CHECK_NEAR(left.back() / oldOut, std::pow(10.0, 6.0 / 20.0), 0.01);
}

// Through the engine: a project resent (unchanged) every few blocks plays the same samples as one sent once, with a
// volume lane, an effect lane and a modulator moving values throughout.
TEST(engine_resend_of_an_unchanged_project_changes_no_sample) {
    using namespace cawtest;
    auto project = [] {
        ProjectSpec p = testSignalProject({testSignalLayer("Saw", Shape::Saw, {{"freq", 110}, {"level", 0.5}},
                                                           {effect("org.caw.utility", {{"gain", -3}}),
                                                            effect("org.caw.eq", {{"b2_gain", 2}, {"b6_gain", -2}})}),
                                           testSignalLayer("Sine", Shape::Sine, {{"freq", 440}, {"level", 0.3}},
                                                           {effect("org.caw.chorus", {})})});
        p.layers[0].automation.push_back({"volume", {{0, 0.5}, {8, 1.0}, {16, 0.7}}});
        ProjectAutomationLaneSpec lane;
        lane.targetType = "component";
        lane.moduleId = "Saw";
        lane.component = 1;
        lane.target = "b2_gain";
        lane.points = {{0, -4}, {12, 4}};
        p.automation.push_back(lane);
        ModulatorSpec lfo;
        lfo.id = lfo.name = "lfo";
        lfo.component = effect("org.caw.mod.lfo", {{"rate", 3}});
        p.modulators.push_back(lfo);
        ModLinkSpec link;
        link.id = 1;
        link.source = "lfo";
        link.target = {"component", "Sine", "mix", 0};
        link.amount = 0.4;
        p.modulation.push_back(link);
        return p;
    };
    auto render = [&](int resendEvery) {
        Engine e(48000);
        e.setMixParallel(Engine::MixParallel::Never);
        std::vector<float> out;
        if (e.setProject(project()).find("\"ok\":true") == std::string::npos) return out;
        float l[256], r[256];
        for (int c = 0; c < 8; ++c) e.process(l, r, 256);
        e.play();
        for (int c = 0; c < 400; ++c) {
            if (resendEvery && c % resendEvery == 0) e.setProject(project());
            e.process(l, r, 256);
            out.insert(out.end(), l, l + 256);
            out.insert(out.end(), r, r + 256);
        }
        return out;
    };
    const std::vector<float> once = render(0), resent = render(3);
    CHECK(!once.empty());
    CHECK(same(once, resent));
}

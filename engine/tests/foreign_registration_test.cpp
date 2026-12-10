// Foreign registrations (a hosted plug-in's processor, made by its loader): create, listing, unload, refusals, projects; the plug-in C API's answers.
#include <cmath>
#include <cstdio>
#include <memory>
#include <string>
#include <vector>

#include "caw.h"
#include "engine.h"
#include "json.h"
#include "module_registry.h"
#include "project.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;

namespace {

constexpr const char* kForeignId = "org.example.foreign.double";
const double kCentre = std::cos(3.14159265358979323846 / 4.0);  // the pan law at centre

const PortDescriptor kPorts[] = {
    {"in", PortType::Audio, ChannelLayout::Stereo, true},
    {"out", PortType::Audio, ChannelLayout::Stereo, false},
};
const ModuleDescriptor kForeign{kForeignId, 1, kPorts, 2, nullptr, 0};
const ModuleDescriptor kReserved{"org.caw.foreign.double", 1, kPorts, 2, nullptr, 0};
const ModuleDescriptor kBuiltinClash{"test.foreign.builtin", 1, kPorts, 2, nullptr, 0};

// Stands in for an open plug-in bundle: counts how many are alive.
struct Bundle {
    static inline int alive = 0;
    Bundle() { ++alive; }
    ~Bundle() { --alive; }
    Bundle(const Bundle&) = delete;
    Bundle& operator=(const Bundle&) = delete;
};

// A foreign processor: doubles its input. It keeps its owner (the bundle) alive, as a plug-in's instance must.
class DoubleProcessor final : public ModuleProcessor {
public:
    explicit DoubleProcessor(std::shared_ptr<void> owner) : owner_(std::move(owner)) {}
    const ModuleDescriptor& descriptor() const noexcept override { return kForeign; }
    void process(const StereoProcessBlock& block) noexcept override {
        for (uint32_t i = 0; i < block.frames; ++i) {
            block.outputLeft[i] = block.inputLeft ? 2.0f * block.inputLeft[i] : 0.0f;
            block.outputRight[i] = block.inputRight ? 2.0f * block.inputRight[i] : 0.0f;
        }
    }

private:
    std::shared_ptr<void> owner_;
};

int createCalls = 0;
std::unique_ptr<ModuleProcessor> createDouble(const std::shared_ptr<void>& owner) noexcept {
    ++createCalls;
    try {
        return std::make_unique<DoubleProcessor>(owner);
    } catch (...) {
        return {};
    }
}
std::unique_ptr<ModuleProcessor> createNothing(const std::shared_ptr<void>&) noexcept { return {}; }
// Breaks the contract: its instance keeps no copy of the owner, so an unload could free the bundle under it.
class OwnerlessProcessor final : public ModuleProcessor {
public:
    const ModuleDescriptor& descriptor() const noexcept override { return kForeign; }
    void process(const StereoProcessBlock&) noexcept override {}
};
std::unique_ptr<ModuleProcessor> createOwnerless(const std::shared_ptr<void>&) noexcept {
    try {
        return std::make_unique<OwnerlessProcessor>();
    } catch (...) {
        return {};
    }
}
ModuleProcessor* makeBuiltin() noexcept { return nullptr; }

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

void runLast(Engine& e, int frames, float& left, float& right) {
    std::vector<float> l(64), r(64);
    for (int done = 0; done < frames; done += 64) e.process(l.data(), r.data(), 64);
    left = l.back();
    right = r.back();
}

}  // namespace

TEST(foreign_registration_creates_through_its_hook_and_lists_as_loaded) {
    ModuleRegistry registry;
    createCalls = 0;
    const ModuleLoadResult added = registry.addForeign(kForeign, std::make_shared<Bundle>(), &createDouble);
    CHECK(added.success);
    CHECK(added.error == ModuleLoadError::None);
    CHECK_EQ(added.componentId, std::string(kForeignId));
    CHECK(registry.find(kForeignId) == &kForeign);
    CHECK(registry.isLoadedComponent(kForeignId));
    CHECK(!registry.isBuiltin(kForeignId));
    const std::vector<const ModuleDescriptor*> loaded = registry.loadedComponents();
    CHECK_EQ(loaded.size(), 1u);
    CHECK(!loaded.empty() && loaded[0] == &kForeign);
    CHECK(registry.builtinComponents().empty());

    auto instance = registry.create(kForeignId);
    CHECK(instance != nullptr);
    CHECK_EQ(createCalls, 1);
    if (instance) {
        const float inL[] = {0.25f, -0.5f}, inR[] = {1.0f, 0.0f};
        float outL[2] = {}, outR[2] = {};
        CHECK(instance->activate(48000.0, 2));
        instance->process(StereoProcessBlock{inL, inR, outL, outR, 2, 48000.0});
        CHECK_NEAR(outL[0], 0.5, 1e-7);
        CHECK_NEAR(outL[1], -1.0, 1e-7);
        CHECK_NEAR(outR[0], 2.0, 1e-7);
    }
    instance.reset();
    CHECK(registry.removeForeign(kForeignId));
}

TEST(foreign_registration_create_failure_returns_null) {
    ModuleRegistry registry;
    CHECK(registry.addForeign(kForeign, std::make_shared<Bundle>(), &createNothing).success);
    CHECK(registry.create(kForeignId) == nullptr);
}

TEST(foreign_registration_refuses_an_instance_that_keeps_no_copy_of_the_owner) {
    ModuleRegistry registry;
    auto bundle = std::make_shared<Bundle>();
    std::weak_ptr<Bundle> watch = bundle;
    CHECK(registry.addForeign(kForeign, std::move(bundle), &createOwnerless).success);
    auto instance = registry.create(kForeignId);
    CHECK(instance == nullptr);  // refused: nothing would keep the bundle loaded under it
    // So no instance can outlive the bundle: with none alive the entry leaves and the bundle is freed.
    CHECK(registry.removeForeign(kForeignId));
    CHECK(watch.expired());
}

TEST(foreign_registration_unload_waits_for_instances_then_frees_the_owner) {
    const int before = Bundle::alive;
    {
        ModuleRegistry registry;
        auto bundle = std::make_shared<Bundle>();
        std::weak_ptr<Bundle> watch = bundle;
        CHECK(registry.addForeign(kForeign, std::move(bundle), &createDouble).success);
        CHECK_EQ(Bundle::alive, before + 1);

        auto instance = registry.create(kForeignId);
        CHECK(instance != nullptr);
        CHECK(!registry.removeForeign(kForeignId));  // a live instance keeps the entry and its owner
        CHECK(registry.find(kForeignId) != nullptr);
        CHECK(!watch.expired());

        instance.reset();
        // The generic unload (the app's, caw_engine_unload_component) is for loaded components only: a foreign
        // entry leaves only through its loader, so the loader's own bookkeeping can't go stale.
        CHECK(!registry.unload(kForeignId));
        CHECK(registry.find(kForeignId) != nullptr);
        CHECK(registry.removeForeign(kForeignId));
        CHECK(registry.find(kForeignId) == nullptr);
        CHECK(!registry.isLoadedComponent(kForeignId));
        CHECK(watch.expired());  // the registry held the last reference: the owner is freed
        CHECK_EQ(Bundle::alive, before);

        // Unloading again, or removing an id that isn't foreign, does nothing.
        CHECK(!registry.removeForeign(kForeignId));
        CHECK(registry.add(kBuiltinClash, &makeBuiltin));
        CHECK(!registry.removeForeign(kBuiltinClash.id));
        CHECK(registry.find(kBuiltinClash.id) != nullptr);
    }
    CHECK_EQ(Bundle::alive, before);
}

TEST(foreign_registration_keeps_the_owner_while_the_loader_holds_its_own_reference) {
    // The loader may keep the bundle (a cache): that never blocks the unload, only instances do.
    ModuleRegistry registry;
    auto bundle = std::make_shared<Bundle>();
    CHECK(registry.addForeign(kForeign, bundle, &createDouble).success);
    CHECK(registry.removeForeign(kForeignId));
    CHECK_EQ(bundle.use_count(), 1);
}

TEST(foreign_registration_refuses_duplicate_reserved_and_invalid_entries) {
    ModuleRegistry registry;
    CHECK(registry.add(kBuiltinClash, &makeBuiltin));
    const ModuleDescriptor clash{kBuiltinClash.id, 1, kPorts, 2, nullptr, 0};
    const ModuleLoadResult builtin = registry.addForeign(clash, std::make_shared<Bundle>(), &createDouble);
    CHECK(!builtin.success);
    CHECK(builtin.error == ModuleLoadError::DuplicateId);

    CHECK(registry.addForeign(kForeign, std::make_shared<Bundle>(), &createDouble).success);
    const ModuleLoadResult twice = registry.addForeign(kForeign, std::make_shared<Bundle>(), &createDouble);
    CHECK(!twice.success);
    CHECK(twice.error == ModuleLoadError::DuplicateId);

    const ModuleLoadResult reserved = registry.addForeign(kReserved, std::make_shared<Bundle>(), &createDouble);
    CHECK(!reserved.success);
    CHECK(reserved.error == ModuleLoadError::InvalidDescriptor);
    CHECK(registry.find(kReserved.id) == nullptr);

    const ModuleDescriptor other{"org.example.foreign.other", 1, kPorts, 2, nullptr, 0};
    CHECK(registry.addForeign(other, nullptr, &createDouble).error == ModuleLoadError::InvalidArgument);
    CHECK(registry.addForeign(other, std::make_shared<Bundle>(), nullptr).error == ModuleLoadError::InvalidArgument);
    const ModuleDescriptor invalid{"", 1, kPorts, 2, nullptr, 0};
    CHECK(registry.addForeign(invalid, std::make_shared<Bundle>(), &createDouble).error ==
          ModuleLoadError::InvalidDescriptor);
    CHECK_EQ(registry.size(), 2u);

    // A built-in can't replace or retire a foreign entry.
    CHECK(!registry.replaceBuiltin(kForeign, &makeBuiltin));
    CHECK(!registry.retireBuiltin(kForeignId));
    CHECK(registry.isLoadedComponent(kForeignId));
}

TEST(foreign_registration_plays_in_a_project_naming_its_id) {
    Engine e(48000);
    auto bundle = std::make_shared<Bundle>();
    std::weak_ptr<Bundle> watch = bundle;
    CHECK(e.registerForeignComponent(kForeign, std::move(bundle), &createDouble).success);
    CHECK(e.nativeComponentsJson().find(kForeignId) != std::string::npos);
    e.setMasterBypass(true);

    ProjectSpec p;
    p.bpm = 120;
    p.loopBars = 1;
    p.master = 1.0;
    p.modules.push_back({"hold", "---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"});
    p.layers.push_back(
        cawtest::testSignalNotesLayer("t", cawtest::Shape::Dc, "hold", {{"level", 0.5}}, {{kForeignId, {}}}));
    CHECK(ok(e.setProject(p)));
    e.play();
    float l = 0, r = 0;
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 1.0 * kCentre, 1e-5);  // 0.5 doubled by the foreign processor
    CHECK_NEAR(r, 1.0 * kCentre, 1e-5);
    CHECK(!e.unregisterForeignComponent(kForeignId));  // the playing chain keeps it

    p.layers[0].components.clear();
    CHECK(ok(e.setProject(p)));
    runLast(e, 2048, l, r);
    CHECK_NEAR(l, 0.5 * kCentre, 1e-5);
    e.setProject(p);  // drains what the audio thread retired
    CHECK(e.unregisterForeignComponent(kForeignId));
    CHECK(watch.expired());
    CHECK(e.nativeComponentsJson().find(kForeignId) == std::string::npos);
}

// API 57: the plug-in loader's C API. Without plug-in hosting (CAW_PLUGIN_HOSTING) every call answers that it is
// unavailable; with it, the trust is checked before the file is read (the loader's own tests: plugin_loader_test.cpp),
// and Isolated is unavailable only in a build without the isolated host (CAW_ISOLATED_HOST, on by default: then a
// missing file fails as a file, never as "Isolated is not part of this build"). That proves the option is compiled
// in, not that the host is found (the file is read first): isolated_module_test.cpp starts the real host.
TEST(plugin_c_api_answers_unavailable_without_hosting_and_checks_the_trust_first) {
    CawEngine* e = caw_engine_create(48000);
    CHECK(e != nullptr);
    auto take = [](char* s) {
        std::string out = s ? s : "";
        caw_free(s);
        return out;
    };
    const std::string noFormat = take(caw_engine_load_plugin(e, "/no/such.clap", CAW_NATIVE_TRUST_TRUSTED, 0));
    CHECK(noFormat.find("\"errorCode\":3") != std::string::npos);
    const std::string blocked = take(caw_engine_load_plugin(e, "/no/such.clap", CAW_NATIVE_TRUST_BLOCKED, CAW_SCAN_CLAP));
    const std::string isolated = take(caw_engine_load_plugin(e, "/no/such.clap", CAW_NATIVE_TRUST_ISOLATED, CAW_SCAN_CLAP));
    const std::string unload = take(caw_engine_unload_plugin(e, "/no/such.clap"));
#if CAW_PLUGIN_LOADER
    CHECK(blocked.find("\"errorCode\":1") != std::string::npos);
#if CAW_ISOLATED_HOST
    CHECK(isolated.find("\"errorCode\":4,") != std::string::npos);  // LoadFailed: the file itself
    CHECK(isolated.find("could not read the plug-in") != std::string::npos);
#else
    CHECK(isolated.find("\"errorCode\":2") != std::string::npos);
#endif
    CHECK(unload.find("\"errorCode\":15") != std::string::npos);
    CHECK_EQ(caw_engine_plugin_idle(e), 0);
#else
    CHECK(blocked.find("\"errorCode\":12") != std::string::npos);
    CHECK(isolated.find("\"errorCode\":12") != std::string::npos);
    CHECK(unload.find("\"errorCode\":12") != std::string::npos);
    CHECK_EQ(caw_engine_plugin_idle(e), -1);
#endif
    CHECK(blocked.find("\"ok\":false") != std::string::npos && blocked.find("\"plugins\":[]") != std::string::npos);
    // The static scan works in every build and never opens: a file that isn't there is an error, not a crash.
    const std::string scan = take(caw_engine_scan_plugin(nullptr, "/no/such.clap", CAW_SCAN_CLAP));
    CHECK(scan.find("\"ok\":false") != std::string::npos);
    const std::string both = take(caw_engine_scan_plugin(nullptr, "/no/such.clap", CAW_SCAN_CLAP | CAW_SCAN_VST3));
    CHECK(both.find("CAW_SCAN_CLAP, CAW_SCAN_VST3 or CAW_SCAN_LV2") != std::string::npos);
    const std::string clapLv2 = take(caw_engine_scan_plugin(nullptr, "/no/such.lv2", CAW_SCAN_CLAP | CAW_SCAN_LV2));
    CHECK(clapLv2.find("CAW_SCAN_CLAP, CAW_SCAN_VST3 or CAW_SCAN_LV2") != std::string::npos);
    caw_engine_destroy(e);
}

#if CAW_PLUGIN_LOADER && CAW_ISOLATED_HOST && defined(CAW_LOADER_FIXTURE)
// The same C API with a real .clap file (the loader's fixture) under Isolated: the host beside the engine starts and
// lists the file's two plug-ins (which the missing-file check above cannot show: the file is read first); it unloads
// by path.
TEST(plugin_c_api_isolated_starts_the_host_for_a_real_file) {
    CawEngine* e = caw_engine_create(48000);
    CHECK(e != nullptr);
    if (!e) return;
    auto take = [](char* s) {
        std::string out = s ? s : "";
        caw_free(s);
        return out;
    };
    const std::string loaded = take(caw_engine_load_plugin(e, CAW_LOADER_FIXTURE, CAW_NATIVE_TRUST_ISOLATED, CAW_SCAN_CLAP));
    CHECK(loaded.find("\"ok\":true") != std::string::npos);
    CHECK(loaded.find("org.example.caw-loader.gain") != std::string::npos);
    CHECK(loaded.find("org.example.caw-loader.invert") != std::string::npos);
    if (loaded.find("\"ok\":true") == std::string::npos) std::fprintf(stderr, "isolated C API load: %s\n", loaded.c_str());
    CHECK(take(caw_engine_unload_plugin(e, CAW_LOADER_FIXTURE)).find("\"ok\":true") != std::string::npos);
    // API 59: with the SHA-256 the choice was made for; another one is refused before the host runs anything.
    const std::string wrong = take(caw_engine_load_plugin_expect(e, CAW_LOADER_FIXTURE, CAW_NATIVE_TRUST_ISOLATED,
                                                                 CAW_SCAN_CLAP, std::string(64, 'b').c_str()));
    CHECK(wrong.find("\"ok\":false") != std::string::npos && wrong.find("SHA-256 differs") != std::string::npos);
    const std::string scan = take(caw_engine_scan_plugin(e, CAW_LOADER_FIXTURE, CAW_SCAN_CLAP));
    // The scan's top-level "sha256": the plug-in's identity (API 61), not a "files" entry's (the file's own hash).
    caw::Json parsed;
    std::string parseError;
    const bool parsedOk = caw::parseJson(scan, parsed, parseError);
    CHECK(parsedOk && parsed.string("sha256").size() == 64);
    if (parsedOk && parsed.string("sha256").size() == 64) {
        const std::string sha = parsed.string("sha256");
        const std::string right = take(caw_engine_load_plugin_expect(e, CAW_LOADER_FIXTURE, CAW_NATIVE_TRUST_ISOLATED,
                                                                     CAW_SCAN_CLAP, sha.c_str()));
        CHECK(right.find("\"ok\":true") != std::string::npos);
        CHECK(take(caw_engine_unload_plugin(e, CAW_LOADER_FIXTURE)).find("\"ok\":true") != std::string::npos);
    }
    caw_engine_destroy(e);
}
#endif

// A foreign entry registered without a lend hook is never lent to a render, even when asked for by id, nor withheld;
// and a registry never borrows a registration lend() did not make (one without the shared withdrawn flag).
TEST(foreign_registration_without_a_lend_hook_is_never_lent) {
    ModuleRegistry registry;
    CHECK(registry.addForeign(kForeign, std::make_shared<Bundle>(), &createDouble).success);
    CHECK(!registry.lend({kForeignId}));
    CHECK(!registry.withhold(kForeignId));
    ModuleRegistration forged;
    forged.descriptor = &kForeign;
    forged.foreignOwner = std::make_shared<Bundle>();
    forged.foreignCreate = &createDouble;
    forged.lent = true;
    ModuleRegistry other;
    other.borrow(std::make_shared<const std::vector<ModuleRegistration>>(std::vector<ModuleRegistration>{forged}));
    CHECK(other.find(kForeignId) == nullptr);
}

namespace {
int lendCalls = 0;
// A Trusted plug-in's lend hook, as the loader's: the render shares the registry's owner.
ForeignLoan lendShared(const std::shared_ptr<void>& owner) noexcept {
    ++lendCalls;
    return {owner, &kForeign, &createDouble};
}
ForeignLoan lendNothing(const std::shared_ptr<void>&) noexcept { return {}; }
}  // namespace

// API 60: a hosted plug-in's entry (with a lend hook) is lent as its hook says. Sharing the owner, the entry can't be
// removed while the render holds the copy or an instance of it; withheld, it is not lent again and the copy makes no
// new instance; removed, the same. A hook that answers nothing lends nothing.
TEST(foreign_registration_with_a_lend_hook_is_lent_and_withheld) {
    const int before = Bundle::alive;
    ModuleRegistry registry;
    CHECK(registry.addForeign(kForeign, std::make_shared<Bundle>(), &createDouble, &lendShared).success);
    CHECK(!registry.lend({}));
    lendCalls = 0;
    LentComponents lent = registry.lend({kForeignId});
    CHECK(lent && lent->size() == 1);
    CHECK_EQ(lendCalls, 1);
    CHECK(!registry.removeForeign(kForeignId));  // the render holds the entry's owner
    {
        ModuleRegistry render;
        render.borrow(lent);
        CHECK(render.find(kForeignId) != nullptr);
        CHECK(render.isLoadedComponent(kForeignId));
        std::unique_ptr<ModuleProcessor> instance = render.create(kForeignId);
        CHECK(instance != nullptr);
        lent.reset();
        CHECK(!registry.removeForeign(kForeignId));  // the render's registry and instance still hold it
        CHECK(registry.withhold(kForeignId));
        CHECK(!registry.lend({kForeignId}));
        CHECK(render.find(kForeignId) == nullptr);  // withheld since: a render's next build reads it as not loaded
        CHECK(render.create(kForeignId) == nullptr);
        CHECK_EQ(Bundle::alive, before + 1);
    }
    CHECK(registry.removeForeign(kForeignId));
    CHECK_EQ(Bundle::alive, before);

    ModuleRegistry silent;
    CHECK(silent.addForeign(kForeign, std::make_shared<Bundle>(), &createDouble, &lendNothing).success);
    CHECK(!silent.lend({kForeignId}));
}

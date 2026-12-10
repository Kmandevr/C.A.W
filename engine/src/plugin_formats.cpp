// The loader's per-format seam (plugin_formats.h): CLAP and VST3 bound to their adapters in src/hosting/.
#include "plugin_formats.h"

#include <algorithm>

#include "clap_plugin.h"
#include "clap_processor.h"
#if CAW_PLUGIN_HOSTING_VST3
#include "vst3_plugin.h"
#include "vst3_processor.h"
#endif

namespace caw::formats {

namespace {

// ---- CLAP: a plug-in's id is its own descriptor id.

class ClapBinary final : public OpenedBinary {
public:
    explicit ClapBinary(std::shared_ptr<hosting::ClapBundle> bundle) : bundle_(std::move(bundle)) {
        skipped_ = bundle_->skipped();
        for (const hosting::ClapPluginInfo& info : bundle_->plugins()) plugins_.push_back({info.id, info.name});
    }
    void* nativeHandle() const noexcept override { return bundle_->nativeHandle(); }
    std::unique_ptr<hosting::HostedInstance> create(const std::string& id, std::string& error) override {
        hosting::ClapResult r;
        auto plugin = hosting::ClapPlugin::create(bundle_, id, r);
        if (!plugin) {
            error = r.message;
            return {};
        }
        return std::make_unique<hosting::ClapProcessor>(std::move(plugin));
    }

private:
    std::shared_ptr<hosting::ClapBundle> bundle_;
};

std::shared_ptr<OpenedBinary> openClap(const OpenRequest& request, std::string& error) {
    hosting::ClapResult r;
    auto bundle = hosting::ClapBundle::open(request.binary, r, request.loadFrom);
    if (!bundle) {
        error = r.message;
        return {};
    }
    return std::make_shared<ClapBinary>(std::move(bundle));
}

std::string checkClapId(const std::string&) { return {}; }

// ---- VST3: a class's id is "vst3." and its class id as 32 upper-case hex digits.

#if CAW_PLUGIN_HOSTING_VST3
class Vst3Binary final : public OpenedBinary {
public:
    explicit Vst3Binary(std::shared_ptr<hosting::Vst3Module> module) : module_(std::move(module)) {
        skipped_ = module_->skipped();
        for (const hosting::Vst3ClassInfo& info : module_->classes())
            plugins_.push_back({"vst3." + info.idText(), info.name});
    }
    void* nativeHandle() const noexcept override { return module_->nativeHandle(); }
    std::unique_ptr<hosting::HostedInstance> create(const std::string& id, std::string& error) override {
        const auto& classes = module_->classes();
        const auto it = std::find_if(classes.begin(), classes.end(),
                                     [&](const hosting::Vst3ClassInfo& c) { return "vst3." + c.idText() == id; });
        if (it == classes.end()) {
            error = "the module lists no class " + id;
            return {};
        }
        hosting::Vst3Result r;
        auto plugin = hosting::Vst3Plugin::create(module_, it->cid, r);
        if (!plugin) {
            error = r.message;
            return {};
        }
        return std::make_unique<hosting::Vst3Processor>(std::move(plugin));
    }

private:
    std::shared_ptr<hosting::Vst3Module> module_;
};

std::shared_ptr<OpenedBinary> openVst3(const OpenRequest& request, std::string& error) {
    hosting::Vst3Result r;
    auto module = hosting::Vst3Module::open(request.binary, r, request.loadFrom);
    if (!module) {
        error = r.message;
        return {};
    }
    return std::make_shared<Vst3Binary>(std::move(module));
}
#else
std::shared_ptr<OpenedBinary> openVst3(const OpenRequest&, std::string& error) {
    error = "VST3 hosting is not part of this build";
    return {};
}
#endif

std::string checkVst3Id(const std::string& id) {
    bool hex = id.size() == 5 + 32 && id.rfind("vst3.", 0) == 0;
    for (std::size_t k = 5; hex && k < id.size(); ++k)
        hex = (id[k] >= '0' && id[k] <= '9') || (id[k] >= 'A' && id[k] <= 'F');
    return hex ? std::string() : std::string("The plug-in file lists a malformed VST3 id; it was not loaded.");
}

constexpr bool kVst3Built =
#if CAW_PLUGIN_HOSTING_VST3
    true;
#else
    false;
#endif

const Format kClap{PluginFormat::Clap, scan::Kind::Clap, "clap", "CLAP", true, &openClap, &checkClapId};
const Format kVst3{PluginFormat::Vst3, scan::Kind::Vst3, "vst3", "VST3", kVst3Built, &openVst3, &checkVst3Id};

}  // namespace

const Format& formatOf(PluginFormat format) noexcept {
    switch (format) {
        case PluginFormat::Vst3: return kVst3;
        default: return kClap;
    }
}

}  // namespace caw::formats

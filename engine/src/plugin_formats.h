// The plug-in loader's one seam per hosted format (CLAP, VST3, LV2): open a scanned binary, list its plug-ins, make one, check an id.
#pragma once

// Internal to the loader (plugin_loader.cpp) and PluginFile: everything the loader does that depends on the format
// goes through Format, so the scan from held handles, the trust, the plug-in thread, registration, Isolated and
// exports stay the same code for every format. Opening and creating run on the thread the binary belongs to (the
// loader's plug-in thread, or the isolated host's main thread), as each adapter's header asks.

#include <memory>
#include <string>
#include <vector>

#include "hosted_instance.h"
#include "plugin_loader.h"
#include "scan/policy.h"

namespace caw::lv2 {
struct Bundle;
}

namespace caw::formats {

// One plug-in an opened binary lists: its C.A.W id (the format's own scheme, see Format::checkId), name and vendor.
struct ListedPlugin {
    std::string id, name, vendor;
};

// One opened plug-in binary of a format. Closed (deinit, unloaded) when the last reference goes: the loader's
// OpenBundle and every instance made from it hold one.
class OpenedBinary {
public:
    virtual ~OpenedBinary() = default;
    // The dlopen handle or HMODULE the binary was loaded as (checked against the held file on Windows).
    virtual void* nativeHandle() const noexcept = 0;
    // An instance of the listed plug-in `id` (main thread); null with `error`.
    virtual std::unique_ptr<hosting::HostedInstance> create(const std::string& id, std::string& error) = 0;
    // The plug-ins it lists, in its order, and those it holds that could not be listed, each with its reason.
    const std::vector<ListedPlugin>& plugins() const noexcept { return plugins_; }
    const std::vector<std::string>& skipped() const noexcept { return skipped_; }

protected:
    std::vector<ListedPlugin> plugins_;
    std::vector<std::string> skipped_;
};

// What the scan resolved, for open(): the binary's path, what the system loader opens instead (loadPathOf), the
// bundle folder (or the file's folder), an LV2 bundle's model, and the held file's descriptor (Android loads from
// it: dlopenHeld; -1 on Windows).
struct OpenRequest {
    std::string binary;
    std::string loadFrom;
    std::string root;
    std::shared_ptr<const lv2::Bundle> lv2;
    int loadFd = -1;
};

struct Format {
    PluginFormat format;
    scan::Kind kind;       // what scanPlugin resolves and scans
    const char* id;        // "clap", "vst3", "lv2": the load JSON's "format"
    const char* name;      // "CLAP", "VST3", "LV2": for messages
    bool available;        // built into this engine
    // Opens the scanned binary on the calling thread; null with `error`.
    std::shared_ptr<OpenedBinary> (*open)(const OpenRequest& request, std::string& error);
    // The format's own rule for a listed id (the loader checks the rest: org.caw., registered, twice in the file).
    // Empty when it passes, else the refusal (LoadFailed), naming the id or the rule.
    std::string (*checkId)(const std::string& id);
};

const Format& formatOf(PluginFormat format) noexcept;

}  // namespace caw::formats

// What the plug-in loader asks of any hosted format's instance beyond ModuleProcessor: idle work, restarts and latency.
#pragma once

// Every format adapter's processor (ClapProcessor, Vst3Processor, Lv2Processor) is one, so the loader
// (plugin_loader.cpp) and the isolated host (PluginFile) drive each the same way without knowing its format.
// Every call here is a main-thread call (the thread the instance was made on, see each adapter's header).

#include <cstdint>
#include <string>

#include <caw/module.hpp>

namespace caw::hosting {

class HostedInstance : public ModuleProcessor {
public:
    // The plug-in's own idle work (CLAP's on_main_thread, VST3's requested restarts read, LV2's worker replies off a
    // live run): no restart is done and the descriptor's latency is not changed. Never throws.
    virtual void pluginIdle() noexcept = 0;
    // A restart the plug-in asked for, done (each adapter's header says how). True when one was.
    virtual bool serviceRestart() noexcept = 0;
    // Why the last restart (or an activation after one) left the instance out of the chain (cleared); empty if none.
    virtual std::string takeRestartProblem() = 0;
    // The latency the plug-in reports now (0 while it is inactive); refreshLatency() puts the adapter's in the descriptor.
    virtual uint32_t currentLatency() const noexcept = 0;
    // descriptor().latencyFrames set from the latency the adapter last read (no call into the plug-in). True if changed.
    virtual bool refreshLatency() noexcept = 0;
    // Whether the plug-in asked the host for more main-thread work since the last call (cleared).
    virtual bool askedForMore() noexcept = 0;
    // An offline render's instance (made for an export, never on a device's audio thread): work a format would hand to
    // another thread is done at once in process() instead (LV2's worker), so the render does not depend on timing.
    virtual void runOffline() noexcept {}
    // pluginIdle(), serviceRestart(), then refreshLatency(): the isolated host's whole idle step. True when the
    // descriptor's latency changed.
    bool idle() noexcept {
        pluginIdle();
        serviceRestart();
        return refreshLatency();
    }
};

}  // namespace caw::hosting

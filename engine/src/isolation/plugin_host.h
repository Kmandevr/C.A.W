// The isolated plug-in host process's body (caw_plugin_host): control requests on its main thread, audio on another.
#pragma once

// Built, not wired (CAW_ISOLATED_HOST). The engine starts the host (IsolatedProcessor, isolated_processor.h) with:
//   --region H       the shared region's handle (ShmRegion::createIsolated), attached and checked (attachRegion)
//   --control-in H   the control channel's read end, --control-out H its write end (the same on POSIX)
//   [--wake H]       Windows: the wake event (wake.h); absent elsewhere
//   [--allow-test-faults]  honour TestFault requests (tests only)
// Handles are as HostProcess::childHandleText writes them. It loads only C.A.W components (caw_component.h) for now,
// through the same ModuleRegistry path as a Trusted load, inside this process. It exits when the control channel
// closes (the engine is gone), after Shutdown, or with code 2 on a malformed frame or bad arguments.
namespace caw::isolation {

int runPluginHost(int argc, char** argv);

}  // namespace caw::isolation

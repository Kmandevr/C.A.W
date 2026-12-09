// The isolated plug-in host process's body (caw_plugin_host): control requests on its main thread, audio on another.
#pragma once

// CAW_ISOLATED_HOST; the loader's Isolated loads run here (isolated_module.h). The engine starts the host
// (IsolatedProcessor, isolated_processor.h) with:
//   --region H       the shared region's handle (ShmRegion::createIsolated), attached and checked (attachRegion)
//   --control-in H   the control channel's read end, --control-out H its write end (the same on POSIX)
//   [--wake H]       Windows: the wake event (wake.h); absent elsewhere
//   [--allow-test-faults]  honour TestFault requests (tests only)
//   [--test-mode M]  tests only, with --allow-test-faults: hang-load, nul-load-error, scribble-header, bad-describe or
//                    huge-state
// Handles are as HostProcess::childHandleText writes them. It loads only C.A.W components (caw_component.h) for now,
// through the same ModuleRegistry path as a Trusted load, inside this process. It describes the component (Describe),
// saves and loads its state in chunks, and applies Parameter ring events from their frame with the descriptor's
// smoothing (one ParameterResolver per parameter, buffers made at Prepare: nothing allocates on its audio thread). When no block has come for 50 ms its
// audio loop backs off to sleeps of up to 2 ms (Waiter::setIdleBackoff). It exits when the control channel
// closes (the engine is gone), after Shutdown, or with code 2 on a malformed frame or bad arguments.
namespace caw::isolation {

int runPluginHost(int argc, char** argv);

}  // namespace caw::isolation

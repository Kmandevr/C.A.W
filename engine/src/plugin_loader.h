// Opens third-party CLAP and VST3 plug-ins under the user's trust and registers each with the engine (CMake CAW_PLUGIN_HOSTING).
#pragma once

// The Trusted path of plug-in hosting (docs/engine.md, "CLAP and VST3 plug-in hosting"). load() takes the trust the
// user gave one file (there is no default: Blocked never opens it, Isolated is refused until the isolated host is
// wired), reads every file the plug-in loads through a handle it keeps open (component_file.h), runs the pre-load
// scan on those bytes with the third-party profile (scan::scanPlugin, policy.h Host::Plugin) and refuses a blocking
// verdict before anything of the file runs; then it opens the file from the same handle, lists every plug-in in it
// and registers each with Engine::registerForeignComponent under that one trust. A project names a plug-in by its
// id: a CLAP plug-in's own id (one in C.A.W's org.caw. namespace, or already registered, refuses the whole file),
// a VST3 class "vst3." and its class id in hex. State is the project's component "state"/"stateVersion".
//
// Threads: the loader owns one plug-in main thread (made at the first load). Opening, creating, activating,
// deactivating, state, idle work and destroying an instance, and closing the file, all run there; a caller on any
// other thread waits for it. process() and reset() run on the caller's (audio) thread, unchanged. The plug-in
// thread never takes the engine's control lock, so a control-thread caller holding it can wait for it. A plug-in's
// main-thread requests (CLAP's request_callback, VST3's restarts) are served there every 50 ms; idle() is the
// control thread's pump: the same idle work without the control lock, then, when a latency changed, the
// descriptors and the delay compensation under it (Engine::idleForeignComponents).
//
// Loading from what was scanned: on Linux the binary and every scanned library something in the bundle needs are
// opened as /proc/self/fd/N (glibc then matches the binary's needed libraries by soname to those already loaded);
// on Windows from the final path of each held handle (which denies writers, renames and deletes), the plug-in's
// folder left out of the DLL search, the folder listed again before loading, and the loaded module's file checked
// to be the held file. A needed library that is neither a system library nor scanned, or a search path outside the
// bundle, refuses the file (UnsafeDependency).
//
// Only built with CMake CAW_PLUGIN_HOSTING (CAW_PLUGIN_LOADER is then defined for everything linking caw_core); the
// VST3 half also needs CAW_VST3. Without it the C API answers CAW_PLUGIN_ERROR_UNAVAILABLE.

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "module_registry.h"
#include "scan/plugin_scan.h"

namespace caw {

class Engine;

enum class PluginFormat : uint8_t { Clap, Vst3 };

// The C API's errorCode values (caw.h CAW_PLUGIN_ERROR_*); the first ones are ModuleLoadError's numbers.
enum class PluginLoadError : uint8_t {
    None = 0,
    Blocked = 1,               // the user's trust for the file is Blocked: nothing was read or opened
    IsolationUnavailable = 2,  // Isolated: the isolated host is not wired yet
    InvalidArgument = 3,
    LoadFailed = 4,            // the file could not be read, resolved, opened, or no plug-in in it could be made
    DuplicateId = 10,          // a plug-in's id is already registered (another file, a component, a built-in)
    ScanBlocked = 11,          // the pre-load scan's verdict blocks the file: it was never opened
    Unavailable = 12,          // this engine was built without plug-in hosting (or, for VST3, without CAW_VST3)
    ReservedId = 13,           // a CLAP plug-in's id is in C.A.W's own org.caw. namespace
    InUse = 14,                // unload: an instance of one of its plug-ins still lives (in a project, or retiring)
    NotLoaded = 15,            // unload: no file loaded by that path or SHA-256
    AlreadyLoaded = 16,        // load: that path is loaded already (unload it first)
    UnsafeDependency = 17,     // a library it needs, or a search path, would come from outside what was scanned
};

struct LoadedPlugin {
    std::string id, name, role, format;  // role: "instrument", "effect", "analyzer", "utility"; format "clap", "vst3"
    uint32_t latency = 0;                // frames, as the plug-in reported it once activated at the engine's rate
};

struct PluginLoadResult {
    bool ok = false;
    PluginLoadError error = PluginLoadError::None;
    std::string message;
    std::string sha256;       // the plug-in binary's (set once it was read)
    std::string scanVerdict;  // "clean", "notice", "warning", "blocked" (set once scanned)
    std::vector<LoadedPlugin> plugins;
    std::vector<std::string> skipped;  // plug-ins of the file that could not be made, each with its reason
};

struct PluginUnloadResult {
    bool ok = false;
    PluginLoadError error = PluginLoadError::None;
    std::string message;
    std::vector<std::string> removed;  // the ids no longer registered
};

class PluginLoader {
public:
    explicit PluginLoader(Engine& engine);
    ~PluginLoader();
    PluginLoader(const PluginLoader&) = delete;
    PluginLoader& operator=(const PluginLoader&) = delete;

    static bool vst3Available() noexcept;  // built with CAW_VST3 as well

    // Control thread (any thread but the audio thread); serialised with unload and idle.
    PluginLoadResult load(const std::string& path, PluginFormat format, NativeModuleTrust trust);
    // Removes every plug-in of the file loaded from `pathOrSha256` (the path as load was given it, or the binary's
    // SHA-256), all or none: refused while any instance of one of them lives. The file closes with the last
    // instance (here, when none lives).
    PluginUnloadResult unload(const std::string& pathOrSha256);
    // The control thread's pump: every live instance's idle work on the plug-in thread, under the engine's control
    // lock, then the delay compensation again when a latency changed. Returns how many instances' latency changed.
    uint32_t idle();

    // Tests: live instances of every file this loader opened (they may outlive the loader).
    std::size_t liveInstances() const;

    struct Impl;

private:
    std::unique_ptr<Impl> impl_;
};

// Whether every library the scanned files need can be taken from what was scanned: each needed library is a
// system library (scan::isSystemLibrary) or, by its ELF soname or PE file name, one of the bundle's scanned
// libraries, and every ELF search path (DT_RPATH, DT_RUNPATH: $ORIGIN-relative or absolute) stays inside the
// plug-in's folder or bundle. `preload` gets the indices into s.siblings of the scanned libraries something needs
// (the loader opens those from their held handles before the binary). False with `why` otherwise.
bool pluginDependenciesLoadable(const scan::PluginScan& s, std::string& why, std::vector<std::size_t>& preload);

// The C API's JSON for each (jsonEscape'd text; always valid UTF-8).
std::string pluginLoadJson(const PluginLoadResult& result);
std::string pluginUnloadJson(const PluginUnloadResult& result);

}  // namespace caw

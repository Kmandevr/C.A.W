// Control-thread registry for native module factories, explicitly trusted component libraries and foreign (hosted) processors.
#pragma once

#include <cstddef>
#include <cstdint>
#include <atomic>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "module.h"

namespace caw {

using ModuleFactory = ModuleProcessor* (*)() noexcept;
using ModuleDestroy = void (*)(ModuleProcessor*) noexcept;
// Makes an instance of a foreign registration (ModuleRegistry::addForeign) from its owner; null on failure. The
// instance keeps a copy of `owner` until it is destroyed: that copy is what keeps the entry from being removed under
// it, and create() refuses an instance that took none. The copy must be the instance's first member (destroyed last)
// or be released last in its destructor, so nothing of the instance runs after the owner may be freed.
using ForeignCreate = std::unique_ptr<ModuleProcessor> (*)(const std::shared_ptr<void>& owner) noexcept;
// How a foreign registration is lent to an offline render (ModuleRegistry::lend, API 60): given the registry's owner
// of the entry, the lent copy's owner (that same owner, shared, so the entry can't be removed while the render holds
// it; or a description of the render's own, as an Isolated plug-in's), its descriptor (living as long as that owner)
// and the create its instances are made with. A null owner, descriptor or create: not lent. Called under the lending
// engine's control lock; it must not call into the engine.
struct ForeignLoan {
    std::shared_ptr<void> owner;
    const ModuleDescriptor* descriptor = nullptr;
    ForeignCreate create = nullptr;
};
using ForeignLend = ForeignLoan (*)(const std::shared_ptr<void>& owner) noexcept;

// A processor that takes its parameters' starting values before activate (an isolated component's host gets them
// before its first block, so nothing ramps from the defaults): a chain calls it on the control thread with every
// value, constrained, in descriptor order. Engine-internal; not part of the SDK.
class InitialParameters {
public:
    virtual ~InitialParameters() = default;
    virtual void setInitialParameters(const double* values, uint32_t count) noexcept = 0;
};

// A foreign instance (ForeignCreate) that shows the owner copy it holds, so create checks directly that it holds the
// registration's owner (the same control block) instead of comparing use_count() before and after, which another
// thread copying or releasing the owner meanwhile would upset. An Isolated instance has it. Engine-internal.
class HeldForeignOwner {
public:
    virtual ~HeldForeignOwner() = default;
    virtual const std::shared_ptr<void>& heldForeignOwner() const noexcept = 0;
};

enum class NativeModuleTrust : uint8_t {
    Blocked = 0,
    Isolated = 1,
    Trusted = 2,
};

enum class ModuleLoadError : uint8_t {
    None,
    Blocked,
    IsolationUnavailable,
    InvalidArgument,
    LoadFailed,
    MissingEntryPoint,   // no caw_get_component_v3 export, or it returned nothing
    IncompatibleAbi,     // another C interface version, or structs smaller than this interface's
    IncompleteTable,     // a required function pointer is missing
    InvalidDescriptor,
    ComponentIdMismatch,
    DuplicateId,
    ScanBlocked,         // the pre-load scan refused the file before it was opened (src/scan/, message says why)
};

struct ModuleLoadResult {
    ModuleLoadResult() = default;
    ModuleLoadResult(bool ok, ModuleLoadError code, std::string id, std::string text, std::string sha = {},
                     std::string verdict = {}, bool grace = false)
        : success(ok), error(code), componentId(std::move(id)), message(std::move(text)), sha256(std::move(sha)),
          scanVerdict(std::move(verdict)), graceApplied(grace) {}
    bool success = false;
    ModuleLoadError error = ModuleLoadError::None;
    std::string componentId;
    std::string message;
    // The pre-load scan of the file (set once it ran): its SHA-256, its verdict ("clean", "notice", "warning",
    // "blocked"), and whether the legacy grace turned a block into warnings.
    std::string sha256;
    std::string scanVerdict;
    bool graceApplied = false;
};

struct NativeLibrary;
struct ComponentFile;  // a component file held open from the scan to the load
struct LoadedComponent;  // a component's C table plus the engine-owned copy of its descriptor

struct ModuleRegistration {
    const ModuleDescriptor* descriptor = nullptr;
    ModuleFactory factory = nullptr;
    ModuleDestroy destroy = nullptr;
    std::shared_ptr<NativeLibrary> library;
    std::shared_ptr<const LoadedComponent> component;  // set for dynamically loaded components
    bool internal = false;  // addInternal: never listed
    // Set for a foreign registration (addForeign): the registry's reference to its owner (each instance holds a
    // copy, so use_count() - 1 is the live instances) and the function that makes an instance.
    std::shared_ptr<void> foreignOwner{};
    ForeignCreate foreignCreate = nullptr;
    // A foreign registration that may be lent to offline renders (addForeign's `lend`: a hosted plug-in's, Trusted or
    // Isolated); null: never lent, nor withheld.
    ForeignLend foreignLend = nullptr;
    // A C.A.W component loaded Isolated (loadSharedLibrary, CAW_ISOLATED_HOST): a foreign entry the registry itself
    // made, so unload and a rebuild (replace) treat it as a loaded library's, and removeForeign leaves it alone.
    bool isolated = false;
    // Lending (API 58): set (true) once the user withdrew the loaded component (withhold: Blocked, or its trust
    // changed or forgotten) or it was unloaded. Shared with every lent copy (lend), so lend never lends it again and a
    // render that borrowed it before refuses to make an instance of it (`lent` marks such a copy; the live entry's
    // own instances are not refused, so playback lets it go only when the project stops using it). Made at the first
    // lend or withhold, under the owning engine's lock; a reload (replace) starts a new one.
    mutable std::shared_ptr<std::atomic<bool>> withdrawn{};
    bool lent = false;
};

// A live engine's loaded components lent to an offline render's engine (ModuleRegistry::lend and borrow): copies of
// their registrations, each sharing its library or isolated description, so the libraries stay loaded while it lives.
using LentComponents = std::shared_ptr<const std::vector<ModuleRegistration>>;
// A registration's withdrawn flag (ModuleRegistration::withdrawn), handed back by removeForeign and restored by
// addForeign when a removal is rolled back.
using WithdrawnFlag = std::shared_ptr<std::atomic<bool>>;

// The id of the first of `lent` withdrawn since it was lent (Blocked, trust changed or forgotten, unloaded); empty
// when none. Any thread: a render checks it between chunks and fails "not loaded" (API 60).
std::string withdrawnLentId(const LentComponents& lent) noexcept;

class ModuleRegistry {
public:
    // Static registrations use host-side delete. Dynamic components must export their own destroy function.
    bool add(const ModuleDescriptor& descriptor, ModuleFactory factory, ModuleDestroy destroy = nullptr);
    // An engine-internal built-in (the test signal, org.caw.test.osc): found and created by id like any other,
    // but left out of builtinComponents(), so hosts never list it in a browser or the Library.
    bool addInternal(const ModuleDescriptor& descriptor, ModuleFactory factory);
    // A merged device (fx_merged.h) that reuses an old built-in's id: replaces that static registration in place
    // (its place in builtinComponents() kept), else adds it. Never replaces a loaded library's component.
    bool replaceBuiltin(const ModuleDescriptor& descriptor, ModuleFactory factory);
    // An old built-in a merged device retired (fx_merged.h): its static registration is set aside, so it is no
    // longer found, created or listed (a project naming it is migrated first). Never a loaded library's component.
    bool retireBuiltin(std::string_view id);
    // Registers the retired built-ins again, after the others (tests only: they compare a merged device's variant
    // with the old effect it replaces, as it ran before; no host calls it).
    void restoreRetired();

    // Trust is mandatory. Blocked never opens the library. Isolated never opens it in this process: in a build with
    // CAW_ISOLATED_HOST it is scanned here as below, then the isolated host (caw_plugin_host) loads and describes it,
    // and the entry's instances each run in a host of their own (isolation/isolated_module.h); without the option, or
    // where the platform cannot seal the shared region, Isolated is refused (IsolationUnavailable).
    // Trusted: the library must export caw_get_component_v3 (caw_component.h); its descriptor is copied into
    // engine-owned storage and validated before anything else of it runs.
    // With `replace`, a component already loaded under the id is replaced by the new build (a rebuild):
    // instances made before keep the old library loaded until they are destroyed. A rebuild must have a
    // new file name: the system loader returns the already-loaded library for the same path.
    // Before the library is opened (opening runs its constructors) the file is scanned (src/scan/, the verdict
    // cached by SHA-256): a blocked verdict refuses the load (ScanBlocked); warnings load. The scan reads the open
    // file the loader then loads from (Linux /proc/self/fd/N, Android ANDROID_DLEXT_USE_LIBRARY_FD, Windows a
    // handle that denies writers), so the file can't be swapped in between. `legacySha256` is the app's
    // CAW_LOAD_LEGACY_GRACE: the SHA-256 (hex) of the file the user trusted before 1.0.7; another file is refused.
    // `requiredSha256` (hex; the isolated host's Load): the file must be exactly that one, checked on the scanned
    // bytes before it is opened; another is refused (LoadFailed).
    ModuleLoadResult loadSharedLibrary(const std::string& path, std::string_view expectedId, NativeModuleTrust trust,
                                       bool replace = false, std::string_view legacySha256 = {},
                                       std::string_view requiredSha256 = {});
    // A foreign registration: a processor made outside the C component interface, by a loader that owns what it
    // runs (a hosted plug-in's open bundle). `owner` stays alive while the entry or any instance of it does;
    // `descriptor` lives at least as long as `owner`. Listed, created and unloaded as a loaded component
    // (isLoadedComponent, loadedComponents), but removed only by removeForeign, never by unload (the loader keeps
    // its own bookkeeping). Refused: a null owner or create (InvalidArgument), an invalid
    // descriptor or an id in the reserved org.caw. namespace (InvalidDescriptor), an id already registered
    // (DuplicateId). Control thread only, under the lock that guards the registry (Engine::ctl_).
    // `lend` (API 60; null: never lent) is how lend() lends the entry to an offline render (ForeignLend). `withdrawn`:
    // the flag removeForeign handed back, when a removal is undone (a withheld entry stays withheld, and copies lent
    // before keep following it); null starts without one.
    ModuleLoadResult addForeign(const ModuleDescriptor& descriptor, std::shared_ptr<void> owner, ForeignCreate create,
                                ForeignLend lend = nullptr, WithdrawnFlag withdrawn = nullptr);
    // Removes a foreign registration: false while an instance still holds it, or a render still holds a lent copy
    // sharing its owner, or for another kind of entry (an Isolated load's included: unload removes that). Renders that
    // borrowed it before then make no new instance of it, as after unload. With `keep`, its withdrawn flag is handed
    // back there instead of set: the caller sets it once the removal stands, or gives it back to addForeign.
    bool removeForeign(std::string_view id, WithdrawnFlag* keep = nullptr);
    // Unloads a loaded library's component, Trusted or Isolated (never another foreign registration); false while a
    // created processor holds it.
    bool unload(std::string_view id);

    // The loaded libraries' components named in `ids`, Trusted and Isolated, under the trust they were loaded with: for
    // an offline render of this engine's project (an export, stems, freeze) to borrow. A Trusted entry is shared by
    // reference (its library stays loaded while the result lives, and unload of it is refused meanwhile); an Isolated
    // one is lent as a description of its own (isolation::copyIsolatedComponent: never the live entry's owner; a load
    // timeout the live entry had is carried into it). A foreign registration with a lend hook (a hosted plug-in's,
    // API 60) is lent as its ForeignLend says: a Trusted plug-in shares the entry's owner (the open file stays open, and
    // its removal is refused, until the render ends), an Isolated one a description of its own as above. A withheld or
    // unloaded entry is not lent, nor a foreign one without a hook. Null when nothing is lent.
    LentComponents lend(const std::vector<std::string>& ids) const;
    // The user withdrew loaded component or plug-in `id` (Blocked, or its trust changed or forgotten): it is never lent
    // again, and renders that borrowed it make no new instance of it. It stays loaded for the live engine's instances.
    // False when no loaded (Trusted or Isolated) component or lendable plug-in has that id.
    bool withhold(std::string_view id);
    // Adds what another registry lent (lend()): nothing is opened or loaded again, and the trust stays the one the
    // user chose. An id this registry already has is skipped, and so is any registration lend() did not make.
    void borrow(const LentComponents& lent);

    const ModuleDescriptor* find(std::string_view id) const noexcept;
    // Whether create(id) makes a dynamically loaded (third-party) component or a foreign one, not a built-in.
    bool isLoadedComponent(std::string_view id) const noexcept;
    // True for a statically registered (built-in or internal) component, false for a loaded library's, a foreign
    // registration's or an unknown id.
    bool isBuiltin(std::string_view id) const noexcept;
    // Descriptors of the dynamically loaded components and foreign registrations, in load order.
    std::vector<const ModuleDescriptor*> loadedComponents() const;
    // Descriptors of the statically registered (built-in) components, in registration order; internal ones
    // (addInternal) are left out.
    std::vector<const ModuleDescriptor*> builtinComponents() const;
    // A new instance. A loaded component's instance is not yet activated: the host calls
    // activate(sampleRate, maxFrames) before processing and destroys it off the audio thread.
    std::unique_ptr<ModuleProcessor> create(std::string_view id) const noexcept;
    // A mono-in, mono-out component that declares kDomainPerChannel, run as dual mono (#120 layout rules): one
    // instance per channel behind a stereo descriptor (the same id, parameters and timing; ports "in" and "out"
    // stereo, domains whole). Both instances get the same parameters; state saves and loads the left one's and
    // loads it into both. Null for any other component.
    std::unique_ptr<ModuleProcessor> createDualMono(std::string_view id) const noexcept;
    std::size_t size() const noexcept { return registrations_.size(); }

private:
    // Opens a scanned library and registers its component (the rest of loadSharedLibrary).
    ModuleLoadResult openScanned(const std::string& path, ComponentFile& file, std::string_view expectedId,
                                 bool replace);
    // Has the isolated host describe a scanned library and registers it (the rest of an Isolated load).
    ModuleLoadResult registerIsolated(const std::string& path, std::string_view expectedId, bool replace,
                                      const std::string& sha256);
    std::vector<ModuleRegistration> registrations_;
    std::vector<ModuleRegistration> retired_;  // retireBuiltin: never found, created or listed
};

// One descriptor as JSON for hosts (the app): identity, role, timing, ports, parameters with their
// choices and capability flags, and UI controls. Field names are stable (snake_case).
std::string moduleDescriptorJson(const ModuleDescriptor& descriptor);

}  // namespace caw

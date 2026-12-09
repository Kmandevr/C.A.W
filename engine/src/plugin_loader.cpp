// The Trusted plug-in loader: scan from a held handle, open on the plug-in main thread, register each plug-in with the engine.
#include "plugin_loader.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <map>
#include <mutex>
#include <new>
#include <thread>
#include <utility>

#if defined(__linux__) && !defined(__ANDROID__)
#include <dlfcn.h>
#endif

#include "clap_plugin.h"
#include "clap_processor.h"
#include "component_file.h"
#include "engine.h"
#include "json.h"
#include "scan/plugin_scan.h"
#include "scan/scan.h"
#if CAW_PLUGIN_HOSTING_VST3
#include "vst3_plugin.h"
#include "vst3_processor.h"
#endif

namespace caw {

namespace {

constexpr uint32_t kProbeFrames = 1024;  // the block size a plug-in is activated with once, to read its latency

class HostedProcessor;

// The plug-in main thread: runs what it is given, one call at a time, and every 50 ms the live instances' own idle
// work (CLAP's on_main_thread, VST3's restarts). run() waits for the call; on the thread itself it runs inline.
class PluginThread {
public:
    PluginThread() : thread_([this] { loop(); }) {}
    ~PluginThread() {
        {
            std::lock_guard<std::mutex> lock(m_);
            stop_ = true;
        }
        wake_.notify_all();
        if (here()) thread_.detach();  // never: the last reference is dropped off this thread (see OpenBundle)
        else thread_.join();
    }
    PluginThread(const PluginThread&) = delete;
    PluginThread& operator=(const PluginThread&) = delete;

    bool here() const noexcept { return std::this_thread::get_id() == thread_.get_id(); }

    template <class F>
    void run(F&& f) {
        if (here()) {
            f();
            return;
        }
        using Fn = std::remove_reference_t<F>;
        Task task{[](void* c) { (*static_cast<Fn*>(c))(); }, &f, false};
        std::unique_lock<std::mutex> lock(m_);
        queue_.push_back(&task);
        wake_.notify_all();
        done_.wait(lock, [&] { return task.done; });
    }

    // Plug-in thread only: the instances alive now (HostedProcessor adds and removes itself there).
    std::vector<HostedProcessor*> live;

private:
    struct Task {
        void (*call)(void*);
        void* context;
        bool done;
    };
    void loop();

    std::mutex m_;
    std::condition_variable wake_, done_;
    std::deque<Task*> queue_;
    bool stop_ = false;
    std::thread thread_;  // last: started once everything it uses exists
};

// The deep copy of a descriptor the registry keeps for a plug-in (its string_views point into these).
struct OwnedDescriptor {
    ModuleDescriptor d;
    std::deque<std::string> strings;
    std::vector<PortDescriptor> ports;
    std::vector<ParameterDescriptor> parameters;
    std::deque<std::vector<std::string_view>> choices;
    std::vector<UiControlDescriptor> ui;

    std::string_view keep(std::string_view s) { return s.empty() ? std::string_view{} : strings.emplace_back(s); }
    void copy(const ModuleDescriptor& from) {
        d = from;
        d.id = keep(from.id);
        d.name = keep(from.name);
        d.customUiId = keep(from.customUiId);
        for (uint32_t i = 0; i < from.portCount; ++i) {
            PortDescriptor p = from.ports[i];
            p.id = keep(p.id);
            ports.push_back(p);
        }
        for (uint32_t i = 0; i < from.parameterCount; ++i) {
            ParameterDescriptor p = from.parameters[i];
            p.id = keep(p.id);
            p.name = keep(p.name);
            p.unit = keep(p.unit);
            p.group = keep(p.group);
            if (p.choices && p.choiceCount) {
                std::vector<std::string_view>& c = choices.emplace_back();
                for (uint32_t k = 0; k < p.choiceCount; ++k) c.push_back(keep(p.choices[k]));
                p.choices = c.data();
            }
            parameters.push_back(p);
        }
        for (uint32_t i = 0; i < from.uiControlCount; ++i) {
            UiControlDescriptor u = from.uiControls[i];
            u.id = keep(u.id);
            u.label = keep(u.label);
            u.parameterId = keep(u.parameterId);
            ui.push_back(u);
        }
        d.ports = ports.empty() ? nullptr : ports.data();
        d.parameters = parameters.empty() ? nullptr : parameters.data();
        d.uiControls = ui.empty() ? nullptr : ui.data();
        // An instance reports its latency once activated; the registered descriptor is an instance's before that.
        d.latencyFrames = 0;
    }
};

// One loaded file: the handles its scan read (kept open while it is loaded), the open bundle or module and the
// plug-in thread it belongs to. Closed on that thread when the last of its plug-ins' entries and instances goes.
struct OpenBundle {
    std::shared_ptr<PluginThread> thread;  // first: destroyed last, after the bundle closed on it
    PluginFormat format = PluginFormat::Clap;
    std::string path, sha256;
    std::vector<std::unique_ptr<ComponentFile>> files;  // the binary first, then the bundle's other libraries
    std::string loadFrom;                               // what the system loader opened ("" = the path)
    std::shared_ptr<hosting::ClapBundle> clap;
#if CAW_PLUGIN_HOSTING_VST3
    std::shared_ptr<hosting::Vst3Module> vst3;
#endif

    ~OpenBundle() {
        if (thread) {
            try {
                thread->run([this] {
                    clap.reset();
#if CAW_PLUGIN_HOSTING_VST3
                    vst3.reset();
#endif
                });
            } catch (...) {
            }
        }
#if defined(__linux__) && !defined(__ANDROID__)
        // As the registry does for a component: glibc may keep a library loaded after dlclose, and then its name
        // /proc/self/fd/N stays taken; closing N would let the next file opened get N and dlopen hand back this
        // library by that name. Keep N open while it stays loaded.
        if (!loadFrom.empty() && !files.empty()) {
            if (void* still = dlopen(loadFrom.c_str(), RTLD_NOW | RTLD_NOLOAD)) {
                dlclose(still);
                files.front()->fd = -1;
            }
        }
#endif
    }
};

// One registered plug-in: the registry's owner for its entry (each instance keeps a copy).
struct PluginEntry {
    std::shared_ptr<OpenBundle> bundle;
    std::string clapId;
#if CAW_PLUGIN_HOSTING_VST3
    hosting::Vst3ClassId cid{};
#endif
    OwnedDescriptor descriptor;
};

// Makes the adapter's processor of `entry` (plug-in thread). Null when the plug-in refuses.
std::unique_ptr<ModuleProcessor> makeInner(PluginEntry& entry, hosting::ClapProcessor*& clap, void*& vst3,
                                           std::string& error) {
    clap = nullptr;
    vst3 = nullptr;
    if (entry.bundle->clap) {
        hosting::ClapResult r;
        auto plugin = hosting::ClapPlugin::create(entry.bundle->clap, entry.clapId, r);
        if (!plugin) {
            error = r.message;
            return {};
        }
        auto p = std::make_unique<hosting::ClapProcessor>(std::move(plugin));
        clap = p.get();
        return p;
    }
#if CAW_PLUGIN_HOSTING_VST3
    if (entry.bundle->vst3) {
        hosting::Vst3Result r;
        auto plugin = hosting::Vst3Plugin::create(entry.bundle->vst3, entry.cid, r);
        if (!plugin) {
            error = r.message;
            return {};
        }
        auto p = std::make_unique<hosting::Vst3Processor>(std::move(plugin));
        vst3 = p.get();
        return p;
    }
#endif
    error = "the file is closed";
    return {};
}

// A hosted plug-in instance as the engine sees it: the adapter's processor, with every main-thread call taken to
// the plug-in thread. Audio-thread calls go straight through.
class HostedProcessor final : public ModuleProcessor {
public:
    HostedProcessor(std::shared_ptr<void> owner, PluginEntry& entry) : owner_(std::move(owner)), entry_(entry) {}
    ~HostedProcessor() override {
        if (!inner_) return;
        try {
            thread().run([this] {
                auto& live = thread().live;
                live.erase(std::remove(live.begin(), live.end(), this), live.end());
                inner_.reset();  // ClapPlugin / Vst3Plugin: stop, deactivate, destroy (main thread)
            });
        } catch (...) {
        }
    }

    // Caller's thread (the registry's create): the instance, made on the plug-in thread.
    bool make() {
        thread().run([this] {
            try {
                std::string error;
                inner_ = makeInner(entry_, clap_, vst3_, error);
                if (inner_) thread().live.push_back(this);
            } catch (...) {
                inner_.reset();
            }
        });
        return inner_ != nullptr;
    }

    const ModuleDescriptor& descriptor() const noexcept override { return inner_->descriptor(); }
    bool usesProcessPorts() const noexcept override { return inner_->usesProcessPorts(); }
    bool processPorts(const ProcessBlock& block) noexcept override { return inner_->processPorts(block); }
    using ModuleProcessor::process;
    bool process(const AudioProcessBlock& block) noexcept override { return inner_->process(block); }
    void reset() noexcept override { inner_->reset(); }
    bool quiet() const noexcept override { return inner_->quiet(); }
    uint32_t readDisplay(float* out, uint32_t max) const noexcept override { return inner_->readDisplay(out, max); }
    uint32_t stateVersion() const noexcept override { return inner_->stateVersion(); }

    bool activate(double sampleRate, uint32_t maxFrames) noexcept override {
        bool ok = false;
        onThread([&] { ok = inner_->activate(sampleRate, maxFrames); });
        return ok;
    }
    void deactivate() noexcept override {
        onThread([&] { inner_->deactivate(); });
    }
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override {
        bool ok = false;
        written = 0;
        onThread([&] { ok = inner_->saveState(destination, capacity, written); });
        return ok;
    }
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override {
        bool ok = false;
        onThread([&] { ok = inner_->loadState(source, size, version); });
        return ok;
    }

    // Plug-in thread: the plug-in's own idle work (served every 50 ms).
    void pluginIdle() noexcept {
        try {
            if (clap_) clap_->plugin().idle();
#if CAW_PLUGIN_HOSTING_VST3
            if (vst3_) static_cast<hosting::Vst3Processor*>(vst3_)->plugin().idle();
#endif
        } catch (...) {
        }
    }
    // Plug-in thread, under the engine's control lock: the processor's idle; true when its latency changed.
    bool processorIdle() noexcept {
        if (clap_) return clap_->idle();
#if CAW_PLUGIN_HOSTING_VST3
        if (vst3_) return static_cast<hosting::Vst3Processor*>(vst3_)->idle();
#endif
        return false;
    }

private:
    PluginThread& thread() const noexcept { return *entry_.bundle->thread; }
    template <class F>
    void onThread(F&& f) const noexcept {
        try {
            thread().run(f);
        } catch (...) {  // the queue could not take the call (out of memory): the call fails
        }
    }

    std::shared_ptr<void> owner_;  // first member: destroyed last (ForeignCreate's contract)
    PluginEntry& entry_;
    std::unique_ptr<ModuleProcessor> inner_;
    hosting::ClapProcessor* clap_ = nullptr;
    void* vst3_ = nullptr;  // hosting::Vst3Processor*, with CAW_PLUGIN_HOSTING_VST3
};

void PluginThread::loop() {
    std::unique_lock<std::mutex> lock(m_);
    for (;;) {
        const bool woken = wake_.wait_for(lock, std::chrono::milliseconds(50), [&] { return stop_ || !queue_.empty(); });
        if (!queue_.empty()) {
            Task* task = queue_.front();
            queue_.pop_front();
            lock.unlock();
            try {
                task->call(task->context);
            } catch (...) {
            }
            lock.lock();
            task->done = true;
            done_.notify_all();
            continue;
        }
        if (stop_) return;
        if (!woken) {
            lock.unlock();
            for (HostedProcessor* p : live) p->pluginIdle();
            lock.lock();
        }
    }
}

std::unique_ptr<ModuleProcessor> createHosted(const std::shared_ptr<void>& owner) noexcept {
    try {
        auto* entry = static_cast<PluginEntry*>(owner.get());
        auto p = std::make_unique<HostedProcessor>(owner, *entry);
        if (!p->make()) return {};
        return p;
    } catch (...) {
        return {};
    }
}

const char* roleName(ModuleRole role) noexcept {
    switch (role) {
        case ModuleRole::Instrument: return "instrument";
        case ModuleRole::Effect: return "effect";
        case ModuleRole::Analyzer: return "analyzer";
        default: return "utility";
    }
}

std::string lowerHex(std::string s) {
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

PluginLoadResult fail(PluginLoadError error, std::string message) {
    PluginLoadResult r;
    r.error = error;
    r.message = std::move(message);
    return r;
}

}  // namespace

struct PluginLoader::Impl {
    explicit Impl(Engine& e) : engine(e) {}
    Engine& engine;
    std::mutex m;  // load, unload and idle, one at a time
    std::shared_ptr<PluginThread> thread;
    struct Loaded {
        std::string path, sha256;
        std::vector<std::shared_ptr<PluginEntry>> entries;
    };
    std::vector<Loaded> loaded;
};

PluginLoader::PluginLoader(Engine& engine) : impl_(std::make_unique<Impl>(engine)) {}
PluginLoader::~PluginLoader() = default;

bool PluginLoader::vst3Available() noexcept {
#if CAW_PLUGIN_HOSTING_VST3
    return true;
#else
    return false;
#endif
}

PluginLoadResult PluginLoader::load(const std::string& path, PluginFormat format, NativeModuleTrust trust) try {
    // The trust first: Blocked reads nothing, Isolated is not wired; nothing else is a choice.
    if (trust == NativeModuleTrust::Blocked)
        return fail(PluginLoadError::Blocked, "The plug-in is blocked by the user's trust setting; it was not read.");
    if (trust == NativeModuleTrust::Isolated)
        return fail(PluginLoadError::IsolationUnavailable,
                    "Isolated plug-in hosting is not available yet; choose Trusted explicitly or keep the plug-in Blocked.");
    if (trust != NativeModuleTrust::Trusted)
        return fail(PluginLoadError::InvalidArgument, "Unknown plug-in trust level.");
    if (path.empty()) return fail(PluginLoadError::InvalidArgument, "A plug-in path is required.");
    if (format == PluginFormat::Vst3 && !vst3Available())
        return fail(PluginLoadError::Unavailable, "VST3 hosting is not part of this build.");

    Impl& s = *impl_;
    std::lock_guard<std::mutex> lock(s.m);
    for (const Impl::Loaded& l : s.loaded)
        if (l.path == path) return fail(PluginLoadError::AlreadyLoaded, "This plug-in file is loaded already.");

    // The scan reads every file through a handle that stays open: the binary is then loaded from its handle.
    auto bundle = std::make_shared<OpenBundle>();
    bundle->format = format;
    bundle->path = path;
    std::map<std::string, ComponentFile*> held;
    const scan::PluginFileReader reader = [&](const std::string& file) {
        scan::FileScan f;
        auto handle = std::make_unique<ComponentFile>();
        std::vector<uint8_t> bytes;
        bool tooLarge = false;
        if (!handle->open(file, f.error) || !handle->read(scan::Limits{}.maxFileBytes, bytes, tooLarge, f.error))
            return f;
        f = scan::scanBytes(file, std::move(bytes), tooLarge);
        held[file] = handle.get();
        bundle->files.push_back(std::move(handle));
        return f;
    };
    const scan::PluginScan scanned =
        scan::scanPlugin(path, format == PluginFormat::Clap ? scan::Kind::Clap : scan::Kind::Vst3, {}, reader);
    if (!scanned.ok()) {
        PluginLoadResult r = fail(PluginLoadError::LoadFailed, "The pre-load scan could not read the plug-in: " +
                                                                   (scanned.error().empty() ? "no scan" : scanned.error()));
        r.sha256 = scanned.scan.sha256;
        return r;
    }
    PluginLoadResult result;
    result.sha256 = scanned.scan.sha256;
    result.scanVerdict = scan::verdictId(scanned.decision.verdict);
    if (scanned.decision.verdict == scan::Verdict::Blocked) {
        result.error = PluginLoadError::ScanBlocked;
        result.message = scanned.decision.reason;
        return result;
    }
    bundle->sha256 = scanned.scan.sha256;
    const std::string& binary = scanned.resolved.binary;
#if defined(__linux__) && !defined(__ANDROID__)
    // glibc loads /proc/self/fd/N: the inode the scan read, whatever the path names now (the registry's way).
    if (auto it = held.find(binary); it != held.end() && it->second->fd >= 0)
        bundle->loadFrom = "/proc/self/fd/" + std::to_string(it->second->fd);
    else
        return fail(PluginLoadError::LoadFailed, "The scanned plug-in binary is not held open.");
#endif
    // On Windows the handles deny writers, renames and deletes until the file closes, so the path names what was read.

    if (!s.thread) s.thread = std::make_shared<PluginThread>();
    bundle->thread = s.thread;

    // Open, list and make each plug-in once (its descriptor and latency), on the plug-in thread.
    std::vector<std::shared_ptr<PluginEntry>> entries;
    std::string openError;
    const double rate = s.engine.sampleRate();
    s.thread->run([&] {
        try {
            if (format == PluginFormat::Clap) {
                hosting::ClapResult r;
                bundle->clap = hosting::ClapBundle::open(binary, r, bundle->loadFrom);
                if (!bundle->clap) {
                    openError = r.message;
                    return;
                }
                for (const std::string& why : bundle->clap->skipped()) result.skipped.push_back(why);
                for (const hosting::ClapPluginInfo& info : bundle->clap->plugins()) {
                    auto entry = std::make_shared<PluginEntry>();
                    entry->bundle = bundle;
                    entry->clapId = info.id;
                    entries.push_back(std::move(entry));
                }
            }
#if CAW_PLUGIN_HOSTING_VST3
            else {
                hosting::Vst3Result r;
                bundle->vst3 = hosting::Vst3Module::open(binary, r, bundle->loadFrom);
                if (!bundle->vst3) {
                    openError = r.message;
                    return;
                }
                for (const std::string& why : bundle->vst3->skipped()) result.skipped.push_back(why);
                for (const hosting::Vst3ClassInfo& info : bundle->vst3->classes()) {
                    auto entry = std::make_shared<PluginEntry>();
                    entry->bundle = bundle;
                    entry->cid = info.cid;
                    entries.push_back(std::move(entry));
                }
            }
#endif
            // The probe: one instance of each, its descriptor copied, activated once for its latency.
            std::vector<std::shared_ptr<PluginEntry>> made;
            for (auto& entry : entries) {
                hosting::ClapProcessor* clap = nullptr;
                void* vst3 = nullptr;
                std::string error;
                std::unique_ptr<ModuleProcessor> probe = makeInner(*entry, clap, vst3, error);
                const std::string name = format == PluginFormat::Clap ? entry->clapId : std::string("a VST3 class");
                if (!probe) {
                    result.skipped.push_back(name + ": " + error);
                    continue;
                }
                entry->descriptor.copy(probe->descriptor());
                LoadedPlugin p;
                p.id = std::string(entry->descriptor.d.id);
                p.name = std::string(entry->descriptor.d.name);
                p.role = roleName(entry->descriptor.d.role);
                p.format = format == PluginFormat::Clap ? "clap" : "vst3";
                if (probe->activate(rate, kProbeFrames)) {
                    p.latency = probe->descriptor().latencyFrames;
                    probe->deactivate();
                }
                probe.reset();
                result.plugins.push_back(std::move(p));
                made.push_back(entry);
            }
            entries = std::move(made);
        } catch (const std::bad_alloc&) {
            openError = "out of memory";
        } catch (...) {
            openError = "the plug-in failed while it was listed";
        }
    });
    auto closeAll = [&] { entries.clear(); bundle.reset(); };  // closes on the plug-in thread (~OpenBundle)
    if (!openError.empty()) {
        closeAll();
        result.plugins.clear();
        result.error = PluginLoadError::LoadFailed;
        result.message = "The plug-in could not be opened: " + openError;
        return result;
    }
    if (entries.empty()) {
        closeAll();
        result.error = PluginLoadError::LoadFailed;
        result.message = "No plug-in in the file could be made.";
        return result;
    }
    // A CLAP id names itself: one in C.A.W's own namespace refuses the whole file.
    for (const auto& entry : entries)
        if (entry->descriptor.d.id.substr(0, 8) == "org.caw.") {
            const std::string id(entry->descriptor.d.id);
            closeAll();
            result.plugins.clear();
            result.error = PluginLoadError::ReservedId;
            result.message = "The plug-in id " + id + " is in C.A.W's own org.caw. namespace; the file was not loaded.";
            return result;
        }
    // Register every one, or none.
    std::vector<std::string> registered;
    for (const auto& entry : entries) {
        const ModuleLoadResult r =
            s.engine.registerForeignComponent(entry->descriptor.d, std::shared_ptr<void>(entry), &createHosted);
        if (!r.success) {
            for (const std::string& id : registered) s.engine.unregisterForeignComponent(id);
            closeAll();
            result.plugins.clear();
            result.error = r.error == ModuleLoadError::DuplicateId ? PluginLoadError::DuplicateId
                                                                   : PluginLoadError::LoadFailed;
            result.message = "The plug-in " + r.componentId + " could not be registered: " + r.message;
            return result;
        }
        registered.push_back(r.componentId);
    }
    s.loaded.push_back({path, bundle->sha256, std::move(entries)});
    result.ok = true;
    return result;
} catch (const std::bad_alloc&) {
    return fail(PluginLoadError::LoadFailed, "Out of memory while loading the plug-in.");
}

PluginUnloadResult PluginLoader::unload(const std::string& pathOrSha256) try {
    PluginUnloadResult result;
    Impl& s = *impl_;
    std::lock_guard<std::mutex> lock(s.m);
    const std::string sha = lowerHex(pathOrSha256);
    auto it = std::find_if(s.loaded.begin(), s.loaded.end(), [&](const Impl::Loaded& l) {
        return l.path == pathOrSha256 || (!l.sha256.empty() && l.sha256 == sha);
    });
    if (pathOrSha256.empty() || it == s.loaded.end()) {
        result.error = PluginLoadError::NotLoaded;
        result.message = "No plug-in file is loaded by that path or SHA-256.";
        return result;
    }
    // All or none: an entry refused (an instance lives) puts back the ones already removed.
    std::vector<std::shared_ptr<PluginEntry>> removed;
    for (const auto& entry : it->entries) {
        const std::string id(entry->descriptor.d.id);
        if (s.engine.unregisterForeignComponent(id)) {
            removed.push_back(entry);
            continue;
        }
        for (const auto& back : removed)
            s.engine.registerForeignComponent(back->descriptor.d, std::shared_ptr<void>(back), &createHosted);
        result.error = PluginLoadError::InUse;
        result.message = "The plug-in " + id + " is still in use (a project plays it); remove it from the project first.";
        return result;
    }
    for (const auto& entry : removed) result.removed.emplace_back(entry->descriptor.d.id);
    s.loaded.erase(it);  // the last references: the file closes on the plug-in thread
    result.ok = true;
    return result;
} catch (const std::bad_alloc&) {
    PluginUnloadResult r;
    r.error = PluginLoadError::LoadFailed;
    r.message = "Out of memory while unloading the plug-in.";
    return r;
}

uint32_t PluginLoader::idle() {
    Impl& s = *impl_;
    std::lock_guard<std::mutex> lock(s.m);
    if (!s.thread) return 0;
    struct Context {
        PluginThread* thread;
        uint32_t changed = 0;
    } context{s.thread.get()};
    s.engine.idleForeignComponents(
        [](void* c) {
            auto& ctx = *static_cast<Context*>(c);
            ctx.thread->run([&] {
                for (HostedProcessor* p : ctx.thread->live)
                    if (p->processorIdle()) ++ctx.changed;
            });
            return ctx.changed > 0;
        },
        &context);
    return context.changed;
}

std::size_t PluginLoader::liveInstances() const {
    Impl& s = *impl_;
    std::lock_guard<std::mutex> lock(s.m);
    if (!s.thread) return 0;
    std::size_t n = 0;
    s.thread->run([&] { n = s.thread->live.size(); });
    return n;
}

std::string pluginLoadJson(const PluginLoadResult& r) {
    auto q = [](std::string_view v) { return "\"" + jsonEscape(v) + "\""; };
    std::string j = std::string("{\"ok\":") + (r.ok ? "true" : "false") + ",\"error\":" + q(r.message) +
                    ",\"errorCode\":" + std::to_string(static_cast<int>(r.error)) + ",\"sha256\":" + q(r.sha256) +
                    ",\"scan_verdict\":" + q(r.scanVerdict) + ",\"plugins\":[";
    for (size_t i = 0; i < r.plugins.size(); ++i) {
        const LoadedPlugin& p = r.plugins[i];
        j += (i ? ",{" : "{") + std::string("\"id\":") + q(p.id) + ",\"name\":" + q(p.name) + ",\"role\":" + q(p.role) +
             ",\"format\":" + q(p.format) + ",\"latency\":" + std::to_string(p.latency) + "}";
    }
    j += "],\"skipped\":[";
    for (size_t i = 0; i < r.skipped.size(); ++i) j += (i ? "," : "") + q(r.skipped[i]);
    return j + "]}";
}

std::string pluginUnloadJson(const PluginUnloadResult& r) {
    auto q = [](std::string_view v) { return "\"" + jsonEscape(v) + "\""; };
    std::string j = std::string("{\"ok\":") + (r.ok ? "true" : "false") + ",\"error\":" + q(r.message) +
                    ",\"errorCode\":" + std::to_string(static_cast<int>(r.error)) + ",\"removed\":[";
    for (size_t i = 0; i < r.removed.size(); ++i) j += (i ? "," : "") + q(r.removed[i]);
    return j + "]}";
}

}  // namespace caw

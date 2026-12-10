// The plug-in loader: scan from a held handle, open on the plug-in main thread (Trusted) or in the isolated host, register each plug-in with the engine.
#include "plugin_loader.h"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <filesystem>
#include <map>
#include <mutex>
#include <new>
#include <thread>
#include <type_traits>
#include <utility>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <dlfcn.h>
#endif

#include "clap_plugin.h"
#include "clap_processor.h"
#include "component_file.h"
#include "engine.h"
#if CAW_ISOLATED_HOST
#include "isolation/isolated_module.h"
#endif
#include "json.h"
#include "scan/scan.h"
#include "utf8_path.h"
#if CAW_PLUGIN_HOSTING_VST3
#include "vst3_plugin.h"
#include "vst3_processor.h"
#endif

namespace caw {

namespace fs = std::filesystem;

namespace {

constexpr uint32_t kProbeFrames = 1024;  // the block size a plug-in is activated with once, to read its latency
// Isolated: the most plug-ins of one file probed, and the time all the probes of a file get together.
constexpr std::size_t kMaxIsolatedProbes = 64;
constexpr uint32_t kIsolatedProbeBudgetMs = 60000;
constexpr auto kIdleEvery = std::chrono::milliseconds(50);
// A render's (lent) instance after a state load: its idle work is run until it asks nothing more of the host for
// kSettleQuiet (callbacks, latency changes, restarts, rescans), polled every kSettlePoll from the render's thread,
// and at most for kSettleLimit; then its latency is read. A plug-in quiet for kSettleQuiet that asks again later is
// not waited for (the render runs with the latency read then).
constexpr auto kSettleQuiet = std::chrono::milliseconds(20);
constexpr auto kSettlePoll = std::chrono::milliseconds(1);
constexpr auto kSettleLimit = std::chrono::seconds(3);
// Tests (PluginLoader::stallPluginThreadForTest): the plug-in thread sleeps gStallMs before the task after the next
// gStallSkip ones (-1: off).
std::atomic<int> gStallSkip{-1};
std::atomic<uint32_t> gStallMs{0};
constexpr std::size_t kMaxFolderEntries = 4096;  // a folder listed for the change check, at most
constexpr std::size_t kMaxRestartProblems = 64;   // restart problems kept until the pump takes them

class HostedProcessor;

// The plug-in main thread: runs what it is given, one call at a time, and every 50 ms (whatever else it is given)
// the live instances' own idle work (CLAP's on_main_thread, VST3's restarts). run() waits for the call; on the
// thread itself it runs inline. run() never allocates or throws: its tasks live on the callers' stacks.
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
    void run(F&& f) noexcept {
        using Fn = std::remove_reference_t<F>;
        void* context = const_cast<void*>(static_cast<const void*>(&f));
        const auto call = [](void* c) noexcept {
            try {
                (*static_cast<Fn*>(c))();
            } catch (...) {
            }
        };
        if (here()) {
            call(context);
            return;
        }
        Task task;
        task.call = call;
        task.context = context;
        std::unique_lock<std::mutex> lock(m_);
        if (tail_) tail_->next = &task;
        else head_ = &task;
        tail_ = &task;
        wake_.notify_all();
        done_.wait(lock, [&] { return task.done; });
    }

    // Plug-in thread only: the instances alive now (HostedProcessor adds and removes itself there), and why a
    // restart left one out of the chain (the pump takes them; the oldest dropped past kMaxRestartProblems).
    std::vector<HostedProcessor*> live;
    std::vector<std::string> restartProblems;

private:
    struct Task {
        void (*call)(void*) noexcept = nullptr;
        void* context = nullptr;
        Task* next = nullptr;
        bool done = false;
    };
    void loop();

    std::mutex m_;
    std::condition_variable wake_, done_;
    Task* head_ = nullptr;
    Task* tail_ = nullptr;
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

#if defined(_WIN32)
// The final path of an open file (reparse points resolved), without the \\?\ prefix LoadLibraryExW may refuse.
std::wstring finalPath(HANDLE file) {
    DWORD n = GetFinalPathNameByHandleW(file, nullptr, 0, FILE_NAME_NORMALIZED);
    if (n == 0) return {};
    std::wstring s(n, L'\0');
    n = GetFinalPathNameByHandleW(file, s.data(), n, FILE_NAME_NORMALIZED);
    if (n == 0 || n >= s.size()) return {};
    s.resize(n);
    if (s.rfind(L"\\\\?\\UNC\\", 0) == 0) return L"\\\\" + s.substr(8);
    if (s.rfind(L"\\\\?\\", 0) == 0) return s.substr(4);
    return s;
}
std::string utf8(const std::wstring& w) {
    const std::u8string u = fs::path(w).u8string();
    return std::string(u.begin(), u.end());
}
// Whether the file a loaded module was mapped from is the held file (volume and file index compared).
bool moduleIsFile(HMODULE module, HANDLE held) {
    std::wstring name(32768, L'\0');
    const DWORD n = GetModuleFileNameW(module, name.data(), static_cast<DWORD>(name.size()));
    if (n == 0 || n >= name.size()) return false;
    name.resize(n);
    HANDLE mapped = CreateFileW(name.c_str(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (mapped == INVALID_HANDLE_VALUE) return false;
    BY_HANDLE_FILE_INFORMATION a{}, b{};
    const bool ok = GetFileInformationByHandle(mapped, &a) && GetFileInformationByHandle(held, &b) &&
                    a.dwVolumeSerialNumber == b.dwVolumeSerialNumber && a.nFileIndexHigh == b.nFileIndexHigh &&
                    a.nFileIndexLow == b.nFileIndexLow;
    CloseHandle(mapped);
    return ok;
}
#endif

// What the system loader opens for a held file: /proc/self/fd/N on Linux (the inode that was scanned), the held
// handle's final path on Windows (the handle denies writers, renames and deletes), the path elsewhere.
std::string loadPathOf(const ComponentFile& file, const std::string& path) {
#if defined(_WIN32)
    (void)path;
    const std::wstring w = finalPath(file.handle);
    return w.empty() ? std::string() : utf8(w);
#elif defined(__linux__) && !defined(__ANDROID__)
    (void)path;
    return file.fd >= 0 ? "/proc/self/fd/" + std::to_string(file.fd) : std::string();
#else
    (void)file;
    return path;
#endif
}

// A folder's entry names, sorted (more than kMaxFolderEntries: "" appended, so it never compares equal to a
// listing that fitted). Listed before the scan and again before loading: a DLL added in between refuses the load.
std::vector<std::string> listFolder(const fs::path& folder) {
    std::vector<std::string> names;
    std::error_code ec;
    for (fs::directory_iterator it(folder, ec), end; !ec && it != end; it.increment(ec)) {
        if (names.size() >= kMaxFolderEntries) {
            names.push_back("");
            break;
        }
        const std::u8string u = it->path().filename().u8string();
        names.emplace_back(u.begin(), u.end());
    }
    if (ec) names.assign(1, "\n");  // unreadable: never equal to a readable listing
    std::sort(names.begin(), names.end());
    return names;
}

// One loaded file: the handles its scan read (kept open while it is loaded), the libraries of it loaded before the
// binary, the open bundle or module and the plug-in thread it belongs to. Closed on that thread when the last of its
// plug-ins' entries and instances goes.
struct OpenBundle {
    std::shared_ptr<PluginThread> thread;  // first: destroyed last, after the bundle closed on it
    PluginFormat format = PluginFormat::Clap;
    std::string path, sha256;
    std::vector<std::unique_ptr<ComponentFile>> files;  // the binary first, then the bundle's other libraries
    std::vector<std::pair<std::string, ComponentFile*>> loadedFrom;  // each name the system loader opened, its file
    std::vector<void*> preloaded;  // the bundle's libraries opened before the binary, in order
    std::shared_ptr<hosting::ClapBundle> clap;
#if CAW_PLUGIN_HOSTING_VST3
    std::shared_ptr<hosting::Vst3Module> vst3;
#endif

    // Plug-in thread: the bundle, then the libraries loaded for it, in reverse.
    void close() noexcept {
        clap.reset();
#if CAW_PLUGIN_HOSTING_VST3
        vst3.reset();
#endif
        for (auto it = preloaded.rbegin(); it != preloaded.rend(); ++it) {
#if defined(_WIN32)
            FreeLibrary(static_cast<HMODULE>(*it));
#else
            dlclose(*it);
#endif
        }
        preloaded.clear();
    }

    ~OpenBundle() {
        if (thread) thread->run([this] { close(); });
        else close();
#if defined(__linux__) && !defined(__ANDROID__)
        // As the registry does for a component: glibc may keep a library loaded after dlclose, and then its name
        // /proc/self/fd/N stays taken; closing N would let the next file opened get N and dlopen hand back this
        // library by that name. Keep N open while it stays loaded.
        for (const auto& [name, file] : loadedFrom) {
            if (void* still = dlopen(name.c_str(), RTLD_NOW | RTLD_NOLOAD)) {
                dlclose(still);
                file->fd = -1;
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
// the plug-in thread. process() and processPorts() go straight through; reset() (which the engine may call on the
// control thread, while CLAP and VST3 allow it on the audio thread only) is done at the start of the next block.
// A lent instance (`lent`: made by an offline render's engine from a lent entry, API 60) is the same, on the same
// plug-in thread, except for its idle work and latency: neither the 50 ms sweep nor the live engine's pump touch it
// (that engine's compensation is not the render's), so it reads its latency itself at activate (as every instance
// does) and after a state load, once its idle work has settled (settle).
class HostedProcessor final : public ModuleProcessor, public HeldForeignOwner {
public:
    HostedProcessor(std::shared_ptr<void> owner, PluginEntry& entry, bool lent)
        : owner_(std::move(owner)), entry_(entry), lent_(lent) {}
    ~HostedProcessor() override {
        if (!inner_) return;
        thread().run([this] {
            auto& live = thread().live;
            live.erase(std::remove(live.begin(), live.end(), this), live.end());
            inner_.reset();  // ClapPlugin / Vst3Plugin: stop, deactivate, destroy (main thread)
        });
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
    bool processPorts(const ProcessBlock& block) noexcept override {
        takeReset();
        return inner_->processPorts(block);
    }
    using ModuleProcessor::process;
    bool process(const AudioProcessBlock& block) noexcept override {
        takeReset();
        return inner_->process(block);
    }
    void reset() noexcept override { resetPending_.store(true, std::memory_order_release); }
    bool quiet() const noexcept override { return inner_->quiet(); }
    uint32_t readDisplay(float* out, uint32_t max) const noexcept override { return inner_->readDisplay(out, max); }
    uint32_t stateVersion() const noexcept override { return inner_->stateVersion(); }

    bool activate(double sampleRate, uint32_t maxFrames) noexcept override {
        bool ok = false;
        thread().run([&] { ok = inner_->activate(sampleRate, maxFrames); });
        if (ok) resetPending_.store(false, std::memory_order_relaxed);  // activate starts from a clean state
        return ok;
    }
    void deactivate() noexcept override {
        thread().run([&] { inner_->deactivate(); });
    }
    bool saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept override {
        bool ok = false;
        written = 0;
        thread().run([&] { ok = inner_->saveState(destination, capacity, written); });
        return ok;
    }
    bool loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept override {
        bool ok = false;
        thread().run([&] {
            ok = inner_->loadState(source, size, version);
        });
        // A render's instance: the latency the state set (the plug-in reports it to its idle work, maybe over several
        // callbacks), read before the render's compensation is worked out. A live one leaves it to the pump.
        if (ok && lent_) settle();
        return ok;
    }
    const std::shared_ptr<void>& heldForeignOwner() const noexcept override { return owner_; }
    bool lent() const noexcept { return lent_; }

    // Plug-in thread: the plug-in's own idle work (every 50 ms, and in the pump), a restart it asked for included
    // (the adapter keeps the audio thread out meanwhile). True when the latency the adapter now holds differs from
    // the descriptor's (refreshLatency will change it).
    bool pluginIdle() noexcept {
        try {
            if (clap_) {
                clap_->plugin().idle();
                clap_->serviceRestart();
                noteRestartProblem(clap_->takeRestartProblem());  // a restart's, or an activation's that kept it out
                return (clap_->plugin().active() ? clap_->plugin().latency() : 0) != clap_->descriptor().latencyFrames;
            }
#if CAW_PLUGIN_HOSTING_VST3
            if (vst3_) {
                auto* v = static_cast<hosting::Vst3Processor*>(vst3_);
                v->plugin().idle();
                v->serviceRestart();
                noteRestartProblem(v->takeRestartProblem());
                return (v->plugin().active() ? v->plugin().latency() : 0) != v->descriptor().latencyFrames;
            }
#endif
        } catch (...) {
        }
        return false;
    }
    void noteRestartProblem(std::string problem) {
        if (problem.empty()) return;
        auto& kept = thread().restartProblems;
        if (kept.size() >= kMaxRestartProblems) kept.erase(kept.begin());
        kept.push_back(std::string(descriptor().id) + ": " + problem);
    }
    // Plug-in thread (the pump's under the engine's control lock): the descriptor's latency from the adapter's (no
    // plug-in code). True when it changed.
    bool refreshLatency() noexcept {
        if (clap_) return clap_->refreshLatency();
#if CAW_PLUGIN_HOSTING_VST3
        if (vst3_) return static_cast<hosting::Vst3Processor*>(vst3_)->refreshLatency();
#endif
        return false;
    }

private:
    PluginThread& thread() const noexcept { return *entry_.bundle->thread; }
    // Plug-in thread: whether the plug-in asked the host for more main-thread work since the last call (the requests
    // only a lent instance reads: no live code takes them).
    bool askedForMore() noexcept {
        if (clap_) {
            const hosting::ClapHostRequests r = clap_->plugin().takeRequests();
            return r.callback || r.latencyChanged || r.restart || r.paramsRescan || r.audioPortsRescan;
        }
#if CAW_PLUGIN_HOSTING_VST3
        if (vst3_) return static_cast<hosting::Vst3Processor*>(vst3_)->plugin().takeRequests().restartFlags != 0;
#endif
        return false;
    }
    // A lent instance after its state loaded (the render's thread; see kSettleQuiet): idle work until quiet or the
    // limit, waiting between polls off the plug-in thread, then the latency. The only idle work a lent instance gets
    // (the plug-in thread's 50 ms sweep and the live pump leave it alone), so a render never depends on wall-clock
    // timing once it plays.
    void settle() noexcept {
        try {
            const auto start = std::chrono::steady_clock::now();
            auto quietSince = start;
            for (;;) {
                bool busy = false;
                thread().run([&] {
                    pluginIdle();
                    busy = askedForMore();
                });
                const auto now = std::chrono::steady_clock::now();
                if (busy) quietSince = now;
                else if (now - quietSince >= kSettleQuiet) break;
                if (now - start >= kSettleLimit) break;
                std::this_thread::sleep_for(kSettlePoll);
            }
        } catch (...) {
        }
        thread().run([&] { refreshLatency(); });
    }
    // Audio thread: a reset asked for since the last block, done here (lock-free exchange).
    void takeReset() noexcept {
        if (resetPending_.load(std::memory_order_relaxed) && resetPending_.exchange(false, std::memory_order_acquire))
            inner_->reset();
    }

    std::shared_ptr<void> owner_;  // first member: destroyed last (ForeignCreate's contract)
    PluginEntry& entry_;
    const bool lent_;
    std::unique_ptr<ModuleProcessor> inner_;
    hosting::ClapProcessor* clap_ = nullptr;
    void* vst3_ = nullptr;  // hosting::Vst3Processor*, with CAW_PLUGIN_HOSTING_VST3
    std::atomic<bool> resetPending_{false};
};

void PluginThread::loop() {
    auto due = std::chrono::steady_clock::now() + kIdleEvery;
    std::unique_lock<std::mutex> lock(m_);
    for (;;) {
        wake_.wait_until(lock, due, [&] { return stop_ || head_ != nullptr; });
        if (Task* task = head_) {
            head_ = task->next;
            if (!head_) tail_ = nullptr;
            lock.unlock();
            if (int skip = gStallSkip.load(std::memory_order_acquire); skip >= 0) {
                gStallSkip.store(skip - 1, std::memory_order_release);
                if (skip == 0)
                    std::this_thread::sleep_for(std::chrono::milliseconds(gStallMs.load(std::memory_order_acquire)));
            }
            task->call(task->context);
            lock.lock();
            task->done = true;
            done_.notify_all();
        } else if (stop_) {
            return;
        }
        // The idle sweep is due every 50 ms however many calls arrive meanwhile.
        if (std::chrono::steady_clock::now() >= due) {
            lock.unlock();
            // Live instances only: a render's (lent) instance gets its idle work at its state load (settle), never on
            // the clock, so what it renders does not depend on when this sweep falls.
            for (HostedProcessor* p : live)
                if (!p->lent()) p->pluginIdle();
            lock.lock();
            due = std::chrono::steady_clock::now() + kIdleEvery;
        }
    }
}

std::unique_ptr<ModuleProcessor> makeHosted(const std::shared_ptr<void>& owner, bool lent) noexcept {
    try {
        auto* entry = static_cast<PluginEntry*>(owner.get());
        auto p = std::make_unique<HostedProcessor>(owner, *entry, lent);
        if (!p->make()) return {};
        return p;
    } catch (...) {
        return {};
    }
}
std::unique_ptr<ModuleProcessor> createHosted(const std::shared_ptr<void>& owner) noexcept {
    return makeHosted(owner, false);
}
std::unique_ptr<ModuleProcessor> createLentHosted(const std::shared_ptr<void>& owner) noexcept {
    return makeHosted(owner, true);
}

// ForeignLend of a Trusted plug-in (API 60): the render shares the registry's owner, so the open file stays open, and
// unload is refused, until the render lets it go (even after the live engine and the loader are gone); its instances
// are made on the same plug-in thread, as lent ones.
ForeignLoan lendHosted(const std::shared_ptr<void>& owner) noexcept {
    auto* entry = static_cast<PluginEntry*>(owner.get());
    if (!entry) return {};
    return {owner, &entry->descriptor.d, &createLentHosted};
}

#if CAW_ISOLATED_HOST
// ForeignLend of an Isolated plug-in: a description of the render's own (isolation::copyIsolatedComponent, as an
// Isolated C.A.W component is lent), so each render instance starts a host of its own, counted against the exports'
// cap, and the render never holds the live entry: a host timeout in an export never stops playback's instances.
ForeignLoan lendIsolatedPlugin(const std::shared_ptr<void>& owner) noexcept {
    try {
        const auto* live = static_cast<const isolation::IsolatedComponent*>(owner.get());
        if (!live) return {};
        std::shared_ptr<isolation::IsolatedComponent> copy = isolation::copyIsolatedComponent(*live);
        if (!copy) return {};
        const ModuleDescriptor* descriptor = &copy->descriptor;
        return {std::move(copy), descriptor, &isolation::createIsolatedModule};
    } catch (...) {
        return {};
    }
}
#endif

const char* roleName(ModuleRole role) noexcept {
    switch (role) {
        case ModuleRole::Instrument: return "instrument";
        case ModuleRole::Effect: return "effect";
        case ModuleRole::Analyzer: return "analyzer";
        default: return "utility";
    }
}

std::string lower(std::string s) {
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

PluginLoadResult fail(PluginLoadError error, std::string message) {
    PluginLoadResult r;
    r.error = error;
    r.message = std::move(message);
    return r;
}

// Whether `inner` (lexically normalised) lies inside or is `outer`.
bool within(const fs::path& inner, const fs::path& outer) {
    const fs::path a = inner.lexically_normal(), b = outer.lexically_normal();
    auto i = a.begin();
    for (auto j = b.begin(); j != b.end(); ++j, ++i) {
        if (j->empty() && std::next(j) == b.end()) break;  // a trailing separator
        if (i == a.end() || *i != *j) return false;
    }
    return true;
}

}  // namespace

bool pluginDependenciesLoadable(const scan::PluginScan& s, std::string& why, std::vector<std::size_t>& preload) {
    preload.clear();
    if (!s.ok()) {
        why = "the plug-in was not scanned";
        return false;
    }
    const bool pe = s.scan.report->format == scan::Format::Pe32Plus;
    const fs::path root = utf8Path(s.resolved.root);
    // What the bundle's scanned libraries provide: an ELF library by its soname (glibc matches a needed name to a
    // loaded library's soname), a DLL by its file name (Windows matches a loaded module's name).
    std::vector<std::pair<std::string, std::size_t>> provided;
    for (std::size_t i = 0; i < s.siblings.size(); ++i) {
        const scan::ScannedFile& f = s.siblings[i];
        if (!f.scan.ok || !f.scan.report) continue;
        if (pe) {
            const std::u8string u = utf8Path(f.path).filename().u8string();
            provided.emplace_back(lower(std::string(u.begin(), u.end())), i);
        } else if (!f.scan.report->soname.empty()) {
            provided.emplace_back(f.scan.report->soname, i);
        }
    }
    auto check = [&](const std::string& path, const std::string& shown, const scan::Report& r) {
        if (!pe) {
            for (const std::string& list : r.searchPaths) {
                std::size_t start = 0;
                for (;;) {
                    const std::size_t end = list.find(':', start);
                    const std::string one = list.substr(start, end == std::string::npos ? std::string::npos : end - start);
                    fs::path at;
                    std::string rest;
                    if (one.rfind("$ORIGIN", 0) == 0) rest = one.substr(7);
                    else if (one.rfind("${ORIGIN}", 0) == 0) rest = one.substr(9);
                    if (one.empty() || one == "(empty)") {
                        why = shown + " has an empty library search path (the current folder)";
                        return false;
                    }
                    if (one.rfind("$ORIGIN", 0) == 0 || one.rfind("${ORIGIN}", 0) == 0) {
                        at = utf8Path(path).parent_path() / utf8Path(rest.empty() || rest[0] != '/' ? rest : rest.substr(1));
                    } else if (one[0] == '/' && one.find('$') == std::string::npos) {
                        at = utf8Path(one);
                    } else {
                        why = shown + " searches for libraries in " + one + ", which is not inside the plug-in";
                        return false;
                    }
                    if (!within(at, root)) {
                        why = shown + " searches for libraries in " + one + ", outside the plug-in's own folder";
                        return false;
                    }
                    if (end == std::string::npos) break;
                    start = end + 1;
                }
            }
        }
        for (const std::string& library : r.libraries) {
            if (library.find('/') != std::string::npos || library.find('\\') != std::string::npos) {
                why = shown + " needs a library by path (" + library + ")";
                return false;
            }
            if (scan::isSystemLibrary(library, pe)) continue;
            const std::string name = pe ? lower(library) : library;
            auto it = std::find_if(provided.begin(), provided.end(), [&](const auto& p) { return p.first == name; });
            if (it == provided.end()) {
                why = shown + " needs " + library +
                      ", which is neither a system library nor a library of the plug-in that was scanned";
                return false;
            }
            preload.push_back(it->second);
        }
        return true;
    };
    if (!check(s.resolved.binary, s.resolved.name, *s.scan.report)) return false;
    for (const scan::ScannedFile& f : s.siblings)
        if (f.scan.ok && f.scan.report && !check(f.path, f.name, *f.scan.report)) return false;
    std::sort(preload.begin(), preload.end());
    preload.erase(std::unique(preload.begin(), preload.end()), preload.end());
    return true;
}

namespace {

// A plug-in file scanned through handles it keeps open (bundle->files), checked, and ready to open (openHeld).
struct HeldScan {
    std::shared_ptr<OpenBundle> bundle;
    std::string binary;      // the binary's path as the scan resolved it
    std::string binaryFrom;  // what the system loader opens for it (loadPathOf)
    ComponentFile* binaryFile = nullptr;
    std::vector<std::pair<std::string, ComponentFile*>> libraries;  // the bundle's libraries the binary needs, in order
};

// The scan and every check before anything of the file runs: the scan (third-party profile) of every file the plug-in
// loads, read through a handle kept open; a SHA-256 other than `expectedSha256` (when given; any case) refused; a
// blocking verdict refused; every library it needs from the system or what was scanned; the binary's folder unchanged
// since it was listed. False with the result's error and message set (its sha256 and scanVerdict once known).
bool scanHeld(const std::string& path, PluginFormat format, const std::string& expectedSha256, HeldScan& out,
              PluginLoadResult& result) {
    auto refuse = [&](PluginLoadError error, std::string message) {
        result.error = error;
        result.message = std::move(message);
        return false;
    };
    auto bundle = std::make_shared<OpenBundle>();
    bundle->format = format;
    bundle->path = path;
    std::map<std::string, ComponentFile*> held;
    fs::path folder;
    std::vector<std::string> listedBefore;
    const scan::PluginFileReader reader = [&](const std::string& file) {
        scan::FileScan f;
        if (held.empty()) {
            folder = utf8Path(file).parent_path();
            listedBefore = listFolder(folder);
        }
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
    result.sha256 = scanned.scan.sha256;
    if (!scanned.ok())
        return refuse(PluginLoadError::LoadFailed, "The pre-load scan could not read the plug-in: " +
                                                       (scanned.error().empty() ? "no scan" : scanned.error()));
    if (!expectedSha256.empty() && lower(expectedSha256) != scanned.scan.sha256)
        return refuse(PluginLoadError::LoadFailed,
                      "The plug-in file is not the one that was scanned (its SHA-256 differs); scan it again.");
    result.scanVerdict = scan::verdictId(scanned.decision.verdict);
    if (scanned.decision.verdict == scan::Verdict::Blocked)
        return refuse(PluginLoadError::ScanBlocked, scanned.decision.reason);
    // Every library the plug-in needs comes from the system or from what was scanned.
    std::vector<std::size_t> preload;
    std::string why;
    if (!pluginDependenciesLoadable(scanned, why, preload))
        return refuse(PluginLoadError::UnsafeDependency, "The plug-in can't be loaded from what was scanned: " + why + ".");
    bundle->sha256 = scanned.scan.sha256;
    // What the system loader opens: the held files (binary, then the libraries it needs).
    auto heldFile = [&](const std::string& file) -> ComponentFile* {
        auto it = held.find(file);
        return it == held.end() ? nullptr : it->second;
    };
    out.binary = scanned.resolved.binary;
    out.binaryFile = heldFile(out.binary);
    out.binaryFrom = out.binaryFile ? loadPathOf(*out.binaryFile, out.binary) : std::string();
    if (out.binaryFrom.empty()) return refuse(PluginLoadError::LoadFailed, "The scanned plug-in binary is not held open.");
    out.libraries.clear();
    for (std::size_t i : preload) {
        ComponentFile* f = heldFile(scanned.siblings[i].path);
        const std::string from = f ? loadPathOf(*f, scanned.siblings[i].path) : std::string();
        if (from.empty()) return refuse(PluginLoadError::LoadFailed, "A scanned library of the plug-in is not held open.");
        out.libraries.emplace_back(from, f);
    }
    // A file added beside the binary since the scan (a DLL the search could pick up) refuses the load.
    if (listFolder(folder) != listedBefore)
        return refuse(PluginLoadError::LoadFailed, "The plug-in's folder changed after it was scanned; scan it again.");
    out.bundle = std::move(bundle);
    return true;
}

struct Listed {
    std::string id;  // a CLAP id, or a VST3 class's "vst3." id
    std::string name;
};

// On the thread the bundle belongs to (the plug-in thread, or the isolated host's main thread): the needed
// libraries, then the binary, from the held files; the plug-ins listed. False with `openError`.
bool openHeld(HeldScan& h, PluginFormat format, std::vector<Listed>& listed, std::vector<std::string>& skipped,
              std::string& openError) {
    OpenBundle& bundle = *h.bundle;
    try {
        // Libraries that need each other: each round opens what it can, until none is left or none opens.
        std::vector<std::pair<std::string, ComponentFile*>> left = h.libraries;
        std::string lastError;
        while (!left.empty()) {
            std::vector<std::pair<std::string, ComponentFile*>> again;
            for (const auto& [from, file] : left) {
#if defined(_WIN32)
                HMODULE m = LoadLibraryExW(utf8Path(from).c_str(), nullptr, LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
                if (m && !moduleIsFile(m, file->handle)) {
                    FreeLibrary(m);
                    openError = "a library of the plug-in was not loaded from the file that was scanned";
                    return false;
                }
                void* lib = m;
                if (!lib) lastError = "LoadLibrary failed with Windows error " + std::to_string(GetLastError());
#else
                dlerror();
                void* lib = dlopen(from.c_str(), RTLD_NOW | RTLD_LOCAL);
                if (!lib) {
                    const char* detail = dlerror();
                    lastError = detail ? detail : "dlopen failed";
                }
#endif
                if (lib) {
                    bundle.preloaded.push_back(lib);
                    bundle.loadedFrom.emplace_back(from, file);
                } else {
                    again.emplace_back(from, file);
                }
            }
            if (again.size() == left.size()) {
                openError = "a library of the plug-in could not be loaded: " + lastError;
                return false;
            }
            left = std::move(again);
        }
        bundle.loadedFrom.emplace_back(h.binaryFrom, h.binaryFile);
        void* native = nullptr;
        if (format == PluginFormat::Clap) {
            hosting::ClapResult r;
            bundle.clap = hosting::ClapBundle::open(h.binary, r, h.binaryFrom);
            if (!bundle.clap) {
                openError = r.message;
                return false;
            }
            native = bundle.clap->nativeHandle();
            for (const std::string& why : bundle.clap->skipped()) skipped.push_back(why);
            for (const hosting::ClapPluginInfo& info : bundle.clap->plugins()) listed.push_back({info.id, info.name});
        }
#if CAW_PLUGIN_HOSTING_VST3
        else {
            hosting::Vst3Result r;
            bundle.vst3 = hosting::Vst3Module::open(h.binary, r, h.binaryFrom);
            if (!bundle.vst3) {
                openError = r.message;
                return false;
            }
            native = bundle.vst3->nativeHandle();
            for (const std::string& why : bundle.vst3->skipped()) skipped.push_back(why);
            for (const hosting::Vst3ClassInfo& info : bundle.vst3->classes())
                listed.push_back({"vst3." + info.idText(), info.name});
        }
#endif
#if defined(_WIN32)
        if (!moduleIsFile(static_cast<HMODULE>(native), h.binaryFile->handle)) {
            openError = "the plug-in was not loaded from the file that was scanned";
            return false;
        }
#else
        (void)native;
#endif
        return true;
    } catch (const std::bad_alloc&) {
        openError = "out of memory";
    } catch (...) {
        openError = "the plug-in failed while it was listed";
    }
    return false;
}

// The ids of a file's plug-ins, before any is registered: none in C.A.W's org.caw. namespace (in any case), none
// registered already, none twice in the file; a VST3 id is "vst3." and 32 upper-case hex digits. Empty when they
// pass, else the refusal (its message names the id).
std::pair<PluginLoadError, std::string> checkIds(Engine& engine, const std::vector<Listed>& listed, PluginFormat format) {
    for (std::size_t i = 0; i < listed.size(); ++i) {
        const std::string& id = listed[i].id;
        if (lower(id).rfind("org.caw.", 0) == 0)
            return {PluginLoadError::ReservedId,
                    "The plug-in id " + id + " is in C.A.W's own org.caw. namespace; the file was not loaded."};
        if (format == PluginFormat::Vst3) {
            bool hex = id.size() == 5 + 32 && id.rfind("vst3.", 0) == 0;
            for (std::size_t k = 5; hex && k < id.size(); ++k)
                hex = (id[k] >= '0' && id[k] <= '9') || (id[k] >= 'A' && id[k] <= 'F');
            if (!hex) return {PluginLoadError::LoadFailed, "The plug-in file lists a malformed VST3 id; it was not loaded."};
        }
        if (engine.componentRegistered(id))
            return {PluginLoadError::DuplicateId,
                    "A component with the id " + id + " is already registered; the file was not loaded."};
        for (std::size_t j = 0; j < i; ++j)
            if (listed[j].id == id)
                return {PluginLoadError::DuplicateId, "The file lists the id " + id + " twice; it was not loaded."};
    }
    return {PluginLoadError::None, {}};
}

}  // namespace

// The isolated host's handle on one plug-in file: the bundle opened on its thread, and its plug-ins.
struct PluginFile::Impl {
    std::shared_ptr<OpenBundle> bundle;  // no plug-in thread: it closes on the thread that drops it
    PluginFormat format = PluginFormat::Clap;
    std::vector<Listed> listed;
};

PluginFile::PluginFile() : impl_(std::make_unique<Impl>()) {}
PluginFile::~PluginFile() = default;

std::unique_ptr<PluginFile> PluginFile::open(const std::string& path, PluginFormat format,
                                             const std::string& expectedSha256, PluginLoadResult& result) try {
    result = PluginLoadResult{};
    if (path.empty()) {
        result.error = PluginLoadError::InvalidArgument;
        result.message = "A plug-in path is required.";
        return {};
    }
    if (format == PluginFormat::Vst3 && !PluginLoader::vst3Available()) {
        result.error = PluginLoadError::Unavailable;
        result.message = "VST3 hosting is not part of this build.";
        return {};
    }
    HeldScan h;
    if (!scanHeld(path, format, expectedSha256, h, result)) return {};
    std::unique_ptr<PluginFile> file(new PluginFile());
    file->impl_->format = format;
    std::string openError;
    if (!openHeld(h, format, file->impl_->listed, result.skipped, openError)) {
        result.error = PluginLoadError::LoadFailed;
        result.message = "The plug-in could not be opened: " + openError;
        return {};
    }
    file->impl_->bundle = std::move(h.bundle);
    for (const Listed& l : file->impl_->listed) {
        LoadedPlugin p;
        p.id = l.id;
        p.name = l.name;
        p.format = format == PluginFormat::Clap ? "clap" : "vst3";
        result.plugins.push_back(std::move(p));
    }
    result.ok = true;
    return file;
} catch (const std::bad_alloc&) {
    result.ok = false;
    result.error = PluginLoadError::LoadFailed;
    result.message = "Out of memory while opening the plug-in.";
    return {};
}

std::unique_ptr<ModuleProcessor> PluginFile::create(const std::string& id, std::string& error) try {
    PluginEntry entry;
    entry.bundle = impl_->bundle;
    const auto it = std::find_if(impl_->listed.begin(), impl_->listed.end(), [&](const Listed& l) { return l.id == id; });
    if (it == impl_->listed.end()) {
        error = "the file lists no plug-in " + id;
        return {};
    }
    if (impl_->format == PluginFormat::Clap) entry.clapId = id;
#if CAW_PLUGIN_HOSTING_VST3
    else entry.cid = impl_->bundle->vst3->classes()[static_cast<std::size_t>(it - impl_->listed.begin())].cid;
#endif
    hosting::ClapProcessor* clap = nullptr;
    void* vst3 = nullptr;
    auto p = makeInner(entry, clap, vst3, error);
    if (p && std::string_view(p->descriptor().id) != id) {
        error = "its instance names another id";
        return {};
    }
    return p;
} catch (...) {
    error = "the plug-in failed while it was made";
    return {};
}

std::string PluginFile::takeRestartProblem(ModuleProcessor& instance) {
    if (auto* c = dynamic_cast<hosting::ClapProcessor*>(&instance)) return c->takeRestartProblem();
#if CAW_PLUGIN_HOSTING_VST3
    if (auto* v = dynamic_cast<hosting::Vst3Processor*>(&instance)) return v->takeRestartProblem();
#endif
    return {};
}

bool PluginFile::idle(ModuleProcessor& instance) noexcept {
    if (auto* c = dynamic_cast<hosting::ClapProcessor*>(&instance)) return c->idle();
#if CAW_PLUGIN_HOSTING_VST3
    if (auto* v = dynamic_cast<hosting::Vst3Processor*>(&instance)) return v->idle();
#endif
    return false;
}

struct PluginLoader::Impl {
    explicit Impl(Engine& e) : engine(e) {}
    Engine& engine;
    std::mutex m;  // load, unload and idle, one at a time
    std::shared_ptr<PluginThread> thread;
    std::vector<std::string> restartProblems;  // taken from the plug-in thread by idle(), until takeRestartProblems()
    // One registered plug-in: its descriptor (the registry's copy is made from it), the registry's owner and maker
    // (a Trusted PluginEntry and createHosted, or an Isolated IsolatedComponent and createIsolatedModule).
    struct Registered {
        const ModuleDescriptor* descriptor = nullptr;
        std::shared_ptr<void> owner;
        ForeignCreate create = nullptr;
        ForeignLend lend = nullptr;  // how an offline render borrows it (API 60)
    };
    struct Loaded {
        std::string path, sha256;
        std::vector<Registered> entries;
        bool isolated = false;  // entries owned by IsolatedComponents
    };
    std::vector<Loaded> loaded;

    // Registers every one, or none: the refusal's error and message, or None.
    std::pair<PluginLoadError, std::string> registerAll(const std::vector<Registered>& entries) {
        std::vector<std::string> registered;
        for (const Registered& entry : entries) {
            const ModuleLoadResult r =
                engine.registerForeignComponent(*entry.descriptor, entry.owner, entry.create, entry.lend);
            if (!r.success) {
                for (const std::string& id : registered) engine.unregisterForeignComponent(id);
                return {r.error == ModuleLoadError::DuplicateId ? PluginLoadError::DuplicateId : PluginLoadError::LoadFailed,
                        "The plug-in " + r.componentId + " could not be registered: " + r.message};
            }
            registered.push_back(r.componentId);
        }
        return {PluginLoadError::None, {}};
    }

    PluginLoadResult loadIsolated(const std::string& path, PluginFormat format, const std::string& expectedSha256);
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

bool PluginLoader::isolationAvailable() noexcept {
#if CAW_ISOLATED_HOST
    return true;
#else
    return false;
#endif
}

PluginLoadResult PluginLoader::load(const std::string& path, PluginFormat format, NativeModuleTrust trust,
                                    const std::string& expectedSha256) try {
    // The trust first: Blocked reads nothing; nothing but Trusted and Isolated is a choice.
    if (trust == NativeModuleTrust::Blocked)
        return fail(PluginLoadError::Blocked, "The plug-in is blocked by the user's trust setting; it was not read.");
    if (trust == NativeModuleTrust::Isolated && !isolationAvailable())
        return fail(PluginLoadError::IsolationUnavailable,
                    "Isolated plug-in hosting is not part of this build; choose Trusted explicitly or keep the plug-in "
                    "Blocked.");
    if (trust != NativeModuleTrust::Trusted && trust != NativeModuleTrust::Isolated)
        return fail(PluginLoadError::InvalidArgument, "Unknown plug-in trust level.");
    if (path.empty()) return fail(PluginLoadError::InvalidArgument, "A plug-in path is required.");
    if (format == PluginFormat::Vst3 && !vst3Available())
        return fail(PluginLoadError::Unavailable, "VST3 hosting is not part of this build.");

    Impl& s = *impl_;
    std::lock_guard<std::mutex> lock(s.m);
    for (const Impl::Loaded& l : s.loaded)
        if (l.path == path) return fail(PluginLoadError::AlreadyLoaded, "This plug-in file is loaded already.");
    if (trust == NativeModuleTrust::Isolated) return s.loadIsolated(path, format, expectedSha256);

    PluginLoadResult result;
    HeldScan held;
    if (!scanHeld(path, format, expectedSha256, held, result)) return result;
    std::shared_ptr<OpenBundle> bundle = held.bundle;

    if (!s.thread) s.thread = std::make_shared<PluginThread>();
    bundle->thread = s.thread;

    // 1. On the plug-in thread: the needed libraries, then the binary, from the held files; the plug-ins listed.
    std::vector<Listed> listed;
    std::vector<std::shared_ptr<PluginEntry>> entries;
    std::string openError;
    s.thread->run([&] {
        if (!openHeld(held, format, listed, result.skipped, openError) && openError.empty()) openError = "unknown";
    });
    held.bundle.reset();
    auto refuse = [&](PluginLoadError error, std::string message) {
        entries.clear();
        bundle.reset();  // closes on the plug-in thread (~OpenBundle)
        result.plugins.clear();
        result.error = error;
        result.message = std::move(message);
        return result;
    };
    if (!openError.empty()) return refuse(PluginLoadError::LoadFailed, "The plug-in could not be opened: " + openError);

    // 2. The ids, before any instance is made.
    if (auto [error, message] = checkIds(s.engine, listed, format); error != PluginLoadError::None)
        return refuse(error, std::move(message));

    // 3. On the plug-in thread: one instance of each, its descriptor copied, activated once for its latency.
    const double rate = s.engine.sampleRate();
    s.thread->run([&] {
        try {
            for (std::size_t i = 0; i < listed.size(); ++i) {
                auto entry = std::make_shared<PluginEntry>();
                entry->bundle = bundle;
                if (format == PluginFormat::Clap) entry->clapId = listed[i].id;
#if CAW_PLUGIN_HOSTING_VST3
                else entry->cid = bundle->vst3->classes()[i].cid;
#endif
                hosting::ClapProcessor* clap = nullptr;
                void* vst3 = nullptr;
                std::string error;
                std::unique_ptr<ModuleProcessor> probe = makeInner(*entry, clap, vst3, error);
                if (!probe) {
                    result.skipped.push_back(listed[i].id + ": " + error);
                    continue;
                }
                entry->descriptor.copy(probe->descriptor());
                if (entry->descriptor.d.id != listed[i].id) {
                    result.skipped.push_back(listed[i].id + ": its instance names another id");
                    continue;
                }
                LoadedPlugin p;
                p.id = listed[i].id;
                p.name = std::string(entry->descriptor.d.name);
                p.role = roleName(entry->descriptor.d.role);
                p.format = format == PluginFormat::Clap ? "clap" : "vst3";
                if (probe->activate(rate, kProbeFrames)) {
                    p.latency = probe->descriptor().latencyFrames;
                    probe->deactivate();
                }
                probe.reset();
                result.plugins.push_back(std::move(p));
                entries.push_back(std::move(entry));
            }
        } catch (const std::bad_alloc&) {
            openError = "out of memory";
        } catch (...) {
            openError = "the plug-in failed while it was made";
        }
    });
    if (!openError.empty()) return refuse(PluginLoadError::LoadFailed, "The plug-in could not be opened: " + openError);
    if (entries.empty()) return refuse(PluginLoadError::LoadFailed, "No plug-in in the file could be made.");

    // 4. Register every one, or none.
    // 4. Register every one, or none.
    std::vector<Impl::Registered> registrations;
    for (const auto& entry : entries) registrations.push_back({&entry->descriptor.d, entry, &createHosted, &lendHosted});
    if (auto [error, message] = s.registerAll(registrations); error != PluginLoadError::None)
        return refuse(error, std::move(message));
    s.loaded.push_back({path, bundle->sha256, std::move(registrations)});
    result.ok = true;
    return result;
} catch (const std::bad_alloc&) {
    return fail(PluginLoadError::LoadFailed, "Out of memory while loading the plug-in.");
}

// The Isolated path: scanned here as Trusted is (nothing of the file runs in this process), listed and described by
// caw_plugin_host, each plug-in registered as an isolated component whose instances run in their own host.
PluginLoadResult PluginLoader::Impl::loadIsolated(const std::string& path, PluginFormat format,
                                                  const std::string& expectedSha256) {
#if CAW_ISOLATED_HOST
    PluginLoadResult result;
    {
        // The scan, its verdict and the dependency checks, from held handles that close again here: the host opens
        // the file itself and refuses one whose SHA-256 is not this scan's.
        HeldScan held;
        if (!scanHeld(path, format, expectedSha256, held, result)) return result;
    }
    auto refuse = [&](PluginLoadError error, std::string message) {
        result.plugins.clear();
        result.error = error;
        result.message = std::move(message);
        return result;
    };
    const isolation::LoadFormat kind = format == PluginFormat::Clap ? isolation::LoadFormat::Clap : isolation::LoadFormat::Vst3;
    auto codeOf = [](ModuleLoadError code) {
        return code == ModuleLoadError::IsolationUnavailable ? PluginLoadError::IsolationUnavailable : PluginLoadError::LoadFailed;
    };
    // 1. The host lists the file's plug-ins (the listing checked: decodeList).
    std::vector<isolation::ListedPlugin> fromHost;
    ModuleLoadError code = ModuleLoadError::None;
    std::string why;
    if (!isolation::listIsolatedPlugins(path, kind, result.sha256, &fromHost, &result.skipped, &code, &why))
        return refuse(codeOf(code), why);
    std::vector<Listed> listed;
    for (const isolation::ListedPlugin& p : fromHost) listed.push_back({p.id, p.name});
    // 2. The ids, before any instance is made.
    if (auto [error, message] = checkIds(engine, listed, format); error != PluginLoadError::None)
        return refuse(error, std::move(message));
    // 3. Each plug-in in a probe host of its own: described at the engine's rate, its ports within what the host runs.
    // One that can't run isolated refuses the whole file.
    // The probes share one deadline, and a file has at most kMaxIsolatedProbes plug-ins: a shell of many classes
    // can't hold the loader for minutes.
    if (listed.size() > kMaxIsolatedProbes)
        return refuse(PluginLoadError::LoadFailed, "The file lists " + std::to_string(listed.size()) +
                                                       " plug-ins; Isolated runs files of at most " +
                                                       std::to_string(kMaxIsolatedProbes) + ".");
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(kIsolatedProbeBudgetMs);
    std::vector<std::shared_ptr<isolation::IsolatedComponent>> components;
    for (const Listed& l : listed) {
        const auto left =
            std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
        if (left <= 0)
            return refuse(PluginLoadError::LoadFailed, "The file's plug-ins were not all described within " +
                                                           std::to_string(kIsolatedProbeBudgetMs / 1000) + " s.");
        auto c = isolation::describeIsolatedComponent(path, l.id, result.sha256, &code, &why, kind, engine.sampleRate(),
                                                      static_cast<uint32_t>(left));
        if (!c) return refuse(codeOf(code), "The plug-in " + l.id + " can't run Isolated: " + why);
        LoadedPlugin p;
        p.id = l.id;
        p.name = c->described.name;
        p.role = roleName(c->descriptor.role);
        p.format = format == PluginFormat::Clap ? "clap" : "vst3";
        p.latency = c->described.latencyFrames;  // the plug-in's own; its descriptor adds the exchange's delay
        result.plugins.push_back(std::move(p));
        components.push_back(std::move(c));
    }
    if (components.empty()) return refuse(PluginLoadError::LoadFailed, "No plug-in in the file could be made.");
    // 4. Register every one, or none.
    std::vector<Registered> registrations;
    for (const auto& c : components)
        registrations.push_back({&c->descriptor, c, &isolation::createIsolatedModule, &lendIsolatedPlugin});
    if (auto [error, message] = registerAll(registrations); error != PluginLoadError::None)
        return refuse(error, std::move(message));
    loaded.push_back({path, result.sha256, std::move(registrations), true});
    result.ok = true;
    return result;
#else
    (void)path;
    (void)format;
    (void)expectedSha256;
    return fail(PluginLoadError::IsolationUnavailable, "Isolated plug-in hosting is not part of this build.");
#endif
}

PluginUnloadResult PluginLoader::unload(const std::string& pathOrSha256) try {
    PluginUnloadResult result;
    Impl& s = *impl_;
    std::lock_guard<std::mutex> lock(s.m);
    const std::string sha = lower(pathOrSha256);
    auto it = std::find_if(s.loaded.begin(), s.loaded.end(), [&](const Impl::Loaded& l) {
        return l.path == pathOrSha256 || (!l.sha256.empty() && l.sha256 == sha);
    });
    if (pathOrSha256.empty() || it == s.loaded.end()) {
        result.error = PluginLoadError::NotLoaded;
        result.message = "No plug-in file is loaded by that path or SHA-256.";
        return result;
    }
    // All or none: an entry refused (an instance lives) puts back the ones already removed, each with its withdrawn
    // flag (a withheld plug-in stays withheld, and what a render borrowed keeps following it); set once all are gone.
    std::vector<std::pair<Impl::Registered, WithdrawnFlag>> removed;
    for (const auto& entry : it->entries) {
        const std::string id(entry.descriptor->id);
        WithdrawnFlag withdrawn;
        if (s.engine.unregisterForeignComponent(id, &withdrawn)) {
            removed.emplace_back(entry, std::move(withdrawn));
            continue;
        }
        result.error = PluginLoadError::InUse;
        result.message = "The plug-in " + id + " is still in use (a project plays it, or an export renders it); remove it from the project "
                         "first, or wait for the export.";
        // Put back what was removed. One that can't go back (its id was taken meanwhile, out of memory) stays
        // removed: the loader's record then lists only what is registered, and the message names it.
        std::vector<std::string> lost;
        for (const auto& [back, withdrawn] : removed) {
            const ModuleLoadResult r =
                s.engine.registerForeignComponent(*back.descriptor, back.owner, back.create, back.lend, withdrawn);
            if (!r.success) {
                if (withdrawn) withdrawn->store(true, std::memory_order_release);  // gone: renders refuse it
                lost.emplace_back(back.descriptor->id);
            }
        }
        if (!lost.empty()) {
            auto& entries = it->entries;
            entries.erase(std::remove_if(entries.begin(), entries.end(),
                                         [&](const Impl::Registered& e) {
                                             return std::find(lost.begin(), lost.end(), std::string(e.descriptor->id)) !=
                                                    lost.end();
                                         }),
                          entries.end());
            for (const std::string& id2 : lost) {
                result.message += " " + id2 + " could not be registered again and is no longer loaded.";
                result.removed.push_back(id2);
            }
        }
        return result;
    }
    for (const auto& [entry, withdrawn] : removed) {
        if (withdrawn) withdrawn->store(true, std::memory_order_release);  // renders that borrowed it refuse it
        result.removed.emplace_back(entry.descriptor->id);
    }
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
    // The plug-ins' own idle work, without the engine's control lock (it may take as long as a plug-in takes).
    bool pending = false;
    // A render's (lent) instances are left out: their idle work runs at their state load (settle), and their latency
    // is their render's, never this engine's compensation.
    std::vector<std::string> problems;
    if (s.thread)
        s.thread->run([&] {
            for (HostedProcessor* p : s.thread->live)
                if (!p->lent() && p->pluginIdle()) pending = true;
            problems.swap(s.thread->restartProblems);
        });
    for (std::string& p : problems) {
        if (s.restartProblems.size() >= kMaxRestartProblems) s.restartProblems.erase(s.restartProblems.begin());
        s.restartProblems.push_back(std::move(p));
    }
    // Isolated plug-ins: each running host's latency (its host does the idle work itself).
    std::vector<const void*> isolated;
    for (const Impl::Loaded& l : s.loaded)
        if (l.isolated)
            for (const Impl::Registered& r : l.entries) isolated.push_back(r.owner.get());
#if CAW_ISOLATED_HOST
    if (!isolated.empty() && isolation::IsolatedModuleProcessor::pollLatencies(isolated)) pending = true;
#endif
    if (!pending) return 0;
    // A latency changed: the descriptors take it, and the compensation follows, under the control lock. That lock is
    // taken on the plug-in thread (by try_lock: Engine::idleForeignComponents), never held while waiting for it: a
    // render's slow plug-in call there must not stall the live engine's control calls. Busy: the next pump retries.
    struct Context {
        PluginThread* thread;
        const std::vector<const void*>* isolated;
        uint32_t changed = 0;
    } context{s.thread.get(), &isolated};
    const auto refresh = [](void* c) {
        auto& ctx = *static_cast<Context*>(c);
        if (ctx.thread)  // on the plug-in thread already: inline
            ctx.thread->run([&] {
                for (HostedProcessor* p : ctx.thread->live)
                    if (!p->lent() && p->refreshLatency()) ++ctx.changed;
            });
#if CAW_ISOLATED_HOST
        if (!ctx.isolated->empty()) ctx.changed += isolation::IsolatedModuleProcessor::refreshLatencies(*ctx.isolated);
#endif
        return ctx.changed > 0;
    };
    if (s.thread) s.thread->run([&] { s.engine.idleForeignComponents(refresh, &context); });
    else s.engine.idleForeignComponents(refresh, &context);  // Isolated only: no plug-in thread to wait for
    return context.changed;
}

std::vector<std::string> PluginLoader::takeRestartProblems() {
    Impl& s = *impl_;
    std::lock_guard<std::mutex> lock(s.m);
    std::vector<std::string> out;
    out.swap(s.restartProblems);
    return out;
}

void PluginLoader::stallPluginThreadForTest(int skipTasks, uint32_t ms) noexcept {
    gStallMs.store(ms, std::memory_order_release);
    gStallSkip.store(skipTasks, std::memory_order_release);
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

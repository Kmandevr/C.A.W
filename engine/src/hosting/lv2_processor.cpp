// An LV2 plug-in instance as an engine component (lv2_processor.h): ports, features, worker rings, state blob, blocks.
#include "lv2_processor.h"

#include <lv2/atom/atom.h>
#include <lv2/atom/forge.h>
#include <lv2/atom/util.h>
#include <lv2/buf-size/buf-size.h>
#include <lv2/core/lv2.h>
#include <lv2/log/log.h>
#include <lv2/midi/midi.h>
#include <lv2/options/options.h>
#include <lv2/parameters/parameters.h>
#include <lv2/state/state.h>
#include <lv2/time/time.h>
#include <lv2/urid/urid.h>
#include <lv2/worker/worker.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <mutex>
#include <thread>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <semaphore.h>
#endif

#include "fp_environment.h"

namespace caw::hosting {

namespace {

constexpr uint32_t kRingBytes = 1u << 16;          // each worker ring
constexpr uint32_t kMinAtomBytes = 8192;           // an atom port's buffer, at least
constexpr uint32_t kMaxAtomBytes = 1u << 20;       // and at most
// The MIDI input's buffer: the sequence header, kLv2EventCapacity notes and the reset's 48 controllers (each MIDI event
// 24 bytes: time, header, 3 bytes padded to 8), and a time:Position object (well under 1 KiB), rounded up.
constexpr uint32_t kMidiSequenceBytes = ((16 + (kLv2EventCapacity + 48) * 24 + 1024) + 7) / 8 * 8;
static_assert(kMidiSequenceBytes <= kMaxAtomBytes);
constexpr uint32_t kMaxStateKeyBytes = 4096;
constexpr uint32_t kMaxStateProperties = 65536;
constexpr char kStateMagic[8] = {'C', 'A', 'W', 'L', 'V', '2', 'S', '1'};

thread_local const void* tInRun = nullptr;   // the instance whose run() this thread is in (worker routing)
thread_local const void* tMain = nullptr;    // the instance whose main-thread call (instantiate, restore, activate)
                                             // this thread is in, the audio thread kept out: work is done at once
thread_local const void* tDirect = nullptr;  // the instance whose worker responses go straight to work_response here

// Sets a thread-local to `value` for a scope.
struct ThreadMark {
    ThreadMark(const void*& slot, const void* value) noexcept : slot_(slot), was_(slot) { slot = value; }
    ~ThreadMark() { slot_ = was_; }
    const void*& slot_;
    const void* was_;
};

uint32_t urid(const char* u) noexcept { return UridMap::instance().map(u); }

// What an abandoned instance's stuck worker thread may still touch, kept (reachably) for the process's life.
void keepForever(std::shared_ptr<void> p) noexcept {
    static std::mutex* lock = new std::mutex;
    static auto* kept = new std::vector<std::shared_ptr<void>>;
    try {
        const std::lock_guard<std::mutex> hold(*lock);
        kept->push_back(std::move(p));
    } catch (...) {
        new std::shared_ptr<void>(std::move(p));  // leaked, never freed under the thread
    }
}

}  // namespace

// A single-producer, single-consumer byte ring of messages (a 4-byte size, then the bytes), made once.
struct Lv2Processor::Ring {
    explicit Ring(uint32_t capacity) : bytes(new uint8_t[capacity]), size(capacity) {}
    std::unique_ptr<uint8_t[]> bytes;
    const uint32_t size;  // a power of two
    std::atomic<uint32_t> head{0}, tail{0};  // write and read positions (free-running)

    void put(uint32_t at, const void* data, uint32_t n) noexcept {
        const uint32_t start = at & (size - 1), first = std::min(n, size - start);
        std::memcpy(bytes.get() + start, data, first);
        std::memcpy(bytes.get(), static_cast<const uint8_t*>(data) + first, n - first);
    }
    void get(uint32_t at, void* data, uint32_t n) const noexcept {
        const uint32_t start = at & (size - 1), first = std::min(n, size - start);
        std::memcpy(data, bytes.get() + start, first);
        std::memcpy(static_cast<uint8_t*>(data) + first, bytes.get(), n - first);
    }
    bool write(const void* data, uint32_t n) noexcept {
        const uint32_t h = head.load(std::memory_order_relaxed), t = tail.load(std::memory_order_acquire);
        if (n > size - 4 || size - (h - t) < n + 4) return false;
        put(h, &n, 4);
        if (n) put(h + 4, data, n);
        head.store(h + 4 + n, std::memory_order_release);
        return true;
    }
    // The next message into `out` (room `room`): its size, or -1 when none. One larger than `room` is dropped (-2).
    int64_t read(uint8_t* out, uint32_t room) noexcept {
        const uint32_t t = tail.load(std::memory_order_relaxed), h = head.load(std::memory_order_acquire);
        if (h == t) return -1;
        uint32_t n = 0;
        get(t, &n, 4);
        if (n <= room && n) get(t + 4, out, n);
        tail.store(t + 4 + n, std::memory_order_release);
        return n <= room ? static_cast<int64_t>(n) : -2;
    }
    bool empty() const noexcept { return head.load(std::memory_order_acquire) == tail.load(std::memory_order_acquire); }
};

// The live worker's thread and the semaphore that wakes it. Posting is real-time safe (sem_post: a futex wake on
// Linux and Android; ReleaseSemaphore on Windows): scheduleWork posts from the audio thread, never locking.
struct Lv2Processor::WorkerThread {
#if defined(_WIN32)
    HANDLE semaphore = CreateSemaphoreW(nullptr, 0, 0x7fffffff, nullptr);
    ~WorkerThread() {
        if (semaphore) CloseHandle(semaphore);
    }
    bool made() const noexcept { return semaphore != nullptr; }
    void post() noexcept { ReleaseSemaphore(semaphore, 1, nullptr); }
    void wait() noexcept { WaitForSingleObject(semaphore, INFINITE); }
#else
    sem_t semaphore{};
    const bool semaphoreMade = sem_init(&semaphore, 0, 0) == 0;  // not on macOS (no unnamed semaphores): no thread
    ~WorkerThread() {
        if (semaphoreMade) sem_destroy(&semaphore);
    }
    bool made() const noexcept { return semaphoreMade; }
    void post() noexcept { sem_post(&semaphore); }
    void wait() noexcept {
        while (sem_wait(&semaphore) != 0 && errno == EINTR) {
        }
    }
#endif
    // What the thread touches, all its own or kept alive past the processor if it is abandoned (stopWorker): never
    // the processor itself (a plug-in's own callbacks during work() aside, such as log:log's).
    Ring* requests = nullptr;
    Ring* responses = nullptr;
    const void* iface = nullptr;  // const LV2_Worker_Interface*
    void* handle = nullptr;       // LV2_Handle
    std::atomic<bool> stop{false}, done{false}, worked{false};
    std::atomic<uint64_t> refused{0};
    std::vector<uint8_t> message;  // one request, read off the ring (made before the thread starts)
    std::thread thread;

    void loop() noexcept;  // the thread's body: work() for each request, until stop
};

struct Lv2Processor::Param {
    uint32_t port = 0;
    bool rateScaled = false;      // lv2:sampleRate: the parameter is a fraction of the rate
    std::vector<float> values;    // a choice parameter's scale point values, by choice
};

// The features an instance gets, and their C callbacks (the handles point at the processor).
struct Lv2Processor::Host {
    LV2_URID_Map map{};
    LV2_URID_Unmap unmap{};
    LV2_Worker_Schedule schedule{};
    LV2_Log_Log log{};
    LV2_State_Map_Path mapPath{};
    LV2_State_Free_Path freePath{};
    int32_t minBlock = 1, maxBlock = 0, nominalBlock = 0, sequenceSize = 0;
    float sampleRate = 0.0f;
    LV2_Options_Option options[6]{};
    LV2_Feature fMap{}, fUnmap{}, fOptions{}, fBounded{}, fSchedule{}, fLog{}, fMapPath{}, fFreePath{};
    const LV2_Feature* instantiateFeatures[9]{};
    const LV2_Feature* saveFeatures[3]{};     // map and free path: no worker (save() runs beside run())
    const LV2_Feature* restoreFeatures[4]{};  // and worker:schedule (restore keeps the audio thread out)
    LV2_Atom_Forge forge{};
    // URIDs the blocks use.
    uint32_t sequence = 0, chunk = 0, midiEvent = 0, position = 0, speed = 0, bpm = 0, bar = 0, barBeat = 0,
             beat = 0, beatUnit = 0, beatsPerBar = 0;

    static LV2_URID mapUri(LV2_URID_Map_Handle, const char* u) {
        return u ? UridMap::instance().map(std::string_view(u, strnlen(u, UridMap::kUridMaxBytes + 1))) : 0;
    }
    static const char* unmapUri(LV2_URID_Unmap_Handle, LV2_URID id) { return UridMap::instance().unmap(id); }
    static int logPrintf(LV2_Log_Handle handle, LV2_URID, const char*, ...) {
        static_cast<Lv2Processor*>(handle)->droppedLogs_.fetch_add(1, std::memory_order_relaxed);
        return 0;
    }
    static int logVprintf(LV2_Log_Handle handle, LV2_URID, const char*, va_list) {
        static_cast<Lv2Processor*>(handle)->droppedLogs_.fetch_add(1, std::memory_order_relaxed);
        return 0;
    }
    // Paths in C.A.W's state are kept as they are (absolute): the abstract path is a copy of the absolute one.
    static char* copyPath(LV2_State_Map_Path_Handle, const char* path) {
        if (!path) return nullptr;
        const std::size_t n = strnlen(path, 65536);
        char* out = static_cast<char*>(std::malloc(n + 1));
        if (out) {
            std::memcpy(out, path, n);
            out[n] = '\0';
        }
        return out;
    }
    static void freePathFn(LV2_State_Free_Path_Handle, char* path) { std::free(path); }

    static LV2_Worker_Status respond(LV2_Worker_Respond_Handle handle, uint32_t size, const void* data) {
        auto* self = static_cast<Lv2Processor*>(handle);
        if (size && !data) return LV2_WORKER_ERR_UNKNOWN;
        if (tDirect == self) {  // a main-thread call, audio kept out (or an offline run): straight to the plug-in
            const auto* w = static_cast<const LV2_Worker_Interface*>(self->worker_);
            if (w && w->work_response) w->work_response(self->handle_, size, data);
            return LV2_WORKER_SUCCESS;
        }
        if (!self->responses_->write(data, size)) {
            self->workerRefused_.fetch_add(1, std::memory_order_relaxed);
            return LV2_WORKER_ERR_NO_SPACE;
        }
        return LV2_WORKER_SUCCESS;
    }
    // A response from the worker thread's work(): into the ring (its handle is the WorkerThread, not the processor).
    static LV2_Worker_Status respondQueued(LV2_Worker_Respond_Handle handle, uint32_t size, const void* data) {
        auto* t = static_cast<WorkerThread*>(handle);
        if (size && !data) return LV2_WORKER_ERR_UNKNOWN;
        if (!t->responses->write(data, size)) {
            t->refused.fetch_add(1, std::memory_order_relaxed);
            return LV2_WORKER_ERR_NO_SPACE;
        }
        return LV2_WORKER_SUCCESS;
    }
    static LV2_Worker_Status scheduleWork(LV2_Worker_Schedule_Handle handle, uint32_t size, const void* data) {
        auto* self = static_cast<Lv2Processor*>(handle);
        if (size && !data) return LV2_WORKER_ERR_UNKNOWN;
        const auto* w = static_cast<const LV2_Worker_Interface*>(self->worker_);
        const bool inRun = tInRun == self;
        if (inRun && !self->offline_.load(std::memory_order_acquire)) {  // live run(): to the worker thread
            if (!self->requests_->write(data, size)) {
                self->workerRefused_.fetch_add(1, std::memory_order_relaxed);
                return LV2_WORKER_ERR_NO_SPACE;
            }
            if (WorkerThread* t = self->wake_.load(std::memory_order_acquire)) t->post();
            return LV2_WORKER_SUCCESS;
        }
        if (!inRun && tMain != self) {
            // Not from run() nor from a call that keeps the audio thread out (a plug-in thread of its own, or save(),
            // which runs beside run()): the spec gives no such caller, and doing the work here would race run().
            self->workerRefused_.fetch_add(1, std::memory_order_relaxed);
            return LV2_WORKER_ERR_UNKNOWN;
        }
        if (!self->handle_) {  // during instantiate: done once it returns
            try {
                const auto* bytes = static_cast<const uint8_t*>(data);
                self->queued_.emplace_back(bytes, bytes + size);
                return LV2_WORKER_SUCCESS;
            } catch (...) {
                return LV2_WORKER_ERR_NO_SPACE;
            }
        }
        if (!w || !w->work) return LV2_WORKER_ERR_UNKNOWN;
        self->worked_.store(true, std::memory_order_relaxed);
        // At once: an offline run()'s responses go through the ring (delivered right after it, in the same block), a
        // main-thread call's straight to the plug-in.
        const ThreadMark direct(tDirect, inRun ? tDirect : self);
        return w->work(self->handle_, &respond, self, size, data);
    }

    // The state blob being written (save) or read (restore).
    struct StateWriter {
        std::vector<uint8_t>* out;
        uint32_t count = 0;
        bool failed = false;
    };
    struct StateItem {
        uint32_t key, type, flags;
        const uint8_t* value;
        uint32_t size;
    };
    struct StateReader {
        std::vector<StateItem> items;
    };
    static void put32(std::vector<uint8_t>& o, uint32_t v) {
        for (int i = 0; i < 4; ++i) o.push_back(static_cast<uint8_t>(v >> (8 * i)));
    }
    static LV2_State_Status store(LV2_State_Handle handle, uint32_t key, const void* value, size_t size, uint32_t type,
                                  uint32_t flags) {
        auto* w = static_cast<StateWriter*>(handle);
        if (!(flags & LV2_STATE_IS_POD)) return LV2_STATE_ERR_BAD_FLAGS;
        const char* k = UridMap::instance().unmap(key);
        const char* t = UridMap::instance().unmap(type);
        if (!k || !t || (size && !value)) return LV2_STATE_ERR_UNKNOWN;
        const std::size_t kn = std::strlen(k), tn = std::strlen(t);
        if (w->out->size() + kn + tn + size + 16 > kMaxLv2StateBytes || w->count >= kMaxStateProperties) {
            w->failed = true;
            return LV2_STATE_ERR_NO_SPACE;
        }
        try {
            put32(*w->out, static_cast<uint32_t>(kn));
            w->out->insert(w->out->end(), k, k + kn);
            put32(*w->out, static_cast<uint32_t>(tn));
            w->out->insert(w->out->end(), t, t + tn);
            put32(*w->out, flags);
            put32(*w->out, static_cast<uint32_t>(size));
            const auto* v = static_cast<const uint8_t*>(value);
            if (size) w->out->insert(w->out->end(), v, v + size);
            ++w->count;
        } catch (...) {
            w->failed = true;
            return LV2_STATE_ERR_NO_SPACE;
        }
        return LV2_STATE_SUCCESS;
    }
    static const void* retrieve(LV2_State_Handle handle, uint32_t key, size_t* size, uint32_t* type, uint32_t* flags) {
        auto* r = static_cast<StateReader*>(handle);
        for (const StateItem& item : r->items)
            if (item.key == key) {
                if (size) *size = item.size;
                if (type) *type = item.type;
                if (flags) *flags = item.flags;
                return item.value;
            }
        return nullptr;
    }
};

std::unique_ptr<Lv2Processor> Lv2Processor::create(std::shared_ptr<Lv2Library> library, const std::string& uri,
                                                    std::string& error) try {
    const lv2::Plugin* plugin = library ? library->plugin(uri) : nullptr;
    const LV2_Descriptor* d = library ? library->descriptor(uri) : nullptr;
    if (!plugin || !d) {
        error = "the binary lists no plug-in " + uri;
        return {};
    }
    if (std::string why = lv2Unsupported(*plugin); !why.empty()) {
        error = plugin->name + " can't run in C.A.W: " + why;
        return {};
    }
    std::unique_ptr<Lv2Processor> p(new Lv2Processor());
    p->library_ = std::move(library);
    p->plugin_ = plugin;
    p->lv2_ = d;
    p->id_ = lv2::pluginId(plugin->uri);

    bool audioIn = false;
    p->controls_.assign(plugin->ports.size(), 0.0f);
    p->audio_.resize(plugin->ports.size());
    p->atoms_.resize(plugin->ports.size());
    for (const lv2::Port& port : plugin->ports) {
        const uint32_t i = port.index;
        switch (port.kind) {
            case lv2::PortKind::Audio:
                (port.input ? p->audioIns_ : p->audioOuts_).push_back(i);
                audioIn |= port.input;
                break;
            case lv2::PortKind::Cv: (port.input ? p->cvIns_ : p->cvOuts_).push_back(i); break;
            case lv2::PortKind::Atom:
                if (!port.sequence) break;  // connectionOptional (lv2Unsupported): connected to null
                (port.input ? p->atomIns_ : p->atomOuts_).push_back(i);
                if (port.input && port.supportsMidi && p->midiIn_ < 0) p->midiIn_ = static_cast<int32_t>(i);
                if (port.input && port.supportsPosition && p->positionIn_ < 0) p->positionIn_ = static_cast<int32_t>(i);
                break;
            case lv2::PortKind::Control: {
                const float lo = port.hasMinimum ? port.minimum : 0.0f;
                p->controls_[i] = port.hasDefault ? port.defaultValue : lo;
                if (!port.input) {
                    if (port.reportsLatency && p->latencyPort_ < 0) p->latencyPort_ = static_cast<int32_t>(i);
                    break;
                }
                ParameterDescriptor pd;
                pd.id = p->strings_.emplace_back(port.symbol);
                pd.name = p->strings_.emplace_back(port.name);
                Param param;
                param.port = i;
                if (port.enumeration && port.scalePoints.size() >= 2 && port.scalePoints.size() <= kMaxParameterChoices) {
                    std::vector<std::string_view>& labels = p->choices_.emplace_back();
                    std::size_t best = 0;
                    for (std::size_t k = 0; k < port.scalePoints.size(); ++k) {
                        const lv2::ScalePoint& sp = port.scalePoints[k];
                        std::string label = sp.label.empty() ? std::to_string(sp.value) : sp.label;
                        labels.push_back(p->strings_.emplace_back(std::move(label)));
                        param.values.push_back(sp.value);
                        if (std::fabs(sp.value - p->controls_[i]) < std::fabs(port.scalePoints[best].value - p->controls_[i]))
                            best = k;
                    }
                    pd.minimum = 0.0;
                    pd.maximum = static_cast<double>(labels.size() - 1);
                    pd.step = 1.0;
                    pd.defaultValue = static_cast<double>(best);
                    pd.choices = labels.data();
                    pd.choiceCount = static_cast<uint32_t>(labels.size());
                } else if (port.toggled) {
                    pd.minimum = 0.0;
                    pd.maximum = 1.0;
                    pd.step = 1.0;
                    pd.defaultValue = p->controls_[i] > 0.0f ? 1.0 : 0.0;
                } else {
                    double mn = lo, mx = port.hasMaximum ? port.maximum : 1.0;
                    if (!(mx > mn)) mx = mn + 1.0;
                    pd.minimum = mn;
                    pd.maximum = mx;
                    pd.defaultValue = std::clamp(static_cast<double>(p->controls_[i]), mn, mx);
                    if (port.integer && std::floor(mn) == mn && std::floor(mx) == mx) pd.step = 1.0;
                    param.rateScaled = port.sampleRate;
                }
                p->parameters_.push_back(pd);
                p->params_.push_back(std::move(param));
                break;
            }
            case lv2::PortKind::Other: break;  // connectionOptional (lv2Unsupported): connected to null
        }
    }
    if (audioIn) p->ports_.push_back(stereoInput("in"));
    p->ports_.push_back(stereoOutput("out"));
    if (p->midiIn_ >= 0) p->ports_.push_back({"notes", PortType::Event, ChannelLayout::None, true, 0, false, 0.0f});

    ModuleDescriptor& m = p->descriptor_;
    m.id = p->id_;
    m.name = plugin->name;
    m.apiVersion = 1;
    m.version = 1;
    m.role = plugin->instrument ? ModuleRole::Instrument
             : plugin->analyzer ? ModuleRole::Analyzer
             : audioIn          ? ModuleRole::Effect
                                : ModuleRole::Utility;
    m.ports = p->ports_.data();
    m.portCount = static_cast<uint32_t>(p->ports_.size());
    m.parameters = p->parameters_.empty() ? nullptr : p->parameters_.data();
    m.parameterCount = static_cast<uint32_t>(p->parameters_.size());
    m.maxStateBytes = static_cast<uint32_t>(kMaxLv2StateBytes);
    m.capabilities = p->midiIn_ >= 0 ? kCapabilityNotesIn : 0u;
    if (validateModuleDescriptor(m) != ModuleValidation::Ok) {
        error = plugin->name + " can't run in C.A.W: its ports make no valid component description";
        return {};
    }

    p->requests_ = std::make_unique<Ring>(kRingBytes);
    p->responses_ = std::make_unique<Ring>(kRingBytes);
    p->audioScratch_.assign(kRingBytes, 0);

    // The features (their values are set at instantiate).
    p->host_ = std::make_unique<Host>();
    Host& h = *p->host_;
    h.map = {p.get(), &Host::mapUri};
    h.unmap = {p.get(), &Host::unmapUri};
    h.schedule = {p.get(), &Host::scheduleWork};
    h.log.handle = p.get();
    h.log.printf = &Host::logPrintf;
    h.log.vprintf = &Host::logVprintf;
    h.mapPath = {p.get(), &Host::copyPath, &Host::copyPath};
    h.freePath = {p.get(), &Host::freePathFn};
    h.options[0] = {LV2_OPTIONS_INSTANCE, 0, urid(LV2_BUF_SIZE__minBlockLength), sizeof(int32_t), urid(LV2_ATOM__Int), &h.minBlock};
    h.options[1] = {LV2_OPTIONS_INSTANCE, 0, urid(LV2_BUF_SIZE__maxBlockLength), sizeof(int32_t), urid(LV2_ATOM__Int), &h.maxBlock};
    h.options[2] = {LV2_OPTIONS_INSTANCE, 0, urid(LV2_BUF_SIZE__nominalBlockLength), sizeof(int32_t), urid(LV2_ATOM__Int), &h.nominalBlock};
    h.options[3] = {LV2_OPTIONS_INSTANCE, 0, urid(LV2_BUF_SIZE__sequenceSize), sizeof(int32_t), urid(LV2_ATOM__Int), &h.sequenceSize};
    h.options[4] = {LV2_OPTIONS_INSTANCE, 0, urid(LV2_PARAMETERS__sampleRate), sizeof(float), urid(LV2_ATOM__Float), &h.sampleRate};
    h.options[5] = {LV2_OPTIONS_INSTANCE, 0, 0, 0, 0, nullptr};
    h.fMap = {LV2_URID__map, &h.map};
    h.fUnmap = {LV2_URID__unmap, &h.unmap};
    h.fOptions = {LV2_OPTIONS__options, h.options};
    h.fBounded = {LV2_BUF_SIZE__boundedBlockLength, nullptr};
    h.fSchedule = {LV2_WORKER__schedule, &h.schedule};
    h.fLog = {LV2_LOG__log, &h.log};
    h.fMapPath = {LV2_STATE__mapPath, &h.mapPath};
    h.fFreePath = {LV2_STATE__freePath, &h.freePath};
    const LV2_Feature* all[] = {&h.fMap, &h.fUnmap, &h.fOptions, &h.fBounded, &h.fSchedule, &h.fLog, &h.fMapPath, &h.fFreePath, nullptr};
    std::copy(std::begin(all), std::end(all), h.instantiateFeatures);
    h.saveFeatures[0] = &h.fMapPath;
    h.saveFeatures[1] = &h.fFreePath;
    h.saveFeatures[2] = nullptr;
    h.restoreFeatures[0] = &h.fMapPath;
    h.restoreFeatures[1] = &h.fFreePath;
    h.restoreFeatures[2] = &h.fSchedule;
    h.restoreFeatures[3] = nullptr;
    lv2_atom_forge_init(&h.forge, &h.map);
    h.sequence = urid(LV2_ATOM__Sequence);
    h.chunk = urid(LV2_ATOM__Chunk);
    h.midiEvent = urid(LV2_MIDI__MidiEvent);
    h.position = urid(LV2_TIME__Position);
    h.speed = urid(LV2_TIME__speed);
    h.bpm = urid(LV2_TIME__beatsPerMinute);
    h.bar = urid(LV2_TIME__bar);
    h.barBeat = urid(LV2_TIME__barBeat);
    h.beat = urid(LV2_TIME__beat);
    h.beatUnit = urid(LV2_TIME__beatUnit);
    h.beatsPerBar = urid(LV2_TIME__beatsPerBar);
    return p;
} catch (const std::bad_alloc&) {
    error = "out of memory while making the plug-in";
    return {};
}

Lv2Processor::~Lv2Processor() { destroyInstance(); }

void Lv2Processor::destroyInstance() noexcept {
    stopWorker();
    if (abandoned_) {
        // Its worker thread may still be in work(): the instance, the library's code, the rings and the features
        // are kept for the process's life, never cleaned up or unloaded under it.
        if (handle_) keepForever(std::shared_ptr<void>(handle_, [](void*) {}));
        keepForever(library_);
        keepForever(std::shared_ptr<void>(std::move(requests_)));
        keepForever(std::shared_ptr<void>(std::move(responses_)));
        keepForever(std::shared_ptr<void>(std::move(host_)));
        handle_ = nullptr;
        worker_ = nullptr;
        state_ = nullptr;
        return;
    }
    if (!handle_) return;
    const auto* d = static_cast<const LV2_Descriptor*>(lv2_);
    if (active_ && d->deactivate) d->deactivate(handle_);
    active_ = false;
    d->cleanup(handle_);
    handle_ = nullptr;
    worker_ = nullptr;
    state_ = nullptr;
}

bool Lv2Processor::instantiate(double sampleRate, uint32_t maxFrames) noexcept {
    try {
        const auto* d = static_cast<const LV2_Descriptor*>(lv2_);
        Host& h = *host_;
        // Buffers first (the plug-in may read options and connect nothing yet; run() comes only after activate).
        for (const lv2::Port& port : plugin_->ports) {
            if (port.kind == lv2::PortKind::Audio || port.kind == lv2::PortKind::Cv)
                audio_[port.index].assign(maxFrames, 0.0f);
            if (port.kind == lv2::PortKind::Atom && port.sequence) {
                uint32_t bytes = std::clamp(port.minimumSize, kMinAtomBytes, kMaxAtomBytes);
                if (static_cast<int32_t>(port.index) == midiIn_ || static_cast<int32_t>(port.index) == positionIn_)
                    bytes = std::max(bytes, kMidiSequenceBytes);  // every note a block takes, the reset's and a position
                atoms_[port.index].assign((bytes + 7) / 8, 0);
            }
        }
        silence_.assign(maxFrames, 0.0f);
        uint32_t sequenceBytes = kMinAtomBytes;
        for (uint32_t i : atomIns_) sequenceBytes = std::max<uint32_t>(sequenceBytes, static_cast<uint32_t>(atoms_[i].size() * 8));
        for (uint32_t i : atomOuts_) sequenceBytes = std::max<uint32_t>(sequenceBytes, static_cast<uint32_t>(atoms_[i].size() * 8));
        h.minBlock = 1;
        h.maxBlock = static_cast<int32_t>(maxFrames);
        h.nominalBlock = static_cast<int32_t>(maxFrames);
        h.sequenceSize = static_cast<int32_t>(sequenceBytes);
        h.sampleRate = static_cast<float>(sampleRate);
        queued_.clear();
        // The control ports' values at this rate (lv2:sampleRate defaults scale with it).
        for (const lv2::Port& port : plugin_->ports)
            if (port.kind == lv2::PortKind::Control && port.sampleRate && port.hasDefault && sampleRate_ != sampleRate)
                controls_[port.index] = static_cast<float>(port.defaultValue * sampleRate);
        const ThreadMark main(tMain, this);
        handle_ = d->instantiate(d, sampleRate, library_->bundlePath().c_str(), h.instantiateFeatures);
        if (!handle_) return false;
        sampleRate_ = sampleRate;
        instanceFrames_ = maxFrames;
        worker_ = d->extension_data ? d->extension_data(LV2_WORKER__interface) : nullptr;
        state_ = d->extension_data ? d->extension_data(LV2_STATE__interface) : nullptr;
        const auto* w = static_cast<const LV2_Worker_Interface*>(worker_);
        if (w && !w->work) worker_ = nullptr;
        const auto* s = static_cast<const LV2_State_Interface*>(state_);
        if (s && (!s->save || !s->restore)) state_ = nullptr;
        // Work scheduled during instantiate: done now, its responses straight to the plug-in.
        if (worker_) {
            const ThreadMark direct(tDirect, this);
            for (const std::vector<uint8_t>& q : queued_)
                w->work(handle_, &Host::respond, this, static_cast<uint32_t>(q.size()), q.empty() ? nullptr : q.data());
        }
        queued_.clear();
        connectAll();
        return true;
    } catch (...) {
        return false;
    }
}

void Lv2Processor::connectAll() noexcept {
    const auto* d = static_cast<const LV2_Descriptor*>(lv2_);
    for (const lv2::Port& port : plugin_->ports) {
        void* where = nullptr;
        switch (port.kind) {
            case lv2::PortKind::Control: where = &controls_[port.index]; break;
            case lv2::PortKind::Audio:
            case lv2::PortKind::Cv: where = audio_[port.index].data(); break;
            case lv2::PortKind::Atom: where = port.sequence ? atoms_[port.index].data() : nullptr; break;
            case lv2::PortKind::Other: break;
        }
        d->connect_port(handle_, port.index, where);
    }
}

bool Lv2Processor::activate(double sampleRate, uint32_t maxFrames) noexcept {
    if (abandoned_) return false;  // its worker thread is stuck in it: never called again
    if (!stopWorker()) return false;
    gate_.open();  // the engine activates only an instance no block runs
    if (maxFrames == 0 || !(sampleRate > 0.0)) return false;
    const auto* d = static_cast<const LV2_Descriptor*>(lv2_);
    if (active_ && d->deactivate) d->deactivate(handle_);
    active_ = false;
    maxFrames_ = 0;
    try {
        const ThreadMark main(tMain, this);
        if (!handle_ || sampleRate != sampleRate_ || maxFrames > instanceFrames_) {
            // Made again at this rate or block size: the state carried over. What the old instance's worker had in
            // flight is dropped with it (its requests and responses mean nothing to a new instance).
            std::vector<uint8_t> carried;
            bool carry = false;
            if (handle_) {
                if (hasPendingState_) {
                    // A state still not restored: the instance plays its defaults, so that state is what is carried
                    // (a save would carry the defaults, and its restore then drop the kept state for good).
                    carried = pendingState_;
                    carry = true;
                } else {
                    carry = saveBlob(carried);
                    if (!carry)
                        restartProblem_ = "its state could not be saved to carry it to the new sample rate or block size";
                }
                destroyInstance();
                dropWork();
            } else if (hasPendingState_) {
                carried = pendingState_;
                carry = true;
            }
            if (!instantiate(sampleRate, maxFrames)) {
                if (carry && !carried.empty()) {  // kept: saved with the project, restored by a later activate
                    pendingState_ = std::move(carried);
                    hasPendingState_ = true;
                }
                restartProblem_ = "it could not be made again at " + std::to_string(static_cast<long long>(sampleRate)) +
                                  " Hz; its state is kept";
                return false;
            }
            if (carry && !carried.empty()) {
                const bool loaded = hasPendingState_;  // a state the project gave it (else the old instance's)
                if (!restoreBlob(carried.data(), carried.size())) {
                    pendingState_ = std::move(carried);
                    hasPendingState_ = true;
                    restartProblem_ = "its state could not be restored into the instance made at the new sample rate "
                                      "or block size; it plays from its defaults, and its state is kept (saved with "
                                      "the project) until it restores: changes made to it meanwhile are not saved";
                    if (loaded) return false;
                } else {
                    hasPendingState_ = false;
                    pendingState_.clear();
                }
            } else {
                hasPendingState_ = false;
                pendingState_.clear();
            }
        } else {
            finishWork();  // the same instance: its worker's requests and responses delivered, not lost
            if (hasPendingState_) {
                // A kept state (its restore failed): tried again on every activate. Until it restores, saveState
                // returns it, so the changes made to the defaults instance are not saved: said each time.
                if (restoreBlob(pendingState_.data(), pendingState_.size())) {
                    hasPendingState_ = false;
                    pendingState_.clear();
                } else {
                    restartProblem_ = "its kept state still could not be restored; it plays from its defaults, and "
                                      "changes made to it are not saved (the project keeps the state it could not "
                                      "restore)";
                }
            }
        }
        sentPosition_ = false;
        notesOff_.store(false, std::memory_order_relaxed);
        if (d->activate) d->activate(handle_);
        active_ = true;
        maxFrames_ = maxFrames;
        // One frame of silence for a plug-in reporting latency, so the port holds it before the first block.
        if (latencyPort_ >= 0) {
            const float* in[2] = {silence_.data(), silence_.data()};
            std::vector<float> l(1), r(1);
            float* out[2] = {l.data(), r.data()};
            run(in, out, 1, nullptr, 0, nullptr, nullptr);
        }
        descriptor_.latencyFrames = latency_.load(std::memory_order_relaxed);
        startWorker();
        return true;
    } catch (...) {
        active_ = false;
        return false;
    }
}

void Lv2Processor::deactivate() noexcept {
    if (!stopWorker()) return;  // abandoned: its worker thread is still in it, nothing else is called
    if (active_ && handle_) {
        const auto* d = static_cast<const LV2_Descriptor*>(lv2_);
        if (d->deactivate) d->deactivate(handle_);
    }
    active_ = false;
    maxFrames_ = 0;
}

void Lv2Processor::startWorker() noexcept {
    if (!worker_ || !handle_ || abandoned_ || offline_.load(std::memory_order_acquire) || workerThread_) return;
    try {
        auto t = std::make_unique<WorkerThread>();
        if (!t->made()) return;  // no thread: the plug-in thread's idle work does the requests (pluginIdle)
        t->message.assign(kRingBytes, 0);
        t->requests = requests_.get();
        t->responses = responses_.get();
        t->iface = worker_;
        t->handle = handle_;
        WorkerThread* raw = t.get();
        t->thread = std::thread([raw] { raw->loop(); });
        wake_.store(raw, std::memory_order_release);
        workerThread_ = std::move(t);
        if (!requests_->empty()) raw->post();  // made before it started
    } catch (...) {
        wake_.store(nullptr, std::memory_order_release);
    }
}

bool Lv2Processor::stopWorker() noexcept {
    if (!workerThread_) return !abandoned_;
    WorkerThread& t = *workerThread_;
    wake_.store(nullptr, std::memory_order_release);
    t.stop.store(true, std::memory_order_release);
    t.post();
    const auto until = std::chrono::steady_clock::now() + workerStopLimit_;
    while (!t.done.load(std::memory_order_acquire)) {
        if (std::chrono::steady_clock::now() >= until) {
            // A work() still running after the limit (a plug-in stuck in it): fail closed, as the CLAP and VST3
            // gates do. The thread is left running and everything it may still touch kept for the process's life;
            // the instance is never called again (abandon()).
            t.thread.detach();
            keepForever(std::shared_ptr<void>(std::move(workerThread_)));
            abandon();
            return false;
        }
        std::this_thread::sleep_for(std::chrono::microseconds(50));
    }
    t.thread.join();
    workerRefused_.fetch_add(t.refused.load(std::memory_order_relaxed), std::memory_order_relaxed);
    if (t.worked.load(std::memory_order_relaxed)) worked_.store(true, std::memory_order_relaxed);
    workerThread_.reset();
    return true;
}

void Lv2Processor::abandon() noexcept {
    abandoned_ = true;
    gate_.close(std::chrono::milliseconds(0));  // no block enters it again (one still running finishes on its own)
    active_ = false;
    maxFrames_ = 0;
    restartProblem_ = "its worker thread did not stop within " + std::to_string(workerStopLimit_.count()) +
                      " ms (stuck in its work); it is out of the chain until the project is opened again, and "
                      "changes made to it since its last save are not saved";
}

void Lv2Processor::WorkerThread::loop() noexcept {
    const auto* w = static_cast<const LV2_Worker_Interface*>(iface);
    for (;;) {
        wait();
        for (;;) {
            if (stop.load(std::memory_order_acquire)) {
                done.store(true, std::memory_order_release);
                return;
            }
            const int64_t n = requests->read(message.data(), static_cast<uint32_t>(message.size()));
            if (n == -1) break;
            if (n < 0) continue;
            worked.store(true, std::memory_order_relaxed);
            w->work(handle, &Host::respondQueued, this, static_cast<uint32_t>(n), n ? message.data() : nullptr);
        }
    }
}

void Lv2Processor::doRequests(std::vector<uint8_t>& message) noexcept {
    const auto* w = static_cast<const LV2_Worker_Interface*>(worker_);
    if (!handle_ || !w) return;
    for (;;) {
        const int64_t n = requests_->read(message.data(), static_cast<uint32_t>(message.size()));
        if (n == -1) return;
        if (n < 0) continue;
        worked_.store(true, std::memory_order_relaxed);
        w->work(handle_, &Host::respond, this, static_cast<uint32_t>(n), n ? message.data() : nullptr);
    }
}

void Lv2Processor::finishWork() noexcept {
    // Main thread, audio kept out, the worker thread stopped: responses already made go straight to the plug-in,
    // then requests still waiting are done, their responses straight to it too (no run() between to take them).
    const auto* w = static_cast<const LV2_Worker_Interface*>(worker_);
    const ThreadMark direct(tDirect, this);
    for (;;) {
        const int64_t n = responses_->read(audioScratch_.data(), static_cast<uint32_t>(audioScratch_.size()));
        if (n == -1) break;
        if (n >= 0 && w && w->work_response) w->work_response(handle_, static_cast<uint32_t>(n), n ? audioScratch_.data() : nullptr);
    }
    for (;;) {
        const int64_t n = requests_->read(audioScratch_.data(), static_cast<uint32_t>(audioScratch_.size()));
        if (n == -1) break;
        if (n < 0 || !w) continue;
        worked_.store(true, std::memory_order_relaxed);
        w->work(handle_, &Host::respond, this, static_cast<uint32_t>(n), n ? audioScratch_.data() : nullptr);
    }
}

void Lv2Processor::dropWork() noexcept {
    while (requests_->read(audioScratch_.data(), static_cast<uint32_t>(audioScratch_.size())) != -1) {
    }
    while (responses_->read(audioScratch_.data(), static_cast<uint32_t>(audioScratch_.size())) != -1) {
    }
}

void Lv2Processor::reset() noexcept {
    if (midiIn_ >= 0) notesOff_.store(true, std::memory_order_release);
}

void Lv2Processor::deliverResponses() noexcept {
    const auto* w = static_cast<const LV2_Worker_Interface*>(worker_);
    for (;;) {
        const int64_t n = responses_->read(audioScratch_.data(), static_cast<uint32_t>(audioScratch_.size()));
        if (n == -1) return;
        if (n < 0 || !w || !w->work_response) continue;
        w->work_response(handle_, static_cast<uint32_t>(n), n ? audioScratch_.data() : nullptr);
    }
}

namespace {

// One engine event as MIDI 1.0 bytes (the CLAP adapter's conversion: MIDI 2.0 values scaled down by dropping low
// bits); 0 for one not passed on.
uint32_t toMidi1(const Event& e, uint8_t out[3]) noexcept {
    const uint32_t type = e.data[0] >> 28;
    if (type == 0x4) {
        const uint32_t status = (e.data[0] >> 20) & 0xF;
        const uint8_t channel = static_cast<uint8_t>((e.data[0] >> 16) & 0xF);
        const uint8_t index = static_cast<uint8_t>((e.data[0] >> 8) & 0x7F);
        const uint32_t value = e.data[1];
        switch (status) {
            case 0x9:
            case 0x8: {
                uint8_t velocity = static_cast<uint8_t>((value >> 16) >> 9);
                if (status == 0x9 && velocity == 0) velocity = 1;  // MIDI 1.0's velocity 0 is a note off
                out[0] = static_cast<uint8_t>((status << 4) | channel);
                out[1] = index;
                out[2] = velocity;
                return 3;
            }
            case 0xA:
            case 0xB:
                out[0] = static_cast<uint8_t>((status << 4) | channel);
                out[1] = index;
                out[2] = static_cast<uint8_t>(value >> 25);
                return 3;
            case 0xC:
                out[0] = static_cast<uint8_t>(0xC0 | channel);
                out[1] = static_cast<uint8_t>((value >> 24) & 0x7F);
                return 2;
            case 0xD:
                out[0] = static_cast<uint8_t>(0xD0 | channel);
                out[1] = static_cast<uint8_t>(value >> 25);
                return 2;
            case 0xE: {
                const uint32_t bend = value >> 18;
                out[0] = static_cast<uint8_t>(0xE0 | channel);
                out[1] = static_cast<uint8_t>(bend & 0x7F);
                out[2] = static_cast<uint8_t>(bend >> 7);
                return 3;
            }
            default: return 0;
        }
    }
    if (type == 0x2) {
        const uint8_t status = static_cast<uint8_t>((e.data[0] >> 16) & 0xFF);
        if (status < 0x80 || status >= 0xF0) return 0;
        out[0] = status;
        out[1] = static_cast<uint8_t>((e.data[0] >> 8) & 0x7F);
        out[2] = static_cast<uint8_t>(e.data[0] & 0x7F);
        const uint8_t kind = status & 0xF0;
        return kind == 0xC0 || kind == 0xD0 ? 2 : 3;
    }
    return 0;
}

}  // namespace

void Lv2Processor::writeSequence(int32_t port, const EventInput* notes, const Transport* transport,
                                 uint32_t frames) noexcept {
    Host& h = *host_;
    std::vector<uint64_t>& buffer = atoms_[static_cast<uint32_t>(port)];
    LV2_Atom_Forge& forge = h.forge;
    lv2_atom_forge_set_buffer(&forge, reinterpret_cast<uint8_t*>(buffer.data()), buffer.size() * 8);
    LV2_Atom_Forge_Frame sequence;
    if (!lv2_atom_forge_sequence_head(&forge, &sequence, 0)) return;
    if (port == positionIn_ && transport) {
        const bool playing = transport->playing;
        const uint32_t perBar = transport->beatsPerBar > 0 ? transport->beatsPerBar : 4;
        const bool same = sentPosition_ && sentPlaying_ == playing && sentTempo_ == transport->tempo &&
                          sentBeatsPerBar_ == perBar && std::fabs(nextBeat_ - transport->beat) < 1e-6;
        if (!same) {
            LV2_Atom_Forge_Frame object;
            const double beat = transport->beat;
            const double bar = std::floor(beat / perBar);
            // Rolled back whole when it does not fit, so no half-written object is counted in the sequence.
            const uint32_t offsetBefore = forge.offset;
            const uint32_t sizeBefore = reinterpret_cast<const LV2_Atom*>(buffer.data())->size;
            bool ok = lv2_atom_forge_frame_time(&forge, 0) && lv2_atom_forge_object(&forge, &object, 0, h.position);
            ok = ok && lv2_atom_forge_key(&forge, h.speed) && lv2_atom_forge_float(&forge, playing ? 1.0f : 0.0f);
            ok = ok && lv2_atom_forge_key(&forge, h.bpm) && lv2_atom_forge_float(&forge, static_cast<float>(transport->tempo));
            ok = ok && lv2_atom_forge_key(&forge, h.beat) && lv2_atom_forge_double(&forge, beat);
            ok = ok && lv2_atom_forge_key(&forge, h.bar) && lv2_atom_forge_long(&forge, static_cast<int64_t>(bar));
            ok = ok && lv2_atom_forge_key(&forge, h.barBeat) &&
                 lv2_atom_forge_float(&forge, static_cast<float>(beat - bar * perBar));
            ok = ok && lv2_atom_forge_key(&forge, h.beatUnit) && lv2_atom_forge_int(&forge, 4);
            ok = ok && lv2_atom_forge_key(&forge, h.beatsPerBar) && lv2_atom_forge_float(&forge, static_cast<float>(perBar));
            if (ok) {
                lv2_atom_forge_pop(&forge, &object);
            } else {
                forge.offset = offsetBefore;
                forge.stack = &sequence;
                reinterpret_cast<LV2_Atom*>(buffer.data())->size = sizeBefore;
            }
            sentPosition_ = ok;
            sentPlaying_ = playing;
            sentTempo_ = transport->tempo;
            sentBeatsPerBar_ = perBar;
        }
        nextBeat_ = transport->beat + (playing && sampleRate_ > 0.0 ? transport->tempo / 60.0 * frames / sampleRate_ : 0.0);
    }
    if (port == midiIn_) {
        // One MIDI event, only when the whole of it fits (time, header and padded body): the forge would otherwise
        // leave a half-written event counted in the sequence.
        auto event = [&](uint32_t frame, const uint8_t* bytes, uint32_t n) {
            if (forge.offset + sizeof(LV2_Atom_Event) + lv2_atom_pad_size(n) > forge.size) return false;
            return lv2_atom_forge_frame_time(&forge, frame) && lv2_atom_forge_atom(&forge, n, h.midiEvent) &&
                   lv2_atom_forge_write(&forge, bytes, n);
        };
        if (notesOff_.exchange(false, std::memory_order_acq_rel))
            // Sustain off (CC 64), All Sound Off (CC 120) and All Notes Off (CC 123) on every channel, in that order.
            for (uint8_t channel = 0; channel < 16; ++channel)
                for (const uint8_t controller : {uint8_t{64}, uint8_t{120}, uint8_t{123}}) {
                    const uint8_t bytes[3] = {static_cast<uint8_t>(0xB0 | channel), controller, 0};
                    if (!event(0, bytes, 3)) break;
                }
        if (notes && notes->events) {
            uint32_t written = 0, last = 0;
            for (uint32_t k = 0; k < notes->count; ++k) {
                uint8_t bytes[3] = {0, 0, 0};
                const uint32_t n = toMidi1(notes->events[k], bytes);
                if (!n || written >= kLv2EventCapacity) {
                    droppedNotes_.fetch_add(1, std::memory_order_relaxed);
                    continue;
                }
                const uint32_t frame = std::min(std::max(notes->events[k].frame, last), frames ? frames - 1 : 0);
                if (!event(frame, bytes, n)) {
                    droppedNotes_.fetch_add(notes->count - k, std::memory_order_relaxed);
                    break;
                }
                last = frame;
                ++written;
            }
        }
    }
    lv2_atom_forge_pop(&forge, &sequence);
}

bool Lv2Processor::run(const float* const* in, float* const* out, uint32_t frames, const ParameterValue* parameters,
                       uint32_t parameterCount, const EventInput* notes, const Transport* transport) noexcept {
    const auto* d = static_cast<const LV2_Descriptor*>(lv2_);
    Host& h = *host_;
    // The engine's parameter values, into the control ports.
    const uint32_t count = parameters ? std::min<uint32_t>(parameterCount, static_cast<uint32_t>(params_.size())) : 0;
    for (uint32_t k = 0; k < count; ++k) {
        const double v = parameters[k].value;
        if (!std::isfinite(v)) continue;
        const Param& param = params_[k];
        float value = static_cast<float>(v);
        if (!param.values.empty()) {
            const double index = std::clamp(std::round(v), 0.0, static_cast<double>(param.values.size() - 1));
            value = param.values[static_cast<std::size_t>(index)];
        } else if (param.rateScaled) {
            value = static_cast<float>(v * sampleRate_);
        }
        controls_[param.port] = value;
    }
    // Audio in: C.A.W's stereo to the first two inputs (one input: the mid), the rest silence.
    for (std::size_t k = 0; k < audioIns_.size(); ++k) {
        float* dst = audio_[audioIns_[k]].data();
        if (in && audioIns_.size() == 1) {
            for (uint32_t f = 0; f < frames; ++f) dst[f] = 0.5f * (in[0][f] + in[1][f]);
        } else if (in && k < 2) {
            std::memcpy(dst, in[k], frames * sizeof(float));
        } else {
            std::memset(dst, 0, frames * sizeof(float));
        }
    }
    for (uint32_t i : cvIns_) std::memset(audio_[i].data(), 0, frames * sizeof(float));
    // Atom ports: inputs an empty sequence (the MIDI and position ones written), outputs reset to their capacity.
    for (uint32_t i : atomIns_) {
        if (static_cast<int32_t>(i) == midiIn_ || static_cast<int32_t>(i) == positionIn_) {
            writeSequence(static_cast<int32_t>(i), notes, transport, frames);
            continue;
        }
        auto* seq = reinterpret_cast<LV2_Atom_Sequence*>(atoms_[i].data());
        seq->atom.size = sizeof(LV2_Atom_Sequence_Body);
        seq->atom.type = h.sequence;
        seq->body.unit = 0;
        seq->body.pad = 0;
    }
    for (uint32_t i : atomOuts_) {
        auto* a = reinterpret_cast<LV2_Atom*>(atoms_[i].data());
        a->size = static_cast<uint32_t>(atoms_[i].size() * 8 - sizeof(LV2_Atom));
        a->type = h.chunk;
    }
    {
        const FpControlGuard keep;  // the caller's rounding and flush-to-zero, whatever the plug-in does to them
        const UridMap::RealTimeScope realTime;  // a URI mapped from run() never waits long
        tInRun = this;
        deliverResponses();
        d->run(handle_, frames);
        deliverResponses();  // an offline run's work, done inside it
        const auto* w = static_cast<const LV2_Worker_Interface*>(worker_);
        if (w && w->end_run) w->end_run(handle_);
        tInRun = nullptr;
    }
    // Out: the first two outputs (one: to both), NaN and Inf made 0.
    for (uint32_t c = 0; c < 2; ++c) {
        const std::size_t k = audioOuts_.size() == 1 ? 0 : c;
        float* dst = out[c];
        if (k >= audioOuts_.size()) {
            std::memset(dst, 0, frames * sizeof(float));
            continue;
        }
        const float* src = audio_[audioOuts_[k]].data();
        for (uint32_t f = 0; f < frames; ++f) dst[f] = std::isfinite(src[f]) ? src[f] : 0.0f;
    }
    if (latencyPort_ >= 0) {
        const float l = controls_[static_cast<uint32_t>(latencyPort_)];
        const uint32_t frames32 = std::isfinite(l) && l > 0.0f ? static_cast<uint32_t>(std::min(l + 0.5f, 1048576.0f)) : 0;
        latency_.store(frames32, std::memory_order_relaxed);
    }
    return true;
}

bool Lv2Processor::process(const AudioProcessBlock& block) noexcept {
    const ProcessGate::Pass pass(gate_);
    if (!pass || !active_ || midiIn_ >= 0 || !audioProcessBlockValid(block) || block.frames > maxFrames_ ||
        block.output.channelCount != 2 || (block.input.channelCount != 0 && block.input.channelCount != 2))
        return false;
    return run(block.input.channelCount ? block.input.channels : nullptr, block.output.channels, block.frames,
               block.parameters, block.parameterCount, nullptr, block.transport);
}

bool Lv2Processor::processPorts(const ProcessBlock& block) noexcept {
    const ProcessGate::Pass pass(gate_);
    if (!pass || !active_ || block.frames == 0 || block.frames > maxFrames_ || block.audioOutCount != 1 ||
        !block.audioOut || block.audioOut[0].channelCount != 2 || !block.audioOut[0].valid() ||
        block.audioOut[0].frames < block.frames || block.audioInCount > 1 || block.eventInCount > 1)
        return false;
    const float* const* in = nullptr;
    if (block.audioInCount == 1) {
        const ConstChannelBufferView& view = block.audioIn[0];
        if (view.channelCount != 0 && (view.channelCount != 2 || !view.valid() || view.frames < block.frames)) return false;
        if (view.channelCount == 2) in = view.channels;
    }
    for (uint32_t k = 0; k < block.eventOutCount; ++k) block.eventOut[k].count = 0;
    return run(in, block.audioOut[0].channels, block.frames, block.parameters, block.parameterCount,
               block.eventInCount ? block.eventIn : nullptr, block.transport);
}

void Lv2Processor::pluginIdle() noexcept {
    // Only where no worker thread runs (none could be made): the requests are done here instead.
    if (workerThread_ || !handle_ || !worker_ || requests_->empty()) return;
    try {
        std::vector<uint8_t> message(kRingBytes);
        doRequests(message);
    } catch (...) {
    }
}

std::string Lv2Processor::takeRestartProblem() {
    std::string out;
    out.swap(restartProblem_);
    return out;
}

uint64_t Lv2Processor::workerRefused() const noexcept {
    uint64_t n = workerRefused_.load(std::memory_order_relaxed);
    if (workerThread_) n += workerThread_->refused.load(std::memory_order_relaxed);
    return n;
}

uint32_t Lv2Processor::currentLatency() const noexcept { return active_ ? latency_.load(std::memory_order_relaxed) : 0; }

bool Lv2Processor::refreshLatency() noexcept {
    const uint32_t latency = currentLatency();
    const bool changed = latency != descriptor_.latencyFrames;
    descriptor_.latencyFrames = latency;
    return changed;
}

bool Lv2Processor::askedForMore() noexcept {
    bool worked = worked_.exchange(false, std::memory_order_relaxed);
    if (workerThread_ && workerThread_->worked.exchange(false, std::memory_order_relaxed)) worked = true;
    return worked || (!workerThread_ && !requests_->empty()) || currentLatency() != descriptor_.latencyFrames;
}

bool Lv2Processor::saveBlob(std::vector<uint8_t>& out) const {
    out.assign(kStateMagic, kStateMagic + 8);
    Host::put32(out, 0);  // the count, set below
    const auto* s = static_cast<const LV2_State_Interface*>(state_);
    if (!handle_ || !s) return true;
    Host::StateWriter writer{&out};
    const LV2_State_Status status =
        s->save(handle_, &Host::store, &writer, LV2_STATE_IS_POD | LV2_STATE_IS_PORTABLE, host_->saveFeatures);
    if (status != LV2_STATE_SUCCESS || writer.failed) return false;
    for (int i = 0; i < 4; ++i) out[8 + i] = static_cast<uint8_t>(writer.count >> (8 * i));
    return true;
}

bool Lv2Processor::restoreBlob(const uint8_t* data, std::size_t size) noexcept {
    try {
        if (size < 12 || std::memcmp(data, kStateMagic, 8) != 0 || size > kMaxLv2StateBytes) return false;
        auto get32 = [&](std::size_t at) {
            return static_cast<uint32_t>(data[at]) | static_cast<uint32_t>(data[at + 1]) << 8 |
                   static_cast<uint32_t>(data[at + 2]) << 16 | static_cast<uint32_t>(data[at + 3]) << 24;
        };
        const uint32_t count = get32(8);
        if (count > kMaxStateProperties) return false;
        Host::StateReader reader;
        std::size_t at = 12;
        auto text = [&](uint32_t& id) {
            if (at + 4 > size) return false;
            const uint32_t n = get32(at);
            at += 4;
            if (n == 0 || n > kMaxStateKeyBytes || n > size - at) return false;
            id = UridMap::instance().map(std::string_view(reinterpret_cast<const char*>(data + at), n));
            at += n;
            return id != 0;
        };
        for (uint32_t k = 0; k < count; ++k) {
            Host::StateItem item{};
            if (!text(item.key) || !text(item.type) || at + 8 > size) return false;
            item.flags = get32(at);
            item.size = get32(at + 4);
            at += 8;
            if (item.size > size - at) return false;
            item.value = data + at;
            at += item.size;
            reader.items.push_back(item);
        }
        if (at != size) return false;
        if (!handle_) return true;  // validated only (no instance yet)
        const auto* s = static_cast<const LV2_State_Interface*>(state_);
        if (!s) return count == 0;
        const ThreadMark main(tMain, this);
        const ThreadMark direct(tDirect, this);
        return s->restore(handle_, &Host::retrieve, &reader, 0, host_->restoreFeatures) == LV2_STATE_SUCCESS;
    } catch (...) {
        return false;
    }
}

bool Lv2Processor::saveState(uint8_t* destination, uint32_t capacity, uint32_t& written) const noexcept {
    written = 0;
    try {
        std::vector<uint8_t> bytes;
        if (hasPendingState_) bytes = pendingState_;  // not restored yet (no instance, or a restore that failed)
        else if (abandoned_ || !saveBlob(bytes)) return false;  // abandoned: its stuck worker thread is in it
        if (bytes.size() > capacity || !destination) return false;
        std::memcpy(destination, bytes.data(), bytes.size());
        written = static_cast<uint32_t>(bytes.size());
        return true;
    } catch (...) {
        return false;
    }
}

bool Lv2Processor::loadState(const uint8_t* source, uint32_t size, uint32_t version) noexcept {
    if (version != 1 || (size && !source)) return false;
    try {
        if (abandoned_) return false;
        if (size == 0) return true;  // nothing saved: the plug-in keeps its own defaults
        if (!handle_) {
            if (!restoreBlob(source, size)) return false;  // checked now, restored once the instance is made
            pendingState_.assign(source, source + size);
            hasPendingState_ = true;
            return true;
        }
        // restore() is in the instantiation class: no run() meanwhile (a block that comes is refused), and no work()
        // on the worker thread either (stopped, then started again).
        if (!gate_.close()) {
            gate_.open();
            return false;
        }
        const bool running = workerThread_ != nullptr;
        if (!stopWorker()) return false;  // abandoned (the gate stays shut)
        // Work from before the restore is finished first, never delivered after it (a sampler's "load sample X"
        // landing on the preset just loaded): responses waiting and requests still to do, straight to the plug-in.
        // Finished, not dropped: a response may hand over memory only work_response frees.
        finishWork();
        const bool ok = restoreBlob(source, size);
        if (ok) {
            hasPendingState_ = false;  // a state kept from a failed restore is replaced by this one
            pendingState_.clear();
        }
        if (running) startWorker();
        gate_.open();
        return ok;
    } catch (...) {
        return false;
    }
}

}  // namespace caw::hosting

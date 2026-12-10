// Host-side VST3 adapter: opens a VST3 module binary, lists its audio classes and runs one instance (docs/engine.md; the plug-in loader, src/plugin_loader.h, wires it in).
#pragma once

// The sibling of clap_plugin.h, with the same shape and rules. Self-contained: it needs only the C++ standard library
// and the VST3 interface headers (in the .cpp files: steinbergmedia/vst3_pluginterfaces, MIT, cmake/CAWVst3.cmake),
// never the engine core, the registry, the scan or the isolation code, so the same unit runs in-process (Trusted) and
// inside an isolated host process. Nothing of Steinberg's public.sdk, base or VSTGUI is used: every host-side COM
// object (stream, event list, parameter changes and queues, component handler, host application, message and
// attribute list) is this adapter's own (vst3_host_objects.h).
//
// Opening: the caller passes the binary to load, the file scan::resolvePluginBinary(path, Kind::Vst3) finds inside a
// .vst3 bundle (Contents/<arch>/X.so, or the Windows X.vst3). This file does not resolve bundles itself, so that it
// stays free of the scan (which lives in caw_core); the loader batch resolves, scans and then opens the very file.
//
// Every call into the plug-in is untrusted: interface pointers are checked, tresults are checked, counts are clamped,
// strings are copied with bounds (fixed char8/char16 arrays read up to their size), and anything a plug-in gets wrong
// refuses with a reason. Every call into the plug-in is inside try/catch: an exception from its C++ fails closed
// (WrongState, false or silence), and one from process() or reset() marks the instance faulted: silent until the next
// activate(). Callbacks the plug-in makes into the host never let an exception escape.
//
// Threads: VST3's UI thread is this adapter's main thread. A module and every plug-in made from it share one main
// thread: the one that opened the module, until bindMainThread() moves it (call it on the new thread, while no other
// thread uses them). Open, create, activate, deactivate, parameter reads, state, idle, destroying a plug-in and
// closing the module (dropping its last reference: ModuleExit/ExitDll and the unload) happen there; elsewhere the
// calls refuse (WrongState) or do nothing, and a debug build asserts it in the destructors. process() and reset() run
// on whichever thread calls them, one at a time; only they and setParameter() are real-time safe (no allocation,
// lock, log or I/O: everything is preallocated by activate()). What the plug-in does from its audio thread is held to
// the same: a message it sends there (IConnectionPoint::notify) is dropped and counted (droppedMessages()), since the
// component and controller are connected through host proxies that pass messages on the main thread only, and the
// host application makes messages and attribute lists, and their setters fill them, on the main thread only.
//
// Stopping: the caller stops calling process() and reset() before deactivate() or destroying the instance (as with
// ClapPlugin). deactivate() clears active() first, so a process() that starts after it outputs silence, but one
// already running is not waited for; a debug build asserts that none is.

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace caw::hosting {

enum class Vst3Error : uint8_t {
    None,
    InvalidArgument,   // empty path, a bad size, a value out of range
    LoadFailed,        // not a file, or the system loader could not open it
    MissingEntry,      // Linux: no ModuleEntry or ModuleExit (Steinberg: hosts must reject such a module)
    EntryFailed,       // ModuleEntry / InitDll returned false
    MissingFactory,    // no GetPluginFactory, or it returned null
    UnknownClass,      // no listed audio module class has this class id
    CreateFailed,      // createInstance failed or gave no IComponent / IAudioProcessor
    InitializeFailed,  // IComponent::initialize did not return kResultOk
    UnsupportedBuses,  // more buses or channels than the host takes
    ActivateFailed,    // 32-bit float refused, setupProcessing, setActive or setProcessing refused
    WrongState,        // called on the wrong thread or in a state VST3 forbids
    StateFailed,       // getState / setState refused
    StateTooLarge,     // more than kMaxVst3StateBytes
    UnknownParameter,
    QueueFull,         // more parameter changes than the queue holds before the next process()
};

struct Vst3Result {
    bool ok = true;
    Vst3Error error = Vst3Error::None;
    std::string message;
};

using Vst3ClassId = std::array<uint8_t, 16>;

// One audio module class a module's factory lists (copied from PClassInfo, PClassInfo2 or PClassInfoW).
struct Vst3ClassInfo {
    Vst3ClassId cid{};
    std::string name, category, subCategories, vendor, version, sdkVersion;
    int32_t cardinality = 0;
    uint32_t classFlags = 0;
    std::string idText() const;  // the class id as 32 upper-case hex digits
    // Whether `token` is one of the '|'-separated sub-categories ("Instrument", "Fx", "Analyzer", ...).
    bool hasSubCategory(std::string_view token) const noexcept;
};

// One parameter (copied from the controller's ParameterInfo). Values are normalized, 0..1.
struct Vst3ParamInfo {
    uint32_t id = 0;
    std::string title, shortTitle, units;
    int32_t stepCount = 0;
    double defaultNormalized = 0.0;
    int32_t unitId = 0;
    int32_t flags = 0;  // Vst::ParameterInfo::ParameterFlags as given (kCanAutomate = 1, kIsReadOnly = 2, ...)
};

// One audio bus (copied from BusInfo, its channel count after the host's arrangement).
struct Vst3BusInfo {
    uint32_t channels = 0;
    int32_t busType = 0;  // 0 main, 1 aux
    uint32_t flags = 0;
    std::string name;
};

// An event for process(), in the block's frames, non-decreasing (a late or out-of-order one is moved to the last
// frame the block allows, as ClapPlugin does).
struct Vst3InputEvent {
    enum class Type : uint8_t { NoteOn, NoteOff, PolyPressure, Controller, ParamValue, Midi };
    Type type = Type::NoteOn;
    uint32_t frame = 0;
    // Notes and poly pressure: VST3's note tuple (a note off needs its key; noteId -1 = none).
    int32_t noteId = -1;
    int16_t channel = 0;
    int16_t key = 60;
    double velocity = 1.0;  // 0..1: a note's velocity or a poly pressure
    // Controller: a MIDI controller number of Vst::ControllerNumbers (0..127 control change, 128 kAfterTouch,
    // 129 kPitchBend) on `channel`, value 0..1; it reaches the plug-in only through its IMidiMapping.
    uint16_t controller = 0;
    // ParamValue: a parameter id and its normalized value (clamped to 0..1). Controller: the value.
    uint32_t paramId = 0;
    double value = 0.0;
    // Midi: a MIDI 1.0 channel message, converted: notes and poly pressure to events, control change, channel
    // pressure and pitch bend to controllers; anything else is dropped and counted.
    uint8_t midi[3] = {0, 0, 0};
};

// An event the plug-in added to the output list in the last block.
struct Vst3OutputEvent {
    uint32_t frame = 0;
    uint16_t type = 0;  // Vst::Event::EventTypes
    int32_t noteId = -1;
    int16_t channel = -1, key = -1;
    double value = 0.0;  // a note's velocity or a poly pressure
};

// The host's transport for a block (null in process(): free running).
struct Vst3Transport {
    double tempo = 120.0;
    double beat = 0.0;  // song position of the block's first frame, in quarter notes
    uint16_t beatsPerBar = 4;
    bool playing = false;
};

// Limits on what a plug-in may report; past them the host refuses or clamps (never walks past a count).
inline constexpr uint32_t kMaxVst3Classes = 4096;            // classes one factory may list
inline constexpr uint32_t kMaxVst3Parameters = 8192;
inline constexpr uint32_t kMaxVst3Buses = 16;                // per direction and media type
inline constexpr uint32_t kMaxVst3BusChannels = 64;
inline constexpr size_t kMaxVst3BusBufferBytes = 64u << 20;  // every bus's buffers, per direction, at activate
inline constexpr size_t kMaxVst3StateBytes = 64u << 20;      // component and controller state together: 64 MiB
inline constexpr uint32_t kVst3EventCapacity = 4096;         // input events per block (notes, pressure)
inline constexpr uint32_t kVst3OutputEventCapacity = 1024;   // events a plug-in may add per block
inline constexpr uint32_t kVst3ParamQueueCapacity = 1024;    // setParameter changes held until the next block
inline constexpr uint32_t kVst3EditQueueCapacity = 1024;     // the controller's performEdit changes, likewise
inline constexpr uint32_t kVst3PointsPerParameter = 64;      // points one parameter's queue holds in a block
inline constexpr uint32_t kVst3OutputParameterQueues = 256;  // parameters a plug-in may report in a block
inline constexpr uint32_t kVst3OutputValueQueueCapacity = 1024;  // reported values held for the main thread

// Live host-side COM objects (streams, lists, queues, handlers, host applications, messages, attribute lists) of
// every module and plug-in: 0 once all are closed and the plug-in released every reference it took.
int64_t vst3HostObjectsAlive() noexcept;

// What the plug-in asked of the host since the last takeRequests().
struct Vst3HostRequests {
    // IComponentHandler::restartComponent flags (Vst::RestartFlags), or-ed. idle() acts on kLatencyChanged
    // (latency() re-read), kIoChanged (the buses re-read: at once while inactive, else at the next activate(), with
    // needsReactivate() true until then) and kReloadComponent (the buses likewise, and needsRecreate(): the parameter
    // list may have changed, which only a new instance reads); the others are recorded only.
    uint32_t restartFlags = 0;
    uint32_t edits = 0;         // performEdit calls taken (queued for the processor)
    uint32_t refusedEdits = 0;  // performEdit calls refused: off the main thread, unknown id, queue full
};

class Vst3Module;

// One plug-in instance: its component (IComponent, IAudioProcessor) and edit controller (the same object, or a
// separate class connected to it through IConnectionPoint), with the host objects it is given.
class Vst3Plugin {
public:
    // Creates and initializes the class `cid` of an open module on the calling (main) thread: the component, its
    // controller, their connection, the component handler, the controller synchronised with the component's state,
    // stereo main buses where the plug-in takes them (else its own arrangement), the main buses activated, and the
    // parameter list read. Null with the reason in `result`.
    static std::unique_ptr<Vst3Plugin> create(std::shared_ptr<Vst3Module> module, const Vst3ClassId& cid,
                                              Vst3Result& result);
    // Main thread: a new instance of the same class from the same module (a kReloadComponent restart asks for one).
    std::unique_ptr<Vst3Plugin> createAnother(Vst3Result& result) const;
    ~Vst3Plugin();  // stops, deactivates, disconnects, terminates and releases (main thread)
    Vst3Plugin(const Vst3Plugin&) = delete;
    Vst3Plugin& operator=(const Vst3Plugin&) = delete;

    void bindMainThread() noexcept;  // this plug-in and its module (see the top of this file)

    const Vst3ClassInfo& info() const noexcept;
    const std::vector<Vst3BusInfo>& audioInputs() const noexcept;
    const std::vector<Vst3BusInfo>& audioOutputs() const noexcept;
    bool acceptsNotes() const noexcept;           // an event input bus
    bool separateController() const noexcept;     // the controller is its own object (connected)
    bool hasController() const noexcept;
    bool hasMidiMapping() const noexcept;         // the controller implements IMidiMapping

    // ---- Main thread
    // Sizes every buffer and list (UnsupportedBuses past kMaxVst3BusBufferBytes a direction), maps MIDI controllers
    // (IMidiMapping), then setupProcessing, setActive(true), reads the latency and setProcessing(true). Frames
    // 1..2^20. Clears a fault.
    Vst3Result activate(double sampleRate, uint32_t maxFrames);
    void deactivate() noexcept;  // clears active(), then setProcessing(false), setActive(false) (see Stopping above)
    bool active() const noexcept;
    bool faulted() const noexcept;          // process() or reset() threw: silent until activate()
    bool needsReactivate() const noexcept;  // a kIoChanged or kReloadComponent restart came while active
    bool needsRecreate() const noexcept;    // a kReloadComponent restart came: make a new instance for its parameters
    uint32_t latency() const noexcept;  // getLatencySamples, read at activate and after a kLatencyChanged restart

    const std::vector<Vst3ParamInfo>& parameters() const noexcept;
    const Vst3ParamInfo* parameter(uint32_t id) const noexcept;
    // The controller's normalized value (getParamNormalized), and its plain value for a normalized one.
    bool parameterValue(uint32_t id, double& normalized) const noexcept;
    bool plainValue(uint32_t id, double normalized, double& plain) const noexcept;
    // Any thread that is the only one setting parameters (the queue has one producer): a normalized value (clamped)
    // for the processor at frame 0 of the next process() (VST3 has no other path to the processor). On the main
    // thread the controller is also told (setParamNormalized).
    Vst3Result setParameter(uint32_t id, double normalized) noexcept;

    // The component's and the controller's state (getState into a bounded IBStream), at most kMaxVst3StateBytes
    // together. Loading: component setState, then the controller's setComponentState with the same bytes, then
    // its setState with its own (skipped when empty). A controller that does not implement getState or setState
    // (kNotImplemented) is not a failure.
    Vst3Result saveState(std::vector<uint8_t>& component, std::vector<uint8_t>& controller);
    Vst3Result loadState(const uint8_t* component, size_t componentSize, const uint8_t* controller,
                         size_t controllerSize);

    // Requests recorded since the last call (cleared).
    Vst3HostRequests takeRequests() noexcept;
    // Acts on the restarts asked for (Vst3HostRequests::restartFlags), and passes the parameter values the plug-in
    // reported in its output parameter changes to the controller (setParamNormalized) and to outputValue(). Returns
    // true when latency() changed.
    bool idle() noexcept;
    // The last value the plug-in reported for a parameter (a meter, or a value it changed itself), as of idle().
    bool outputValue(uint32_t id, double& normalized) const noexcept;

    // ---- Audio thread
    // One block: `in` and `out` are stereo (in may be null: silence). Events sorted by frame. Returns false and
    // writes silence on any failure (inactive, faulted, too many frames, process refused or threw). NaN and Inf
    // output become 0. `accepted`, when given, has eventCount entries: 1 for each event passed on, else 0. The
    // values the plug-in reports (its output parameter changes, the last per parameter) are queued for idle().
    bool process(const float* const* in, float* const* out, uint32_t frames, const Vst3InputEvent* events,
                 uint32_t eventCount, const Vst3Transport* transport = nullptr, uint8_t* accepted = nullptr) noexcept;
    // VST3 has no reset: setProcessing(false) then setProcessing(true), which the interface allows on the
    // processing thread for clearing delay lines and the like.
    void reset() noexcept;
    uint64_t droppedEvents() const noexcept;     // past a capacity, unknown parameter, unmapped controller, ...
    uint32_t deliveredEvents() const noexcept;   // the caller's events the last process() passed on
    uint32_t outputEventCount() const noexcept;  // valid until the next process()
    bool outputEvent(uint32_t index, Vst3OutputEvent& out) const noexcept;  // frame clamped to the block
    uint64_t droppedMessages() const noexcept;   // notify calls off the main thread, refused
    uint64_t droppedOutputValues() const noexcept;  // reported values past the queue for idle()

    bool isMainThread() const noexcept;

    struct Impl;

private:
    explicit Vst3Plugin(std::unique_ptr<Impl> impl);
    std::unique_ptr<Impl> impl_;
};

// An open VST3 module: loaded, entered (ModuleEntry on Linux, InitDll on Windows), its factory taken and its audio
// module classes copied. Shared by the plug-ins made from it; the factory release, ModuleExit/ExitDll and the
// unload happen when the last one goes.
class Vst3Module {
public:
    // `binaryPath` (UTF-8) is the shared library itself (see the top of this file). macOS is refused.
    // `loadFrom`, when given, is what the system loader opens instead, `loadFd` the held file's descriptor (as
    // ClapBundle::open takes them).
    static std::shared_ptr<Vst3Module> open(const std::string& binaryPath, Vst3Result& result,
                                            const std::string& loadFrom = {}, int loadFd = -1);
    ~Vst3Module();
    Vst3Module(const Vst3Module&) = delete;
    Vst3Module& operator=(const Vst3Module&) = delete;

    const std::string& path() const noexcept { return path_; }
    void* nativeHandle() const noexcept { return handle_; }  // the dlopen handle or HMODULE
    // Classes of category "Audio Module Class" with a valid entry, in factory order. Other categories (controllers,
    // test providers) are not listed; a duplicate class id or one that could not be read is named in skipped().
    const std::vector<Vst3ClassInfo>& classes() const noexcept { return classes_; }
    const std::vector<std::string>& skipped() const noexcept { return skipped_; }
    uint32_t factoryVersion() const noexcept { return factoryVersion_; }  // 1, 2 or 3 (IPluginFactory3)
    const Vst3ClassInfo* find(const Vst3ClassId& cid) const noexcept;
    const Vst3ClassInfo* findByName(std::string_view name) const noexcept;
    bool onMainThread() const noexcept;
    void bindMainThread() noexcept;

private:
    friend class Vst3Plugin;
    Vst3Module() = default;
    std::string path_;
    void* handle_ = nullptr;
    void* exit_ = nullptr;      // ModuleExit / ExitDll, called only after an entry that returned true
    void* factory_ = nullptr;   // IPluginFactory*
    void* host_ = nullptr;      // the host application (IHostApplication*) given to every plug-in as its context
    uint32_t factoryVersion_ = 0;
    std::atomic<std::thread::id> mainThread_{};
    std::vector<Vst3ClassInfo> classes_;
    std::vector<std::string> skipped_;
};

const char* vst3ErrorName(Vst3Error error) noexcept;

}  // namespace caw::hosting

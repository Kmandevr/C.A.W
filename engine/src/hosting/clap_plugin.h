// Host-side CLAP adapter: opens a .clap file, lists its plug-ins and runs one instance (docs/engine.md; the plug-in loader, src/plugin_loader.h, wires it in).
#pragma once

// Self-contained: it needs only the C++ standard library and the CLAP headers (in clap_plugin.cpp), never the
// engine core, the registry or the isolation code, so the same unit runs in-process (Trusted) and inside an
// isolated host process. Every call into the plug-in is untrusted: function pointers are checked before each call,
// strings are copied with bounds, counts are clamped, and anything a plug-in gets wrong refuses with a reason.
//
// Threads follow CLAP's two symbolic threads (clap/ext/thread-check.h). A bundle and every plug-in made from it share
// one main thread: the thread that opened the bundle, until bindMainThread() moves it (call it on the new thread,
// while no other thread uses them). Open, create, activate, deactivate, parameters, state, idle, destroying a plug-in
// and closing the bundle (dropping its last reference, which runs deinit and unloads the code) happen there; a
// debug build asserts it in the destructors, and the other calls refuse (WrongState) or do nothing elsewhere.
// process() and reset() run on the audio thread, which is whichever thread calls them (one at a time). Only
// process(), reset() and setParameter() (while active) are real-time safe: no allocation, lock, log or I/O
// (everything they use is preallocated by activate()). Which thread is the main one when the engine wires this in
// (the control thread in-process, the isolated host's loop) is the later batch's choice (docs/decisions.md).

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace caw::hosting {

enum class ClapError : uint8_t {
    None,
    InvalidArgument,      // empty path or id, a bad size, a value out of range
    LoadFailed,           // the system loader could not open the file
    MissingEntry,         // no clap_entry symbol, or its functions are missing
    IncompatibleVersion,  // clap_version_is_compatible refused the entry's, a descriptor's or a plug-in's version
    InitFailed,           // clap_entry.init returned false
    MissingFactory,       // no clap.plugin-factory, or its functions are missing
    UnknownId,            // no listed plug-in has this id
    CreateFailed,         // create_plugin returned null, a plug-in with missing functions, or another plug-in
    PluginInitFailed,     // clap_plugin.init returned false
    UnsupportedPorts,     // more audio ports or channels than the host takes
    ActivateFailed,
    WrongState,           // called in a state CLAP forbids (state while ..., activate while active, ...)
    StateFailed,          // the plug-in refused to save or load, or no state extension
    StateTooLarge,        // more than kMaxClapStateBytes
    UnknownParameter,
    QueueFull,            // more parameter changes than the queue holds before the next process()
};

struct ClapResult {
    bool ok = true;
    ClapError error = ClapError::None;
    std::string message;
};

// One plug-in a bundle lists (copied from its clap_plugin_descriptor).
struct ClapPluginInfo {
    std::string id, name, vendor, url, version, description;
    std::vector<std::string> features;
    bool hasFeature(std::string_view feature) const noexcept;
};

// One parameter (copied from its clap_param_info). `flags` holds the CLAP_PARAM_* bits as given.
struct ClapParamInfo {
    uint32_t id = 0;
    uint32_t flags = 0;
    void* cookie = nullptr;
    std::string name;
    std::string module;
    double minimum = 0.0, maximum = 0.0, defaultValue = 0.0;
};

// One audio port (copied from its clap_audio_port_info).
struct ClapPortInfo {
    uint32_t id = 0;
    uint32_t channels = 0;
    uint32_t flags = 0;
    std::string name;
};

// An event for process(), in the block's frames, non-decreasing (an out-of-order or late event is moved to the
// block's last frame it may use, never dropped silently: see process()).
struct ClapInputEvent {
    enum class Type : uint8_t { NoteOn, NoteOff, ParamValue, Midi };
    Type type = Type::NoteOn;
    uint32_t frame = 0;
    // Notes: CLAP's note tuple (-1 = wildcard for note off; a note on needs channel and key >= 0).
    int32_t noteId = -1;
    int16_t channel = 0;
    int16_t key = 60;
    double velocity = 1.0;  // 0..1
    // ParamValue: a parameter id and its plain value (clamped to the parameter's range).
    uint32_t paramId = 0;
    double value = 0.0;
    // Midi: a MIDI 1.0 channel message, sent as is to note port 0 when it takes the MIDI dialect (else dropped).
    uint8_t midi[3] = {0, 0, 0};
};

// An event the plug-in pushed in the last block (its CLAP type and space; the fields its type has).
struct ClapOutputEvent {
    uint32_t frame = 0;
    uint16_t spaceId = 0;
    uint16_t type = 0;  // CLAP_EVENT_* in the core space
    int32_t noteId = -1;
    int16_t channel = -1, key = -1;
    uint32_t paramId = 0;
    double value = 0.0;  // a note's velocity or a parameter's value
    uint8_t midi[3] = {0, 0, 0};
};

// The host's transport for a block (null in process(): free running).
struct ClapTransport {
    double tempo = 120.0;
    double beat = 0.0;  // song position of the block's first frame, in beats
    uint16_t beatsPerBar = 4;
    bool playing = false;
};

// Limits on what a plug-in may report; past them the host refuses or clamps (never walks past a count).
inline constexpr uint32_t kMaxClapPlugins = 4096;          // plug-ins one bundle may list
inline constexpr uint32_t kMaxClapParameters = 8192;
inline constexpr uint32_t kMaxClapAudioPorts = 16;         // per direction
inline constexpr uint32_t kMaxClapPortChannels = 64;
inline constexpr uint32_t kMaxClapFeatures = 64;
inline constexpr size_t kMaxClapText = 4096;               // descriptor strings, log messages
inline constexpr size_t kMaxClapStateBytes = 64u << 20;    // 64 MiB
inline constexpr uint32_t kClapEventCapacity = 4096;       // input events per block, queued changes included
inline constexpr uint32_t kClapOutputEventCapacity = 1024; // events a plug-in may push per block
inline constexpr uint32_t kClapParamQueueCapacity = 1024;  // setParameter changes held until the next block

class ClapBundle;

// What the plug-in asked of the host since the last takeRequests() (CLAP_PARAM_RESCAN_* flags as given).
struct ClapHostRequests {
    bool restart = false, process = false, callback = false, paramsFlush = false, stateDirty = false,
         latencyChanged = false;
    uint32_t paramsRescan = 0;
    uint32_t audioPortsRescan = 0;
};

// One plug-in instance and the minimal clap_host it is given. Its extensions: log (forwarded to the sink off the
// audio thread, dropped on it), thread-check (answered from the recorded thread ids), params (rescan, clear and
// flush requests recorded), state (mark_dirty recorded), latency (changed recorded) and audio-ports (no rescan
// supported; a request recorded). Every other extension is refused (null).
class ClapPlugin {
public:
    using LogSink = std::function<void(int32_t severity, std::string_view message)>;

    // Creates and initialises the plug-in `id` of an open bundle on the calling (main) thread, then reads its
    // audio ports, note ports and parameters. Null with the reason in `result`.
    static std::unique_ptr<ClapPlugin> create(std::shared_ptr<ClapBundle> bundle, std::string_view id,
                                              ClapResult& result);
    ~ClapPlugin();  // stops, deactivates and destroys the instance (main thread)
    ClapPlugin(const ClapPlugin&) = delete;
    ClapPlugin& operator=(const ClapPlugin&) = delete;

    // Makes the calling thread the main thread of this plug-in and its bundle (see the top of this file).
    void bindMainThread() noexcept;

    const ClapPluginInfo& info() const noexcept;
    const std::vector<ClapPortInfo>& audioInputs() const noexcept;
    const std::vector<ClapPortInfo>& audioOutputs() const noexcept;
    // Whether note port 0 takes CLAP note events, MIDI, or neither (no note input).
    bool acceptsNotes() const noexcept;

    // ---- Main thread
    // Prepares every buffer and event list, then activates. Frames are clamped by CLAP to [1, INT32_MAX].
    ClapResult activate(double sampleRate, uint32_t minFrames, uint32_t maxFrames);
    // Stops processing if needed (called here on the main thread, once the audio thread no longer runs the
    // instance), then deactivates.
    void deactivate() noexcept;
    bool active() const noexcept;
    // The plug-in's latency in frames, read at activate() and again after a latency-changed request; 0 inactive.
    uint32_t latency() const noexcept;

    const std::vector<ClapParamInfo>& parameters() const noexcept;
    const ClapParamInfo* parameter(uint32_t id) const noexcept;
    // The plug-in's current value (clap_plugin_params.get_value).
    bool parameterValue(uint32_t id, double& value) const noexcept;
    // Any thread that is the only one setting parameters (the queue has one producer): the change is applied at
    // frame 0 of the next process(). While inactive it is flushed at once (main thread only, then). Clamped.
    ClapResult setParameter(uint32_t id, double value) noexcept;

    // State through clap_ostream / clap_istream, at most kMaxClapStateBytes.
    ClapResult saveState(std::vector<uint8_t>& out);
    ClapResult loadState(const uint8_t* data, size_t size);

    // Requests recorded since the last call (cleared). idle() does what the main thread owes the plug-in: its
    // on_main_thread callback, a parameter flush while inactive, a rescan of parameter info, a latency re-read.
    ClapHostRequests takeRequests() noexcept;
    void idle();
    // Main thread: whether the plug-in asked for a restart (clap_host.request_restart) since the last call (cleared;
    // takeRequests() reports it too). The owner deactivates and activates the instance (ClapProcessor::serviceRestart).
    bool takeRestartRequest() noexcept;
    // Main thread, inactive: the audio ports read again (a restart may change them). Refuses as create() does.
    ClapResult rescanAudioPorts();

    // Messages from the plug-in's log extension (called off the audio thread only; the sink must be thread-safe).
    void setLogSink(LogSink sink);

    // While a holder keeps views of parameters() (ClapProcessor does), a rescan of parameter info the plug-in asks
    // for is not done: parameterRescanNeeded() turns true instead, for the owner to recreate the holder.
    void lockParameterInfo() noexcept;
    bool parameterRescanNeeded() const noexcept;
    uint64_t droppedLogMessages() const noexcept;

    // ---- Audio thread
    // One block: `in` and `out` are stereo (in may be null: silence). Events sorted by frame. Returns false and
    // writes silence on any failure (inactive, too many frames, start_processing or process refused). Calls
    // start_processing first if it has not run since activate(). NaN and Inf output become 0.
    bool process(const float* const* in, float* const* out, uint32_t frames, const ClapInputEvent* events,
                 uint32_t eventCount, const ClapTransport* transport = nullptr) noexcept;
    void reset() noexcept;  // clap_plugin.reset (audio thread, active)
    // Events dropped (past kClapEventCapacity, unknown parameter, plug-in output past its capacity) so far.
    uint64_t droppedEvents() const noexcept;
    // Events the plug-in pushed in the last block (audio thread, valid until the next process()).
    uint32_t outputEventCount() const noexcept;
    bool outputEvent(uint32_t index, ClapOutputEvent& out) const noexcept;
    // How many of the caller's events the last process() put in the plug-in's list (0 when it failed before that).
    uint32_t deliveredEvents() const noexcept;

    // The thread-check answers (exposed for tests).
    bool isMainThread() const noexcept;
    bool isAudioThread() const noexcept;

    struct Impl;

private:
    explicit ClapPlugin(std::unique_ptr<Impl> impl);
    std::unique_ptr<Impl> impl_;
};

// An open .clap file: loaded, entry checked and initialised, factory read and its descriptors copied. Shared by
// the plug-ins made from it (each keeps it open); deinit and unload when the last one goes.
class ClapBundle {
public:
    // On Linux and Windows a .clap is the shared library itself; a macOS bundle directory is not read (refused).
    // `loadFrom`, when given, is what the system loader opens instead of `path` (the plug-in loader's
    // /proc/self/fd/N for a file it holds open since its scan); `path` is still checked and given to init. `loadFd`,
    // the held file's descriptor, is what Android loads from (dlopenHeld).
    static std::shared_ptr<ClapBundle> open(const std::string& path, ClapResult& result,
                                            const std::string& loadFrom = {}, int loadFd = -1);
    ~ClapBundle();
    ClapBundle(const ClapBundle&) = delete;
    ClapBundle& operator=(const ClapBundle&) = delete;

    const std::string& path() const noexcept { return path_; }
    void* nativeHandle() const noexcept { return handle_; }  // the dlopen handle or HMODULE
    // Listed plug-ins with a valid descriptor, in factory order (one with a missing or duplicate id is left out
    // and named in skipped()).
    const std::vector<ClapPluginInfo>& plugins() const noexcept { return plugins_; }
    const std::vector<std::string>& skipped() const noexcept { return skipped_; }
    const ClapPluginInfo* find(std::string_view id) const noexcept;
    bool onMainThread() const noexcept;
    void bindMainThread() noexcept;  // ClapPlugin::bindMainThread calls it

private:
    friend class ClapPlugin;
    ClapBundle() = default;
    std::string path_;
    void* handle_ = nullptr;
    const void* entry_ = nullptr;    // const clap_plugin_entry_t*
    const void* factory_ = nullptr;  // const clap_plugin_factory_t*
    bool initialised_ = false;
    std::atomic<std::thread::id> mainThread_{};
    std::vector<ClapPluginInfo> plugins_;
    std::vector<std::string> skipped_;
};

const char* clapErrorName(ClapError error) noexcept;

}  // namespace caw::hosting

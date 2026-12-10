// The isolated plug-in host's control messages: versioned, bounded frames for load, describe, state, prepare and shutdown.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

// CAW_ISOLATED_HOST (used by the loader's Isolated path, isolated_module.h): the engine (IsolatedProcessor) sends
// requests over a pipe or socket and the
// host (caw_plugin_host) answers each with one Reply carrying the same request id. A frame is a 16-byte header
// (little-endian: magic "CAWC", version, type, request id, payload bytes) and at most kMaxControlPayload bytes of
// payload. Strings are a u16 length and that many bytes, numbers little-endian. Either side treats the other's frames
// as limited input: a wrong magic or an oversized payload ends the channel (the stream can no longer be trusted to be
// in step), any other bad field is refused with a Reply. The audio never passes here: it uses the shared ring, and so do
// parameter changes while the audio runs (BlockEventKind::Parameter, spsc_ring.h).
// A Reply is a u32 status, a u64 value and a text, then a body for the requests that have one (Describe, StateSave,
// StateRead; empty otherwise). The engine reads every Reply as untrusted: the description is checked field by field
// (decodeDescribePage, checkDescribed) and the state's size against kMaxIsolatedStateBytes and the chunk it asked for.
namespace caw::isolation {

inline constexpr uint32_t kControlMagic = 0x43574143u;  // "CAWC" in little-endian byte order
inline constexpr uint16_t kControlVersion = 5;  // 2: Describe, the state requests, SetParameters, Reply bodies;
                                                // 3: Load carries the scanned file's SHA-256;
                                                // 4: Load carries the file's format and a rate; List (plug-in
                                                // files); Latency; 5: LoadFormat::Lv2, List carries a vendor,
                                                // Load carries flags (kLoadOffline)
inline constexpr std::size_t kControlHeaderBytes = 16;
inline constexpr uint32_t kMaxControlPayload = 65536;
inline constexpr std::size_t kMaxControlPath = 2048;  // a component file's path, in bytes
inline constexpr std::size_t kMaxControlId = 256;     // a component id, in bytes
inline constexpr std::size_t kMaxControlSha256 = 64;  // a SHA-256 in hex

// What a Load or List names: a C.A.W component library, or a third-party CLAP or VST3 file or LV2 bundle
// (CAW_PLUGIN_HOSTING).
enum class LoadFormat : uint32_t { Component = 0, Clap = 1, Vst3 = 2, Lv2 = 3 };

// Load's flags. kLoadOffline: an offline render's host (export, stems): a plug-in's instance does at once the work a
// format would hand to another thread (an LV2 worker's, HostedInstance::runOffline), so the render does not depend on
// timing. Any other bit is refused (BadMessage).
inline constexpr uint32_t kLoadOffline = 1u;

enum class ControlType : uint16_t {
    Hello = 1,      // engine: u16 version | reply value: the host's process id
    // engine: string path, string component id, string SHA-256 (64 lowercase hex digits the engine's scan gave, or
    // empty), u32 format (LoadFormat), f64 sample rate, u32 max frames, u32 flags (kLoadOffline). With a SHA-256 the host refuses a file whose
    // own scan (before it is opened) gives another: LoadFailed. A plug-in (Clap, Vst3) is scanned, checked and opened
    // as the plug-in loader's Trusted path does (plugin_loader.h, PluginFile), its instance made and activated once at
    // the rate and frames to learn its latency (the description's), then deactivated; one that takes notes or MIDI is
    // refused (LoadFailed: the host passes none yet). A component ignores the rate and frames.
    Load = 2,
    Prepare = 3,    // engine: f64 sample rate, u32 max frames, u32 channels; the host's audio loop starts
    Release = 4,    // engine: (nothing); the audio loop stops and the component is deactivated
    Shutdown = 5,   // engine: (nothing); the host replies and exits
    TestFault = 6,  // engine: u32 kind (ControlFault), u32 argument; only a host started with --allow-test-faults
    // engine: u32 first parameter | reply value: the parameter count; body: a page of the loaded component's
    // description from that parameter on (encodeDescribePage). The engine asks page by page until it has them all.
    Describe = 7,
    // engine: (nothing); the host keeps a copy of the component's state | reply value: its size in bytes (at most
    // kMaxIsolatedStateBytes); body: u32 state version. Read it with StateRead.
    StateSave = 8,
    StateRead = 9,        // engine: u64 offset, u32 most bytes (at most kMaxStateChunk) | body: the bytes from there
    StateLoadBegin = 10,  // engine: u64 size (at most the description's maxStateBytes), u32 state version
    StateLoadData = 11,   // engine: u64 offset (the bytes sent so far), then up to kMaxStateChunk bytes
    // engine: (nothing); all the bytes have come. Before Prepare the host keeps the state and loads it right after the
    // component activates (Prepare fails with StateFailed when the component refuses it); while the audio runs it
    // pauses its audio loop, loads it and goes on.
    StateLoadEnd = 12,
    // engine: u32 first index, u32 count, count f32 plain values; before Prepare only (a restarted host's parameters).
    SetParameters = 13,
    // engine: string path, string SHA-256 (as Load's), u32 format (Clap or Vst3) | reply value: the plug-in count;
    // body: the file's plug-ins (encodeList). Before any Load; the host opens the file as Load does, lists it and
    // closes it. For Clap and Vst3, Load's and List's SHA-256 is required (64 hex digits): the host never opens a
    // plug-in file unchecked.
    List = 14,
    // engine: (nothing) | reply value: the loaded component's latency now, in frames (at most kMaxDescribedLatency).
    // A plug-in's is read again after a state loads and after its main-thread work (idle) reports a change, so it can
    // differ from the described one (Load's, with the plug-in's default state); the engine's pump asks for it and
    // compensates the difference (isolated_module.h).
    Latency = 15,
    Reply = 100,    // host: u32 status (ControlStatus), u64 value, string text, then the request's body (if any)
};

enum class ControlStatus : uint32_t {
    Ok = 0,
    BadMessage = 1,    // a field out of range, or a type the host does not know
    WrongState = 2,    // e.g. Prepare before Load
    LoadFailed = 3,    // the component did not load or create
    PrepareFailed = 4, // activate refused, or the ring cannot carry the request
    Unsupported = 5,   // another protocol version, or a test fault without --allow-test-faults
    StateFailed = 6,   // the component refused to save or load a state, or the bytes did not add up
};

enum class ControlFault : uint32_t {
    Crash = 1,  // the host's audio thread ends the process abnormally at its next block
    Hang = 2,   // the host's audio thread stops beating and never returns
    Pause = 3,  // the host's audio thread stops beating for the argument's milliseconds (at most 10,000), then goes on
};
inline constexpr uint32_t kMaxTestPauseMs = 10000;
inline constexpr std::size_t kMaxReplyText = 1024;  // bytes of a Reply's text
// The most bytes a Reply's body holds: what is left after its status, value and an empty text (a Reply with a body
// has no text).
inline constexpr std::size_t kMaxReplyBody = kMaxControlPayload - (4 + 8 + 2);

// The description's and the state's hard limits (the engine refuses a Reply past them).
inline constexpr uint32_t kMaxDescribedParameters = 4096;
inline constexpr std::size_t kMaxDescribedName = 256;  // bytes of a component's name, a parameter's id or name
inline constexpr std::size_t kMaxDescribedUnit = 64;
inline constexpr uint32_t kMaxDescribedChannels = 1024;  // audio channels in or out, all ports together
inline constexpr uint32_t kMaxDescribedLatency = 1u << 24;
inline constexpr uint32_t kMaxDescribedChoices = 4096;
inline constexpr uint32_t kMaxDescribedSmoothing = 1u << 20;
inline constexpr uint64_t kMaxIsolatedStateBytes = 64ull << 20;  // as the CLAP and VST3 adapters' 64 MiB
inline constexpr uint32_t kMaxStateChunk = kMaxControlPayload - 1024;  // a StateRead or StateLoadData's bytes

// A described parameter (Describe), in the component's descriptor order: its index is a Parameter event's index.
inline constexpr uint32_t kDescribedAutomatable = 1u, kDescribedModulatable = 2u, kDescribedMidiMappable = 4u;
struct DescribedParameter {
    std::string id, name, unit;
    double minimum = 0.0, maximum = 1.0, defaultValue = 0.0, step = 0.0;
    uint32_t curve = 0;            // caw::ParameterCurve: 0 linear, 1 exponential
    uint32_t smoothingFrames = 0;  // at most kMaxDescribedSmoothing
    uint32_t flags = 0;            // kDescribed* bits
    uint32_t choiceCount = 0;      // a choice parameter's label count (the labels are not described)
    bool operator==(const DescribedParameter&) const = default;
};
// The loaded component as the host describes it: the engine's copy of its descriptor, all of it checked.
struct IsolatedDescriptor {
    std::string id, name;
    uint32_t role = 0;      // caw::ModuleRole
    uint32_t version = 1;   // the component's own version
    uint32_t inputChannels = 0, outputChannels = 0;  // audio channels, all audio ports together
    uint32_t latencyFrames = 0;
    uint32_t tailFrames = 0;     // caw::kInfiniteTail for one that never falls silent
    // At most kMaxIsolatedStateBytes (the host caps a larger declaration). The state's version is not described: a
    // component behind the C interface reports it only with a saved state (StateSave's reply).
    uint32_t maxStateBytes = 0;
    std::vector<DescribedParameter> parameters;
    bool operator==(const IsolatedDescriptor&) const = default;
};

// A plug-in file's listing (List): at most kMaxListedPlugins plug-ins, each an id and a name, and at most
// kMaxListedSkipped reasons for plug-ins the file holds that could not be listed.
inline constexpr uint32_t kMaxListedPlugins = 256;
inline constexpr uint32_t kMaxListedSkipped = 64;
struct ListedPlugin {
    std::string id;    // at most kMaxControlId bytes, never empty
    std::string name;  // at most kMaxDescribedName bytes
    std::string vendor = {};  // at most kMaxDescribedName bytes; may be empty
    bool operator==(const ListedPlugin&) const = default;
};

struct ControlHeader {
    uint32_t magic = kControlMagic;
    uint16_t version = kControlVersion;
    uint16_t type = 0;
    uint32_t requestId = 0;
    uint32_t payloadBytes = 0;
};

// Encodes / decodes the 16-byte header. decodeHeader fails (with the reason) on a wrong magic or a payload over
// kMaxControlPayload; the version and type are the caller's to judge.
void encodeHeader(const ControlHeader& h, unsigned char out[kControlHeaderBytes]) noexcept;
bool decodeHeader(const unsigned char in[kControlHeaderBytes], ControlHeader* out, std::string* error);

// A payload being written. Fails (ok() false) once it would pass kMaxControlPayload or a string its limit.
class ControlWriter {
public:
    void u16(uint16_t v);
    void u32(uint32_t v);
    void u64(uint64_t v);
    void f64(double v);
    void str(const std::string& s, std::size_t maxBytes);
    void raw(const void* p, std::size_t n) { put(p, n); }
    void f32(float v);
    bool ok() const noexcept { return ok_; }
    const std::vector<unsigned char>& bytes() const noexcept { return bytes_; }

private:
    void put(const void* p, std::size_t n);
    std::vector<unsigned char> bytes_;
    bool ok_ = true;
};

// A payload being read: every read is bounded by the payload's size; the first short read fails it for good.
class ControlReader {
public:
    ControlReader(const unsigned char* data, std::size_t size) noexcept : data_(data), size_(size) {}
    uint16_t u16() noexcept;
    uint32_t u32() noexcept;
    uint64_t u64() noexcept;
    double f64() noexcept;
    std::string str(std::size_t maxBytes);  // refuses a longer string, or one with a NUL byte
    float f32() noexcept;
    // The bytes not yet read (none once failed); rest() consumes them.
    std::size_t remaining() const noexcept { return ok_ ? size_ - pos_ : 0; }
    const unsigned char* rest() noexcept {
        const unsigned char* p = data_ + pos_;
        pos_ = size_;
        return p;
    }
    bool ok() const noexcept { return ok_; }
    bool done() const noexcept { return ok_ && pos_ == size_; }  // read exactly the whole payload

private:
    bool take(void* p, std::size_t n) noexcept;
    const unsigned char* data_;
    std::size_t size_;
    std::size_t pos_ = 0;
    bool ok_ = true;
};

// A Reply's text made safe to send: NUL bytes removed, cut to at most `maxBytes` at a UTF-8 character boundary.
std::string safeReplyText(const std::string& text, std::size_t maxBytes = kMaxReplyText);

// One whole frame (header + payload) as bytes, for a channel to write; empty when the payload is over the limit.
std::vector<unsigned char> encodeFrame(ControlType type, uint32_t requestId, const ControlWriter& payload);

// Writes a page of `d` from parameter `first` on into `w` (a Reply's body, empty so far): the header, then as many
// parameters as fit in kMaxReplyBody. False when not even the header and one parameter (if any are left) fit, or a string
// is over its limit. `count` gets the parameters written.
// `maxCount` caps the page's parameters (tests: a host that sends one a page).
bool encodeDescribePage(const IsolatedDescriptor& d, uint32_t first, ControlWriter* w, uint32_t* count,
                        uint32_t maxCount = 0xffffffffu);
// Reads a page: the header into `header` (its parameters left empty), the description's parameter count into
// `totalParameters`, and the page's parameters appended to `params`.
// Fails closed (with the reason) on any field out of range: counts, string lengths, non-finite values or ones past the
// float range (parameter values travel as f32), inverted ranges, a
// default outside its range, unknown bits, a page that does not start at `first` or runs past the count, bytes left
// over.
bool decodeDescribePage(ControlReader& r, uint32_t first, IsolatedDescriptor* header, uint32_t* totalParameters,
                        std::vector<DescribedParameter>* params, std::string* error);
// A List Reply's body: u32 count, then each plug-in's id, name and vendor; u32 count, then each skipped reason (at most
// kMaxReplyText bytes each). False when a list is over its limit, an id empty or over kMaxControlId, or the whole
// over kMaxReplyBody (names and reasons are made safe and cut here, ids never: a long id is the caller's to skip).
bool encodeList(const std::vector<ListedPlugin>& plugins, const std::vector<std::string>& skipped, ControlWriter* w);
// Reads one, failing closed (with the reason) on a count over its limit, an empty, over-long or duplicate id, a string
// with a NUL byte or over its limit, or bytes left over (both lists then empty). Names and reasons are made safe again
// here (safeReplyText), whatever the host sent.
bool decodeList(ControlReader& r, std::vector<ListedPlugin>* plugins, std::vector<std::string>* skipped,
                std::string* error);
// The whole description's own checks: no empty or duplicate parameter id.
bool checkDescribed(const IsolatedDescriptor& d, std::string* error);

}  // namespace caw::isolation

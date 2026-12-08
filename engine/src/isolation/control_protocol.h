// The isolated plug-in host's control messages: versioned, bounded frames for load, prepare, release and shutdown.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

// Built, not wired (CAW_ISOLATED_HOST): the engine (IsolatedProcessor) sends requests over a pipe or socket and the
// host (caw_plugin_host) answers each with one Reply carrying the same request id. A frame is a 16-byte header
// (little-endian: magic "CAWC", version, type, request id, payload bytes) and at most kMaxControlPayload bytes of
// payload. Strings are a u16 length and that many bytes, numbers little-endian. Either side treats the other's frames
// as limited input: a wrong magic or an oversized payload ends the channel (the stream can no longer be trusted to be
// in step), any other bad field is refused with a Reply. The audio never passes here: it uses the shared ring.
namespace caw::isolation {

inline constexpr uint32_t kControlMagic = 0x43574143u;  // "CAWC" in little-endian byte order
inline constexpr uint16_t kControlVersion = 1;
inline constexpr std::size_t kControlHeaderBytes = 16;
inline constexpr uint32_t kMaxControlPayload = 4096;
inline constexpr std::size_t kMaxControlPath = 2048;  // a component file's path, in bytes
inline constexpr std::size_t kMaxControlId = 256;     // a component id, in bytes

enum class ControlType : uint16_t {
    Hello = 1,      // engine: u16 version | reply value: the host's process id
    Load = 2,       // engine: string path, string component id
    Prepare = 3,    // engine: f64 sample rate, u32 max frames, u32 channels; the host's audio loop starts
    Release = 4,    // engine: (nothing); the audio loop stops and the component is deactivated
    Shutdown = 5,   // engine: (nothing); the host replies and exits
    TestFault = 6,  // engine: u32 kind (ControlFault), u32 argument; only a host started with --allow-test-faults
    Reply = 100,    // host: u32 status (ControlStatus), u64 value, string text
};

enum class ControlStatus : uint32_t {
    Ok = 0,
    BadMessage = 1,    // a field out of range, or a type the host does not know
    WrongState = 2,    // e.g. Prepare before Load
    LoadFailed = 3,    // the component did not load or create
    PrepareFailed = 4, // activate refused, or the ring cannot carry the request
    Unsupported = 5,   // another protocol version, or a test fault without --allow-test-faults
};

enum class ControlFault : uint32_t {
    Crash = 1,  // the host's audio thread ends the process abnormally at its next block
    Hang = 2,   // the host's audio thread stops beating and never returns
    Pause = 3,  // the host's audio thread stops beating for the argument's milliseconds (at most 10,000), then goes on
};
inline constexpr uint32_t kMaxTestPauseMs = 10000;
inline constexpr std::size_t kMaxReplyText = 1024;  // bytes of a Reply's text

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

}  // namespace caw::isolation

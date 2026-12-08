// The isolated plug-in host's control frames: header and payload encoding, every read bounded.
#include "isolation/control_protocol.h"

#include <cstring>

namespace caw::isolation {

namespace {

void putLe(unsigned char* out, uint64_t v, std::size_t n) noexcept {
    for (std::size_t i = 0; i < n; ++i) out[i] = static_cast<unsigned char>(v >> (8 * i));
}

uint64_t getLe(const unsigned char* in, std::size_t n) noexcept {
    uint64_t v = 0;
    for (std::size_t i = 0; i < n; ++i) v |= uint64_t{in[i]} << (8 * i);
    return v;
}

}  // namespace

void encodeHeader(const ControlHeader& h, unsigned char out[kControlHeaderBytes]) noexcept {
    putLe(out, h.magic, 4);
    putLe(out + 4, h.version, 2);
    putLe(out + 6, h.type, 2);
    putLe(out + 8, h.requestId, 4);
    putLe(out + 12, h.payloadBytes, 4);
}

bool decodeHeader(const unsigned char in[kControlHeaderBytes], ControlHeader* out, std::string* error) {
    ControlHeader h;
    h.magic = static_cast<uint32_t>(getLe(in, 4));
    h.version = static_cast<uint16_t>(getLe(in + 4, 2));
    h.type = static_cast<uint16_t>(getLe(in + 6, 2));
    h.requestId = static_cast<uint32_t>(getLe(in + 8, 4));
    h.payloadBytes = static_cast<uint32_t>(getLe(in + 12, 4));
    if (h.magic != kControlMagic) {
        if (error) *error = "control frame: bad magic";
        return false;
    }
    if (h.payloadBytes > kMaxControlPayload) {
        if (error) *error = "control frame: payload over the limit";
        return false;
    }
    *out = h;
    return true;
}

void ControlWriter::put(const void* p, std::size_t n) {
    if (!ok_ || bytes_.size() + n > kMaxControlPayload) {
        ok_ = false;
        return;
    }
    const auto* b = static_cast<const unsigned char*>(p);
    bytes_.insert(bytes_.end(), b, b + n);
}

void ControlWriter::u16(uint16_t v) {
    unsigned char b[2];
    putLe(b, v, 2);
    put(b, 2);
}

void ControlWriter::u32(uint32_t v) {
    unsigned char b[4];
    putLe(b, v, 4);
    put(b, 4);
}

void ControlWriter::u64(uint64_t v) {
    unsigned char b[8];
    putLe(b, v, 8);
    put(b, 8);
}

void ControlWriter::f64(double v) {
    uint64_t bits;
    std::memcpy(&bits, &v, sizeof bits);
    u64(bits);
}

void ControlWriter::str(const std::string& s, std::size_t maxBytes) {
    if (s.size() > maxBytes || s.size() > 0xffffu || s.find('\0') != std::string::npos) {
        ok_ = false;
        return;
    }
    u16(static_cast<uint16_t>(s.size()));
    put(s.data(), s.size());
}

bool ControlReader::take(void* p, std::size_t n) noexcept {
    if (!ok_ || size_ - pos_ < n) {
        ok_ = false;
        std::memset(p, 0, n);
        return false;
    }
    std::memcpy(p, data_ + pos_, n);
    pos_ += n;
    return true;
}

uint16_t ControlReader::u16() noexcept {
    unsigned char b[2];
    take(b, 2);
    return static_cast<uint16_t>(getLe(b, 2));
}

uint32_t ControlReader::u32() noexcept {
    unsigned char b[4];
    take(b, 4);
    return static_cast<uint32_t>(getLe(b, 4));
}

uint64_t ControlReader::u64() noexcept {
    unsigned char b[8];
    take(b, 8);
    return getLe(b, 8);
}

double ControlReader::f64() noexcept {
    const uint64_t bits = u64();
    double v;
    std::memcpy(&v, &bits, sizeof v);
    return v;
}

std::string ControlReader::str(std::size_t maxBytes) {
    const uint16_t n = u16();
    if (!ok_ || n > maxBytes || size_ - pos_ < n) {
        ok_ = false;
        return {};
    }
    std::string s(reinterpret_cast<const char*>(data_ + pos_), n);
    pos_ += n;
    if (s.find('\0') != std::string::npos) {
        ok_ = false;
        return {};
    }
    return s;
}

std::string safeReplyText(const std::string& text, std::size_t maxBytes) {
    std::string out;
    out.reserve(text.size() < maxBytes ? text.size() : maxBytes);
    for (char c : text)
        if (c != '\0') out.push_back(c);
    if (out.size() > maxBytes) {
        std::size_t cut = maxBytes;
        // Back off continuation bytes (10xxxxxx), so the cut falls before a character's lead byte.
        while (cut > 0 && (static_cast<unsigned char>(out[cut]) & 0xc0u) == 0x80u) --cut;
        out.resize(cut);
    }
    return out;
}

std::vector<unsigned char> encodeFrame(ControlType type, uint32_t requestId, const ControlWriter& payload) {
    if (!payload.ok()) return {};
    ControlHeader h;
    h.type = static_cast<uint16_t>(type);
    h.requestId = requestId;
    h.payloadBytes = static_cast<uint32_t>(payload.bytes().size());
    std::vector<unsigned char> frame(kControlHeaderBytes + payload.bytes().size());
    encodeHeader(h, frame.data());
    if (!payload.bytes().empty())
        std::memcpy(frame.data() + kControlHeaderBytes, payload.bytes().data(), payload.bytes().size());
    return frame;
}

}  // namespace caw::isolation

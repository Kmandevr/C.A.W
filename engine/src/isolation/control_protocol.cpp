// The isolated plug-in host's control frames: header and payload encoding, every read bounded.
#include "isolation/control_protocol.h"

#include <cfloat>
#include <cmath>
#include <cstring>
#include <unordered_set>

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

void ControlWriter::f32(float v) {
    uint32_t bits;
    std::memcpy(&bits, &v, sizeof bits);
    u32(bits);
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

float ControlReader::f32() noexcept {
    const uint32_t bits = u32();
    float v;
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

namespace {

constexpr uint32_t kMaxRole = 6;  // caw::ModuleRole::Analyzer
constexpr uint32_t kKnownDescribedFlags = kDescribedAutomatable | kDescribedModulatable | kDescribedMidiMappable;

std::size_t describedParameterBytes(const DescribedParameter& p) {
    return 3 * 2 + p.id.size() + p.name.size() + p.unit.size() + 4 * 8 + 4 * 4;
}

bool bad(std::string* error, const std::string& what) {
    if (error) *error = "describe: " + what;
    return false;
}

}  // namespace

bool encodeDescribePage(const IsolatedDescriptor& d, uint32_t first, ControlWriter* w, uint32_t* count,
                        uint32_t maxCount) {
    *count = 0;
    const auto total = static_cast<uint32_t>(d.parameters.size());
    if (first > total) return false;
    w->str(d.id, kMaxControlId);
    w->str(d.name, kMaxDescribedName);
    w->u32(d.role);
    w->u32(d.version);
    w->u32(d.inputChannels);
    w->u32(d.outputChannels);
    w->u32(d.latencyFrames);
    w->u32(d.tailFrames);
    w->u32(d.maxStateBytes);
    w->u32(total);
    w->u32(first);
    // The page's parameter count goes before the parameters: work out how many fit first.
    std::size_t room = w->bytes().size() + 4 <= kMaxReplyBody ? kMaxReplyBody - w->bytes().size() - 4 : 0;
    uint32_t n = 0;
    for (uint32_t i = first; i < total && n < maxCount; ++i) {
        const DescribedParameter& p = d.parameters[i];
        if (p.id.size() > kMaxDescribedName || p.name.size() > kMaxDescribedName || p.unit.size() > kMaxDescribedUnit)
            return false;
        const std::size_t bytes = describedParameterBytes(p);
        if (bytes > room) break;
        room -= bytes;
        ++n;
    }
    if (first < total && n == 0) return false;
    w->u32(n);
    for (uint32_t i = first; i < first + n; ++i) {
        const DescribedParameter& p = d.parameters[i];
        w->str(p.id, kMaxDescribedName);
        w->str(p.name, kMaxDescribedName);
        w->str(p.unit, kMaxDescribedUnit);
        w->f64(p.minimum);
        w->f64(p.maximum);
        w->f64(p.defaultValue);
        w->f64(p.step);
        w->u32(p.curve);
        w->u32(p.smoothingFrames);
        w->u32(p.flags);
        w->u32(p.choiceCount);
    }
    *count = n;
    return w->ok();
}

bool decodeDescribePage(ControlReader& r, uint32_t first, IsolatedDescriptor* header, uint32_t* totalParameters,
                        std::vector<DescribedParameter>* params, std::string* error) {
    IsolatedDescriptor h;
    h.id = r.str(kMaxControlId);
    h.name = r.str(kMaxDescribedName);
    h.role = r.u32();
    h.version = r.u32();
    h.inputChannels = r.u32();
    h.outputChannels = r.u32();
    h.latencyFrames = r.u32();
    h.tailFrames = r.u32();
    h.maxStateBytes = r.u32();
    const uint32_t total = r.u32();
    const uint32_t pageFirst = r.u32();
    const uint32_t pageCount = r.u32();
    if (!r.ok()) return bad(error, "a malformed header");
    if (h.id.empty()) return bad(error, "no component id");
    if (h.role > kMaxRole) return bad(error, "an unknown role");
    if (h.version == 0) return bad(error, "component version 0");
    if (h.inputChannels > kMaxDescribedChannels || h.outputChannels > kMaxDescribedChannels)
        return bad(error, "too many channels");
    if (h.latencyFrames > kMaxDescribedLatency) return bad(error, "a latency over the limit");
    if (h.maxStateBytes > kMaxIsolatedStateBytes) return bad(error, "a state size over the limit");
    if (total > kMaxDescribedParameters) return bad(error, "too many parameters");
    if (pageFirst != first || first > total) return bad(error, "a page that does not start where asked");
    if (pageCount > total - first || (first < total && pageCount == 0)) return bad(error, "a page count out of range");
    for (uint32_t i = 0; i < pageCount; ++i) {
        DescribedParameter p;
        p.id = r.str(kMaxDescribedName);
        p.name = r.str(kMaxDescribedName);
        p.unit = r.str(kMaxDescribedUnit);
        p.minimum = r.f64();
        p.maximum = r.f64();
        p.defaultValue = r.f64();
        p.step = r.f64();
        p.curve = r.u32();
        p.smoothingFrames = r.u32();
        p.flags = r.u32();
        p.choiceCount = r.u32();
        if (!r.ok()) return bad(error, "a malformed parameter");
        const std::string which = "parameter " + std::to_string(first + i) + ": ";
        if (p.id.empty()) return bad(error, which + "no id");
        if (!std::isfinite(p.minimum) || !std::isfinite(p.maximum) || !std::isfinite(p.defaultValue) ||
            !std::isfinite(p.step))
            return bad(error, which + "a value that is not finite");
        // The engine and the host carry parameter values as f32 (Parameter events, SetParameters): a range past the
        // float range would make those conversions undefined.
        if (std::fabs(p.minimum) > FLT_MAX || std::fabs(p.maximum) > FLT_MAX || std::fabs(p.defaultValue) > FLT_MAX ||
            std::fabs(p.step) > FLT_MAX)
            return bad(error, which + "a value past the float range");
        if (p.minimum > p.maximum) return bad(error, which + "an inverted range");
        if (p.defaultValue < p.minimum || p.defaultValue > p.maximum) return bad(error, which + "a default outside its range");
        if (p.step < 0.0) return bad(error, which + "a negative step");
        if (p.curve > 1 || (p.curve == 1 && !(p.minimum > 0.0))) return bad(error, which + "a bad curve");
        if (p.smoothingFrames > kMaxDescribedSmoothing) return bad(error, which + "smoothing over the limit");
        if (p.flags & ~kKnownDescribedFlags) return bad(error, which + "unknown flags");
        if (p.choiceCount > kMaxDescribedChoices ||
            (p.choiceCount && (p.step != 1.0 || p.maximum - p.minimum + 1.0 != static_cast<double>(p.choiceCount))))
            return bad(error, which + "a bad choice count");
        params->push_back(std::move(p));
    }
    if (!r.done()) return bad(error, "bytes left over");
    *header = std::move(h);
    *totalParameters = total;
    return true;
}

bool checkDescribed(const IsolatedDescriptor& d, std::string* error) {
    std::unordered_set<std::string> ids;
    for (const DescribedParameter& p : d.parameters)
        if (p.id.empty() || !ids.insert(p.id).second) return bad(error, "a duplicate parameter id '" + p.id + "'");
    return true;
}

}  // namespace caw::isolation

namespace caw::isolation {

bool encodeList(const std::vector<ListedPlugin>& plugins, const std::vector<std::string>& skipped, ControlWriter* w) {
    if (plugins.size() > kMaxListedPlugins || skipped.size() > kMaxListedSkipped) return false;
    w->u32(static_cast<uint32_t>(plugins.size()));
    for (const ListedPlugin& p : plugins) {
        if (p.id.empty() || p.id.size() > kMaxControlId || p.id.find('\0') != std::string::npos) return false;
        w->str(p.id, kMaxControlId);
        w->str(safeReplyText(p.name, kMaxDescribedName), kMaxDescribedName);
        w->str(safeReplyText(p.vendor, kMaxDescribedName), kMaxDescribedName);
    }
    w->u32(static_cast<uint32_t>(skipped.size()));
    for (const std::string& why : skipped) w->str(safeReplyText(why), kMaxReplyText);
    return w->ok() && w->bytes().size() <= kMaxReplyBody;
}

bool decodeList(ControlReader& r, std::vector<ListedPlugin>* plugins, std::vector<std::string>* skipped,
                std::string* error) {
    auto refuse = [&](const char* what) {
        plugins->clear();
        skipped->clear();
        if (error) *error = std::string("list: ") + what;
        return false;
    };
    plugins->clear();
    skipped->clear();
    const uint32_t count = r.u32();
    if (!r.ok() || count > kMaxListedPlugins) return refuse("a plug-in count over the limit");
    for (uint32_t i = 0; i < count; ++i) {
        ListedPlugin p;
        p.id = r.str(kMaxControlId);
        p.name = safeReplyText(r.str(kMaxDescribedName), kMaxDescribedName);
        p.vendor = safeReplyText(r.str(kMaxDescribedName), kMaxDescribedName);
        if (!r.ok()) return refuse("a malformed plug-in");
        if (p.id.empty()) return refuse("a plug-in with no id");
        for (const ListedPlugin& q : *plugins)
            if (q.id == p.id) return refuse("a plug-in id listed twice");
        plugins->push_back(std::move(p));
    }
    const uint32_t skips = r.u32();
    if (!r.ok() || skips > kMaxListedSkipped) return refuse("a skipped count over the limit");
    for (uint32_t i = 0; i < skips; ++i) {
        skipped->push_back(safeReplyText(r.str(kMaxReplyText)));
        if (!r.ok()) return refuse("a malformed skipped reason");
    }
    if (!r.done()) return refuse("bytes left over");
    return true;
}

}  // namespace caw::isolation

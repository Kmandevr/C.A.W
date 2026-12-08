// Minimal recursive JSON parser with depth and size limits, plus string escaping for output.
#include "json.h"

#include <cstdio>
#include <cstdlib>

namespace caw {

const Json* Json::get(const std::string& key) const {
    if (type != Type::Object) return nullptr;
    auto it = obj.find(key);
    return it == obj.end() ? nullptr : &it->second;
}

double Json::number(const std::string& key, double fallback) const {
    const Json* j = get(key);
    if (!j) return fallback;
    if (j->type == Type::Number) return j->num;
    if (j->type == Type::Bool) return j->b ? 1.0 : 0.0;
    return fallback;
}

std::string Json::string(const std::string& key, const std::string& fallback) const {
    const Json* j = get(key);
    return j && j->type == Type::String ? j->str : fallback;
}

bool Json::boolean(const std::string& key, bool fallback) const {
    const Json* j = get(key);
    if (!j) return fallback;
    if (j->type == Type::Bool) return j->b;
    if (j->type == Type::Number) return j->num != 0.0;
    return fallback;
}

namespace {

constexpr size_t kMaxJsonBytes = 16 * 1024 * 1024;
constexpr int kMaxJsonDepth = 64;

class Parser {
public:
    explicit Parser(std::string_view s) : s_(s) {}

    bool parse(Json& out, std::string& err) {
        if (s_.size() > kMaxJsonBytes) {
            err = "project is too large";
            return false;
        }
        if (!value(out, 0)) {
            err = err_.empty() ? "malformed JSON" : err_;
            err += " at byte " + std::to_string(i_);
            return false;
        }
        ws();
        if (i_ != s_.size()) {
            err = "extra text after JSON at byte " + std::to_string(i_);
            return false;
        }
        return true;
    }

private:
    void ws() {
        while (i_ < s_.size() && (s_[i_] == ' ' || s_[i_] == '\n' || s_[i_] == '\r' || s_[i_] == '\t')) ++i_;
    }

    bool lit(const char* w) {
        size_t n = 0;
        while (w[n]) ++n;
        if (s_.substr(i_, n) != w) return false;
        i_ += n;
        return true;
    }

    static void utf8(std::string& o, unsigned cp) {
        if (cp < 0x80) {
            o += static_cast<char>(cp);
        } else if (cp < 0x800) {
            o += static_cast<char>(0xC0 | (cp >> 6));
            o += static_cast<char>(0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
            o += static_cast<char>(0xE0 | (cp >> 12));
            o += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
            o += static_cast<char>(0x80 | (cp & 0x3F));
        } else {
            o += static_cast<char>(0xF0 | (cp >> 18));
            o += static_cast<char>(0x80 | ((cp >> 12) & 0x3F));
            o += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
            o += static_cast<char>(0x80 | (cp & 0x3F));
        }
    }

    bool hex4(unsigned& v) {
        if (i_ + 4 > s_.size()) return false;
        v = 0;
        for (int k = 0; k < 4; ++k) {
            const char c = s_[i_++];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= static_cast<unsigned>(c - '0');
            else if (c >= 'a' && c <= 'f') v |= static_cast<unsigned>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') v |= static_cast<unsigned>(c - 'A' + 10);
            else return false;
        }
        return true;
    }

    bool string(std::string& o) {
        if (i_ >= s_.size() || s_[i_] != '"') return false;
        ++i_;
        while (i_ < s_.size()) {
            const char c = s_[i_++];
            if (c == '"') return true;
            if (c != '\\') {
                o += c;
                continue;
            }
            if (i_ >= s_.size()) return false;
            const char e = s_[i_++];
            switch (e) {
                case '"': o += '"'; break;
                case '\\': o += '\\'; break;
                case '/': o += '/'; break;
                case 'b': o += '\b'; break;
                case 'f': o += '\f'; break;
                case 'n': o += '\n'; break;
                case 'r': o += '\r'; break;
                case 't': o += '\t'; break;
                case 'u': {
                    unsigned cp;
                    if (!hex4(cp)) return false;
                    if (cp >= 0xD800 && cp < 0xDC00 && s_.substr(i_, 2) == "\\u") {
                        i_ += 2;
                        unsigned lo;
                        if (!hex4(lo)) return false;
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    }
                    utf8(o, cp);
                    break;
                }
                default: return false;
            }
        }
        return false;
    }

    bool value(Json& out, int depth) {
        if (depth > kMaxJsonDepth) {
            err_ = "JSON is nested too deeply";
            return false;
        }
        ws();
        if (i_ >= s_.size()) return false;
        const char c = s_[i_];
        if (c == '{') {
            ++i_;
            out.type = Json::Type::Object;
            ws();
            if (i_ < s_.size() && s_[i_] == '}') {
                ++i_;
                return true;
            }
            while (true) {
                ws();
                std::string key;
                if (!string(key)) return false;
                ws();
                if (i_ >= s_.size() || s_[i_] != ':') return false;
                ++i_;
                Json v;
                if (!value(v, depth + 1)) return false;
                out.obj[key] = std::move(v);
                ws();
                if (i_ < s_.size() && s_[i_] == ',') {
                    ++i_;
                    continue;
                }
                if (i_ < s_.size() && s_[i_] == '}') {
                    ++i_;
                    return true;
                }
                return false;
            }
        }
        if (c == '[') {
            ++i_;
            out.type = Json::Type::Array;
            ws();
            if (i_ < s_.size() && s_[i_] == ']') {
                ++i_;
                return true;
            }
            while (true) {
                Json v;
                if (!value(v, depth + 1)) return false;
                out.arr.push_back(std::move(v));
                ws();
                if (i_ < s_.size() && s_[i_] == ',') {
                    ++i_;
                    continue;
                }
                if (i_ < s_.size() && s_[i_] == ']') {
                    ++i_;
                    return true;
                }
                return false;
            }
        }
        if (c == '"') {
            out.type = Json::Type::String;
            return string(out.str);
        }
        if (lit("true")) {
            out.type = Json::Type::Bool;
            out.b = true;
            return true;
        }
        if (lit("false")) {
            out.type = Json::Type::Bool;
            return true;
        }
        if (lit("null")) return true;
        if (c == '-' || (c >= '0' && c <= '9')) {
            const size_t start = i_;
            ++i_;
            while (i_ < s_.size() && ((s_[i_] >= '0' && s_[i_] <= '9') || s_[i_] == '.' || s_[i_] == 'e' ||
                                      s_[i_] == 'E' || s_[i_] == '+' || s_[i_] == '-'))
                ++i_;
            const std::string t(s_.substr(start, i_ - start));
            char* end = nullptr;
            out.type = Json::Type::Number;
            out.num = std::strtod(t.c_str(), &end);
            return end && *end == '\0';
        }
        return false;
    }

    std::string_view s_;
    size_t i_ = 0;
    std::string err_;
};

}  // namespace

bool parseJson(std::string_view text, Json& out, std::string& error) {
    out = Json{};
    return Parser(text).parse(out, error);
}

namespace {

// The length of the well-formed UTF-8 sequence at s[i] (RFC 3629: no overlong forms, no surrogates, nothing past
// U+10FFFF), or 0 when it is not one; `bad` is then how many bytes to replace with one U+FFFD (the maximal
// subpart, as Unicode's "U+FFFD substitution of maximal subparts" practice does: at least 1).
size_t utf8Sequence(std::string_view s, size_t i, size_t& bad) {
    const unsigned char c = static_cast<unsigned char>(s[i]);
    bad = 1;
    size_t len = 0;
    unsigned char lo = 0x80, hi = 0xBF;  // the second byte's range
    if (c >= 0xC2 && c <= 0xDF) len = 2;
    else if (c == 0xE0) len = 3, lo = 0xA0;
    else if (c >= 0xE1 && c <= 0xEC) len = 3;
    else if (c == 0xED) len = 3, hi = 0x9F;
    else if (c >= 0xEE && c <= 0xEF) len = 3;
    else if (c == 0xF0) len = 4, lo = 0x90;
    else if (c >= 0xF1 && c <= 0xF3) len = 4;
    else if (c == 0xF4) len = 4, hi = 0x8F;
    else return 0;
    for (size_t k = 1; k < len; ++k) {
        if (i + k >= s.size()) return 0;
        const unsigned char d = static_cast<unsigned char>(s[i + k]);
        if (k == 1 ? (d < lo || d > hi) : (d < 0x80 || d > 0xBF)) return 0;
        bad = k + 1;
    }
    return len;
}

}  // namespace

size_t utf8SequenceLength(std::string_view s, size_t i) {
    if (i >= s.size()) return 0;
    if (static_cast<unsigned char>(s[i]) < 0x80) return 1;
    size_t bad = 1;
    return utf8Sequence(s, i, bad);
}

std::string jsonEscape(std::string_view s) {
    std::string o;
    o.reserve(s.size() + 8);
    for (size_t i = 0; i < s.size(); ++i) {
        const char ch = s[i];
        const unsigned char c = static_cast<unsigned char>(ch);
        if (c >= 0x80) {
            // Well-formed UTF-8 passes through unchanged; anything else becomes U+FFFD, so the output is always
            // valid JSON text (RFC 8259 requires UTF-8) whatever bytes a file name or a binary held.
            size_t bad = 1;
            const size_t len = utf8Sequence(s, i, bad);
            if (len) {
                o.append(s.substr(i, len));
                i += len - 1;
            } else {
                o += "\xEF\xBF\xBD";
                i += bad - 1;
            }
            continue;
        }
        switch (c) {
            case '"': o += "\\\""; break;
            case '\\': o += "\\\\"; break;
            case '\n': o += "\\n"; break;
            case '\r': o += "\\r"; break;
            case '\t': o += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof buf, "\\u%04x", c);
                    o += buf;
                } else {
                    o += ch;
                }
        }
    }
    return o;
}

namespace {
constexpr char kBase64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
int base64Value(char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}
}  // namespace

std::string base64Encode(const uint8_t* data, size_t size) {
    std::string out;
    out.reserve((size + 2) / 3 * 4);
    for (size_t i = 0; i < size; i += 3) {
        const uint32_t n = static_cast<uint32_t>(data[i]) << 16 |
                           (i + 1 < size ? static_cast<uint32_t>(data[i + 1]) << 8 : 0) |
                           (i + 2 < size ? static_cast<uint32_t>(data[i + 2]) : 0);
        out += kBase64[n >> 18 & 63];
        out += kBase64[n >> 12 & 63];
        out += i + 1 < size ? kBase64[n >> 6 & 63] : '=';
        out += i + 2 < size ? kBase64[n & 63] : '=';
    }
    return out;
}

bool base64Decode(std::string_view text, std::vector<uint8_t>& out) {
    if (text.size() % 4 != 0) return false;
    std::vector<uint8_t> bytes;
    bytes.reserve(text.size() / 4 * 3);
    for (size_t i = 0; i < text.size(); i += 4) {
        int v[4];
        for (int k = 0; k < 4; ++k) v[k] = base64Value(text[i + k]);
        const bool last = i + 4 == text.size();
        const int pad = last ? (text[i + 3] == '=') + (text[i + 2] == '=' && text[i + 3] == '=') : 0;
        if (v[0] < 0 || v[1] < 0 || (pad < 2 && v[2] < 0) || (pad < 1 && v[3] < 0)) return false;
        const uint32_t n = static_cast<uint32_t>(v[0]) << 18 | static_cast<uint32_t>(v[1]) << 12 |
                           static_cast<uint32_t>(pad < 2 ? v[2] : 0) << 6 | static_cast<uint32_t>(pad < 1 ? v[3] : 0);
        bytes.push_back(static_cast<uint8_t>(n >> 16));
        if (pad < 2) bytes.push_back(static_cast<uint8_t>(n >> 8 & 255));
        if (pad < 1) bytes.push_back(static_cast<uint8_t>(n & 255));
    }
    out = std::move(bytes);
    return true;
}

}  // namespace caw

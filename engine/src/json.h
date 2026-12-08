// Minimal JSON reader and writer for project files and the C API's results (no third-party dependency).
#pragma once

#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

namespace caw {

struct Json {
    enum class Type { Null, Bool, Number, String, Array, Object } type = Type::Null;
    bool b = false;
    double num = 0.0;
    std::string str;
    std::vector<Json> arr;
    std::map<std::string, Json> obj;

    const Json* get(const std::string& key) const;
    double number(const std::string& key, double fallback) const;
    std::string string(const std::string& key, const std::string& fallback = "") const;
    bool boolean(const std::string& key, bool fallback) const;
};

// Parses text into out; returns false and sets error on malformed input. Depth and size are bounded.
bool parseJson(std::string_view text, Json& out, std::string& error);

// Standard base64 (RFC 4648, with padding), for binary data in JSON such as component state.
std::string base64Encode(const uint8_t* data, size_t size);
// False (out unchanged) for anything but well-formed padded base64.
bool base64Decode(std::string_view text, std::vector<uint8_t>& out);

// Escapes a string for writing inside JSON quotes. Bytes that are not well-formed UTF-8 become U+FFFD (one per
// maximal subpart), so the result is valid JSON text whatever the input; well-formed UTF-8 is unchanged.
std::string jsonEscape(std::string_view s);
// The length of the well-formed UTF-8 sequence starting at s[i] (1 for ASCII), or 0 when it is not one.
size_t utf8SequenceLength(std::string_view s, size_t i);

}  // namespace caw

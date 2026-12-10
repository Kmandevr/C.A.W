// An LV2 bundle's Turtle read into what a host needs (plug-ins, binary, ports, features), from bytes the caller holds, with limits.
#pragma once

// Part of the pre-load scan (scan/plugin_scan.cpp): manifest.ttl's lv2:binary names the file to scan, so the data is
// read before any code is. Only serd (ISC) parses; nothing here opens a file: the caller's reader returns the bytes of
// a bundle-relative file (the plug-in loader reads them through handles it keeps open, so the Turtle the user's trust
// covers is the Turtle used). Every byte is untrusted: file count, sizes, triples, strings, nesting, plug-ins, ports
// and scale points are bounded, and anything past a limit or malformed fails the whole bundle closed, with a sentence
// naming the problem and the file.
//
// What is read: manifest.ttl, then every rdfs:seeAlso of a subject the manifest types lv2:Plugin (each file once).
// A seeAlso or lv2:binary must name a file inside the bundle by a relative path: an absolute URI, a file:// outside the
// bundle or a path safeRelativePath refuses (with "..", "\", ":", an empty part, a Windows device name) refuses the
// bundle. A `\` outside a string or IRI (a Turtle local-name escape) refuses the file: the bracket-depth check before
// serd must split the text as serd does. ui:binary libraries (a UI's) are listed in
// uiBinaries and never loaded or scanned; nothing is read for a UI. Data about any other subject is ignored: only
// plug-ins the manifest types and gives a binary are listed (one typed in the bundle without a binary is skipped).
//
// Self-contained (the C++ standard library and serd), so the isolated host and the scan share it.

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace caw::lv2 {

struct TtlLimits {
    uint32_t maxFiles = 64;                    // Turtle files read (manifest.ttl and seeAlso files)
    uint64_t maxFileBytes = 4ull << 20;        // each
    uint64_t maxTotalBytes = 16ull << 20;      // all together
    uint32_t maxTriples = 200000;              // all files together
    uint32_t maxStringBytes = 8192;            // a URI, name or literal
    uint32_t maxNesting = 64;                  // [ ] and ( ) nested in one file
    uint32_t maxPlugins = 512;                 // in one bundle
    uint32_t maxPorts = 4096;                  // per plug-in
    uint32_t maxScalePoints = 1024;            // per port
    uint32_t maxFeatures = 256;                // required + optional + extension data, per plug-in
};

enum class PortKind : uint8_t { Audio, Control, Atom, Cv, Other };

struct ScalePoint {
    std::string label;
    float value = 0.0f;
};

struct Port {
    uint32_t index = 0;
    std::string symbol, name;
    bool input = false;  // lv2:InputPort (else lv2:OutputPort)
    PortKind kind = PortKind::Other;
    bool sequence = false;          // atom:bufferType atom:Sequence
    bool supportsMidi = false;      // atom:supports midi:MidiEvent
    bool supportsPosition = false;  // atom:supports time:Position
    bool hasMinimum = false, hasMaximum = false, hasDefault = false;
    float minimum = 0.0f, maximum = 1.0f, defaultValue = 0.0f;
    bool integer = false, toggled = false, enumeration = false, reportsLatency = false, connectionOptional = false;
    bool sampleRate = false;   // lv2:sampleRate: minimum and maximum are fractions of the sample rate
    uint32_t minimumSize = 0;  // rsz:minimumSize (bytes) of an atom port, 0 when not given
    std::vector<ScalePoint> scalePoints;  // sorted by value
};

struct Plugin {
    std::string uri, name, vendor;
    std::string binary;  // bundle-relative path ('/' separated) of its lv2:binary
    std::vector<Port> ports;  // by index: ports[i].index == i
    std::vector<std::string> requiredFeatures, optionalFeatures, extensionData;  // URIs, sorted, unique
    bool instrument = false;     // rdf:type lv2:InstrumentPlugin
    bool analyzer = false;       // rdf:type lv2:AnalyserPlugin
    bool inPlaceBroken = false;  // lv2:requiredFeature lv2:inPlaceBroken
};

struct Bundle {
    std::vector<Plugin> plugins;  // sorted by URI
    std::vector<std::string> skipped;     // plug-ins the bundle types that are not listed, each "uri: reason"
    std::vector<std::string> uiBinaries;  // bundle-relative paths of ui:binary libraries (never loaded)
    std::vector<std::string> files;       // the Turtle files read, bundle-relative, in the order read
};

// Returns the bytes of a bundle-relative file ('/' separated, already checked: no "..", no absolute path), or false
// with `error` (one sentence).
using DataReader = std::function<bool(const std::string& relative, std::vector<uint8_t>& bytes, std::string& error)>;

// Reads manifest.ttl and the seeAlso files of its plug-ins through `read`. False with `error` (one sentence naming
// the file and the problem); a bundle that types no plug-in with a binary is not an error (plugins empty).
bool readBundle(const DataReader& read, Bundle& out, std::string& error, const TtlLimits& limits = {});

// Whether `relative` is a path readBundle would read or name: non-empty parts separated by '/', none "." or "..",
// no '\', ':' or control byte, none ending in '.' or ' ' and none a Windows device name (CON, PRN, AUX, NUL, COM1-9,
// LPT1-9, with any extension; refused on every platform), at most 1024 bytes.
bool safeRelativePath(const std::string& relative) noexcept;

// The C.A.W id of an LV2 plug-in: "lv2." and its URI. Empty `why` when the URI may be one: at most 252 bytes (an id
// of at most 256), printable ASCII without spaces, quotes ('"', '\''), '\\', '<', '>' or control bytes.
std::string pluginId(const std::string& uri);
bool idAllowed(const std::string& id, std::string& why);

}  // namespace caw::lv2

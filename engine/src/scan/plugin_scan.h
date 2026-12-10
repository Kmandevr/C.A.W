// A third-party plug-in's pre-load scan: find the binaries a .clap file or .vst3 or .lv2 bundle loads, then scan and weigh them.
#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "policy.h"
#include "scan_file.h"

namespace caw::lv2 {
struct Bundle;
}

namespace caw::scan {

struct BundleLimits {
    uint32_t maxPathBytes = 4096;           // the path given, and each binary's
    uint32_t maxNameBytes = 200;            // the bundle's name and each name listed in its architecture folder
    uint32_t maxEntries = 64;               // entries listed in the architecture folder (an LV2 binary's folder)
    uint64_t maxLibraryBytes = 1ull << 30;  // the architecture folder's library files together (each is also
                                            // held to the scan's 256 MiB)
    uint32_t maxDependencyChecks = 4096;    // folder lookups for bundled dependencies, all files together
};

struct ResolvedBinary {
    bool ok = false;
    std::string error;       // why there is no binary to scan (one sentence)
    std::string binary;      // UTF-8: the file to scan and load
    std::string name;        // the binary as the JSON names it: "Contents/<arch>/X.so" in a bundle, else its file name
    std::string root;        // UTF-8: the bundle folder, or the folder that holds the file
    bool bundle = false;     // a .vst3 or .lv2 bundle folder (otherwise the path itself is the binary)
    std::string archFolder;  // a VST3 bundle's Contents/<arch> folder name
    // A bundle's other library files in its architecture folder (by name, or by an ELF or MZ start), scanned with
    // the binary: {UTF-8 path, the name the JSON gives it}.
    std::vector<std::pair<std::string, std::string>> siblings;
};

// The VST3 bundle architecture folder for a platform ("x86_64-linux", "aarch64-linux", "x86_64-win",
// "arm64-win"), or empty where C.A.W hosts no VST3 plug-in (Android, macOS, iOS, other architectures).
std::string vst3ArchFolder(const Platform& platform);

// Finds the binary `path` (UTF-8) names for `kind` (Clap or Vst3) on `platform`, reading directory entries, file
// types and, in a bundle's architecture folder, each file's first four bytes; never following a symbolic link:
// - Clap: the path is the library itself (a single file on Linux, Android and Windows). A folder (a macOS
//   bundle) is refused.
// - Vst3: a bundle folder X.vst3 whose Contents/<arch>/ holds X.so (Linux) or X.vst3 (Windows; a second .vst3
//   there is refused), its other library files becoming siblings; or, on Windows only, a single X.vst3 file
//   (the legacy form).
// - Lv2: a bundle folder X.lv2 holding a manifest.ttl (Linux and Windows; LV2 has no Android form). Only the
//   bundle is checked here (binary stays empty): its Turtle names the binary, so scanPlugin reads that first
//   (scan/lv2_ttl.h) and fills binary, name and siblings (lv2Binary).
// The path, the bundle, its folders and every file in the architecture folder must not be symbolic links, and the
// binary must resolve inside the bundle. A Component kind is refused (a component is scanned with scanFile).
ResolvedBinary resolvePluginBinary(const std::string& path, Kind kind, const Platform& platform = runningPlatform(),
                                   const BundleLimits& limits = {});

struct ScannedFile {
    std::string path;  // UTF-8
    std::string name;  // as the JSON names it
    FileScan scan;
};

// One LV2 Turtle file read by the scan (bundle-relative), with its SHA-256.
struct ScannedData {
    std::string name;
    std::string sha256;
    uint64_t size = 0;
};

struct PluginScan {
    ResolvedBinary resolved;
    FileScan scan;                      // of resolved.binary (ok false when it could not be resolved or read)
    std::vector<ScannedFile> siblings;  // the bundle's other libraries, scanned in the same call
    PolicyInput input;                  // inputFor(kind)
    // The third-party profile's verdict over every file scanned, each finding marked with its file, plus a
    // bundled_dependency_unscanned finding (blocking) for each library a scanned file needs that lies in the
    // plug-in's own folder or bundle (beside it, or on an $ORIGIN or in-bundle search path) and was not scanned.
    Decision decision;
    // What the user's trust is given for (the "sha256" of the scan's JSON, the load's expected SHA-256, the isolated
    // host's check, the app's trust key): pluginIdentity(*this), for every format.
    std::string identity;
    std::vector<ScannedData> data;              // LV2: every Turtle file read, in the order read
    std::shared_ptr<const lv2::Bundle> lv2;     // LV2: the bundle's model (the plug-ins of `resolved.binary` only)
    bool ok() const { return resolved.ok && scan.ok && scan.report; }
    std::string error() const { return !resolved.ok ? resolved.error : scan.error; }
};

// The one call a plug-in loader makes before opening anything: resolve, read, scan and weigh. Load
// resolved.binary only when ok() and the verdict is not Blocked, and only under the user's choice
// (Isolated, Trusted or Blocked). Off the audio thread only: it reads every binary in full.
// `read` scans one file (the binary, then each sibling) in place of scanFile: the plug-in loader passes one that
// reads the file through a handle it keeps open and then loads from (component_file.h), so what is scanned is what
// is loaded.
// `readData` reads one LV2 Turtle file's bytes (the path checked inside the bundle, never through a symbolic link)
// in place of reading it by path: the loader again reads through a handle it keeps, so the Turtle hashed and parsed
// is the Turtle used. False with the reason.
using PluginFileReader = std::function<FileScan(const std::string& path)>;
using PluginDataReader = std::function<bool(const std::string& path, std::vector<uint8_t>& bytes, std::string& error)>;
PluginScan scanPlugin(const std::string& path, Kind kind, const BundleLimits& limits = {},
                      const PluginFileReader& read = {}, const PluginDataReader& readData = {});

// The identity tag, version 2 (2026-12-10; version 1 was the binary's SHA-256 alone for CLAP and VST3, and the binary
// and Turtle for LV2, so a library preloaded beside the binary ran under a trust that did not cover it).
inline constexpr const char* kPluginIdentityTag = "caw-plugin-identity-v2";

// A plug-in's identity: the SHA-256 (hex, lowercase) of the UTF-8 text
//   "caw-plugin-identity-v2\nbinary <the binary's SHA-256>\nlibraries <count>\n"
//   then for each library scanned with it (s.siblings), sorted by name bytewise: "<bundle-relative name>\n<SHA-256>\n"
//   "data <count>\n" then for each LV2 Turtle file read (s.data), sorted the same way: "<name>\n<SHA-256>\n"
// with '%', control bytes and DEL in a name percent-encoded (%xx, lowercase). Any change to the binary, a library
// the bundle may load or the Turtle is another plug-in. Empty when the binary or a library has no SHA-256 (unread,
// or past the size cap): such a plug-in is Blocked anyway.
std::string pluginIdentity(const PluginScan& s);

// scanJson with "binary" (the resolved file) and "files" (every file scanned: {"file","sha256","size","format",
// "arch"}; an LV2 Turtle file's format "turtle", arch "none") added, each finding with its "file", "sha256" the
// identity; or {"ok":false,"error"} when it could not be resolved or read.
std::string pluginScanJson(const PluginScan& s);

}  // namespace caw::scan

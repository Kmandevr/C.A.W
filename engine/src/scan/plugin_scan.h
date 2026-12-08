// A third-party plug-in's pre-load scan: find the binary a .clap file or .vst3 bundle loads, then scan and weigh it.
#pragma once

#include <cstdint>
#include <string>

#include "policy.h"
#include "scan_file.h"

namespace caw::scan {

struct BundleLimits {
    uint32_t maxPathBytes = 4096;  // the path given, and the binary's
    uint32_t maxNameBytes = 200;   // the bundle's name and each name listed in its architecture folder
    uint32_t maxEntries = 64;      // entries listed in the architecture folder
};

struct ResolvedBinary {
    bool ok = false;
    std::string error;   // why there is no binary to scan (one sentence)
    std::string binary;  // UTF-8: the file to scan and load
    bool bundle = false; // a .vst3 bundle folder (otherwise the path itself is the binary)
    std::string archFolder;  // the bundle's Contents/<arch> folder name, when a bundle
};

// The VST3 bundle architecture folder for a platform ("x86_64-linux", "aarch64-linux", "x86_64-win",
// "arm64-win"), or empty where C.A.W hosts no VST3 plug-in (Android, macOS, iOS, other architectures).
std::string vst3ArchFolder(const Platform& platform);

// Finds the binary `path` (UTF-8) names for `kind` (Clap or Vst3) on `platform`, reading only directory entries
// and file types, never the files, and never following a symbolic link:
// - Clap: the path is the library itself (a single file on Linux, Android and Windows). A folder (a macOS
//   bundle) is refused.
// - Vst3: a bundle folder X.vst3 whose Contents/<arch>/ holds exactly one binary, X.so (Linux) or X.vst3
//   (Windows); or, on Windows only, a single X.vst3 file (the legacy form).
// The path, the bundle and the binary must not be symbolic links, and the binary must resolve inside the bundle.
// A Component kind is refused (a component is scanned with scanFile).
ResolvedBinary resolvePluginBinary(const std::string& path, Kind kind, const Platform& platform = runningPlatform(),
                                   const BundleLimits& limits = {});

struct PluginScan {
    ResolvedBinary resolved;
    FileScan scan;      // of resolved.binary (ok false when it could not be resolved or read)
    PolicyInput input;  // inputFor(kind)
    Decision decision;  // the third-party profile's verdict
    bool ok() const { return resolved.ok && scan.ok && scan.report; }
    std::string error() const { return !resolved.ok ? resolved.error : scan.error; }
};

// The one call a plug-in loader makes before opening anything: resolve, read, scan and weigh. Load
// resolved.binary only when ok() and the verdict is not Blocked, and only under the user's choice
// (Isolated, Trusted or Blocked). Off the audio thread only: it reads the whole binary.
PluginScan scanPlugin(const std::string& path, Kind kind);

// scanJson with "binary" (the resolved file) added, or {"ok":false,"error"} when it could not be resolved or read.
std::string pluginScanJson(const PluginScan& s);

}  // namespace caw::scan

// A plug-in's pre-load scan (plugin_scan.h): .clap and .vst3 binary resolution with limits, then scan and policy.
#include "plugin_scan.h"

#include <algorithm>
#include <filesystem>
#include <iterator>
#include <system_error>
#include <vector>

#include "json.h"
#include "utf8_path.h"

namespace caw::scan {

namespace fs = std::filesystem;

namespace {

ResolvedBinary refuse(std::string why) {
    ResolvedBinary r;
    r.error = std::move(why);
    return r;
}

char lowerAscii(char c) { return c >= 'A' && c <= 'Z' ? static_cast<char>(c - 'A' + 'a') : c; }

bool equalNames(const std::string& a, const std::string& b, bool foldCase) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i)
        if (foldCase ? lowerAscii(a[i]) != lowerAscii(b[i]) : a[i] != b[i]) return false;
    return true;
}

bool endsWith(const std::string& s, const std::string& suffix, bool foldCase) {
    return s.size() >= suffix.size() && equalNames(s.substr(s.size() - suffix.size()), suffix, foldCase);
}

// The entry's own type, never its link target's; Error when it cannot be read.
enum class Entry { Missing, File, Folder, Link, Other, Error };
Entry entryType(const fs::path& p) {
    std::error_code ec;
    const fs::file_status st = fs::symlink_status(p, ec);
    if (ec) return st.type() == fs::file_type::not_found ? Entry::Missing : Entry::Error;
    switch (st.type()) {
        case fs::file_type::not_found: return Entry::Missing;
        case fs::file_type::regular: return Entry::File;
        case fs::file_type::directory: return Entry::Folder;
        case fs::file_type::symlink: return Entry::Link;
        default: return Entry::Other;
    }
}

// `inner` resolves (symbolic links in its parents included) to a path inside `outer`.
bool resolvesInside(const fs::path& inner, const fs::path& outer) {
    std::error_code ec1, ec2;
    const fs::path a = fs::weakly_canonical(inner, ec1);
    const fs::path b = fs::weakly_canonical(outer, ec2);
    if (ec1 || ec2 || a.empty() || b.empty()) return false;
    auto ai = a.begin();
    for (auto bi = b.begin(); bi != b.end(); ++bi, ++ai) {
        if (bi->empty() && std::next(bi) == b.end()) break;  // a trailing separator
        if (ai == a.end() || *ai != *bi) return false;
    }
    return ai != a.end();  // strictly inside
}

}  // namespace

std::string vst3ArchFolder(const Platform& platform) {
    // Steinberg's VST 3 "Plug-in Format Structure" page (read 2026-12-08): Windows folders x86_64-win and
    // arm64-win; Linux x86_64-linux and "the output of uname -m" plus "-linux" for others. aarch64-linux
    // follows from that rule (uname -m prints aarch64 on 64-bit Arm Linux) [Assumption: the page names no
    // aarch64 folder itself].
#if defined(__ANDROID__)
    if (platform.format == Format::Elf64) return {};  // VST3 defines no Android layout
#endif
    if (platform.format == Format::Elf64) {
        if (platform.arch == "x86_64") return "x86_64-linux";
        if (platform.arch == "aarch64") return "aarch64-linux";
    } else if (platform.format == Format::Pe32Plus) {
        if (platform.arch == "x86_64") return "x86_64-win";
        if (platform.arch == "aarch64") return "arm64-win";
    }
    return {};
}

ResolvedBinary resolvePluginBinary(const std::string& path, Kind kind, const Platform& platform,
                                   const BundleLimits& limits) {
    if (kind == Kind::Component) return refuse("a C.A.W component is scanned as a component, not as a plug-in");
    const char* what = kind == Kind::Clap ? "CLAP plug-in" : "VST3 plug-in";
    if (path.empty()) return refuse(std::string("no ") + what + " path");
    if (path.size() > limits.maxPathBytes)
        return refuse("the path is longer than " + std::to_string(limits.maxPathBytes) + " bytes");
    if (path.find('\0') != std::string::npos) return refuse("the path holds a NUL byte");
    if (platform.format == Format::Unknown)
        return refuse(std::string("this build of C.A.W hosts no ") + what + "s (macOS and iOS run built-ins only)");
    const fs::path given = utf8Path(path);
    const std::string name = pathText(given.filename());
    if (name.empty()) return refuse("the path names no file or folder (remove a trailing separator)");
    if (name.size() > limits.maxNameBytes)
        return refuse("the name is longer than " + std::to_string(limits.maxNameBytes) + " bytes");
    const Entry top = entryType(given);
    if (top == Entry::Missing) return refuse("no such file or folder");
    if (top == Entry::Error) return refuse("the file or folder could not be read");
    if (top == Entry::Link) return refuse("the path is a symbolic link: give the plug-in's real location");
    if (top == Entry::Other) return refuse("the path is not a file or folder");
    const bool windows = platform.format == Format::Pe32Plus;

    if (kind == Kind::Clap) {
        // CLAP: a library file on Linux and Windows, a bundle folder on macOS (the CLAP headers' entry.h: "files
        // and/or bundles as appropriate in your OS"; C.A.W's own CLAP export builds the single-file form).
        if (top == Entry::Folder)
            return refuse("a .clap folder is a macOS bundle; C.A.W hosts CLAP plug-ins on Linux, Android and Windows, "
                          "where a .clap is a single library file");
        ResolvedBinary r;
        r.ok = true;
        r.binary = path;
        return r;
    }

    // VST3.
    if (!endsWith(name, ".vst3", windows)) return refuse("a VST3 plug-in's name ends in .vst3");
    if (top == Entry::File) {
        // The single-file form is the legacy Windows one (Steinberg: "In previous SDKs, the VST 3 plug-in was
        // defined as a single dll file with the .vst3 extension"; deprecated since VST 3.6.10).
        if (!windows)
            return refuse("a single .vst3 file is the legacy Windows form; here a VST3 plug-in is a bundle folder");
        ResolvedBinary r;
        r.ok = true;
        r.binary = path;
        return r;
    }
    const std::string stem = name.substr(0, name.size() - 5);
    if (stem.empty()) return refuse("the bundle has no name before .vst3");
    const std::string arch = vst3ArchFolder(platform);
    if (arch.empty()) return refuse("this build of C.A.W hosts no VST3 plug-ins on this platform");
    const fs::path contents = given / "Contents";
    const Entry ce = entryType(contents);
    if (ce == Entry::Link) return refuse("the bundle's Contents folder is a symbolic link");
    if (ce != Entry::Folder) return refuse("not a VST3 bundle: no Contents folder");
    const fs::path archDir = contents / arch;
    const Entry ae = entryType(archDir);
    if (ae == Entry::Link) return refuse("the bundle's " + arch + " folder is a symbolic link");
    if (ae != Entry::Folder)
        return refuse("the bundle has no binary for this platform (no Contents/" + arch + " folder)");

    // The architecture folder's binaries, listed with bounds. Steinberg: the binary has the bundle's name.
    const std::string ext = windows ? ".vst3" : ".so";
    std::vector<std::string> candidates;
    std::error_code ec;
    fs::directory_iterator it(archDir, ec), end;
    uint32_t seen = 0;
    for (; !ec && it != end; it.increment(ec)) {
        if (++seen > limits.maxEntries)
            return refuse("the bundle's " + arch + " folder holds more than " + std::to_string(limits.maxEntries) +
                          " entries");
        const std::string entry = pathText(it->path().filename());
        if (entry.size() > limits.maxNameBytes)
            return refuse("a name in the bundle's " + arch + " folder is longer than " +
                          std::to_string(limits.maxNameBytes) + " bytes");
        if (endsWith(entry, ext, windows)) candidates.push_back(entry);
    }
    if (ec) return refuse("the bundle's " + arch + " folder could not be listed");
    if (candidates.empty())
        return refuse("the bundle has no binary for this platform (no " + stem + ext + " in Contents/" + arch + ")");
    if (candidates.size() > 1)
        return refuse("the bundle's Contents/" + arch + " holds " + std::to_string(candidates.size()) +
                      " binaries; a VST3 bundle holds one per platform");
    if (!equalNames(candidates[0], stem + ext, windows))
        return refuse("the bundle's binary " + candidates[0] + " is not named after the bundle (" + stem + ext + ")");
    const fs::path binary = archDir / utf8Path(candidates[0]);
    const Entry be = entryType(binary);
    if (be == Entry::Link) return refuse("the bundle's binary is a symbolic link");
    if (be != Entry::File) return refuse("the bundle's binary is not a file");
    const std::string binaryText = pathText(binary);
    if (binaryText.size() > limits.maxPathBytes)
        return refuse("the binary's path is longer than " + std::to_string(limits.maxPathBytes) + " bytes");
    if (!resolvesInside(binary, given)) return refuse("the bundle's binary resolves outside the bundle");
    ResolvedBinary r;
    r.ok = true;
    r.binary = binaryText;
    r.bundle = true;
    r.archFolder = arch;
    return r;
}

PluginScan scanPlugin(const std::string& path, Kind kind) {
    PluginScan s;
    s.input = inputFor(kind);
    s.resolved = resolvePluginBinary(path, kind);
    if (!s.resolved.ok) return s;
    s.scan = scanFile(s.resolved.binary);
    if (s.scan.ok && s.scan.report) s.decision = decide(*s.scan.report, s.input);
    return s;
}

std::string pluginScanJson(const PluginScan& s) {
    if (!s.ok()) return scanErrorJson(s.error().empty() ? "no scan" : s.error());
    std::string j = scanJson(s.scan, s.decision, s.input);
    // scanJson's object always starts {"ok":true,: add the resolved binary after it.
    const std::string head = "{\"ok\":true,";
    if (j.compare(0, head.size(), head) != 0) return j;
    return head + "\"binary\":\"" + jsonEscape(s.resolved.binary) + "\"," + j.substr(head.size());
}

}  // namespace caw::scan

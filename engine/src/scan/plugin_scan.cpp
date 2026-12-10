// A plug-in's pre-load scan (plugin_scan.h): .clap, .vst3 and .lv2 binary resolution with limits, then scan and policy.
#include "plugin_scan.h"

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <set>
#include <system_error>
#include <vector>

#include "component_file.h"
#include "json.h"
#include "sha256.h"
#include "utf8_path.h"
#if CAW_PLUGIN_HOSTING_LV2
#include "lv2_ttl.h"
#endif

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

fs::path resolvedPath(const fs::path& p) {
    std::error_code ec;
    fs::path c = fs::weakly_canonical(p, ec);
    return ec ? fs::path() : c;
}

// `inner` resolves (symbolic links in its parents included) to a path inside `outer` (or to `outer` itself).
bool resolvesInside(const fs::path& inner, const fs::path& outer, bool allowEqual = false) {
    const fs::path a = resolvedPath(inner), b = resolvedPath(outer);
    if (a.empty() || b.empty()) return false;
    auto ai = a.begin();
    for (auto bi = b.begin(); bi != b.end(); ++bi, ++ai) {
        if (bi->empty() && std::next(bi) == b.end()) break;  // a trailing separator
        if (ai == a.end() || *ai != *bi) return false;
    }
    return allowEqual || ai != a.end();
}

// A library by its name: .so or .so.N on Linux, .dll on Windows.
bool libraryName(const std::string& name, bool windows) {
    if (windows) return endsWith(name, ".dll", true);
    return endsWith(name, ".so", false) || name.find(".so.") != std::string::npos;
}

// The file starts as an ELF or PE (MZ) file does (the first four bytes only).
bool binaryStart(const fs::path& p) {
    std::ifstream f(p, std::ios::binary);
    char b[4] = {};
    f.read(b, 4);
    const std::streamsize n = f.gcount();
    return (n >= 4 && b[0] == 0x7F && b[1] == 'E' && b[2] == 'L' && b[3] == 'F') ||
           (n >= 2 && b[0] == 'M' && b[1] == 'Z');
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
    const char* what = kind == Kind::Clap ? "CLAP plug-in" : kind == Kind::Vst3 ? "VST3 plug-in" : "LV2 plug-in";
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

    auto single = [&] {
        ResolvedBinary r;
        r.ok = true;
        r.binary = path;
        r.name = name;
        fs::path parent = given.parent_path();
        r.root = pathText(parent.empty() ? fs::path(".") : parent);
        return r;
    };
    if (kind == Kind::Clap) {
        // CLAP: a library file on Linux and Windows, a bundle folder on macOS (the CLAP headers' entry.h: "files
        // and/or bundles as appropriate in your OS"; C.A.W's own CLAP export builds the single-file form).
        if (top == Entry::Folder)
            return refuse("a .clap folder is a macOS bundle; C.A.W hosts CLAP plug-ins on Linux, Android and Windows, "
                          "where a .clap is a single library file");
        return single();
    }

    if (kind == Kind::Lv2) {
#if defined(__ANDROID__)
        return refuse("LV2 has no Android plug-in form, so no LV2 plug-in can load on Android");
#elif !CAW_PLUGIN_HOSTING_LV2
        return refuse("this build of C.A.W hosts no LV2 plug-ins");
#else
        // An LV2 bundle: a folder X.lv2 with a manifest.ttl (the LV2 core specification's bundle layout).
        if (!endsWith(name, ".lv2", windows)) return refuse("an LV2 plug-in is a bundle folder whose name ends in .lv2");
        if (top != Entry::Folder) return refuse("an LV2 plug-in is a bundle folder, not a file");
        const Entry manifest = entryType(given / "manifest.ttl");
        if (manifest == Entry::Link) return refuse("the bundle's manifest.ttl is a symbolic link");
        if (manifest != Entry::File) return refuse("not an LV2 bundle: no manifest.ttl");
        ResolvedBinary r;
        r.ok = true;
        r.root = path;
        r.bundle = true;
        return r;
#endif
    }

    // VST3.
    if (!endsWith(name, ".vst3", windows)) return refuse("a VST3 plug-in's name ends in .vst3");
    if (top == Entry::File) {
        // The single-file form is the legacy Windows one (Steinberg: "In previous SDKs, the VST 3 plug-in was
        // defined as a single dll file with the .vst3 extension"; deprecated since VST 3.6.10).
        if (!windows)
            return refuse("a single .vst3 file is the legacy Windows form; here a VST3 plug-in is a bundle folder");
        return single();
    }
    const std::string stem = name.substr(0, name.size() - 5);
    if (stem.empty()) return refuse("the bundle has no name before .vst3");
    const std::string arch = vst3ArchFolder(platform);
    if (arch.empty()) {
#if defined(__ANDROID__)
        return refuse("VST3 has no Android plug-in format (Steinberg's bundle layout names Windows, macOS and Linux "
                      "folders only), so no VST3 plug-in can load on Android");
#else
        return refuse("this build of C.A.W hosts no VST3 plug-ins on this platform");
#endif
    }
    const fs::path contents = given / "Contents";
    const Entry ce = entryType(contents);
    if (ce == Entry::Link) return refuse("the bundle's Contents folder is a symbolic link");
    if (ce != Entry::Folder) return refuse("not a VST3 bundle: no Contents folder");
    const fs::path archDir = contents / arch;
    const Entry ae = entryType(archDir);
    if (ae == Entry::Link) return refuse("the bundle's " + arch + " folder is a symbolic link");
    if (ae != Entry::Folder)
        return refuse("the bundle has no binary for this platform (no Contents/" + arch + " folder)");

    // The architecture folder, listed with bounds. Steinberg: the binary has the bundle's name. Every other
    // library there (by name, or by an ELF or MZ start) is a sibling the binary may load: scanned with it.
    const std::string ext = windows ? ".vst3" : ".so";
    const std::string binaryName = stem + ext;
    std::string found;
    std::vector<std::string> plugins, libraries;
    uint64_t libraryBytes = 0;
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
        const Entry type = entryType(it->path());
        if (type == Entry::Link) return refuse("the bundle's " + arch + " folder holds a symbolic link (" + entry + ")");
        if (type != Entry::File) {
            if (equalNames(entry, binaryName, windows)) return refuse("the bundle's binary is not a file");
            continue;  // a subfolder: not loaded from here
        }
        const bool named = equalNames(entry, binaryName, windows);
        if (named) found = entry;
        if (windows && endsWith(entry, ".vst3", true)) plugins.push_back(entry);
        if (!named && (libraryName(entry, windows) || binaryStart(it->path()))) libraries.push_back(entry);
        if (named || (!libraries.empty() && libraries.back() == entry)) {
            std::error_code sizeError;
            const uint64_t size = fs::file_size(it->path(), sizeError);
            libraryBytes += sizeError ? 0 : size;
            if (libraryBytes > limits.maxLibraryBytes)
                return refuse("the bundle's " + arch + " folder holds more than " +
                              std::to_string(limits.maxLibraryBytes >> 20) + " MiB of libraries");
        }
    }
    if (ec) return refuse("the bundle's " + arch + " folder could not be listed");
    if (plugins.size() > 1)
        return refuse("the bundle's Contents/" + arch + " holds " + std::to_string(plugins.size()) +
                      " binaries; a VST3 bundle holds one per platform");
    if (found.empty()) {
        if (!plugins.empty())
            return refuse("the bundle's binary " + plugins[0] + " is not named after the bundle (" + binaryName + ")");
        return refuse("the bundle has no binary for this platform (no " + binaryName + " in Contents/" + arch + ")");
    }
    const fs::path binary = archDir / utf8Path(found);
    const std::string binaryText = pathText(binary);
    if (binaryText.size() > limits.maxPathBytes)
        return refuse("the binary's path is longer than " + std::to_string(limits.maxPathBytes) + " bytes");
    if (!resolvesInside(binary, given)) return refuse("the bundle's binary resolves outside the bundle");
    ResolvedBinary r;
    r.ok = true;
    r.binary = binaryText;
    r.name = "Contents/" + arch + "/" + found;
    r.root = path;
    r.bundle = true;
    r.archFolder = arch;
    std::sort(libraries.begin(), libraries.end());
    for (const std::string& library : libraries) {
        const fs::path p = archDir / utf8Path(library);
        if (!resolvesInside(p, given)) return refuse("the bundle's library " + library + " resolves outside the bundle");
        r.siblings.push_back({pathText(p), "Contents/" + arch + "/" + library});
    }
    return r;
}

namespace {

struct DependencyCheck {
    const fs::path root;
    const std::set<fs::path>& scanned;  // canonical paths of every file scanned in this call
    uint32_t budget;
    bool overBudget = false;
};

// The folders a binary's loader may take a needed library from that lie in the plug-in's own folder or bundle:
// the binary's own folder (a Windows DLL beside it; any system with $ORIGIN) and each search path that is
// $ORIGIN-relative or absolute and resolves there.
std::vector<fs::path> bundledFolders(const fs::path& binary, const Report& report, const fs::path& root) {
    std::vector<fs::path> out;
    const fs::path origin = binary.parent_path();
    auto add = [&](const fs::path& dir) {
        if (!resolvesInside(dir, root, true)) return;
        const fs::path c = resolvedPath(dir);
        if (!c.empty() && std::find(out.begin(), out.end(), c) == out.end()) out.push_back(c);
    };
    add(origin);
    for (const std::string& list : report.searchPaths) {
        size_t start = 0;
        while (start <= list.size()) {
            const size_t colon = std::min(list.find(':', start), list.size());
            const std::string entry = list.substr(start, colon - start);
            start = colon + 1;
            std::string rest;
            if (entry.rfind("$ORIGIN", 0) == 0) rest = entry.substr(7);
            else if (entry.rfind("${ORIGIN}", 0) == 0) rest = entry.substr(9);
            else if (!entry.empty() && entry[0] == '/') {
                add(utf8Path(entry));
                continue;
            } else {
                continue;  // relative to the host's working folder, or another token: not the plug-in's folder
            }
            add(rest.empty() ? origin : fs::path(origin.native() + utf8Path(rest).native()));
        }
    }
    return out;
}

void checkBundledDependencies(const std::string& binary, const std::string& file, const Report& report,
                              DependencyCheck& check, Decision& d) {
    const std::vector<fs::path> folders = bundledFolders(utf8Path(binary), report, check.root);
    std::set<std::string> named;
    for (const std::string& library : report.libraries) {
        if (library.empty() || library.find('/') != std::string::npos || library.find('\\') != std::string::npos ||
            !named.insert(library).second)
            continue;  // a path is loaded as written, not from a search folder (a non-system dependency already)
        for (const fs::path& folder : folders) {
            if (check.budget == 0) {
                check.overBudget = true;
                return;
            }
            --check.budget;
            const fs::path candidate = folder / utf8Path(library);
            if (entryType(candidate) == Entry::Missing) continue;
            const fs::path c = resolvedPath(candidate);
            if (!c.empty() && check.scanned.count(c)) continue;  // scanned in this call
            const fs::path rel = c.empty() ? candidate.filename() : c.lexically_relative(resolvedPath(check.root));
            Weighed w{{Capability::LoadCode, FindingKind::Dependency,
                       "needs " + library + ", which lies in the plug-in's own folder (" +
                           rel.generic_string() + ") and was not scanned",
                       Strength::Certain, Severity::Warning},
                      Severity::Warning, false, true, "bundled_dependency_unscanned", file};
            d.findings.push_back(std::move(w));
            d.verdict = Verdict::Blocked;
        }
    }
}

void merge(Decision& into, Decision from, const std::string& file) {
    for (Weighed& w : from.findings) {
        w.file = file;
        into.findings.push_back(std::move(w));
    }
    into.blockedBy |= from.blockedBy;
    if (static_cast<int>(from.verdict) > static_cast<int>(into.verdict)) into.verdict = from.verdict;
}

}  // namespace

#if CAW_PLUGIN_HOSTING_LV2
namespace {

// The bundle-relative `relative` inside `root`, every part an entry of its own type (no symbolic link), the last a
// file. Empty with `why` otherwise.
fs::path insideBundle(const fs::path& root, const std::string& relative, std::string& why) {
    fs::path at = root;
    std::size_t start = 0;
    for (;;) {
        const std::size_t end = relative.find('/', start);
        at /= utf8Path(relative.substr(start, end == std::string::npos ? std::string::npos : end - start));
        const Entry e = entryType(at);
        if (e == Entry::Link) {
            why = relative + " is (or lies under) a symbolic link";
            return {};
        }
        if (end == std::string::npos) {
            if (e != Entry::File) {
                why = relative + (e == Entry::Missing ? " does not exist" : " is not a file");
                return {};
            }
            return at;
        }
        if (e != Entry::Folder) {
            why = relative + " does not lie in a folder of the bundle";
            return {};
        }
        start = end + 1;
    }
}

// Reads a bundle file opened part by part from `root`, never through a link (ComponentFile::openInside), so a folder
// swapped for a link after insideBundle's checks leads nowhere.
bool readWhole(const fs::path& root, const std::string& relative, uint64_t limit, std::vector<uint8_t>& bytes,
               std::string& why) {
    ComponentFile file;
    bool tooLarge = false;
    bytes.clear();
    if (!file.openInside(pathText(root), relative, why) || !file.read(limit, bytes, tooLarge, why)) return false;
    if (tooLarge) {
        why = "it is larger than " + std::to_string(limit >> 20) + " MiB";
        return false;
    }
    return true;
}

// The LV2 half of scanPlugin before the binary's scan: the Turtle read and modelled, the binary chosen (the first
// plug-in's, by URI; plug-ins naming another binary are skipped) and its folder's other libraries made siblings
// (ui:binary libraries left out: never loaded). False with s.resolved's error set.
bool lv2Binary(PluginScan& s, const BundleLimits& limits, const PluginDataReader& readData) {
    auto refuseWith = [&](std::string why) {
        s.resolved.ok = false;
        s.resolved.error = std::move(why);
        return false;
    };
    const fs::path root = utf8Path(s.resolved.root);
    const lv2::TtlLimits ttl;
    const lv2::DataReader reader = [&](const std::string& relative, std::vector<uint8_t>& bytes, std::string& why) {
        const fs::path at = insideBundle(root, relative, why);
        if (at.empty()) return false;
        if (readData ? !readData(pathText(at), bytes, why) : !readWhole(root, relative, ttl.maxFileBytes, bytes, why))
            return false;
        s.data.push_back({relative, sha256Hex(bytes), bytes.size()});
        return true;
    };
    auto bundle = std::make_shared<lv2::Bundle>();
    std::string error;
    if (!lv2::readBundle(reader, *bundle, error, ttl)) return refuseWith("the bundle's Turtle: " + error);
    if (bundle->plugins.empty()) {
        std::string why = "the bundle lists no plug-in C.A.W can load";
        if (!bundle->skipped.empty()) why += " (" + bundle->skipped.front() + ")";
        return refuseWith(why);
    }
    const std::string binary = bundle->plugins.front().binary;
    std::vector<lv2::Plugin> kept;
    for (lv2::Plugin& p : bundle->plugins) {
        if (p.binary == binary) kept.push_back(std::move(p));
        else bundle->skipped.push_back(p.uri + ": it is in another binary of the bundle (" + p.binary +
                                       "); C.A.W loads one binary per bundle, " + binary);
    }
    bundle->plugins = std::move(kept);
    std::string why;
    const fs::path binaryPath = insideBundle(root, binary, why);
    if (binaryPath.empty()) return refuseWith("the bundle's binary: " + why);
    const std::string binaryText = pathText(binaryPath);
    if (binaryText.size() > limits.maxPathBytes)
        return refuseWith("the binary's path is longer than " + std::to_string(limits.maxPathBytes) + " bytes");
    s.resolved.binary = binaryText;
    s.resolved.name = binary;
    // The binary's folder's other libraries (by name, or by an ELF or MZ start), scanned with it, as a VST3 bundle's.
    const bool windows = runningPlatform().format == Format::Pe32Plus;
    const fs::path folder = binaryPath.parent_path();
    const std::size_t slash = binary.rfind('/');
    const std::string prefix = slash == std::string::npos ? std::string() : binary.substr(0, slash + 1);
    std::vector<std::string> libraries;
    uint64_t libraryBytes = 0;
    std::error_code ec;
    uint32_t seen = 0;
    for (fs::directory_iterator it(folder, ec), end; !ec && it != end; it.increment(ec)) {
        if (++seen > limits.maxEntries)
            return refuseWith("the binary's folder holds more than " + std::to_string(limits.maxEntries) + " entries");
        const std::string entry = pathText(it->path().filename());
        if (entry.size() > limits.maxNameBytes)
            return refuseWith("a name in the binary's folder is longer than " + std::to_string(limits.maxNameBytes) +
                              " bytes");
        const std::string relative = prefix + entry;
        if (relative == binary || std::binary_search(bundle->uiBinaries.begin(), bundle->uiBinaries.end(), relative) ||
            endsWith(entry, ".ttl", windows))
            continue;
        const Entry type = entryType(it->path());
        if (type == Entry::Link) {
            if (libraryName(entry, windows)) return refuseWith("the bundle's library " + entry + " is a symbolic link");
            continue;
        }
        if (type != Entry::File || !(libraryName(entry, windows) || binaryStart(it->path()))) continue;
        std::error_code sizeError;
        libraryBytes += fs::file_size(it->path(), sizeError);
        if (libraryBytes > limits.maxLibraryBytes)
            return refuseWith("the bundle holds more than " + std::to_string(limits.maxLibraryBytes >> 20) +
                              " MiB of libraries");
        libraries.push_back(entry);
    }
    if (ec) return refuseWith("the binary's folder could not be listed");
    std::sort(libraries.begin(), libraries.end());
    for (const std::string& library : libraries) s.resolved.siblings.push_back({pathText(folder / utf8Path(library)), prefix + library});
    s.lv2 = std::move(bundle);
    return true;
}

}  // namespace
#endif

namespace {

// A name in the identity text: '%', control bytes and DEL percent-encoded, so a name can't forge a line.
std::string identityName(const std::string& name) {
    std::string out;
    for (const char c : name) {
        const unsigned char u = static_cast<unsigned char>(c);
        if (c == '%' || u < 0x20 || u == 0x7F) {
            static const char* hex = "0123456789abcdef";
            out += '%';
            out += hex[u >> 4];
            out += hex[u & 15];
        } else {
            out += c;
        }
    }
    return out;
}

}  // namespace

std::string pluginIdentity(const PluginScan& s) {
    if (!s.scan.ok || s.scan.sha256.empty()) return {};
    std::vector<std::pair<std::string, std::string>> libraries, data;
    for (const ScannedFile& f : s.siblings) {
        if (!f.scan.ok || f.scan.sha256.empty()) return {};  // a library not hashed: nothing to trust
        libraries.emplace_back(identityName(f.name), f.scan.sha256);
    }
    for (const ScannedData& d : s.data) data.emplace_back(identityName(d.name), d.sha256);
    std::sort(libraries.begin(), libraries.end());
    std::sort(data.begin(), data.end());
    std::string text = std::string(kPluginIdentityTag) + "\nbinary " + s.scan.sha256 + "\nlibraries " +
                       std::to_string(libraries.size()) + "\n";
    for (const auto& [name, sha] : libraries) text += name + "\n" + sha + "\n";
    text += "data " + std::to_string(data.size()) + "\n";
    for (const auto& [name, sha] : data) text += name + "\n" + sha + "\n";
    return sha256Hex(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(text.data()), text.size()));
}

PluginScan scanPlugin(const std::string& path, Kind kind, const BundleLimits& limits, const PluginFileReader& read,
                      const PluginDataReader& readData) {
    auto scanOne = [&](const std::string& file) { return read ? read(file) : scanFile(file); };
    PluginScan s;
    s.input = inputFor(kind);
    s.resolved = resolvePluginBinary(path, kind, runningPlatform(), limits);
    if (!s.resolved.ok) return s;
#if CAW_PLUGIN_HOSTING_LV2
    if (kind == Kind::Lv2 && !lv2Binary(s, limits, readData)) return s;
#else
    (void)readData;
#endif
    s.scan = scanOne(s.resolved.binary);
    if (!s.scan.ok || !s.scan.report) return s;
    std::set<fs::path> scanned;
    scanned.insert(resolvedPath(utf8Path(s.resolved.binary)));
    merge(s.decision, decide(*s.scan.report, s.input), s.resolved.name);
    for (const auto& [siblingPath, siblingName] : s.resolved.siblings) {
        ScannedFile f{siblingPath, siblingName, scanOne(siblingPath)};
        if (f.scan.ok && f.scan.report) {
            scanned.insert(resolvedPath(utf8Path(siblingPath)));
            merge(s.decision, decide(*f.scan.report, s.input), siblingName);
        } else {
            Weighed w{{Capability::Packed, FindingKind::Malformed, "could not be read: " + f.scan.error,
                       Strength::Certain, Severity::Warning},
                      Severity::Warning, false, true, "malformed", siblingName};
            s.decision.findings.push_back(std::move(w));
            s.decision.verdict = Verdict::Blocked;
        }
        s.siblings.push_back(std::move(f));
    }
    s.identity = pluginIdentity(s);  // the binary, every library scanned with it and (LV2) the Turtle read
    DependencyCheck check{utf8Path(s.resolved.root), scanned, limits.maxDependencyChecks};
    checkBundledDependencies(s.resolved.binary, s.resolved.name, *s.scan.report, check, s.decision);
    for (const ScannedFile& f : s.siblings)
        if (f.scan.ok && f.scan.report) checkBundledDependencies(f.path, f.name, *f.scan.report, check, s.decision);
    if (check.overBudget) {
        Weighed w{{Capability::LoadCode, FindingKind::Dependency,
                   "needs more libraries than the scan looks for in the plug-in's own folder (" +
                       std::to_string(limits.maxDependencyChecks) + " lookups)",
                   Strength::Certain, Severity::Warning},
                  Severity::Warning, false, true, "bundled_dependency_unscanned", s.resolved.name};
        s.decision.findings.push_back(std::move(w));
        s.decision.verdict = Verdict::Blocked;
    }
    if (s.decision.verdict == Verdict::Blocked)
        for (const Weighed& w : s.decision.findings)
            if (w.blocks) {
                s.decision.reason = pluginBlockedReason(w.file + ": " + w.finding.evidence);
                break;
            }
    return s;
}

std::string pluginScanJson(const PluginScan& s) {
    if (!s.ok()) return scanErrorJson(s.error().empty() ? "no scan" : s.error());
    FileScan shown = s.scan;
    shown.sha256 = s.identity;  // what the user's trust is given for (plugin_scan.h)
    std::string j = scanJson(shown, s.decision, s.input);
    // scanJson's object always starts {"ok":true,: add the resolved binary and the files after it.
    const std::string head = "{\"ok\":true,";
    if (j.compare(0, head.size(), head) != 0) return j;
    auto q = [](std::string_view v) { return "\"" + jsonEscape(v) + "\""; };
    auto file = [&](const std::string& name, const FileScan& f) {
        const char* format = !f.report ? "unknown"
                             : f.report->format == Format::Elf64 ? "elf64"
                             : f.report->format == Format::Pe32Plus ? "pe32+"
                                                                    : "unknown";
        return "{\"file\":" + q(name) + ",\"ok\":" + (f.ok ? "true" : "false") + ",\"sha256\":" + q(f.sha256) +
               ",\"size\":" + std::to_string(f.size) + ",\"format\":" + q(format) +
               ",\"arch\":" + q(f.report ? f.report->arch : std::string("other")) + "}";
    };
    std::string files = "[" + file(s.resolved.name, s.scan);
    for (const ScannedFile& f : s.siblings) files += "," + file(f.name, f.scan);
    for (const ScannedData& d : s.data)
        files += ",{\"file\":" + q(d.name) + ",\"ok\":true,\"sha256\":" + q(d.sha256) + ",\"size\":" +
                 std::to_string(d.size) + ",\"format\":\"turtle\",\"arch\":\"none\"}";
    files += "]";
    return head + "\"binary\":" + q(s.resolved.binary) + ",\"files\":" + files + "," + j.substr(head.size());
}

}  // namespace caw::scan

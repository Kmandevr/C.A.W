// The pre-load scan for third-party plug-ins (1.1.5): .clap and .vst3 binary resolution on crafted folder trees,
// the third-party policy profile (structural problems block, everything else warns) and the JSON's kind.
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <random>
#include <string>
#include <system_error>

#include "caw.h"
#include "json.h"
#include "scan/plugin_scan.h"
#include "scan/policy.h"
#include "scan/scan.h"
#include "scan/scan_file.h"
#include "scan_fixtures.h"
#include "test.h"
#include "utf8_path.h"

using namespace caw::scan;
using namespace caw::scantest;
namespace fs = std::filesystem;

namespace {

fs::path tempDir(const char* name) {
    std::random_device device;
    const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
    const fs::path dir = fs::temp_directory_path() /
                         (std::string("caw_plugin_") + name + "_" + std::to_string(stamp) + "_" + std::to_string(device()));
    std::error_code ec;
    fs::remove_all(dir, ec);
    fs::create_directories(dir);
    return dir;
}

void writeFile(const fs::path& path, const Bytes& bytes) {
    fs::create_directories(path.parent_path());
    std::ofstream f(path, std::ios::binary);
    f.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
}

void removeAll(const fs::path& dir) {
    std::error_code ec;
    fs::remove_all(dir, ec);
}

// A symbolic link, or false where the system won't make one (Windows without the privilege).
bool link(const fs::path& target, const fs::path& at, bool folder = false) {
    std::error_code ec;
    if (folder) fs::create_directory_symlink(target, at, ec);
    else fs::create_symlink(target, at, ec);
    return !ec;
}

const Platform kLinuxX64{Format::Elf64, "x86_64"};
const Platform kLinuxArm{Format::Elf64, "aarch64"};
const Platform kWinX64{Format::Pe32Plus, "x86_64"};
const Platform kWinArm{Format::Pe32Plus, "aarch64"};

std::string path(const fs::path& p) { return caw::pathText(p); }

bool says(const ResolvedBinary& r, const char* text) { return !r.ok && r.error.find(text) != std::string::npos; }

// The third-party profile on a Linux x86-64 build, whatever this machine is.
PolicyInput thirdParty(Kind kind = Kind::Clap) {
    PolicyInput in;
    in.host = Host::Plugin;
    in.kind = kind;
    in.requireFormat = Format::Elf64;
    in.requireArch = "x86_64";
    return in;
}

const Weighed* weighed(const Decision& d, const std::string& id) {
    for (const Weighed& w : d.findings)
        if (w.id == id) return &w;
    return nullptr;
}

Bytes declarationBytes(const std::string& json) {
    Bytes b(json.begin(), json.end());
    b.push_back(0);
    return b;
}

}  // namespace

TEST(plugin_scan_vst3_bundle_resolves_the_one_binary_for_the_platform) {
    const fs::path dir = tempDir("vst3_ok");
    const fs::path bundle = dir / "Echo.vst3";
    writeFile(bundle / "Contents" / "x86_64-linux" / "Echo.so", buildElf({}));
    writeFile(bundle / "Contents" / "aarch64-linux" / "Echo.so", buildElf({}));
    writeFile(bundle / "Contents" / "x86_64-win" / "Echo.vst3", buildPe({}));
    writeFile(bundle / "Contents" / "Resources" / "moduleinfo.json", Bytes{'{', '}'});
    ResolvedBinary r = resolvePluginBinary(path(bundle), Kind::Vst3, kLinuxX64);
    CHECK(r.ok);
    CHECK(r.bundle);
    CHECK_EQ(r.archFolder, std::string("x86_64-linux"));
    CHECK_EQ(fs::path(caw::utf8Path(r.binary)), bundle / "Contents" / "x86_64-linux" / "Echo.so");
    r = resolvePluginBinary(path(bundle), Kind::Vst3, kLinuxArm);
    CHECK(r.ok && r.archFolder == "aarch64-linux");
    r = resolvePluginBinary(path(bundle), Kind::Vst3, kWinX64);
    CHECK(r.ok && r.archFolder == "x86_64-win");
    CHECK_EQ(fs::path(caw::utf8Path(r.binary)), bundle / "Contents" / "x86_64-win" / "Echo.vst3");
    // No arm64-win folder: nothing for Windows on Arm.
    CHECK(says(resolvePluginBinary(path(bundle), Kind::Vst3, kWinArm), "no binary for this platform"));
    CHECK_EQ(vst3ArchFolder(kWinArm), std::string("arm64-win"));
    CHECK(vst3ArchFolder({Format::Elf64, "other"}).empty());
    CHECK(vst3ArchFolder({Format::Unknown, "aarch64"}).empty());
    removeAll(dir);
}

TEST(plugin_scan_vst3_bundle_refuses_a_missing_misnamed_or_doubled_binary) {
    const fs::path dir = tempDir("vst3_bad");
    // An empty architecture folder.
    const fs::path empty = dir / "Empty.vst3";
    fs::create_directories(empty / "Contents" / "x86_64-linux");
    CHECK(says(resolvePluginBinary(path(empty), Kind::Vst3, kLinuxX64), "no binary for this platform"));
    // Only another platform's folder.
    const fs::path other = dir / "Other.vst3";
    writeFile(other / "Contents" / "x86_64-win" / "Other.vst3", buildPe({}));
    CHECK(says(resolvePluginBinary(path(other), Kind::Vst3, kLinuxX64), "no Contents/x86_64-linux"));
    // Two plug-in binaries (Windows: two .vst3 files in the folder).
    const fs::path two = dir / "Two.vst3";
    writeFile(two / "Contents" / "x86_64-win" / "Two.vst3", buildPe({}));
    writeFile(two / "Contents" / "x86_64-win" / "Other.vst3", buildPe({}));
    CHECK(says(resolvePluginBinary(path(two), Kind::Vst3, kWinX64), "holds 2 binaries"));
    // On Linux a second .so is a library beside the binary: a sibling, scanned with it.
    writeFile(two / "Contents" / "x86_64-linux" / "Two.so", buildElf({}));
    writeFile(two / "Contents" / "x86_64-linux" / "Helper.so", buildElf({}));
    const ResolvedBinary withSibling = resolvePluginBinary(path(two), Kind::Vst3, kLinuxX64);
    CHECK(withSibling.ok && withSibling.siblings.size() == 1);
    CHECK(withSibling.ok && withSibling.siblings[0].second == "Contents/x86_64-linux/Helper.so");
    // One binary, not named after the bundle.
    const fs::path named = dir / "Named.vst3";
    writeFile(named / "Contents" / "x86_64-linux" / "Something.so", buildElf({}));
    CHECK(says(resolvePluginBinary(path(named), Kind::Vst3, kLinuxX64), "no Named.so in Contents/x86_64-linux"));
    writeFile(named / "Contents" / "x86_64-win" / "Something.vst3", buildPe({}));
    CHECK(says(resolvePluginBinary(path(named), Kind::Vst3, kWinX64), "not named after the bundle"));
    // A folder where the binary should be.
    const fs::path folder = dir / "Folder.vst3";
    fs::create_directories(folder / "Contents" / "x86_64-linux" / "Folder.so");
    CHECK(says(resolvePluginBinary(path(folder), Kind::Vst3, kLinuxX64), "not a file"));
    // Other files beside the binary are fine.
    const fs::path extra = dir / "Extra.vst3";
    writeFile(extra / "Contents" / "x86_64-linux" / "Extra.so", buildElf({}));
    writeFile(extra / "Contents" / "x86_64-linux" / "notes.txt", Bytes{'x'});
    fs::create_directories(extra / "Contents" / "x86_64-linux" / "presets");
    const ResolvedBinary plain = resolvePluginBinary(path(extra), Kind::Vst3, kLinuxX64);
    CHECK(plain.ok && plain.siblings.empty());
    // A library under another name (ELF bytes, no .so) and a versioned one are siblings; text is not.
    writeFile(extra / "Contents" / "x86_64-linux" / "payload.bin", buildElf({}));
    writeFile(extra / "Contents" / "x86_64-linux" / "libz.so.1", Bytes{'x'});
    const ResolvedBinary more = resolvePluginBinary(path(extra), Kind::Vst3, kLinuxX64);
    CHECK(more.ok && more.siblings.size() == 2);
    // A library past the folder's byte limit.
    BundleLimits small;
    small.maxLibraryBytes = 64;
    CHECK(says(resolvePluginBinary(path(extra), Kind::Vst3, kLinuxX64, small), "MiB of libraries"));
    removeAll(dir);
}

TEST(plugin_scan_never_follows_a_symbolic_link_out_of_a_bundle) {
    const fs::path dir = tempDir("vst3_links");
    const fs::path outside = dir / "outside";
    writeFile(outside / "payload.so", buildElf({}));
    fs::create_directories(outside / "arch");
    writeFile(outside / "arch" / "Arch.so", buildElf({}));
    // The binary is a link to a file outside the bundle.
    const fs::path a = dir / "Escape.vst3";
    fs::create_directories(a / "Contents" / "x86_64-linux");
    if (!link(outside / "payload.so", a / "Contents" / "x86_64-linux" / "Escape.so")) {
        std::printf("  (skipped: this system makes no symbolic links)\n");
        removeAll(dir);
        return;
    }
    CHECK(says(resolvePluginBinary(path(a), Kind::Vst3, kLinuxX64), "symbolic link"));
    // Even a link that stays inside the bundle.
    const fs::path in = dir / "Inside.vst3";
    writeFile(in / "Contents" / "Resources" / "real.so", buildElf({}));
    fs::create_directories(in / "Contents" / "x86_64-linux");
    CHECK(link(in / "Contents" / "Resources" / "real.so", in / "Contents" / "x86_64-linux" / "Inside.so"));
    CHECK(says(resolvePluginBinary(path(in), Kind::Vst3, kLinuxX64), "symbolic link"));
    // The architecture folder, or Contents, is a link.
    const fs::path b = dir / "Arch.vst3";
    fs::create_directories(b / "Contents");
    CHECK(link(outside / "arch", b / "Contents" / "x86_64-linux", true));
    CHECK(says(resolvePluginBinary(path(b), Kind::Vst3, kLinuxX64), "x86_64-linux folder is a symbolic link"));
    const fs::path c = dir / "Contents.vst3";
    fs::create_directories(c);
    fs::create_directories(outside / "contents" / "x86_64-linux");
    writeFile(outside / "contents" / "x86_64-linux" / "Contents.so", buildElf({}));
    CHECK(link(outside / "contents", c / "Contents", true));
    CHECK(says(resolvePluginBinary(path(c), Kind::Vst3, kLinuxX64), "Contents folder is a symbolic link"));
    // The bundle, or a .clap file, given by a link.
    const fs::path real = dir / "Real.vst3";
    writeFile(real / "Contents" / "x86_64-linux" / "Real.so", buildElf({}));
    CHECK(resolvePluginBinary(path(real), Kind::Vst3, kLinuxX64).ok);
    CHECK(link(real, dir / "Alias.vst3", true));
    CHECK(says(resolvePluginBinary(path(dir / "Alias.vst3"), Kind::Vst3, kLinuxX64), "symbolic link"));
    CHECK(link(outside / "payload.so", dir / "linked.clap"));
    CHECK(says(resolvePluginBinary(path(dir / "linked.clap"), Kind::Clap, kLinuxX64), "symbolic link"));
    // A bundle reached through a linked parent folder still resolves inside itself.
    CHECK(link(dir, outside / "parent", true));
    CHECK(resolvePluginBinary(path(outside / "parent" / "Real.vst3"), Kind::Vst3, kLinuxX64).ok);
    removeAll(dir);
}

TEST(plugin_scan_bounds_names_paths_and_listings) {
    const fs::path dir = tempDir("vst3_limits");
    // A bundle name past the limit (210 bytes with .vst3).
    const std::string longStem(205, 'n');
    const fs::path longBundle = dir / (longStem + ".vst3");
    std::error_code ec;
    fs::create_directories(longBundle / "Contents" / "x86_64-linux", ec);
    if (!ec) CHECK(says(resolvePluginBinary(path(longBundle), Kind::Vst3, kLinuxX64), "name is longer than 200"));
    // A name in the architecture folder past the limit.
    const fs::path named = dir / "Names.vst3";
    writeFile(named / "Contents" / "x86_64-linux" / "Names.so", buildElf({}));
    const fs::path longFile = named / "Contents" / "x86_64-linux" / std::string(220, 'x');
    writeFile(longFile, Bytes{'x'});
    if (fs::exists(longFile, ec))  // Windows may refuse a path that long
        CHECK(says(resolvePluginBinary(path(named), Kind::Vst3, kLinuxX64), "longer than 200 bytes"));
    // Too many entries.
    const fs::path many = dir / "Many.vst3";
    writeFile(many / "Contents" / "x86_64-linux" / "Many.so", buildElf({}));
    for (int i = 0; i < 70; ++i) writeFile(many / "Contents" / "x86_64-linux" / ("f" + std::to_string(i)), Bytes{'x'});
    CHECK(says(resolvePluginBinary(path(many), Kind::Vst3, kLinuxX64), "more than 64 entries"));
    BundleLimits wide;
    wide.maxEntries = 100;
    CHECK(resolvePluginBinary(path(many), Kind::Vst3, kLinuxX64, wide).ok);
    // A path past its limit, and an empty one.
    CHECK(says(resolvePluginBinary(std::string(5000, 'a'), Kind::Clap, kLinuxX64), "longer than 4096"));
    CHECK(says(resolvePluginBinary("", Kind::Vst3, kLinuxX64), "no VST3 plug-in path"));
    BundleLimits tight;
    tight.maxPathBytes = 16;
    CHECK(says(resolvePluginBinary(path(named), Kind::Vst3, kLinuxX64, tight), "longer than 16"));
    removeAll(dir);
}

TEST(plugin_scan_refuses_what_is_not_a_plugin_here) {
    const fs::path dir = tempDir("nonbundle");
    // A folder not named .vst3, and a .vst3 folder with no Contents.
    fs::create_directories(dir / "Plain" / "Contents" / "x86_64-linux");
    CHECK(says(resolvePluginBinary(path(dir / "Plain"), Kind::Vst3, kLinuxX64), "ends in .vst3"));
    fs::create_directories(dir / "Hollow.vst3");
    CHECK(says(resolvePluginBinary(path(dir / "Hollow.vst3"), Kind::Vst3, kLinuxX64), "no Contents folder"));
    // A single .vst3 file: the legacy Windows form only.
    writeFile(dir / "Legacy.vst3", buildPe({}));
    CHECK(says(resolvePluginBinary(path(dir / "Legacy.vst3"), Kind::Vst3, kLinuxX64), "legacy Windows form"));
    const ResolvedBinary legacy = resolvePluginBinary(path(dir / "Legacy.vst3"), Kind::Vst3, kWinX64);
    CHECK(legacy.ok && !legacy.bundle && legacy.binary == path(dir / "Legacy.vst3"));
    // CLAP: a file; a .clap folder is a macOS bundle.
    writeFile(dir / "synth.clap", buildElf({}));
    const ResolvedBinary clap = resolvePluginBinary(path(dir / "synth.clap"), Kind::Clap, kLinuxX64);
    CHECK(clap.ok && !clap.bundle && clap.binary == path(dir / "synth.clap"));
    fs::create_directories(dir / "Mac.clap" / "Contents" / "MacOS");
    CHECK(says(resolvePluginBinary(path(dir / "Mac.clap"), Kind::Clap, kLinuxX64), "macOS bundle"));
    // Nothing there, a component, a platform that hosts no plug-ins.
    CHECK(says(resolvePluginBinary(path(dir / "none.clap"), Kind::Clap, kLinuxX64), "no such file"));
    CHECK(says(resolvePluginBinary(path(dir / "synth.clap"), Kind::Component, kLinuxX64), "component"));
    CHECK(says(resolvePluginBinary(path(dir / "synth.clap"), Kind::Clap, {Format::Unknown, "aarch64"}),
               "macOS and iOS"));
    removeAll(dir);
}

TEST(plugin_scan_third_party_profile_blocks_only_structural_problems) {
    // Structural: malformed (a truncated file), unsupported, writable code, invalid declarations, another platform.
    Bytes truncated = buildElf({});
    truncated.resize(100);
    ElfSpec wx;
    wx.writableCode = true;
    ElfSpec bad;
    bad.extraSections = {{"caw_caps", declarationBytes("{not json")}};
    ElfSpec arm;
    arm.machine = 183;
    const struct {
        Bytes bytes;
        const char* id;
    } blocked[] = {{truncated, "malformed"},
                   {Bytes(100, 'a'), "unsupported_format"},
                   {buildElf(wx), "writable_code"},
                   {buildElf(bad), "tampered_declarations"},
                   {buildElf(arm), "wrong_platform"},
                   {buildPe({}), "wrong_platform"}};
    for (const auto& c : blocked) {
        const Decision d = decide(scanBinary(c.bytes), thirdParty());
        CHECK(d.verdict == Verdict::Blocked);
        const Weighed* w = weighed(d, c.id);
        CHECK(w && w->blocks);
        if (!w) std::printf("  missing %s\n", c.id);
        CHECK(d.reason.find("blocked this plug-in") != std::string::npos);
        CHECK_EQ(d.blockedBy, uint32_t(0));  // no capability blocks a plug-in
    }
    // The same Arm64 file passes the platform check on an Arm64 build, and without one.
    PolicyInput armHost = thirdParty();
    armHost.requireArch = "aarch64";
    CHECK(decide(scanBinary(buildElf(arm)), armHost).verdict != Verdict::Blocked);
    CHECK(decide(scanBinary(buildElf(arm)), {Host::Plugin, false}).verdict != Verdict::Blocked);
    // Everything else warns, each with a plain id: network, processes, files, dynamic code, raw system calls,
    // packers, high entropy, dependencies that are not system libraries and search paths.
    ElfSpec s;
    s.imports = {"connect", "fork", "execve", "fopen", "dlopen", "mprotect", "pthread_create"};
    s.needed = {"libc.so", "libpayload.so"};
    s.runpath = "$ORIGIN";
    s.initArrayBytes = 8 * 40;  // more than 16 constructors
    s.extraSections = {{"UPX1", Bytes(16, 1)}};
    std::mt19937 rng(11);
    s.code.resize(8192);
    for (uint8_t& c : s.code) c = uint8_t(rng());
    s.code[0] = 0xb8, s.code[1] = 0x3b, s.code[2] = 0, s.code[3] = 0, s.code[4] = 0, s.code[5] = 0x0f, s.code[6] = 0x05;
    const Report r = scanBinary(buildElf(s));
    CHECK(!r.malformed);
    const Decision d = decide(r, thirdParty(Kind::Vst3));
    CHECK(d.verdict == Verdict::Warning);
    CHECK(d.reason.empty());
    for (const Weighed& w : d.findings) {
        CHECK(!w.blocks);
        CHECK(!w.id.empty());
    }
    for (const char* id : {"internet", "start_programs", "read_files", "load_code", "make_code", "raw_syscall",
                           "packer_section", "high_entropy", "non_system_dependency", "library_search_path",
                           "load_time_code"}) {
        const Weighed* w = weighed(d, id);
        CHECK(w != nullptr);
        if (!w) std::printf("  missing %s\n", id);
    }
    CHECK(weighed(d, "internet")->severity == Severity::Warning);
    CHECK(weighed(d, "load_time_code")->severity == Severity::Notice);
    // The component profile is unchanged: the same file blocks a component, for the same capabilities.
    const Decision c = decide(r, {Host::Component, false});
    CHECK(c.verdict == Verdict::Blocked);
    CHECK((c.blockedBy & capabilityBit(Capability::Internet)) != 0);
    CHECK(c.reason.find("blocked this component") != std::string::npos);
    CHECK(!weighed(c, "wrong_platform"));
    // And a component of another platform is not the component profile's business.
    CHECK(!weighed(decide(scanBinary(buildElf(arm)), {Host::Component, false}), "wrong_platform"));
}

TEST(plugin_scan_inputs_and_kinds) {
    CHECK_EQ(std::string(kindId(Kind::Component)), std::string("component"));
    CHECK_EQ(std::string(kindId(Kind::Clap)), std::string("clap"));
    CHECK_EQ(std::string(kindId(Kind::Vst3)), std::string("vst3"));
    Kind k = Kind::Component;
    CHECK(kindFromId("vst3", k) && k == Kind::Vst3);
    CHECK(!kindFromId("vst2", k));
    const PolicyInput component = inputFor(Kind::Component);
    CHECK(component.host == Host::Component && component.requireFormat == Format::Unknown);
    const PolicyInput clap = inputFor(Kind::Clap);
    CHECK(clap.host == Host::Plugin && clap.kind == Kind::Clap);
    CHECK(clap.requireFormat == runningPlatform().format && clap.requireArch == runningPlatform().arch);
    // A default input is the component profile (an absent kind is a component).
    const PolicyInput none;
    CHECK(none.host == Host::Component && none.kind == Kind::Component);
}

TEST(plugin_scan_json_carries_the_kind_and_the_binary) {
    const fs::path dir = tempDir("json");
    const fs::path clapFile = dir / "fx.clap";
    ElfSpec s;
    s.imports = {"connect"};
    writeFile(clapFile, buildElf(s));
    caw::Json j;
    std::string error;
    char* raw = caw_engine_scan_component(nullptr, path(clapFile).c_str(), nullptr, CAW_SCAN_CLAP);
    CHECK(raw && caw::parseJson(raw, j, error));
    caw_free(raw);
    CHECK(j.boolean("ok", false));
    CHECK_EQ(j.string("kind"), std::string("clap"));
    CHECK_EQ(j.string("host"), std::string("plugin"));
    CHECK_EQ(j.string("binary"), path(clapFile));
    const Platform here = runningPlatform();
    const bool native = here.format == Format::Elf64 && here.arch == "x86_64";
    CHECK_EQ(j.string("verdict"), std::string(native ? "warning" : "blocked"));
    bool sawInternet = false, sawWrongPlatform = false;
    for (const caw::Json& f : j.get("findings") ? j.get("findings")->arr : std::vector<caw::Json>{}) {
        CHECK(!f.string("id").empty());
        sawInternet |= f.string("id") == "internet" && !f.boolean("blocks", true);
        sawWrongPlatform |= f.string("id") == "wrong_platform" && f.boolean("blocks", false);
    }
    CHECK(sawInternet);
    CHECK_EQ(sawWrongPlatform, !native);
    // The same file as a component: kind component, no binary, its verdict as before.
    raw = caw_engine_scan_component(nullptr, path(clapFile).c_str(), nullptr, 0);
    CHECK(raw && caw::parseJson(raw, j, error));
    caw_free(raw);
    CHECK_EQ(j.string("kind"), std::string("component"));
    CHECK_EQ(j.string("host"), std::string("component"));
    CHECK(!j.get("binary"));
    CHECK_EQ(j.string("verdict"), std::string("blocked"));
    // Flags that don't go together.
    for (uint32_t flags : {uint32_t(CAW_SCAN_CLAP) | uint32_t(CAW_SCAN_VST3), uint32_t(CAW_SCAN_VST3) | uint32_t(CAW_LOAD_LEGACY_GRACE),
                           uint32_t(8)}) {
        raw = caw_engine_scan_component(nullptr, path(clapFile).c_str(), nullptr, flags);
        CHECK(raw && std::string(raw).find(R"("ok":false)") != std::string::npos);
        caw_free(raw);
    }
    raw = caw_engine_scan_component(nullptr, path(clapFile).c_str(), "org.example.fx", CAW_SCAN_CLAP);
    CHECK(raw && std::string(raw).find(R"("ok":false)") != std::string::npos);
    caw_free(raw);
    // A .vst3 path that is not a bundle says why.
    raw = caw_engine_scan_component(nullptr, path(clapFile).c_str(), nullptr, CAW_SCAN_VST3);
    CHECK(raw && std::string(raw).find("ends in .vst3") != std::string::npos);
    caw_free(raw);
    removeAll(dir);
}

TEST(plugin_scan_a_real_library_in_a_vst3_bundle) {
    // The engine library itself, as this build's binary, in a bundle for this platform.
    const std::string arch = vst3ArchFolder(runningPlatform());
    if (arch.empty() || fs::file_size(CAW_TEST_LIBCAW_PATH) > Limits{}.maxFileBytes) {
        std::printf("  (skipped: no VST3 layout here, or a library past the scan's size limit)\n");
        return;
    }
    const fs::path dir = tempDir("real");
    const bool windows = runningPlatform().format == Format::Pe32Plus;
    const fs::path bundle = dir / "Engine.vst3";
    const fs::path binary = bundle / "Contents" / arch / (windows ? "Engine.vst3" : "Engine.so");
    fs::create_directories(binary.parent_path());
    fs::copy_file(caw::utf8Path(CAW_TEST_LIBCAW_PATH), binary);
    const PluginScan s = scanPlugin(path(bundle), Kind::Vst3);
    CHECK(s.ok());
    CHECK(s.resolved.bundle);
    CHECK(s.decision.verdict != Verdict::Blocked);
    CHECK(!weighed(s.decision, "wrong_platform"));
    caw::Json j;
    std::string error;
    char* raw = caw_engine_scan_component(nullptr, path(bundle).c_str(), nullptr, CAW_SCAN_VST3);
    CHECK(raw && caw::parseJson(raw, j, error));
    caw_free(raw);
    CHECK_EQ(j.string("kind"), std::string("vst3"));
    CHECK_EQ(fs::path(caw::utf8Path(j.string("binary"))), binary);
    CHECK(j.string("verdict") != "blocked");
    removeAll(dir);
}

TEST(plugin_scan_a_link_in_the_architecture_folder_is_refused) {
    const fs::path dir = tempDir("sibling_link");
    const fs::path bundle = dir / "Linked.vst3";
    writeFile(bundle / "Contents" / "x86_64-linux" / "Linked.so", buildElf({}));
    writeFile(dir / "elsewhere.so", buildElf({}));
    if (!link(dir / "elsewhere.so", bundle / "Contents" / "x86_64-linux" / "libhelper.so")) {
        std::printf("  (skipped: this system makes no symbolic links)\n");
        removeAll(dir);
        return;
    }
    CHECK(says(resolvePluginBinary(path(bundle), Kind::Vst3, kLinuxX64), "holds a symbolic link (libhelper.so)"));
    removeAll(dir);
}

TEST(plugin_scan_an_executable_stack_blocks_a_plugin_and_an_undeclared_component) {
    ElfSpec s;
    s.stackFlags = 7;  // RWX
    s.extraSections = {{"caw_caps", declarationBytes(R"({"format":"caw.capabilities","version":1,"capabilities":[]})")}};
    const Report r = scanBinary(buildElf(s));
    CHECK(!r.malformed);
    const Decision p = decide(r, thirdParty());
    CHECK(p.verdict == Verdict::Blocked);
    const Weighed* w = weighed(p, "exec_stack");
    CHECK(w && w->blocks);
    CHECK(p.reason.find("executable stack") != std::string::npos);
    // The component profile blocks it too: a certain packed finding the component does not declare.
    const Decision c = decide(r, {Host::Component, false});
    CHECK(c.verdict == Verdict::Blocked);
    CHECK((c.blockedBy & capabilityBit(Capability::Packed)) != 0);
    // A non-executable stack (RW), the usual note, is no finding.
    s.stackFlags = 6;
    const Report ok = scanBinary(buildElf(s));
    CHECK(!weighed(decide(ok, thirdParty()), "exec_stack"));
    CHECK(decide(ok, {Host::Component, false}).verdict == Verdict::Clean ||
          decide(ok, {Host::Component, false}).verdict == Verdict::Notice);
}

namespace {

// An ELF for this machine, or 0 where plug-ins here are not ELF (Windows) or the machine is another.
uint16_t nativeElfMachine() {
    const Platform p = runningPlatform();
    if (p.format != Format::Elf64) return 0;
    return p.arch == "x86_64" ? 62 : p.arch == "aarch64" ? 183 : 0;
}

ElfSpec native(std::vector<std::string> needed, std::string runpath = {}) {
    ElfSpec s;
    s.machine = nativeElfMachine();
    s.needed = std::move(needed);
    s.runpath = std::move(runpath);
    return s;
}

bool anyFinding(const PluginScan& s, const std::string& id, const std::string& file = {}) {
    for (const Weighed& w : s.decision.findings)
        if (w.id == id && (file.empty() || w.file == file)) return true;
    return false;
}

}  // namespace

TEST(plugin_scan_a_library_in_the_plugins_own_folder_must_be_scanned) {
    if (!nativeElfMachine()) {
        std::printf("  (skipped: plug-ins here are not ELF)\n");
        return;
    }
    const fs::path dir = tempDir("bundled_dep");
    // A .clap needing a library that lies beside it: never scanned, so it blocks.
    writeFile(dir / "fx.clap", buildElf(native({"libc.so.6", "libhelper.so"})));
    PluginScan s = scanPlugin(path(dir / "fx.clap"), Kind::Clap);
    CHECK(s.ok());
    CHECK(s.decision.verdict != Verdict::Blocked);  // no libhelper.so there yet: a warning only
    CHECK(anyFinding(s, "non_system_dependency", "fx.clap"));
    CHECK(!anyFinding(s, "bundled_dependency_unscanned"));
    writeFile(dir / "libhelper.so", buildElf(native({"libc.so.6"})));
    s = scanPlugin(path(dir / "fx.clap"), Kind::Clap);
    CHECK(s.decision.verdict == Verdict::Blocked);
    CHECK(anyFinding(s, "bundled_dependency_unscanned", "fx.clap"));
    CHECK(s.decision.reason.find("libhelper.so") != std::string::npos);
    // A system library's name shadowed by a file beside it blocks too.
    writeFile(dir / "plain.clap", buildElf(native({"libc.so.6"})));
    CHECK(scanPlugin(path(dir / "plain.clap"), Kind::Clap).decision.verdict != Verdict::Blocked);
    writeFile(dir / "libc.so.6", buildElf(native({})));
    CHECK(anyFinding(scanPlugin(path(dir / "plain.clap"), Kind::Clap), "bundled_dependency_unscanned"));
    // Through an $ORIGIN search path into a subfolder.
    const fs::path sub = dir / "sub";
    writeFile(sub / "deep.clap", buildElf(native({"libc.so.6", "libdeep.so"}, "$ORIGIN/lib")));
    CHECK(!anyFinding(scanPlugin(path(sub / "deep.clap"), Kind::Clap), "bundled_dependency_unscanned"));
    writeFile(sub / "lib" / "libdeep.so", buildElf(native({"libc.so.6"})));
    CHECK(anyFinding(scanPlugin(path(sub / "deep.clap"), Kind::Clap), "bundled_dependency_unscanned"));
    removeAll(dir);
}

TEST(plugin_scan_a_vst3_bundles_libraries_are_scanned_and_marked_per_file) {
    if (!nativeElfMachine()) {
        std::printf("  (skipped: plug-ins here are not ELF)\n");
        return;
    }
    const std::string arch = vst3ArchFolder(runningPlatform());
    const fs::path dir = tempDir("siblings");
    const fs::path bundle = dir / "Synth.vst3";
    const fs::path archDir = bundle / "Contents" / arch;
    const std::string main = "Contents/" + arch + "/Synth.so", helper = "Contents/" + arch + "/libhelper.so";
    writeFile(archDir / "Synth.so", buildElf(native({"libc.so.6", "libhelper.so"}, "$ORIGIN")));
    ElfSpec h = native({"libc.so.6"});
    h.imports = {"connect"};
    writeFile(archDir / "libhelper.so", buildElf(h));
    PluginScan s = scanPlugin(path(bundle), Kind::Vst3);
    CHECK(s.ok());
    CHECK_EQ(s.siblings.size(), size_t(1));
    CHECK(s.decision.verdict == Verdict::Warning);  // the helper was scanned: its network use warns
    CHECK(!anyFinding(s, "bundled_dependency_unscanned"));
    CHECK(anyFinding(s, "internet", helper));
    CHECK(anyFinding(s, "library_search_path", main));
    caw::Json j;
    std::string error;
    CHECK(caw::parseJson(pluginScanJson(s), j, error));
    const caw::Json* files = j.get("files");
    CHECK(files && files->arr.size() == 2);
    CHECK(files && files->arr.size() == 2 && files->arr[1].string("file") == helper);
    bool marked = false;
    for (const caw::Json& f : j.get("findings") ? j.get("findings")->arr : std::vector<caw::Json>{})
        marked |= f.string("id") == "internet" && f.string("file") == helper;
    CHECK(marked);
    // A library elsewhere in the bundle, on the search path but not scanned, blocks.
    writeFile(archDir / "Synth.so",
              buildElf(native({"libc.so.6", "libhelper.so", "libextra.so"}, "$ORIGIN:$ORIGIN/../Resources")));
    writeFile(bundle / "Contents" / "Resources" / "libextra.so", buildElf(native({"libc.so.6"})));
    s = scanPlugin(path(bundle), Kind::Vst3);
    CHECK(s.decision.verdict == Verdict::Blocked);
    CHECK(anyFinding(s, "bundled_dependency_unscanned", main));
    // A structural problem in a sibling blocks the plug-in and the reason names the file.
    std::error_code ec;
    fs::remove(bundle / "Contents" / "Resources" / "libextra.so", ec);
    ElfSpec bad = native({"libc.so.6"});
    bad.writableCode = true;
    writeFile(archDir / "libhelper.so", buildElf(bad));
    s = scanPlugin(path(bundle), Kind::Vst3);
    CHECK(s.decision.verdict == Verdict::Blocked);
    CHECK(anyFinding(s, "writable_code", helper));
    CHECK(s.decision.reason.find("libhelper.so") != std::string::npos);
    removeAll(dir);
}

TEST(plugin_scan_json_is_valid_utf8_whatever_the_names) {
    // Invalid UTF-8 becomes U+FFFD, one per maximal subpart; valid UTF-8 and ASCII are unchanged.
    CHECK_EQ(caw::jsonEscape("plain \"q\" \\ \n"), std::string("plain \\\"q\\\" \\\\ \\n"));
    const std::string valid = "caf\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x8E\xB5";
    CHECK_EQ(caw::jsonEscape(valid), valid);
    const std::string fffd = "\xEF\xBF\xBD";
    CHECK_EQ(caw::jsonEscape("Q\xFE\x1B.so"), "Q" + fffd + "\\u001b.so");
    CHECK_EQ(caw::jsonEscape("\xC0\xAF"), fffd + fffd);               // overlong
    CHECK_EQ(caw::jsonEscape("\xED\xA0\x80"), fffd + fffd + fffd);   // a surrogate
    CHECK_EQ(caw::jsonEscape("\xE2\x82"), fffd);                      // cut short: one maximal subpart
    CHECK_EQ(caw::jsonEscape("\xF4\x90\x80\x80"), fffd + fffd + fffd + fffd);  // past U+10FFFF
    CHECK_EQ(caw::jsonEscape("\xE2\x82x"), fffd + "x");
    CHECK_EQ(caw::utf8SequenceLength("a\xC3\xA9", 1), size_t(2));
    CHECK_EQ(caw::utf8SequenceLength("\x80", 0), size_t(0));
#if !defined(_WIN32)  // Windows names are UTF-16: no such bytes
    // A file named with such bytes reaches the JSON as valid text.
    const fs::path dir = tempDir("utf8");
    const std::string odd = "Q\xFE\x1B.clap";
    std::error_code ec;
    writeFile(dir / caw::utf8Path(odd), buildElf({}));
    if (fs::exists(dir / caw::utf8Path(odd), ec)) {
        char* raw = caw_engine_scan_component(nullptr, (path(dir) + "/" + odd).c_str(), nullptr, CAW_SCAN_CLAP);
        const std::string out = raw ? raw : "";
        caw_free(raw);
        caw::Json j;
        std::string error;
        CHECK(caw::parseJson(out, j, error));
        CHECK(out.find('\x1B') == std::string::npos && out.find('\xFE') == std::string::npos);
        for (size_t i = 0; i < out.size(); i += std::max<size_t>(1, caw::utf8SequenceLength(out, i)))
            CHECK(caw::utf8SequenceLength(out, i) != 0);
    }
    removeAll(dir);
#endif
}

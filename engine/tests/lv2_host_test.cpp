// LV2 hosting: the Turtle model's limits and refusals, an instance's audio, parameters, worker and state, and the loader's Trusted, Isolated and export paths.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "engine.h"
#include "json.h"
#include "lv2_plugin.h"
#include "lv2_processor.h"
#include "plugin_loader.h"
#include "project.h"
#include "scan/plugin_scan.h"
#include "scan/lv2_ttl.h"
#include "test.h"
#include "test_signal.h"

#if CAW_HOSTING_COUNT_ALLOCATIONS
#include "alloc_counter.h"
#endif

using namespace caw;
namespace fs = std::filesystem;

namespace {

constexpr const char* kGainUri = "urn:caw:test:lv2#gain";
constexpr const char* kSynthUri = "urn:caw:test:lv2#synth";
constexpr const char* kNeedsUri = "urn:caw:test:lv2#needs";
const std::string kGainId = std::string("lv2.") + kGainUri;
const std::string kSynthId = std::string("lv2.") + kSynthUri;
const std::string kLongUri = "urn:caw:test:lv2#long-" + std::string(300 - 22, 'x');
constexpr double kRate = 48000.0;
const double kCentre = std::cos(3.14159265358979323846 / 4.0);  // the pan law at centre

const char* kPrefixes =
    "@prefix lv2: <http://lv2plug.in/ns/lv2core#> .\n"
    "@prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .\n"
    "@prefix doap: <http://usefulinc.com/ns/doap#> .\n"
    "@prefix foaf: <http://xmlns.com/foaf/0.1/> .\n"
    "@prefix atom: <http://lv2plug.in/ns/ext/atom#> .\n"
    "@prefix midi: <http://lv2plug.in/ns/ext/midi#> .\n"
    "@prefix urid: <http://lv2plug.in/ns/ext/urid#> .\n"
    "@prefix work: <http://lv2plug.in/ns/ext/worker#> .\n"
    "@prefix state: <http://lv2plug.in/ns/ext/state#> .\n";

std::string binaryName() { return fs::path(CAW_LV2_FIXTURE).filename().string(); }

std::string manifestEntry(const std::string& uri, const std::string& seeAlso, const std::string& binary = {}) {
    return "<" + uri + "> a lv2:Plugin ; lv2:binary <" + (binary.empty() ? binaryName() : binary) +
           "> ; rdfs:seeAlso <" + seeAlso + "> .\n";
}

std::string gainTtl(const std::string& uri = kGainUri, const std::string& extraFeature = {}) {
    return std::string(kPrefixes) + "<" + uri +
           "> a lv2:Plugin, lv2:AmplifierPlugin ;\n"
           "  doap:name \"LV2 test gain\" ;\n"
           "  doap:maintainer [ foaf:name \"C.A.W tests\" ] ;\n"
           "  lv2:requiredFeature urid:map, work:schedule" +
           (extraFeature.empty() ? "" : ", <" + extraFeature + ">") +
           " ;\n"
           "  lv2:optionalFeature lv2:hardRTCapable ;\n"
           "  lv2:extensionData work:interface, state:interface ;\n"
           "  lv2:port [ a lv2:AudioPort, lv2:InputPort ; lv2:index 0 ; lv2:symbol \"in_l\" ; lv2:name \"In L\" ] ,\n"
           "    [ a lv2:AudioPort, lv2:InputPort ; lv2:index 1 ; lv2:symbol \"in_r\" ; lv2:name \"In R\" ] ,\n"
           "    [ a lv2:AudioPort, lv2:OutputPort ; lv2:index 2 ; lv2:symbol \"out_l\" ; lv2:name \"Out L\" ] ,\n"
           "    [ a lv2:AudioPort, lv2:OutputPort ; lv2:index 3 ; lv2:symbol \"out_r\" ; lv2:name \"Out R\" ] ,\n"
           "    [ a lv2:ControlPort, lv2:InputPort ; lv2:index 4 ; lv2:symbol \"gain\" ; lv2:name \"Gain\" ;\n"
           "      lv2:default 1.0 ; lv2:minimum 0.0 ; lv2:maximum 4.0 ] ,\n"
           "    [ a lv2:ControlPort, lv2:InputPort ; lv2:index 5 ; lv2:symbol \"request\" ; lv2:name \"Request\" ;\n"
           "      lv2:portProperty lv2:integer ; lv2:default 0 ; lv2:minimum 0 ; lv2:maximum 100 ] ,\n"
           "    [ a lv2:ControlPort, lv2:OutputPort ; lv2:index 6 ; lv2:symbol \"latency\" ; lv2:name \"Latency\" ;\n"
           "      lv2:portProperty lv2:reportsLatency ; lv2:designation lv2:latency ] .\n";
}

std::string synthTtl() {
    return std::string(kPrefixes) + "<" + kSynthUri +
           "> a lv2:Plugin, lv2:InstrumentPlugin ;\n"
           "  doap:name \"LV2 test synth\" ;\n"
           "  lv2:requiredFeature urid:map ;\n"
           "  lv2:port [ a lv2:InputPort, atom:AtomPort ; atom:bufferType atom:Sequence ; atom:supports midi:MidiEvent ;\n"
           "      lv2:index 0 ; lv2:symbol \"events\" ; lv2:name \"Events\" ] ,\n"
           "    [ a lv2:AudioPort, lv2:OutputPort ; lv2:index 1 ; lv2:symbol \"out_l\" ; lv2:name \"Out L\" ] ,\n"
           "    [ a lv2:AudioPort, lv2:OutputPort ; lv2:index 2 ; lv2:symbol \"out_r\" ; lv2:name \"Out R\" ] .\n";
}

void writeFile(const fs::path& path, const std::string& text) {
    std::ofstream out(path, std::ios::binary);
    out << text;
}

// A fresh <name>.lv2 bundle in the temp folder: the fixture binary and the given Turtle files.
fs::path makeBundle(const std::string& name, const std::vector<std::pair<std::string, std::string>>& files) {
    const fs::path dir = fs::temp_directory_path() / "caw-lv2-host-test" / (name + ".lv2");
    fs::remove_all(dir);
    fs::create_directories(dir);
    fs::copy_file(CAW_LV2_FIXTURE, dir / binaryName());
    for (const auto& [file, text] : files) writeFile(dir / file, text);
    return dir;
}

fs::path gainBundle(const std::string& name = "gain") {
    return makeBundle(name, {{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kGainUri, "gain.ttl")},
                             {"gain.ttl", gainTtl()}});
}

fs::path bothBundle(const std::string& name = "both") {
    return makeBundle(name, {{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kGainUri, "gain.ttl") +
                                                  manifestEntry(kSynthUri, "synth.ttl")},
                             {"gain.ttl", gainTtl()},
                             {"synth.ttl", synthTtl()}});
}

// The model of a bundle on disk, read as the loader reads it (but from paths, not held handles).
bool readModel(const fs::path& bundle, lv2::Bundle& out, std::string& error, const lv2::TtlLimits& limits = {}) {
    const lv2::DataReader reader = [&](const std::string& relative, std::vector<uint8_t>& bytes, std::string& why) {
        std::ifstream in(bundle / relative, std::ios::binary);
        if (!in) {
            why = relative + " could not be read";
            return false;
        }
        bytes.assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
        return true;
    };
    return lv2::readBundle(reader, out, error, limits);
}

std::shared_ptr<hosting::Lv2Library> openLibrary(const fs::path& bundle) {
    auto model = std::make_shared<lv2::Bundle>();
    std::string error;
    CHECK(readModel(bundle, *model, error));
    if (!error.empty()) std::fprintf(stderr, "model: %s\n", error.c_str());
    const std::string binary = (bundle / binaryName()).string();
    auto library = hosting::Lv2Library::open(binary, binary, bundle.string(), model, error);
    if (!library) std::fprintf(stderr, "open: %s\n", error.c_str());
    CHECK(library != nullptr);
    return library;
}

std::unique_ptr<hosting::Lv2Processor> make(const std::shared_ptr<hosting::Lv2Library>& library, const char* uri) {
    if (!library) return {};
    std::string error;
    auto p = hosting::Lv2Processor::create(library, uri, error);
    if (!p) std::fprintf(stderr, "create %s: %s\n", uri, error.c_str());
    CHECK(p != nullptr);
    return p;
}

struct Stereo {
    std::vector<float> l, r;
    explicit Stereo(uint32_t frames) : l(frames), r(frames) {}
    float* outs[2];
    const float* ins[2];
    float* const* o() { outs[0] = l.data(), outs[1] = r.data(); return outs; }
    const float* const* i() { ins[0] = l.data(), ins[1] = r.data(); return ins; }
};

Stereo ramp(uint32_t frames, float base) {
    Stereo s(frames);
    for (uint32_t k = 0; k < frames; ++k) {
        s.l[k] = base + 0.001f * static_cast<float>(k);
        s.r[k] = -base + 0.002f * static_cast<float>(k);
    }
    return s;
}

bool runGain(ModuleProcessor& p, Stereo& in, Stereo& out, uint32_t frames, double gain, double request) {
    const ParameterValue values[2] = {{nullptr, gain}, {nullptr, request}};
    AudioProcessBlock b;
    b.input = {in.i(), 2, frames};
    b.output = {out.o(), 2, frames};
    b.frames = frames;
    b.sampleRate = kRate;
    b.parameters = values;
    b.parameterCount = 2;
    return p.process(b);
}

// Whether out == in * k, sample for sample (the fixture multiplies in float, as this does).
bool scaled(const Stereo& in, const Stereo& out, float k) {
    for (size_t i = 0; i < in.l.size(); ++i)
        if (out.l[i] != in.l[i] * k || out.r[i] != in.r[i] * k) return false;
    return true;
}

Event note(uint32_t frame, bool on, uint32_t key, double velocity, uint32_t noteId) {
    Event e;
    e.frame = frame;
    e.kind = EventKind::Note;
    e.noteId = noteId;
    e.data[0] = (0x4u << 28) | ((on ? 0x9u : 0x8u) << 20) | (key << 8);
    e.data[1] = static_cast<uint32_t>(std::lround(velocity * 65535.0)) << 16;
    return e;
}

bool runSynth(ModuleProcessor& p, Stereo& out, uint32_t frames, const Event* events, uint32_t count) {
    EventInput notes{events, count};
    ChannelBufferView view{out.o(), 2, frames};
    ProcessBlock b;
    b.frames = frames;
    b.sampleRate = kRate;
    b.audioOut = &view;
    b.audioOutCount = 1;
    b.eventIn = &notes;
    b.eventInCount = 1;
    return p.processPorts(b);
}

bool ok(const std::string& result) { return result.find("\"ok\":true") != std::string::npos; }

void runLast(Engine& e, int frames, float& left, float& right) {
    std::vector<float> l(64), r(64);
    for (int done = 0; done < frames; done += 64) e.process(l.data(), r.data(), 64);
    left = l.back();
    right = r.back();
}

// A held DC of 0.5 through `components`; the master bypassed, so the output is exact.
ProjectSpec dcProject(std::vector<ComponentSpec> components) {
    ProjectSpec p;
    p.bpm = 120;
    p.loopBars = 1;
    p.master = 1.0;
    p.modules.push_back({"hold", "---\nkind: pattern\nlength: 16\n---\n0 C4 16 1\n"});
    p.layers.push_back(
        cawtest::testSignalNotesLayer("t", cawtest::Shape::Dc, "hold", {{"level", 0.5}}, std::move(components)));
    return p;
}

}  // namespace

// ---- The Turtle model.

TEST(lv2_ttl_reads_a_bundles_plugins_ports_and_features) {
    const fs::path bundle = bothBundle("model");
    lv2::Bundle model;
    std::string error;
    CHECK(readModel(bundle, model, error));
    CHECK(error.empty());
    CHECK_EQ(model.plugins.size(), size_t(2));
    if (model.plugins.size() != 2) return;
    const lv2::Plugin& gain = model.plugins[0];
    CHECK_EQ(gain.uri, std::string(kGainUri));
    CHECK_EQ(gain.name, std::string("LV2 test gain"));
    CHECK_EQ(gain.vendor, std::string("C.A.W tests"));
    CHECK_EQ(gain.binary, binaryName());
    CHECK(!gain.instrument);
    CHECK_EQ(gain.ports.size(), size_t(7));
    if (gain.ports.size() == 7) {
        CHECK(gain.ports[4].kind == lv2::PortKind::Control && gain.ports[4].input);
        CHECK_EQ(gain.ports[4].symbol, std::string("gain"));
        CHECK(gain.ports[4].hasDefault && gain.ports[4].defaultValue == 1.0f && gain.ports[4].maximum == 4.0f);
        CHECK(gain.ports[5].integer);
        CHECK(gain.ports[6].reportsLatency && !gain.ports[6].input);
    }
    CHECK(std::count(gain.requiredFeatures.begin(), gain.requiredFeatures.end(),
                     std::string("http://lv2plug.in/ns/ext/worker#schedule")) == 1);
    CHECK(std::count(gain.extensionData.begin(), gain.extensionData.end(),
                     std::string("http://lv2plug.in/ns/ext/state#interface")) == 1);
    const lv2::Plugin& synth = model.plugins[1];
    CHECK(synth.instrument);
    CHECK(synth.vendor.empty());
    CHECK(synth.ports.size() == 3 && synth.ports[0].kind == lv2::PortKind::Atom && synth.ports[0].sequence &&
          synth.ports[0].supportsMidi);
    CHECK_EQ(model.files.size(), size_t(3));  // manifest.ttl, gain.ttl, synth.ttl
}

TEST(lv2_ttl_refuses_malformed_oversized_and_escaping_bundles_naming_the_problem) {
    std::string error;
    lv2::Bundle model;
    // Malformed Turtle: the whole bundle fails, naming the file.
    const fs::path bad = makeBundle("malformed", {{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kGainUri, "gain.ttl")},
                                                  {"gain.ttl", std::string(kPrefixes) + "<urn:x> lv2:name \"open"}});
    CHECK(!readModel(bad, model, error));
    CHECK(error.find("gain.ttl") != std::string::npos);
    // Over a limit: a file over maxFileBytes, and too many triples.
    const fs::path good = gainBundle("limits");
    lv2::TtlLimits small;
    small.maxFileBytes = 256;
    error.clear();
    CHECK(!readModel(good, model, error, small));
    CHECK(!error.empty());
    lv2::TtlLimits fewTriples;
    fewTriples.maxTriples = 10;
    error.clear();
    CHECK(!readModel(good, model, error, fewTriples));
    CHECK(!error.empty());
    // Deep nesting is refused before serd recurses.
    std::string deep = std::string(kPrefixes) + "<urn:x> lv2:p ";
    for (int i = 0; i < 200; ++i) deep += "[ lv2:p ";
    deep += "1";
    for (int i = 0; i < 200; ++i) deep += " ]";
    deep += " .\n";
    const fs::path nested = makeBundle("nested", {{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kGainUri, "gain.ttl")},
                                                  {"gain.ttl", deep}});
    error.clear();
    CHECK(!readModel(nested, model, error));
    CHECK(error.find("gain.ttl") != std::string::npos);
    // Paths out of the bundle: a seeAlso or a binary through "..", or absolute.
    for (const auto& [manifest, what] :
         std::vector<std::pair<std::string, std::string>>{{manifestEntry(kGainUri, "../outside.ttl"), "seeAlso .."},
                                                          {manifestEntry(kGainUri, "file:///etc/passwd"), "seeAlso abs"},
                                                          {manifestEntry(kGainUri, "gain.ttl", "../x.so"), "binary .."},
                                                          {manifestEntry(kGainUri, "gain.ttl", "file:///lib/x.so"), "binary abs"}}) {
        const fs::path escape = makeBundle("escape", {{"manifest.ttl", std::string(kPrefixes) + manifest}, {"gain.ttl", gainTtl()}});
        error.clear();
        const bool read = readModel(escape, model, error);
        if (read) std::fprintf(stderr, "not refused: %s\n", what.c_str());
        CHECK(!read);
        CHECK(!error.empty());
    }
    CHECK(!lv2::safeRelativePath("../x") && !lv2::safeRelativePath("/x") && !lv2::safeRelativePath("a\\b") &&
          !lv2::safeRelativePath("c:x") && lv2::safeRelativePath("sub/x.ttl"));
    // A NUL byte in a Turtle file.
    std::string nul = gainTtl();
    nul[nul.size() / 2] = '\0';
    const fs::path withNul = makeBundle("nul", {{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kGainUri, "gain.ttl")},
                                                {"gain.ttl", nul}});
    error.clear();
    CHECK(!readModel(withNul, model, error));
}

// readBundle over files held in memory (no disk), as the fuzz and escape tests feed it.
bool readMemory(const std::vector<std::pair<std::string, std::string>>& files, lv2::Bundle& out, std::string& error,
                const lv2::TtlLimits& limits = {}) {
    const lv2::DataReader reader = [&](const std::string& relative, std::vector<uint8_t>& bytes, std::string& why) {
        for (const auto& [name, text] : files)
            if (name == relative) {
                bytes.assign(text.begin(), text.end());
                return true;
            }
        why = "missing";
        return false;
    };
    return lv2::readBundle(reader, out, error, limits);
}

// Review S1: a Turtle local-name escape (`ex:a\#`, `ex:a\'`) must not hide brackets from the depth check before
// serd, whose reader recurses on them (a deep file overflowed the stack, before any trust choice).
TEST(lv2_ttl_refuses_local_name_escapes_that_would_hide_deep_nesting) {
    for (const std::string escape : {"ex:a\\#", "ex:a\\'", "ex:a\\\""}) {
        std::string deep = "@prefix ex: <http://e/> .\nex:s ex:p " + escape + ", [ ex:p ";
        constexpr int kDepth = 300000;
        deep.reserve(deep.size() + kDepth * 10);
        for (int i = 0; i < kDepth; ++i) deep += "[ ex:p ";
        deep += "1";
        for (int i = 0; i < kDepth; ++i) deep += " ]";
        deep += " ] .\n";
        lv2::Bundle model;
        std::string error;
        CHECK(!readMemory({{"manifest.ttl", deep}}, model, error));
        CHECK(error.find("manifest.ttl") != std::string::npos);
        CHECK(error.find("escape") != std::string::npos);
    }
    // A shallow escape is refused too (LV2 data has no use for one); a backslash inside a string or IRI is not.
    lv2::Bundle model;
    std::string error;
    CHECK(!readMemory({{"manifest.ttl", "@prefix ex: <http://e/> .\nex:s ex:p ex:a\\# .\n"}}, model, error));
    error.clear();
    CHECK(readMemory({{"manifest.ttl", "@prefix ex: <http://e/> .\nex:s ex:p \"a\\\\b\\\"c\" , '''d\\'e''' .\n"}},
                     model, error));
    CHECK(error.empty());
}

// Review S4: Windows drops a trailing dot or space and opens a device for CON, NUL, COM1... with any extension.
TEST(lv2_ttl_refuses_windows_device_names_and_trailing_dots_or_spaces) {
    for (const char* bad : {"a.ttl.", "a.ttl ", "sub./a.ttl", "sub /a.ttl", "CON", "con.ttl", "Nul.so", "aux",
                            "prn.ttl", "sub/COM1.ttl", "lpt9", "LPT1.dll", "com3.x.y", "nul .ttl"})
        CHECK(!lv2::safeRelativePath(bad));
    for (const char* good : {"a.ttl", "console.ttl", "com.ttl", "com0.ttl", "comx.ttl", "lpt10.ttl", "nully/a.ttl",
                             "sub/a b.ttl", ".hidden.ttl"})
        CHECK(lv2::safeRelativePath(good));
    lv2::Bundle model;
    std::string error;
    CHECK(!readMemory({{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kGainUri, "nul.ttl")},
                       {"nul.ttl", gainTtl()}},
                      model, error));
    error.clear();
    CHECK(!readMemory({{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kGainUri, "gain.ttl", "CON.so")},
                       {"gain.ttl", gainTtl()}},
                      model, error));
}

// Random and mutated Turtle through readBundle under the limits: never a crash, a hang or an unbounded result
// (run under ASan/UBSan as well). Deterministic (a fixed seed) so a failure reproduces.
TEST(lv2_ttl_fuzzed_bundles_fail_closed_or_stay_within_limits) {
    uint64_t state = 0x9E3779B97F4A7C15ull;
    auto next = [&]() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        return state;
    };
    const std::string manifest = std::string(kPrefixes) + manifestEntry(kGainUri, "gain.ttl") +
                                 manifestEntry(kSynthUri, "synth.ttl");
    const std::vector<std::string> seeds = {manifest, gainTtl(), synthTtl()};
    const char* tokens[] = {"[", "]", "(", ")", "\\", "#", "'", "\"", "'''", "\"\"\"", "<", ">", ".", ";", ",",
                            "@prefix", "lv2:", "a", "_:b", "^^", "@en", "\n", "1e999", "-0", "%00", "\\u0000",
                            "\xff", "\xc3", "ex:a\\#", "ex:a\\'"};
    lv2::TtlLimits limits;
    limits.maxNesting = 16;
    limits.maxTriples = 2000;
    limits.maxFileBytes = 64 << 10;
    uint32_t accepted = 0;
    for (int round = 0; round < 3000; ++round) {
        std::vector<std::pair<std::string, std::string>> files;
        for (std::size_t f = 0; f < seeds.size(); ++f) {
            std::string text = seeds[f];
            const uint64_t mode = next() % 4;
            if (mode == 0 && round % 10 == 0) {  // pure noise
                text.resize(next() % 512);
                for (char& c : text) c = static_cast<char>(next());
            } else if (mode != 3 || f == 0) {  // a few mutations: flip, delete, insert a token, duplicate a span
                const int edits = 1 + static_cast<int>(next() % 8);
                for (int e = 0; e < edits && !text.empty(); ++e) {
                    const std::size_t at = next() % text.size();
                    switch (next() % 4) {
                        case 0: text[at] = static_cast<char>(next()); break;
                        case 1: text.erase(at, 1 + next() % 16); break;
                        case 2: text.insert(at, tokens[next() % (sizeof tokens / sizeof *tokens)]); break;
                        default: {
                            const std::size_t len = std::min<std::size_t>(1 + next() % 200, text.size() - at);
                            const std::string span = text.substr(at, len);
                            text.insert(next() % text.size(), span);
                        }
                    }
                }
            }
            files.emplace_back(f == 0 ? "manifest.ttl" : f == 1 ? "gain.ttl" : "synth.ttl", std::move(text));
        }
        lv2::Bundle model;
        std::string error;
        if (readMemory(files, model, error, limits)) {
            ++accepted;
            CHECK(model.plugins.size() <= limits.maxPlugins);
            for (const auto& p : model.plugins) {
                CHECK(lv2::safeRelativePath(p.binary));
                CHECK(p.ports.size() <= limits.maxPorts);
                for (std::size_t i = 0; i < p.ports.size(); ++i) CHECK(p.ports[i].index == i);
            }
        } else {
            CHECK(!error.empty());
        }
    }
    CHECK(accepted > 0);  // some mutated bundles stay readable, so the accepting path is fuzzed too
}

TEST(lv2_ids_are_the_uri_bounded_and_printable) {
    std::string why;
    CHECK(lv2::idAllowed(kGainId, why));
    CHECK(!lv2::idAllowed(lv2::pluginId(kLongUri), why));
    CHECK(!why.empty());
    CHECK(!lv2::idAllowed("lv2.urn:a b", why));
    CHECK(!lv2::idAllowed("lv2.urn:a\"b", why));
    CHECK(!lv2::idAllowed(std::string("lv2.urn:a\x01", 10), why));
    CHECK(lv2::idAllowed(lv2::pluginId("urn:" + std::string(248, 'a')), why));   // 256 bytes in all
    CHECK(!lv2::idAllowed(lv2::pluginId("urn:" + std::string(249, 'a')), why));  // 257
}

// ---- An instance.

TEST(lv2_host_plays_a_gain_exactly_and_follows_its_parameters) {
    constexpr uint32_t kFrames = 64;
    auto library = openLibrary(gainBundle());
    auto p = make(library, kGainUri);
    if (!p) return;
    const ModuleDescriptor& d = p->descriptor();
    CHECK_EQ(std::string(d.id), kGainId);
    CHECK_EQ(std::string(d.name), std::string("LV2 test gain"));
    CHECK(d.role == ModuleRole::Effect);
    CHECK_EQ(d.parameterCount, 2u);
    if (d.parameterCount == 2) {
        CHECK_EQ(std::string(d.parameters[0].id), std::string("gain"));
        CHECK(d.parameters[0].minimum == 0.0 && d.parameters[0].maximum == 4.0 && d.parameters[0].defaultValue == 1.0);
        CHECK_EQ(std::string(d.parameters[1].id), std::string("request"));
    }
    CHECK(!p->instantiated());  // made at activate, which knows the rate
    CHECK(p->activate(kRate, kFrames));
    CHECK(p->instantiated());
    CHECK_EQ(p->currentLatency(), 16u);
    CHECK_EQ(p->descriptor().latencyFrames, 16u);
    Stereo in = ramp(kFrames, 0.25f), out(kFrames);
    CHECK(runGain(*p, in, out, kFrames, 0.5, 0));
    CHECK(scaled(in, out, 0.5f));
    CHECK(runGain(*p, in, out, kFrames, 2.0, 0));
    CHECK(scaled(in, out, 2.0f));
    // A larger block than activate's makes the instance again; a smaller one runs as is.
    CHECK(runGain(*p, in, out, kFrames / 2, 3.0, 0));
    for (uint32_t k = 0; k < kFrames / 2; ++k) CHECK(out.l[k] == in.l[k] * 3.0f);
    p->deactivate();
    CHECK(p->activate(kRate, kFrames * 2));
    Stereo in2 = ramp(kFrames * 2, 0.1f), out2(kFrames * 2);
    CHECK(runGain(*p, in2, out2, kFrames * 2, 1.5, 0));
    CHECK(scaled(in2, out2, 1.5f));
    p->deactivate();
}

TEST(lv2_host_worker_round_trips_live_through_the_plugin_thread_and_at_once_offline) {
    constexpr uint32_t kFrames = 64;
    auto library = openLibrary(gainBundle("worker"));
    auto live = make(library, kGainUri);
    if (!live) return;
    CHECK(live->activate(kRate, kFrames));
    Stereo in = ramp(kFrames, 0.25f), out(kFrames);
    CHECK(runGain(*live, in, out, kFrames, 1.0, 50));  // schedules work: the trim is not there yet
    CHECK(scaled(in, out, 1.0f));
    CHECK(runGain(*live, in, out, kFrames, 1.0, 50));
    CHECK(scaled(in, out, 1.0f));  // nothing done until the plug-in thread's idle work runs
    CHECK(live->askedForMore());  // a request waits: the loader's pump runs idle work again soon
    live->pluginIdle();  // work() runs here; its response waits for the next run
    CHECK(runGain(*live, in, out, kFrames, 1.0, 50));
    CHECK(scaled(in, out, 0.5f));
    CHECK_EQ(live->workerRefused(), uint64_t(0));
    CHECK(live->droppedLogs() >= 1u);  // the fixture logs at instantiate; never printed
    live->deactivate();

    auto offline = make(library, kGainUri);
    if (!offline) return;
    offline->runOffline();
    CHECK(offline->activate(kRate, kFrames));
    CHECK(runGain(*offline, in, out, kFrames, 2.0, 25));  // the work done inside run, its response after it
    CHECK(scaled(in, out, 2.0f));
    CHECK(runGain(*offline, in, out, kFrames, 2.0, 25));
    CHECK(scaled(in, out, 0.5f));
    offline->deactivate();
}

TEST(lv2_host_state_round_trips_and_refuses_a_malformed_blob) {
    constexpr uint32_t kFrames = 64;
    auto library = openLibrary(gainBundle("state"));
    auto a = make(library, kGainUri);
    if (!a) return;
    a->runOffline();
    CHECK(a->activate(kRate, kFrames));
    Stereo in = ramp(kFrames, 0.25f), out(kFrames);
    CHECK(runGain(*a, in, out, kFrames, 1.0, 40));
    CHECK(runGain(*a, in, out, kFrames, 1.0, 40));
    CHECK(scaled(in, out, 0.4f));
    std::vector<uint8_t> blob(4096);
    uint32_t written = 0;
    CHECK(a->saveState(blob.data(), static_cast<uint32_t>(blob.size()), written));
    blob.resize(written);
    CHECK(written > 8 && std::memcmp(blob.data(), "CAWLV2S1", 8) == 0);
    a->deactivate();

    // Loaded before the first activate: restored once the instance is made.
    auto b = make(library, kGainUri);
    if (!b) return;
    CHECK(b->loadState(blob.data(), static_cast<uint32_t>(blob.size()), 1));
    CHECK(b->activate(kRate, kFrames));
    CHECK(runGain(*b, in, out, kFrames, 1.0, 0));
    CHECK(scaled(in, out, 0.4f));
    // Loaded into a running instance.
    auto c = make(library, kGainUri);
    if (!c) return;
    CHECK(c->activate(kRate, kFrames));
    CHECK(runGain(*c, in, out, kFrames, 2.0, 0));
    CHECK(scaled(in, out, 2.0f));
    CHECK(c->loadState(blob.data(), static_cast<uint32_t>(blob.size()), 1));
    CHECK(runGain(*c, in, out, kFrames, 2.0, 0));
    CHECK(scaled(in, out, 0.8f));
    // Malformed: another magic, a truncated blob, another version.
    std::vector<uint8_t> wrong = blob;
    wrong[0] = 'X';
    CHECK(!c->loadState(wrong.data(), static_cast<uint32_t>(wrong.size()), 1));
    CHECK(!c->loadState(blob.data(), static_cast<uint32_t>(blob.size() - 3), 1));
    CHECK(!c->loadState(blob.data(), static_cast<uint32_t>(blob.size()), 2));
    CHECK(runGain(*c, in, out, kFrames, 2.0, 0));
    CHECK(scaled(in, out, 0.8f));  // a refused state leaves the instance as it was
    b->deactivate();
    c->deactivate();
}

TEST(lv2_host_plays_midi_notes_into_an_atom_sequence_frame_exactly) {
    constexpr uint32_t kFrames = 64;
    auto library = openLibrary(bothBundle("synth"));
    auto p = make(library, kSynthUri);
    if (!p) return;
    CHECK(p->descriptor().role == ModuleRole::Instrument);
    CHECK(p->usesProcessPorts());
    CHECK(p->activate(kRate, kFrames));
    Stereo out(kFrames);
    const Event on[1] = {note(10, true, 60, 1.0, 1)};
    CHECK(runSynth(*p, out, kFrames, on, 1));
    for (uint32_t k = 0; k < kFrames; ++k) {
        CHECK_EQ(out.l[k], k < 10 ? 0.0f : 1.0f);
        CHECK_EQ(out.r[k], out.l[k]);
    }
    const Event off[1] = {note(20, false, 60, 0.0, 1)};
    CHECK(runSynth(*p, out, kFrames, off, 1));
    for (uint32_t k = 0; k < kFrames; ++k) CHECK_EQ(out.l[k], k < 20 ? 1.0f : 0.0f);
    // A reset sends All Notes Off before the next block.
    CHECK(runSynth(*p, out, kFrames, on, 1));
    p->reset();
    CHECK(runSynth(*p, out, kFrames, nullptr, 0));
    CHECK_EQ(out.l[0], 0.0f);
    p->deactivate();
}

TEST(lv2_host_refuses_a_required_feature_it_lacks_naming_it) {
    const std::string unknown = "urn:caw:test:unknown-feature";
    const fs::path bundle = makeBundle("needs", {{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kNeedsUri, "needs.ttl")},
                                                 {"needs.ttl", gainTtl(kNeedsUri, unknown)}});
    auto library = openLibrary(bundle);
    if (!library) return;
    const lv2::Plugin* model = library->plugin(kNeedsUri);
    CHECK(model != nullptr);
    if (model) CHECK(hosting::lv2Unsupported(*model).find(unknown) != std::string::npos);
    std::string error;
    CHECK(hosting::Lv2Processor::create(library, kNeedsUri, error) == nullptr);
    CHECK(error.find(unknown) != std::string::npos);
    // Through the loader: nothing registered, the reason named.
    Engine e(48000);
    PluginLoader loader(e);
    const PluginLoadResult r = loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted);
    CHECK(!r.ok);
    const std::string all = r.message + [&] {
        std::string s;
        for (const std::string& why : r.skipped) s += why;
        return s;
    }();
    CHECK(all.find(unknown) != std::string::npos);
    CHECK(e.nativeComponentsJson().find("lv2.") == std::string::npos);
}

#if CAW_HOSTING_COUNT_ALLOCATIONS  // not under ThreadSanitizer (CMakeLists.txt)
TEST(lv2_host_process_never_allocates) {
    constexpr uint32_t kFrames = 256;
    auto library = openLibrary(bothBundle("alloc"));
    auto gain = make(library, kGainUri), synth = make(library, kSynthUri);
    if (!gain || !synth) return;
    CHECK(gain->activate(kRate, kFrames) && synth->activate(kRate, kFrames));
    Stereo in = ramp(kFrames, 0.25f), out(kFrames), notesOut(kFrames);
    const Event events[3] = {note(0, true, 60, 0.9, 1), note(5, true, 62, 0.5, 2), note(200, false, 60, 0.0, 1)};
    Transport transport;
    transport.playing = true;
    // Warm: a first block of each (nothing lazily made on the audio thread afterwards).
    CHECK(runGain(*gain, in, out, kFrames, 1.0, 0));
    CHECK(runSynth(*synth, notesOut, kFrames, events, 3));
    {
        cawtest::AllocationScope scope;
        for (int k = 0; k < 4; ++k) {
            CHECK(runGain(*gain, in, out, kFrames, 0.5 + k, 10.0 * k));  // a worker request each block
            CHECK(runSynth(*synth, notesOut, kFrames, events, 3));
        }
        synth->reset();
        CHECK(runSynth(*synth, notesOut, kFrames, nullptr, 0));
        CHECK_EQ(scope.count(), 0u);
    }
    gain->pluginIdle();  // the requests' work, off the audio thread
    {
        cawtest::AllocationScope scope;
        CHECK(runGain(*gain, in, out, kFrames, 1.0, 30));  // their responses delivered
        CHECK_EQ(scope.count(), 0u);
    }
    CHECK(scaled(in, out, 0.3f));
    gain->deactivate();
    synth->deactivate();
}
#endif

// ---- The loader.

TEST(lv2_loader_loads_a_bundle_trusted_and_plays_it_in_a_project) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    CHECK(PluginLoader::lv2Available());
    const fs::path bundle = bothBundle("loader");
    const PluginLoadResult r = loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted);
    if (!r.ok) std::fprintf(stderr, "load: %s\n", r.message.c_str());
    CHECK(r.ok);
    CHECK_EQ(r.sha256.size(), size_t(64));
    CHECK(!r.scanVerdict.empty() && r.scanVerdict != "blocked");
    CHECK_EQ(r.plugins.size(), size_t(2));
    if (r.plugins.size() == 2) {
        CHECK_EQ(r.plugins[0].id, kGainId);
        CHECK_EQ(r.plugins[0].name, std::string("LV2 test gain"));
        CHECK_EQ(r.plugins[0].vendor, std::string("C.A.W tests"));
        CHECK_EQ(r.plugins[0].role, std::string("effect"));
        CHECK_EQ(r.plugins[0].format, std::string("lv2"));
        CHECK_EQ(r.plugins[0].latency, 16u);
        CHECK_EQ(r.plugins[1].id, kSynthId);
        CHECK_EQ(r.plugins[1].role, std::string("instrument"));
    }
    const std::string json = pluginLoadJson(r);
    CHECK(json.find("\"vendor\":\"C.A.W tests\"") != std::string::npos);
    CHECK(json.find("\"format\":\"lv2\"") != std::string::npos);
    CHECK(ok(e.setProject(dcProject({{kGainId, {{"gain", 2.0}}}}))));
    e.play();
    float l = 0, r2 = 0;
    runLast(e, 4096, l, r2);
    CHECK_NEAR(l, 1.0 * kCentre, 1e-5);
    CHECK_NEAR(r2, 1.0 * kCentre, 1e-5);
    CHECK_EQ(e.layerLatency("t"), int64_t(16));  // the latency port's value, read at activate
    // The worker through the plug-in thread's pump: request 50 halves it.
    CHECK(e.setComponentParam("t", 0, "request", 50.0));
    runLast(e, 512, l, r2);
    for (int i = 0; i < 4; ++i) {
        loader.idle();
        runLast(e, 512, l, r2);
    }
    CHECK_NEAR(l, 0.5 * kCentre, 1e-5);
    CHECK(loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted).error ==
          PluginLoadError::AlreadyLoaded);
    e.stop();
    CHECK(ok(e.setProject(dcProject({}))));
}

TEST(lv2_loader_identity_covers_the_turtle_and_refuses_an_edited_bundle) {
    Engine e(48000);
    PluginLoader loader(e);
    const fs::path bundle = gainBundle("identity");
    // The scan the user's choice is made on (caw_engine_scan_plugin's JSON): its "sha256" is the bundle's identity.
    const scan::PluginScan scanned = scan::scanPlugin(bundle.string(), scan::Kind::Lv2);
    CHECK(scanned.ok());
    const std::string scan = scan::pluginScanJson(scanned);
    CHECK(scan.find("\"kind\":\"lv2\"") != std::string::npos);
    CHECK(scan.find("\"turtle\"") != std::string::npos);
    const std::string identity = scanned.identity;
    CHECK_EQ(identity.size(), size_t(64));
    CHECK(identity != scanned.scan.sha256);  // not the binary's alone
    CHECK(scan.find("\"sha256\":\"" + identity + "\"") != std::string::npos);
    // The Turtle changes (a gain range), the binary does not: the identity the user's choice was made for is gone.
    std::string edited = gainTtl();
    edited.replace(edited.find("lv2:maximum 4.0"), 15, "lv2:maximum 8.0");
    writeFile(bundle / "gain.ttl", edited);
    const PluginLoadResult r = loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted, identity);
    CHECK(!r.ok);
    CHECK(r.message.find("SHA-256 differs") != std::string::npos);
    CHECK(e.nativeComponentsJson().find(kGainId) == std::string::npos);
    const PluginLoadResult again = loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted, r.sha256);
    CHECK(again.ok);
    CHECK(again.sha256 != identity);
}

// Review S2 (identity v2): a library beside the LV2 binary (one it could load) is in the identity, with the Turtle.
TEST(lv2_loader_identity_covers_a_library_beside_the_binary) {
    Engine e(48000);
    PluginLoader loader(e);
    const fs::path bundle = gainBundle("identity-library");
    fs::copy_file(CAW_LV2_FIXTURE, bundle / "libhelper.so");  // an ELF library: a sibling, scanned with the binary
    const scan::PluginScan before = scan::scanPlugin(bundle.string(), scan::Kind::Lv2);
    CHECK(before.ok());
    CHECK_EQ(before.siblings.size(), size_t(1));
    CHECK(before.identity == scan::pluginIdentity(before));
    {
        std::ofstream more(bundle / "libhelper.so", std::ios::binary | std::ios::app);
        more << "swapped";
    }
    const scan::PluginScan after = scan::scanPlugin(bundle.string(), scan::Kind::Lv2);
    CHECK(after.ok() && after.scan.sha256 == before.scan.sha256);  // the binary and Turtle are unchanged
    CHECK(after.identity != before.identity);
    const PluginLoadResult r = loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted, before.identity);
    CHECK(!r.ok);
    CHECK(r.message.find("SHA-256 differs") != std::string::npos);
    CHECK(loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted, after.identity).ok);
}

TEST(lv2_loader_refuses_an_id_too_long_and_a_bundle_that_is_not_one) {
    Engine e(48000);
    PluginLoader loader(e);
    const fs::path bundle = makeBundle("long", {{"manifest.ttl", std::string(kPrefixes) + manifestEntry(kLongUri, "long.ttl")},
                                                {"long.ttl", gainTtl(kLongUri)}});
    const PluginLoadResult r = loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted);
    CHECK(!r.ok);
    CHECK(r.message.find("can't take") != std::string::npos);
    CHECK(e.nativeComponentsJson().find("lv2.") == std::string::npos);
    // Not a .lv2 folder, no manifest, an escaping binary: refused before anything is opened.
    const fs::path plain = fs::temp_directory_path() / "caw-lv2-host-test" / "plain";
    fs::create_directories(plain);
    CHECK(!loader.load(plain.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted).ok);
    const fs::path empty = makeBundle("empty", {});
    CHECK(!loader.load(empty.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted).ok);
    const fs::path escape = makeBundle("escape-load", {{"manifest.ttl", std::string(kPrefixes) +
                                                                            manifestEntry(kGainUri, "gain.ttl", "../x.so")},
                                                       {"gain.ttl", gainTtl()}});
    const PluginLoadResult esc = loader.load(escape.string(), PluginFormat::Lv2, NativeModuleTrust::Trusted);
    CHECK(!esc.ok);
    CHECK_EQ(loader.liveInstances(), size_t(0));
}

// An export lends a Trusted LV2 plug-in as it lends CLAP and VST3 ones; the render's instance does its worker's
// work at once, so the render does not depend on the live pump.
TEST(lv2_loader_lends_a_plugin_to_an_export_whose_worker_runs_at_once) {
    Engine live(48000);
    PluginLoader loader(live);
    CHECK(loader.load(gainBundle("lend").string(), PluginFormat::Lv2, NativeModuleTrust::Trusted).ok);
    LentComponents lent = live.lendLoadedComponents({kGainId});
    CHECK(lent && lent->size() == 1);
    Engine offline(48000);
    offline.setMasterBypass(true);
    offline.borrowComponents(lent);
    CHECK(ok(offline.setProjectOffline(dcProject({{kGainId, {{"gain", 2.0}, {"request", 50.0}}}}))));
    CHECK_EQ(loader.idle(), 0u);  // the live pump leaves a render's instances alone
    offline.play();
    std::vector<float> l(512), r(512);
    for (int i = 0; i < 8; ++i) offline.process(l.data(), r.data(), 512);
    CHECK_NEAR(l.back(), 0.5 * kCentre, 1e-5);  // 0.5 * gain 2 * trim 0.5
    CHECK_NEAR(r.back(), 0.5 * kCentre, 1e-5);
}

#if CAW_ISOLATED_HOST
// Isolated: an effect runs in caw_plugin_host and nulls against Trusted; a bundle with an instrument is refused whole
// (the isolated host takes no notes), naming the problem.
TEST(lv2_loader_isolated_plays_an_effect_and_refuses_an_instrument) {
    Engine e(48000);
    e.setMasterBypass(true);
    PluginLoader loader(e);
    const PluginLoadResult synth = loader.load(bothBundle("isolated-synth").string(), PluginFormat::Lv2,
                                               NativeModuleTrust::Isolated);
    CHECK(!synth.ok);
    CHECK(synth.message.find("can't run Isolated") != std::string::npos);
    CHECK(synth.plugins.empty());
    CHECK(e.nativeComponentsJson().find("lv2.") == std::string::npos);

    const fs::path bundle = gainBundle("isolated");
    const PluginLoadResult r = loader.load(bundle.string(), PluginFormat::Lv2, NativeModuleTrust::Isolated);
    if (!r.ok) std::fprintf(stderr, "isolated load: %s\n", r.message.c_str());
    CHECK(r.ok);
    CHECK_EQ(r.plugins.size(), size_t(1));
    if (r.plugins.size() == 1) {
        CHECK_EQ(r.plugins[0].id, kGainId);
        CHECK_EQ(r.plugins[0].vendor, std::string("C.A.W tests"));
        CHECK_EQ(r.plugins[0].format, std::string("lv2"));
        CHECK_EQ(r.plugins[0].latency, 16u);
    }
    CHECK_EQ(loader.liveInstances(), size_t(0));  // nothing of it opened in this process
    CHECK(ok(e.setProject(dcProject({{kGainId, {{"gain", 2.0}}}}))));
    e.play();
    float l = 0, r2 = 0;
    std::vector<float> bl(64), br(64);
    for (int i = 0; i < 200; ++i) {
        e.process(bl.data(), br.data(), 64);
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    l = bl.back();
    r2 = br.back();
    CHECK_NEAR(l, 1.0 * kCentre, 1e-5);
    CHECK_NEAR(r2, 1.0 * kCentre, 1e-5);
    e.stop();
    CHECK(ok(e.setProject(dcProject({}))));
}
#endif

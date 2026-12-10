// An LV2 bundle's Turtle (lv2_ttl.h): manifest.ttl and its plug-ins' seeAlso files parsed by serd, with limits.
#include "lv2_ttl.h"

#include <serd/serd.h>

#include <algorithm>
#include <charconv>
#include <cctype>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <map>
#include <set>
#include <string_view>
#include <unordered_map>

namespace caw::lv2 {

namespace {

// Relative URIs resolve against this base, so a file of the bundle is a URI under it and anything else is not.
constexpr std::string_view kBase = "file:///.caw-lv2-bundle/";

constexpr std::string_view kRdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
constexpr std::string_view kRdfs = "http://www.w3.org/2000/01/rdf-schema#";
constexpr std::string_view kLv2 = "http://lv2plug.in/ns/lv2core#";
constexpr std::string_view kAtom = "http://lv2plug.in/ns/ext/atom#";
constexpr std::string_view kDoap = "http://usefulinc.com/ns/doap#";
constexpr std::string_view kFoaf = "http://xmlns.com/foaf/0.1/";

std::string uri(std::string_view ns, std::string_view name) { return std::string(ns) + std::string(name); }

// The nodes of every file read, interned: a URI (absolute once resolved), a blank node (its file's prefix) or a
// literal (its language kept apart for names).
struct Node {
    char type = 'U';  // 'U', 'B', 'L'
    std::string text;
    std::string lang;
};

struct Store {
    std::vector<Node> nodes;
    std::map<std::string, uint32_t> ids;  // type + lang + '\x01' + text
    std::unordered_map<uint64_t, std::vector<uint32_t>> objects;  // (subject, predicate) -> objects, in order read
    uint32_t triples = 0;

    uint32_t intern(char type, std::string_view text, std::string_view lang = {}) {
        std::string key;
        key.reserve(text.size() + lang.size() + 2);
        key += type;
        key += lang;
        key += '\x01';
        key += text;
        auto [it, added] = ids.emplace(std::move(key), static_cast<uint32_t>(nodes.size()));
        if (added) nodes.push_back({type, std::string(text), std::string(lang)});
        return it->second;
    }
    const uint32_t* find(char type, std::string_view text) const {
        std::string key;
        key += type;
        key += '\x01';
        key += text;
        auto it = ids.find(key);
        return it == ids.end() ? nullptr : &it->second;
    }
    static uint64_t pair(uint32_t s, uint32_t p) { return (static_cast<uint64_t>(s) << 32) | p; }
    void add(uint32_t s, uint32_t p, uint32_t o) {
        auto& list = objects[pair(s, p)];
        if (std::find(list.begin(), list.end(), o) == list.end()) list.push_back(o);
    }
    // The objects of (subject, predicate URI).
    std::vector<uint32_t> get(uint32_t s, const std::string& predicate) const {
        const uint32_t* p = find('U', predicate);
        if (!p) return {};
        auto it = objects.find(pair(s, *p));
        return it == objects.end() ? std::vector<uint32_t>{} : it->second;
    }
    bool has(uint32_t s, const std::string& predicate, const std::string& objectUri) const {
        const uint32_t* o = find('U', objectUri);
        if (!o) return false;
        const auto list = get(s, predicate);
        return std::find(list.begin(), list.end(), *o) != list.end();
    }
};

struct FileContext {
    Store* store = nullptr;
    SerdEnv* env = nullptr;
    const TtlLimits* limits = nullptr;
    std::string file;
    std::string error;
};

std::string percentEncode(const std::string& path) {
    static const char* hex = "0123456789ABCDEF";
    std::string out;
    for (unsigned char c : path) {
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' ||
            c == '_' || c == '~' || c == '/')
            out += static_cast<char>(c);
        else {
            out += '%';
            out += hex[c >> 4];
            out += hex[c & 15];
        }
    }
    return out;
}

int hexValue(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

// A bundle file's URI back to its relative path; false for anything that is not one (another place, a query or
// fragment, a bad escape, an unsafe path).
bool bundlePath(const std::string& u, std::string& relative) {
    if (u.size() <= kBase.size() || u.compare(0, kBase.size(), kBase) != 0) return false;
    const std::string rest = u.substr(kBase.size());
    if (rest.find_first_of("?#") != std::string::npos) return false;
    relative.clear();
    for (std::size_t i = 0; i < rest.size(); ++i) {
        if (rest[i] != '%') {
            relative += rest[i];
            continue;
        }
        if (i + 2 >= rest.size()) return false;
        const int a = hexValue(rest[i + 1]), b = hexValue(rest[i + 2]);
        if (a < 0 || b < 0) return false;
        relative += static_cast<char>(a * 16 + b);
        i += 2;
    }
    return safeRelativePath(relative);
}

SerdStatus onError(void* handle, const SerdError* e) {
    auto* c = static_cast<FileContext*>(handle);
    if (!c->error.empty()) return SERD_SUCCESS;
    char text[256] = {};
    va_list args;
    va_copy(args, *e->args);
    std::vsnprintf(text, sizeof text, e->fmt, args);
    va_end(args);
    std::string message(text);
    while (!message.empty() && (message.back() == '\n' || message.back() == ' ')) message.pop_back();
    c->error = c->file + " is not valid Turtle (line " + std::to_string(e->line) + ", column " + std::to_string(e->col) +
               "): " + message;
    return SERD_SUCCESS;
}

SerdStatus onBase(void* handle, const SerdNode* u) {
    auto* c = static_cast<FileContext*>(handle);
    return serd_env_set_base_uri(c->env, u);
}

SerdStatus onPrefix(void* handle, const SerdNode* name, const SerdNode* u) {
    auto* c = static_cast<FileContext*>(handle);
    return serd_env_set_prefix(c->env, name, u);
}

// A node as text in the store's terms, or false with the context's error set.
bool nodeText(FileContext& c, const SerdNode* n, char& type, std::string& text) {
    if (!n || !n->buf) {
        c.error = c.file + " holds an empty node";
        return false;
    }
    if (n->n_bytes > c.limits->maxStringBytes) {
        c.error = c.file + " holds a string longer than " + std::to_string(c.limits->maxStringBytes) + " bytes";
        return false;
    }
    switch (n->type) {
        case SERD_URI: {
            SerdURI base = SERD_URI_NULL;
            serd_env_get_base_uri(c.env, &base);
            SerdNode resolved = serd_node_new_uri_from_node(n, &base, nullptr);
            if (!resolved.buf) {
                c.error = c.file + " holds a URI that can't be resolved";
                return false;
            }
            text.assign(reinterpret_cast<const char*>(resolved.buf), resolved.n_bytes);
            serd_node_free(&resolved);
            type = 'U';
            break;
        }
        case SERD_CURIE: {
            SerdChunk prefix{}, suffix{};
            if (serd_env_expand(c.env, n, &prefix, &suffix) != SERD_SUCCESS) {
                c.error = c.file + " uses an undefined prefix (" +
                          std::string(reinterpret_cast<const char*>(n->buf), n->n_bytes) + ")";
                return false;
            }
            text.assign(reinterpret_cast<const char*>(prefix.buf), prefix.len);
            text.append(reinterpret_cast<const char*>(suffix.buf), suffix.len);
            type = 'U';
            break;
        }
        case SERD_BLANK:
            text.assign(reinterpret_cast<const char*>(n->buf), n->n_bytes);
            type = 'B';
            break;
        case SERD_LITERAL:
            text.assign(reinterpret_cast<const char*>(n->buf), n->n_bytes);
            type = 'L';
            break;
        default: c.error = c.file + " holds a node of an unknown kind"; return false;
    }
    if (text.size() > c.limits->maxStringBytes) {
        c.error = c.file + " holds a URI longer than " + std::to_string(c.limits->maxStringBytes) + " bytes";
        return false;
    }
    return true;
}

SerdStatus onStatement(void* handle, SerdStatementFlags, const SerdNode*, const SerdNode* subject,
                       const SerdNode* predicate, const SerdNode* object, const SerdNode*, const SerdNode* lang) {
    auto* c = static_cast<FileContext*>(handle);
    if (!c->error.empty()) return SERD_ERR_INTERNAL;
    if (++c->store->triples > c->limits->maxTriples) {
        c->error = "the bundle's Turtle holds more than " + std::to_string(c->limits->maxTriples) + " statements";
        return SERD_ERR_INTERNAL;
    }
    char st = 0, pt = 0, ot = 0;
    std::string s, p, o, l;
    if (!nodeText(*c, subject, st, s) || !nodeText(*c, predicate, pt, p) || !nodeText(*c, object, ot, o))
        return SERD_ERR_INTERNAL;
    if (lang && lang->buf) l.assign(reinterpret_cast<const char*>(lang->buf), std::min<size_t>(lang->n_bytes, 64));
    if (pt != 'U' || st == 'L') return SERD_SUCCESS;  // not a statement a host reads
    Store& store = *c->store;
    store.add(store.intern(st, s), store.intern('U', p), store.intern(ot, o, ot == 'L' ? std::string_view(l) : ""));
    return SERD_SUCCESS;
}

// Nesting of [ ] and ( ) outside IRIs, strings and comments, before serd (whose reader recurses on it). It
// must split the text exactly as serd does, so anything that could make the two disagree is refused: a `\`
// outside a string or IRI (a Turtle local-name escape such as `ex:a\#` or `ex:a\'`, which would otherwise
// hide the rest of the line as a comment or open a fake string; LV2 data has no use for them). A comment ends
// at a line feed or a carriage return, as serd 0.32.10's read_comment ends it. Strings are read as serd reads
// them (a long string ends at the first run of three quotes after an escape is skipped); where the two could
// still differ (a line end in a short string, a character not allowed in an IRI), serd stops with an error
// (strict mode) before reading further. Returns empty, or why the text is refused.
std::string nestingProblem(const std::string& text, uint32_t limit) {
    uint32_t depth = 0;
    for (std::size_t i = 0; i < text.size(); ++i) {
        const char ch = text[i];
        if (ch == '\\') {
            return "uses a \\ escape outside a string or IRI";
        } else if (ch == '#') {
            while (i < text.size() && text[i] != '\n' && text[i] != '\r') ++i;  // serd's read_comment: either ends it
        } else if (ch == '<') {
            while (i < text.size() && text[i] != '>') ++i;
        } else if (ch == '"' || ch == '\'') {
            const bool longString = i + 2 < text.size() && text[i + 1] == ch && text[i + 2] == ch;
            i += longString ? 3 : 1;
            for (; i < text.size(); ++i) {
                if (text[i] == '\\') {
                    ++i;
                    continue;
                }
                if (text[i] != ch) continue;
                if (!longString) break;
                if (i + 2 < text.size() && text[i + 1] == ch && text[i + 2] == ch) {
                    i += 2;
                    break;
                }
            }
        } else if (ch == '[' || ch == '(') {
            if (++depth > limit) return "nests brackets deeper than " + std::to_string(limit);
        } else if ((ch == ']' || ch == ')') && depth > 0) {
            --depth;
        }
    }
    return {};
}

bool parseFile(const std::string& relative, const std::vector<uint8_t>& bytes, uint32_t fileIndex, Store& store,
               const TtlLimits& limits, std::string& error) {
    std::string text(bytes.begin(), bytes.end());
    if (text.find('\0') != std::string::npos) {
        error = relative + " holds a NUL byte";
        return false;
    }
    if (const std::string problem = nestingProblem(text, limits.maxNesting); !problem.empty()) {
        error = relative + " " + problem;
        return false;
    }
    const std::string base = std::string(kBase) + percentEncode(relative);
    SerdNode baseNode = serd_node_from_string(SERD_URI, reinterpret_cast<const uint8_t*>(base.c_str()));
    FileContext c;
    c.store = &store;
    c.limits = &limits;
    c.file = relative;
    c.env = serd_env_new(&baseNode);
    if (!c.env) {
        error = "out of memory while reading " + relative;
        return false;
    }
    SerdReader* reader = serd_reader_new(SERD_TURTLE, &c, nullptr, &onBase, &onPrefix, &onStatement, nullptr);
    if (!reader) {
        serd_env_free(c.env);
        error = "out of memory while reading " + relative;
        return false;
    }
    serd_reader_set_strict(reader, true);
    serd_reader_set_error_sink(reader, &onError, &c);
    const std::string blankPrefix = "f" + std::to_string(fileIndex) + "_";
    serd_reader_add_blank_prefix(reader, reinterpret_cast<const uint8_t*>(blankPrefix.c_str()));
    const SerdStatus status = serd_reader_read_string(reader, reinterpret_cast<const uint8_t*>(text.c_str()));
    serd_reader_free(reader);
    serd_env_free(c.env);
    if (!c.error.empty()) {
        error = c.error;
        return false;
    }
    if (status > SERD_FAILURE) {
        error = relative + " is not valid Turtle";
        return false;
    }
    return true;
}

bool literalNumber(const Node& n, double& out) {
    if (n.type != 'L' || n.text.empty()) return false;
    const char* first = n.text.data();
    const char* last = first + n.text.size();
    if (*first == '+') ++first;
    const auto r = std::from_chars(first, last, out);
    return r.ec == std::errc() && r.ptr == last && std::isfinite(out);
}

// A literal's text, preferring one without a language, then English, then the first.
std::string bestLiteral(const Store& s, const std::vector<uint32_t>& objects) {
    const Node* best = nullptr;
    int bestRank = 99;
    for (uint32_t o : objects) {
        const Node& n = s.nodes[o];
        if (n.type != 'L') continue;
        const int rank = n.lang.empty() ? 0 : (n.lang == "en" || n.lang.rfind("en-", 0) == 0) ? 1 : 2;
        if (rank < bestRank) {
            best = &n;
            bestRank = rank;
        }
    }
    return best ? best->text : std::string();
}

std::vector<std::string> uriList(const Store& s, uint32_t subject, const std::string& predicate) {
    std::vector<std::string> out;
    for (uint32_t o : s.get(subject, predicate))
        if (s.nodes[o].type == 'U') out.push_back(s.nodes[o].text);
    std::sort(out.begin(), out.end());
    out.erase(std::unique(out.begin(), out.end()), out.end());
    return out;
}

// doap:maintainer's foaf:name, else the lv2:project's, else doap:developer's (the plug-in's, then the project's):
// lilv's author (lilv_plugin_get_author_name) with doap:developer after it.
std::string vendorOf(const Store& s, uint32_t plugin) {
    std::vector<uint32_t> subjects{plugin};
    for (uint32_t p : s.get(plugin, uri(kLv2, "project")))
        if (s.nodes[p].type != 'L') subjects.push_back(p);
    for (const char* role : {"maintainer", "developer"})
        for (uint32_t subject : subjects)
            for (uint32_t person : s.get(subject, uri(kDoap, role))) {
                if (s.nodes[person].type == 'L') continue;
                std::string name = bestLiteral(s, s.get(person, uri(kFoaf, "name")));
                if (!name.empty()) return name;
            }
    return {};
}

bool validSymbol(const std::string& symbol) {
    if (symbol.empty() || symbol.size() > 256) return false;
    for (std::size_t i = 0; i < symbol.size(); ++i) {
        const char c = symbol[i];
        const bool letter = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';
        if (!letter && !(i > 0 && c >= '0' && c <= '9')) return false;
    }
    return true;
}

// The plug-in `subject` from the store; false with `why` (it is skipped, the bundle still loads).
bool buildPlugin(const Store& s, uint32_t subject, const TtlLimits& limits, Plugin& p, std::string& why) {
    p.name = bestLiteral(s, s.get(subject, uri(kDoap, "name")));
    if (p.name.empty()) p.name = p.uri;
    p.vendor = vendorOf(s, subject);
    p.instrument = s.has(subject, uri(kRdf, "type"), uri(kLv2, "InstrumentPlugin"));
    p.analyzer = s.has(subject, uri(kRdf, "type"), uri(kLv2, "AnalyserPlugin"));
    p.requiredFeatures = uriList(s, subject, uri(kLv2, "requiredFeature"));
    p.optionalFeatures = uriList(s, subject, uri(kLv2, "optionalFeature"));
    p.extensionData = uriList(s, subject, uri(kLv2, "extensionData"));
    if (p.requiredFeatures.size() + p.optionalFeatures.size() + p.extensionData.size() > limits.maxFeatures) {
        why = "it lists more than " + std::to_string(limits.maxFeatures) + " features";
        return false;
    }
    p.inPlaceBroken = std::binary_search(p.requiredFeatures.begin(), p.requiredFeatures.end(), uri(kLv2, "inPlaceBroken"));

    const std::vector<uint32_t> portNodes = s.get(subject, uri(kLv2, "port"));
    if (portNodes.size() > limits.maxPorts) {
        why = "it has more than " + std::to_string(limits.maxPorts) + " ports";
        return false;
    }
    std::vector<Port> ports(portNodes.size());
    std::vector<bool> seen(portNodes.size(), false);
    std::set<std::string> symbols;
    const std::string type = uri(kRdf, "type");
    const std::string props = uri(kLv2, "portProperty");
    for (uint32_t node : portNodes) {
        if (s.nodes[node].type == 'L') {
            why = "a port is a literal";
            return false;
        }
        double index = -1;
        const auto indices = s.get(node, uri(kLv2, "index"));
        if (indices.size() != 1 || !literalNumber(s.nodes[indices[0]], index) || index < 0 ||
            index >= static_cast<double>(ports.size()) || index != std::floor(index)) {
            why = "a port has no valid lv2:index (0 to " + std::to_string(ports.size() - 1) + ")";
            return false;
        }
        const auto i = static_cast<std::size_t>(index);
        if (seen[i]) {
            why = "two ports have the index " + std::to_string(i);
            return false;
        }
        seen[i] = true;
        Port& port = ports[i];
        port.index = static_cast<uint32_t>(i);
        const auto sym = s.get(node, uri(kLv2, "symbol"));
        if (sym.size() != 1 || s.nodes[sym[0]].type != 'L' || !validSymbol(s.nodes[sym[0]].text)) {
            why = "port " + std::to_string(i) + " has no valid lv2:symbol";
            return false;
        }
        port.symbol = s.nodes[sym[0]].text;
        if (!symbols.insert(port.symbol).second) {
            why = "two ports have the symbol " + port.symbol;
            return false;
        }
        port.name = bestLiteral(s, s.get(node, uri(kLv2, "name")));
        if (port.name.empty()) port.name = port.symbol;
        const bool in = s.has(node, type, uri(kLv2, "InputPort")), out = s.has(node, type, uri(kLv2, "OutputPort"));
        if (in == out) {
            why = "port " + port.symbol + " is not exactly one of lv2:InputPort and lv2:OutputPort";
            return false;
        }
        port.input = in;
        if (s.has(node, type, uri(kLv2, "AudioPort"))) port.kind = PortKind::Audio;
        else if (s.has(node, type, uri(kLv2, "ControlPort"))) port.kind = PortKind::Control;
        else if (s.has(node, type, uri(kAtom, "AtomPort"))) port.kind = PortKind::Atom;
        else if (s.has(node, type, uri(kLv2, "CVPort"))) port.kind = PortKind::Cv;
        port.sequence = s.has(node, uri(kAtom, "bufferType"), uri(kAtom, "Sequence"));
        port.supportsMidi = s.has(node, uri(kAtom, "supports"), "http://lv2plug.in/ns/ext/midi#MidiEvent");
        port.supportsPosition = s.has(node, uri(kAtom, "supports"), "http://lv2plug.in/ns/ext/time#Position");
        double v = 0;
        auto number = [&](const char* name, bool& has, float& out) {
            for (uint32_t o : s.get(node, uri(kLv2, name)))
                if (literalNumber(s.nodes[o], v)) {
                    has = true;
                    out = static_cast<float>(std::clamp(v, -3.0e38, 3.0e38));
                    return;
                }
        };
        number("minimum", port.hasMinimum, port.minimum);
        number("maximum", port.hasMaximum, port.maximum);
        number("default", port.hasDefault, port.defaultValue);
        port.integer = s.has(node, props, uri(kLv2, "integer"));
        port.toggled = s.has(node, props, uri(kLv2, "toggled"));
        port.enumeration = s.has(node, props, uri(kLv2, "enumeration"));
        port.sampleRate = s.has(node, props, uri(kLv2, "sampleRate"));
        port.connectionOptional = s.has(node, props, uri(kLv2, "connectionOptional"));
        port.reportsLatency = s.has(node, props, uri(kLv2, "reportsLatency")) ||
                              s.has(node, uri(kLv2, "designation"), uri(kLv2, "latency"));
        for (uint32_t o : s.get(node, "http://lv2plug.in/ns/ext/resize-port#minimumSize"))
            if (literalNumber(s.nodes[o], v) && v > 0) port.minimumSize = static_cast<uint32_t>(std::min(v, 16777216.0));
        const auto points = s.get(node, uri(kLv2, "scalePoint"));
        if (points.size() > limits.maxScalePoints) {
            why = "port " + port.symbol + " has more than " + std::to_string(limits.maxScalePoints) + " scale points";
            return false;
        }
        for (uint32_t pt : points) {
            ScalePoint sp;
            sp.label = bestLiteral(s, s.get(pt, uri(kRdfs, "label")));
            bool got = false;
            for (uint32_t o : s.get(pt, uri(kRdf, "value")))
                if (literalNumber(s.nodes[o], v)) {
                    sp.value = static_cast<float>(std::clamp(v, -3.0e38, 3.0e38));
                    got = true;
                    break;
                }
            if (got) port.scalePoints.push_back(std::move(sp));
        }
        std::sort(port.scalePoints.begin(), port.scalePoints.end(),
                  [](const ScalePoint& a, const ScalePoint& b) { return a.value < b.value; });
    }
    p.ports = std::move(ports);
    return true;
}

}  // namespace

namespace {

// A Windows device name (CON, PRN, AUX, NUL, COM1-9, LPT1-9), in any case, with or without an extension: Windows
// opens the device for "nul.ttl", so a bundle naming one is refused on every platform.
bool deviceName(std::string_view part) noexcept {
    std::string_view stem = part.substr(0, part.find('.'));
    while (!stem.empty() && stem.back() == ' ') stem.remove_suffix(1);
    auto is = [&](const char* name) {
        const std::size_t n = std::strlen(name);
        if (stem.size() != n) return false;
        for (std::size_t i = 0; i < n; ++i)
            if (std::tolower(static_cast<unsigned char>(stem[i])) != name[i]) return false;
        return true;
    };
    if (is("con") || is("prn") || is("aux") || is("nul")) return true;
    if (stem.size() == 4 && stem[3] >= '1' && stem[3] <= '9') {
        const std::string_view head = stem.substr(0, 3);
        auto headIs = [&](const char* name) {
            for (std::size_t i = 0; i < 3; ++i)
                if (std::tolower(static_cast<unsigned char>(head[i])) != name[i]) return false;
            return true;
        };
        return headIs("com") || headIs("lpt");
    }
    return false;
}

}  // namespace

bool safeRelativePath(const std::string& relative) noexcept {
    if (relative.empty() || relative.size() > 1024) return false;
    std::size_t start = 0;
    for (;;) {
        const std::size_t end = relative.find('/', start);
        const std::string_view part(relative.data() + start,
                                    (end == std::string::npos ? relative.size() : end) - start);
        if (part.empty() || part == "." || part == "..") return false;
        // Windows drops a trailing dot or space, so "a.ttl." would open "a.ttl": refused everywhere.
        if (part.back() == '.' || part.back() == ' ' || deviceName(part)) return false;
        for (char c : part)
            if (c == '\\' || c == ':' || static_cast<unsigned char>(c) < 0x20 || c == 0x7F) return false;
        if (end == std::string::npos) return true;
        start = end + 1;
    }
}

std::string pluginId(const std::string& u) { return "lv2." + u; }

bool idAllowed(const std::string& id, std::string& why) {
    if (id.rfind("lv2.", 0) != 0 || id.size() == 4) {
        why = "an LV2 plug-in's id is \"lv2.\" and its URI";
        return false;
    }
    if (id.size() > 256) {
        why = "the plug-in URI " + id.substr(4, 64) + "... is longer than 252 bytes";
        return false;
    }
    for (std::size_t i = 4; i < id.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(id[i]);
        if (c <= 0x20 || c >= 0x7F || c == '"' || c == '\'' || c == '\\' || c == '<' || c == '>') {
            why = "the plug-in URI " + id.substr(4, 64) +
                  " holds a character C.A.W does not take in an id (a space, quote, backslash, angle bracket, control "
                  "or non-ASCII byte)";
            return false;
        }
    }
    return true;
}

bool readBundle(const DataReader& read, Bundle& out, std::string& error, const TtlLimits& limits) try {
    out = Bundle{};
    Store store;
    uint64_t total = 0;
    std::set<std::string> done;
    auto readOne = [&](const std::string& relative) {
        if (!done.insert(relative).second) return true;
        if (done.size() > limits.maxFiles) {
            error = "the bundle names more than " + std::to_string(limits.maxFiles) + " Turtle files";
            return false;
        }
        std::vector<uint8_t> bytes;
        std::string why;
        if (!read(relative, bytes, why)) {
            error = relative + " could not be read: " + why;
            return false;
        }
        if (bytes.size() > limits.maxFileBytes) {
            error = relative + " is larger than " + std::to_string(limits.maxFileBytes >> 20) + " MiB";
            return false;
        }
        total += bytes.size();
        if (total > limits.maxTotalBytes) {
            error = "the bundle's Turtle files are larger than " + std::to_string(limits.maxTotalBytes >> 20) +
                    " MiB together";
            return false;
        }
        out.files.push_back(relative);
        return parseFile(relative, bytes, static_cast<uint32_t>(out.files.size()), store, limits, error);
    };
    if (!readOne("manifest.ttl")) return false;

    // The plug-ins the manifest types, then every seeAlso of theirs.
    const std::string type = uri(kRdf, "type");
    const uint32_t* typeId = store.find('U', type);
    const uint32_t* pluginClass = store.find('U', uri(kLv2, "Plugin"));
    std::vector<uint32_t> subjects;
    if (typeId && pluginClass)
        for (const auto& [key, objects] : store.objects)
            if (static_cast<uint32_t>(key) == *typeId &&
                std::find(objects.begin(), objects.end(), *pluginClass) != objects.end())
                subjects.push_back(static_cast<uint32_t>(key >> 32));
    std::sort(subjects.begin(), subjects.end(),
              [&](uint32_t a, uint32_t b) { return store.nodes[a].text < store.nodes[b].text; });
    if (subjects.size() > limits.maxPlugins) {
        error = "the bundle lists more than " + std::to_string(limits.maxPlugins) + " plug-ins";
        return false;
    }
    std::vector<std::string> seeAlso;
    for (uint32_t subject : subjects)
        for (const std::string& u : uriList(store, subject, uri(kRdfs, "seeAlso"))) {
            std::string relative;
            if (!bundlePath(u, relative)) {
                error = "manifest.ttl names " + u.substr(0, 200) +
                        " as a plug-in's data: C.A.W reads only files inside the bundle";
                return false;
            }
            seeAlso.push_back(relative);
        }
    for (const std::string& relative : seeAlso)
        if (!readOne(relative)) return false;

    // UI binaries: never loaded; recorded so the scan leaves them out.
    if (const uint32_t* uiBinary = store.find('U', "http://lv2plug.in/ns/extensions/ui#binary"))
        for (const auto& [key, objects] : store.objects)
            if (static_cast<uint32_t>(key) == *uiBinary)
                for (uint32_t o : objects) {
                    std::string relative;
                    if (store.nodes[o].type == 'U' && bundlePath(store.nodes[o].text, relative))
                        out.uiBinaries.push_back(relative);
                }
    std::sort(out.uiBinaries.begin(), out.uiBinaries.end());
    out.uiBinaries.erase(std::unique(out.uiBinaries.begin(), out.uiBinaries.end()), out.uiBinaries.end());

    for (uint32_t subject : subjects) {
        const Node& n = store.nodes[subject];
        if (n.type != 'U') {
            out.skipped.push_back("a plug-in without a URI: skipped");
            continue;
        }
        Plugin p;
        p.uri = n.text;
        if (p.uri.compare(0, kBase.size(), kBase) == 0) {
            out.skipped.push_back(p.uri.substr(kBase.size()) + ": its URI is a path inside the bundle, not a name of its own");
            continue;
        }
        const auto binaries = uriList(store, subject, uri(kLv2, "binary"));
        if (binaries.empty()) {
            out.skipped.push_back(p.uri + ": the bundle names no lv2:binary for it");
            continue;
        }
        if (binaries.size() > 1) {
            error = p.uri.substr(0, 200) + " names more than one lv2:binary";
            return false;
        }
        if (!bundlePath(binaries[0], p.binary)) {
            error = p.uri.substr(0, 200) + " names " + binaries[0].substr(0, 200) +
                    " as its binary: C.A.W loads only a file inside the bundle";
            return false;
        }
        std::string why;
        if (!buildPlugin(store, subject, limits, p, why)) {
            out.skipped.push_back(p.uri + ": " + why);
            continue;
        }
        out.plugins.push_back(std::move(p));
    }
    return true;
} catch (const std::bad_alloc&) {
    error = "out of memory while reading the bundle's Turtle";
    return false;
}

}  // namespace caw::lv2

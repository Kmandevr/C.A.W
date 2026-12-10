// The pre-load scan's verdict: a pure function of a scan report and who is asking (no parsing, no I/O).
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "scan.h"

namespace caw::scan {

enum class Verdict : uint8_t { Clean, Notice, Warning, Blocked };
const char* verdictId(Verdict v) noexcept;

// A C.A.W component declares what it needs and is held to it; a CLAP/VST3 plug-in cannot, so its findings
// warn, except a structurally unsafe file, which blocks (the third-party profile, below).
enum class Host : uint8_t { Component, Plugin };

// What is being scanned: a C.A.W component, or a third-party CLAP, VST3 or LV2 plug-in. Absent means component.
enum class Kind : uint8_t { Component, Clap, Vst3, Lv2 };
const char* kindId(Kind k) noexcept;                     // "component", "clap", "vst3", "lv2"
bool kindFromId(std::string_view id, Kind& out) noexcept;  // the reverse; false for anything else

// The binary format and architecture this build of C.A.W can load (ELF64 on Linux and Android, PE32+ on
// Windows; Format::Unknown where it hosts no third-party plug-in, as on macOS and iOS).
struct Platform {
    Format format = Format::Unknown;
    std::string arch;  // as Report::arch names it: "x86_64", "aarch64"
};
Platform runningPlatform();

struct PolicyInput {
    Host host = Host::Component;
    // The app's grace for a component the user trusted before 1.0.7 (CAW_LOAD_LEGACY_GRACE): a binary with no
    // declaration section loads with its undeclared capabilities as warnings. Never for a malformed file,
    // invalid or tampered declarations, or a binary that has a section.
    bool legacyGrace = false;
    Kind kind = Kind::Component;  // reported in the JSON; Clap, Vst3 and Lv2 go with Host::Plugin
    // For a plug-in: the format and architecture it must be to load here (Format::Unknown: not checked). A file
    // for another platform is blocked as wrong_platform.
    Format requireFormat = Format::Unknown;
    std::string requireArch{};
};
// The input for a kind: a component, or a plug-in held to the running platform.
PolicyInput inputFor(Kind kind);

struct Weighed {
    Finding finding;
    Severity severity = Severity::Notice;  // as this host weighs it
    bool declared = false;                 // the component declares its capability
    bool blocks = false;
    std::string id{};                      // a plain finding id (findingId), e.g. "internet", "raw_syscall"
    std::string file{};                    // a plug-in's: the file in it the finding is about (bundle-relative)
};

// A plain id for a finding, the same for every host: "malformed", "unsupported_format", "tampered_declarations",
// "writable_code", "packer_section", "text_relocations", "high_entropy", "raw_syscall", "non_system_dependency",
// "library_search_path", "load_time_code", or for an import, library, export or string the capability's id
// ("internet", "start_programs", "load_code", "read_files", ...). The policy's own "wrong_platform" is added
// for a plug-in built for another platform.
std::string findingId(const Finding& f);

struct Decision {
    Verdict verdict = Verdict::Clean;
    std::vector<Weighed> findings;
    uint32_t blockedBy = 0;  // capability bits whose undeclared use blocks
    bool graceApplied = false;
    std::string reason;      // for a block: one sentence naming what blocked it
};

// For a component: a certain use (import, library, export, system call, writable code, packer section) of a
// capability it does not declare blocks; so does a malformed or unsupported file and invalid or tampered
// declarations. A declared use is a notice; hints keep their own weight and never block; load-time code is a
// notice. For a plug-in (the third-party profile) a structurally unsafe file blocks: malformed or truncated,
// not ELF64 LE or PE32+, built for another platform (requireFormat/requireArch), invalid or tampered
// declarations, writable and executable code, or an executable stack; every other finding keeps its own weight
// and never blocks.
Decision decide(const Report& report, const PolicyInput& input);

// A blocked plug-in's reason, naming what blocked it (the evidence, with its file when there is one).
std::string pluginBlockedReason(const std::string& what);

}  // namespace caw::scan

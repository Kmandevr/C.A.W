// The pre-load scan's policy (policy.h): findings and declarations in, a verdict and its reason out.
#include "policy.h"

#include <map>

namespace caw::scan {

const char* verdictId(Verdict v) noexcept {
    switch (v) {
        case Verdict::Clean: return "clean";
        case Verdict::Notice: return "notice";
        case Verdict::Warning: return "warning";
        case Verdict::Blocked: return "blocked";
    }
    return "blocked";
}

const char* kindId(Kind k) noexcept {
    switch (k) {
        case Kind::Component: return "component";
        case Kind::Clap: return "clap";
        case Kind::Vst3: return "vst3";
        case Kind::Lv2: return "lv2";
    }
    return "component";
}

bool kindFromId(std::string_view id, Kind& out) noexcept {
    for (Kind k : {Kind::Component, Kind::Clap, Kind::Vst3, Kind::Lv2})
        if (id == kindId(k)) {
            out = k;
            return true;
        }
    return false;
}

Platform runningPlatform() {
    Platform p;
#if defined(_WIN32)
    p.format = Format::Pe32Plus;
#elif defined(__APPLE__)
    p.format = Format::Unknown;  // Mach-O: the scan does not read it, and macOS/iOS host built-ins only
#else
    p.format = Format::Elf64;    // Linux and Android
#endif
#if defined(__x86_64__) || defined(_M_X64)
    p.arch = "x86_64";
#elif defined(__aarch64__) || defined(_M_ARM64)
    p.arch = "aarch64";
#else
    p.arch = "other";
#endif
    return p;
}

PolicyInput inputFor(Kind kind) {
    PolicyInput in;
    in.kind = kind;
    if (kind == Kind::Component) return in;
    in.host = Host::Plugin;
    const Platform p = runningPlatform();
    in.requireFormat = p.format;
    in.requireArch = p.arch;
    return in;
}

namespace {

const char* formatName(Format f) noexcept {
    return f == Format::Elf64 ? "ELF64" : f == Format::Pe32Plus ? "PE32+" : "unknown";
}

bool sectionStartsWith(const Finding& f, std::string_view prefix) {
    return f.kind == FindingKind::Section && f.evidence.compare(0, prefix.size(), prefix) == 0;
}
bool writableCode(const Finding& f) { return sectionStartsWith(f, kWritableExecutableEvidence); }
bool execStack(const Finding& f) { return sectionStartsWith(f, kExecStackEvidence); }

}  // namespace

std::string findingId(const Finding& f) {
    switch (f.kind) {
        case FindingKind::Malformed: return "malformed";
        case FindingKind::Unsupported: return "unsupported_format";
        case FindingKind::Declarations: return "tampered_declarations";
        case FindingKind::Syscall: return "raw_syscall";
        case FindingKind::Entropy: return "high_entropy";
        case FindingKind::LoadTime: return "load_time_code";
        case FindingKind::Dependency:
            return f.evidence.rfind("library search path", 0) == 0 ? "library_search_path" : "non_system_dependency";
        case FindingKind::Section:
            if (writableCode(f)) return "writable_code";
            if (execStack(f)) return "exec_stack";
            if (f.evidence.rfind("packer section", 0) == 0) return "packer_section";
            return "text_relocations";
        case FindingKind::Import:
        case FindingKind::Library:
        case FindingKind::Export:
        case FindingKind::String: return capabilityId(f.capability);
    }
    return capabilityId(f.capability);
}

std::string pluginBlockedReason(const std::string& what) {
    return "The pre-load scan blocked this plug-in: " + what +
           ". A plug-in file that is malformed, of another format or platform, tampered, or has writable and "
           "executable code or an executable stack, or a library it loads from its own folder that was not "
           "scanned, is never loaded.";
}

Decision decide(const Report& report, const PolicyInput& input) {
    Decision d;
    uint32_t declared = 0;
    if (report.declarationState == Report::DeclarationState::Valid)
        for (const Declaration& x : report.declarations) declared |= capabilityBit(x.capability);
    const bool graceAllowed = input.legacyGrace && report.declarationState == Report::DeclarationState::Absent;
    std::string structural;                                  // the first malformed/unsupported/declarations reason
    std::map<Capability, std::string> undeclared;            // capability -> first evidence
    for (const Finding& f : report.findings) {
        Weighed w{f, f.severity, (declared & capabilityBit(f.capability)) != 0, false, findingId(f)};
        if (input.host == Host::Plugin) {
            // The third-party profile: only a structurally unsafe file blocks.
            if (f.kind == FindingKind::Malformed || f.kind == FindingKind::Unsupported ||
                f.kind == FindingKind::Declarations || writableCode(f) || execStack(f)) {
                w.severity = Severity::Warning;
                w.blocks = true;
                if (structural.empty()) structural = f.evidence;
            }
        } else {
            const bool fatal = f.kind == FindingKind::Malformed || f.kind == FindingKind::Unsupported ||
                               f.kind == FindingKind::Declarations || f.kind == FindingKind::Dependency;
            if (fatal) {
                w.severity = Severity::Warning;
                w.blocks = true;
                if (structural.empty()) structural = f.evidence;
            } else if (f.kind == FindingKind::LoadTime) {
                w.severity = Severity::Notice;
            } else if (f.strength == Strength::Certain) {
                if (w.declared) {
                    w.severity = Severity::Notice;
                } else {
                    w.severity = Severity::Warning;
                    if (graceAllowed) {
                        d.graceApplied = true;
                    } else {
                        w.blocks = true;
                        d.blockedBy |= capabilityBit(f.capability);
                        undeclared.emplace(f.capability, f.evidence);
                    }
                }
            }
        }
        if (w.blocks) d.verdict = Verdict::Blocked;
        else if (d.verdict != Verdict::Blocked && w.severity == Severity::Warning) d.verdict = Verdict::Warning;
        else if (d.verdict == Verdict::Clean) d.verdict = Verdict::Notice;
        d.findings.push_back(std::move(w));
    }
    // A plug-in built for another platform could not load here: name it rather than let the loader fail.
    if (input.host == Host::Plugin && input.requireFormat != Format::Unknown && report.format != Format::Unknown &&
        (report.format != input.requireFormat || report.arch != input.requireArch)) {
        Weighed w{{Capability::Packed, FindingKind::Unsupported,
                   "a " + report.arch + " " + formatName(report.format) + " file; this build of C.A.W loads " +
                       input.requireArch + " " + formatName(input.requireFormat),
                   Strength::Certain, Severity::Warning},
                  Severity::Warning, false, true, "wrong_platform"};
        if (structural.empty()) structural = w.finding.evidence;
        d.verdict = Verdict::Blocked;
        d.findings.push_back(std::move(w));
    }
    if (d.verdict == Verdict::Blocked && input.host == Host::Plugin) {
        d.reason = pluginBlockedReason(structural);
    } else if (d.verdict == Verdict::Blocked) {
        d.reason = "The pre-load scan blocked this component: ";
        if (!structural.empty()) {
            d.reason += structural;
            if (!undeclared.empty()) d.reason += "; and ";
        }
        if (!undeclared.empty()) {
            d.reason += "it uses ";
            size_t i = 0;
            for (const auto& [capability, evidence] : undeclared) {
                if (i++) d.reason += i == undeclared.size() ? " and " : ", ";
                d.reason += std::string(capabilityTitle(capability)) + " (" + capabilityId(capability) + ": " + evidence + ")";
            }
            d.reason += " without declaring it. A C.A.W component declares each capability it needs, with a reason, "
                        "in its caw-component.json.";
        } else {
            d.reason += ".";
        }
    }
    return d;
}

}  // namespace caw::scan

// Swing as a playback setting: where a pattern's notes play on a swung 1/8 or 1/16 grid (built strict, like sample_time.cpp).
#include "swing.h"

#include <algorithm>
#include <cmath>
#include <set>
#include <utility>
#include <vector>

#include "json.h"
#include "pattern.h"

namespace caw {

namespace {
double pairSteps(const Swing& s) noexcept { return s.grid == 8 ? 4.0 : 2.0; }
// Where the off-beat lands in its pair: pair * (300 + amount) / 600 (a whole numerator, one rounding).
double offBeat(const Swing& s) noexcept { return (pairSteps(s) * (300 + s.amount)) / 600.0; }
}  // namespace

bool Swing::snaps() const noexcept {
    if (grid != 8 || offGrid == kSwingProportional) return false;  // snap is defined for 1/8 swing only
    return offGrid == kSwingSnap || amount >= 50;
}

std::string Swing::key() const {
    if (!on()) return {};
    return std::to_string(amount) + "/" + std::to_string(grid) + (snaps() ? "s" : "p");
}

Swing resolveSwing(std::initializer_list<const SwingSetting*> nearestFirst) {
    for (const SwingSetting* s : nearestFirst) {
        if (!s || s->mode == SwingSetting::Inherit) continue;
        return s->mode == SwingSetting::Own ? s->swing : Swing{};
    }
    return {};
}

bool readSwing(const Json* field, SwingSetting& out, std::string& error) {
    out = {};
    if (!field || field->type == Json::Type::Null) return true;
    if (field->type == Json::Type::String) {
        if (field->str == "off") out.mode = SwingSetting::Off;
        else if (field->str != "follow") {
            error = "swing must be \"off\", \"follow\" or {\"amount\", \"grid\", \"offgrid\"}";
            return false;
        }
        return true;
    }
    if (field->type != Json::Type::Object) {
        error = "swing must be \"off\", \"follow\" or {\"amount\", \"grid\", \"offgrid\"}";
        return false;
    }
    const double amount = field->number("amount", 0);
    if (!(amount >= 0 && amount <= 100) || amount != std::floor(amount)) {
        error = "swing amount must be a whole number from 0 to 100 (%)";
        return false;
    }
    const std::string grid = field->string("grid", "1/16");
    if (grid != "1/8" && grid != "1/16") {
        error = "swing grid must be \"1/8\" or \"1/16\"";
        return false;
    }
    const std::string offGrid = field->string("offgrid", "auto");
    if (offGrid != "auto" && offGrid != "snap" && offGrid != "proportional") {
        error = "swing offgrid must be \"snap\", \"proportional\" or \"auto\"";
        return false;
    }
    out.mode = SwingSetting::Own;
    out.swing.amount = static_cast<int>(amount);
    out.swing.grid = grid == "1/8" ? 8 : 16;
    out.swing.offGrid = offGrid == "snap" ? kSwingSnap : offGrid == "proportional" ? kSwingProportional : kSwingAuto;
    return true;
}

double swingStep(double step, const Swing& s, double limit) noexcept {
    if (!s.on() || !(step >= 0)) return step;
    const double pair = pairSteps(s), half = pair * 0.5, off = offBeat(s);
    const double base = std::floor(step / pair) * pair;
    if (limit > 0 && base + pair > limit) return step;  // a pair the pattern's end cuts stays straight
    const double u = step - base;
    if (u < half) return base + u * (off / half);
    return base + off + (u - half) * ((pair - off) / half);
}

double unswingStep(double step, const Swing& s) noexcept {
    if (!s.on() || !(step >= 0)) return step;
    const double pair = pairSteps(s), half = pair * 0.5, off = offBeat(s);
    const double base = std::floor(step / pair) * pair;
    const double u = step - base;
    if (u < off) return base + u * (half / off);
    return base + half + (u - off) * (half / (pair - off));
}

std::shared_ptr<const Pattern> swingPattern(const Pattern& p, const Swing& s, double limit) {
    if (!s.on()) return nullptr;
    const size_t n = p.notes.size();
    const bool snap = s.snaps();
    const double pair = pairSteps(s);
    // Snap (1/8 swing): an odd 16th's note goes onto the triplet grid: the pair's second 16th onto its middle
    // triplet (4/3 steps in), its fourth onto the swung off-beat when no note of the same pitch starts on the
    // off-beat itself. Other notes, and every note end, move in proportion.
    std::set<std::pair<double, double>> offBeats;  // (pair start, pitch) of notes on a straight off-beat
    if (snap)
        for (const PatternNote& note : p.notes) {
            const double base = std::floor(note.at / pair) * pair;
            if (note.at - base == 2.0) offBeats.insert({base, note.pitch});
        }
    std::vector<double> at(n), end(n);
    std::vector<bool> snapped(n, false);
    for (size_t i = 0; i < n; ++i) {
        const PatternNote& note = p.notes[i];
        at[i] = swingStep(note.at, s, limit);
        if (!snap || !(note.at >= 0)) continue;
        const double base = std::floor(note.at / pair) * pair;
        if (limit > 0 && base + pair > limit) continue;
        const double u = note.at - base;
        if (u == 1.0) {
            at[i] = base + 4.0 / 3.0;
            snapped[i] = true;
        } else if (u == 3.0 && !offBeats.count({base, note.pitch})) {
            at[i] = swingStep(base + 2.0, s, limit);
            snapped[i] = true;
        }
    }
    for (size_t i = 0; i < n; ++i) {
        const PatternNote& note = p.notes[i];
        const double straightEnd = note.at + note.len;
        end[i] = snapped[i] ? at[i] + (swingStep(straightEnd, s, limit) - swingStep(note.at, s, limit))
                            : swingStep(straightEnd, s, limit);
    }
    for (size_t i = 0; i < n; ++i) {  // a slide stays joined to the note it slides into
        const int to = p.notes[i].slideTo;
        if (to >= 0 && static_cast<size_t>(to) < n && at[static_cast<size_t>(to)] > at[i]) end[i] = at[static_cast<size_t>(to)];
    }
    std::vector<size_t> order(n);
    for (size_t i = 0; i < n; ++i) order[i] = i;
    std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) { return at[a] < at[b]; });
    std::vector<int> where(n);
    for (size_t k = 0; k < n; ++k) where[order[k]] = static_cast<int>(k);
    auto out = std::make_shared<Pattern>();
    out->name = p.name;
    out->summary = p.summary;
    out->lengthSteps = p.lengthSteps;
    out->lengthBars = p.lengthBars;
    out->expressions = p.expressions;
    out->swingAmount = s.amount;
    out->swingGrid = s.grid;
    out->notes.reserve(n);
    for (size_t k = 0; k < n; ++k) {
        const size_t i = order[k];
        PatternNote note = p.notes[i];
        note.at = at[i];
        note.len = std::max(0.0, end[i] - at[i]);
        if (note.slideTo >= 0 && static_cast<size_t>(note.slideTo) < n) note.slideTo = where[static_cast<size_t>(note.slideTo)];
        if (note.slideFrom >= 0 && static_cast<size_t>(note.slideFrom) < n)
            note.slideFrom = where[static_cast<size_t>(note.slideFrom)];
        out->lastEnd = std::max(out->lastEnd, note.at + note.len);
        out->notes.push_back(note);
    }
    out->events.reserve(p.events.size());
    for (size_t a = 0; a < out->notes.size(); ++a) {
        const PatternNote& note = out->notes[a];
        for (int q = 0; q < note.ratchet; ++q) {
            out->events.push_back({sampletime::ratchetStep(note.at, note.len, note.ratchet, q), static_cast<uint32_t>(a),
                                   static_cast<uint16_t>(q), true});
            out->events.push_back({sampletime::ratchetStep(note.at, note.len, note.ratchet, q + 1), static_cast<uint32_t>(a),
                                   static_cast<uint16_t>(q), false});
        }
    }
    std::stable_sort(out->events.begin(), out->events.end(), [](const PatternEvent& a, const PatternEvent& b) {
        if (a.step != b.step) return a.step < b.step;
        return a.on && !b.on;
    });
    return out;
}

}  // namespace caw

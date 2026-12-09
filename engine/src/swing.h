// Swing: a playback setting that moves a pattern's off-beat notes late on a 1/8 or 1/16 grid (built strict: swing.cpp).
#pragma once

#include <initializer_list>
#include <memory>
#include <string>

#include "sample_time.h"  // CAW_STRICT_FN

namespace caw {

struct Json;
struct Pattern;

// How off-grid notes (between a swung pair's two halves) move: kSwingAuto is kSwingSnap for 1/8 swing at 50 % and
// more, kSwingProportional otherwise (docs/engine.md, "Swing").
enum SwingOffGrid : int { kSwingAuto = 0, kSwingSnap = 1, kSwingProportional = 2 };

// One swing: `amount` 0..100 % (0 straight, 100 a full triplet feel: the off-beat lands two thirds of the pair in,
// so the off-beat's place is pair * (300 + amount) / 600), on a 1/8 (`grid` 8: pairs of 8ths, 4 steps) or 1/16 grid
// (`grid` 16: pairs of 16ths, 2 steps).
struct Swing {
    int amount = 0;
    int grid = 16;
    int offGrid = kSwingAuto;
    bool on() const noexcept { return amount > 0; }
    bool snaps() const noexcept;  // the off-grid mode in effect is snap
    std::string key() const;      // "" straight, else a short text naming it (caches and signatures)
};

// A part's swing setting: follow the next scope out (absent in JSON), straight ("off"), or its own.
struct SwingSetting {
    enum Mode { Inherit, Off, Own } mode = Inherit;
    Swing swing;
};

// The swing a part plays with: the first setting that is not Inherit (Off: straight), else straight.
Swing resolveSwing(std::initializer_list<const SwingSetting*> nearestFirst);

// A "swing" field from untrusted JSON: absent or null Inherit; "off" or "follow"; or {"amount": 0..100 (whole),
// "grid": "1/8" | "1/16", "offgrid": "snap" | "proportional" | "auto"}. False with an error naming the problem.
bool readSwing(const Json* field, SwingSetting& out, std::string& error);

// Where a straight position `step` (in steps of the pattern, from its start) plays with swing `s`, the
// proportional mapping: each half of a pair is stretched or squeezed linearly, so the pair's start, its off-beat
// and its end land exactly where the swing puts them and every position between follows in proportion. A pair that
// does not fit whole below `limit` (the pattern's length; 0 none) stays straight.
CAW_STRICT_FN double swingStep(double step, const Swing& s, double limit) noexcept;
// The straight position a swung position came from (the proportional mapping's inverse), for Rook's grid.
CAW_STRICT_FN double unswingStep(double step, const Swing& s) noexcept;

// The pattern `p` as it plays with swing `s` (control thread): note starts and ends moved, snapped off-grid notes
// keep their swung length, slides stay joined, events rebuilt; null when `s` is straight (play `p` as it is).
// `limit`: the pattern's length in steps (0 none).
std::shared_ptr<const Pattern> swingPattern(const Pattern& p, const Swing& s, double limit);

}  // namespace caw

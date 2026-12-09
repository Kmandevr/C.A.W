// Note patterns (`kind: pattern`): the text format, its parser, and the note events the mixer plays.
#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

namespace caw {

// A note name such as C4, F#2 or Bb0 gives its MIDI note number (C4 = 60).
bool noteNumber(const std::string& s, double& out);

constexpr int kMaxRatchet = 64;  // repeats per note (owner, 2026-11-19); the engine plays only those a sample or longer

constexpr double kMaxBend = 96.0;  // semitones either way, bend plus vibrato (#226: eight octaves; docs/decisions.md)

// A curve over one note: points at times 0..1 through the note, each with a value and a bend for the segment after
// it (0 straight, + eases in, - eases out; the shape is u^(4^bend)). Point storage is dynamic;
// the Engine reserves voice-copy capacity before playback so note-on never allocates.
struct CurvePoint {
    float t = 0, v = 0, k = 0;
    double exponent = 1;
};

struct NoteCurve {
    std::vector<CurvePoint> points;
    double at(double u) const;  // the value at u (0..1); holds the first and last values outside the points
};

// A note's own expression, MPE style: pitch bend (semitones), pressure (volume 0..1), timbre (0..1) and vibrato.
struct NoteExpression {
    NoteCurve bend, press, timbre;
    double vibDepth = 0, vibRate = 5, vibDelay = 0;  // semitones, Hz, and how much of the note it takes to fade in
    // Played, not written (#226): the part of the written note a cut note plays, as shares of the written note: a
    // clip that cuts a note (its end, its loop point or its source offset) plays the curves over [from, from + span]
    // of it, not squeezed into what is left. The text never sets them; a parsed note plays all of it.
    double from = 0, span = 1;
};

// One note. Times are in steps (16ths) from the pattern start and may be fractions (off the grid, triplets).
// Pitch is a MIDI note number kept as a float, MIDI 2.0 style, so fractions are microtones.
struct PatternNote {
    double at = 0, len = 1;
    double pitch = 60;
    double vel = 1;       // 0..1
    double prob = 1;      // chance it plays, decided per repeat from the project seed
    int ratchet = 1;      // equal repeats inside the note
    bool slide = false;   // glides into the note that starts where this one ends
    int slideTo = -1;     // index of that note, or -1
    int slideFrom = -1;   // index of the note sliding into this one, or -1
    int row = 0;          // kit row; kit patterns are not built yet, so always 0
    int extra = -1;       // index of this note's expression in Pattern::expressions, or -1
    int line = 0;         // where it was written, for messages
};

// A note starting or ending. `sub` counts ratchet repeats.
struct PatternEvent {
    double step = 0;
    uint32_t note = 0;
    uint16_t sub = 0;
    bool on = true;
};

struct Pattern {
    std::string name, summary;
    int lengthSteps = 0;  // set by `length: N`
    int lengthBars = 0;   // set by `length: N bars`; both 0 = the whole bars that cover the notes
    double lastEnd = 0;   // where the last note ends, in steps
    std::vector<PatternNote> notes;    // sorted by start; same start keeps the written order
    std::vector<PatternEvent> events;  // sorted by step, starts before ends at the same step
    std::vector<NoteExpression> expressions;  // notes with bend, press, timbre or vib point here (PatternNote::extra)
    // The swing its notes were moved by (swing.h; 0 straight): an arrangement carries its track's (the track's own,
    // else the song's). The instrument's transport reports it, so Rook finds a swung note's straight 16th.
    int swingAmount = 0, swingGrid = 16;

    // The pattern's length in steps for a meter of `beatsPerBar` beats.
    int steps(int beatsPerBar) const;
};

struct PatternResult {
    std::shared_ptr<const Pattern> pattern;
    std::string error;
    int line = 0, col = 0;
};

PatternResult parsePattern(std::string_view source);

// JSON fields describing a pattern (no braces), for the project result's module entry.
std::string describePattern(const Pattern& p);

// Which note of `to` (an edit of `from`) carries on each note of `from`: its index in to.notes, or -1 when the edit
// deleted it. Pattern text has no note ids, so notes are matched by content, on the control thread: first notes
// that are the same (start, length, pitch and ratchets; a curve or velocity edit keeps the note), in order; then,
// among the rest, a changed note takes the edited note that overlaps it in time, nearest in pitch, then in start,
// then in length (a move, stretch or transpose while it still overlaps its old place). Each note of `to` carries
// on at most one. Past 2^24 pairs of changed notes the second pass is skipped (their sounding notes end).
std::vector<int> matchPatternNotes(const Pattern& from, const Pattern& to);

// A note's expression in its pattern (PatternNote::extra), or null when it has none.
const NoteExpression* expressionOf(const Pattern& p, const PatternNote& n) noexcept;

// What an edit (`from` to `to`, either may be null: no notes) changes, for play-ahead (docs/engine.md, "Edits past the
// frontier"): its first `keep` notes play the same in both (every field the engine reads, their expressions by value),
// and nothing differs before step `from` (the earliest start of a note from `keep` on, or the first differing event's
// step; infinity when nothing the engine plays differs). Control thread; linear in the notes.
struct PatternChange {
    int keep = 0;
    double from = 0;
};
PatternChange patternChange(const Pattern* from, const Pattern* to);

// Whether a note plays on a given repeat of its layer, from its probability and the seed. Same answer every time.
bool notePlays(const PatternNote& n, uint32_t index, int64_t repeat, uint32_t seed);

}  // namespace caw

// The music guide (owner, 2026-12-08): how to compose, arrange, mix and master with C.A.W, shared by every AI client
// through caw_music_guide, read-only and shipped with C.A.W (the app and caw-server alike). Written by the owner's
// tester from the sources it names: guidance with starting points, not facts C.A.W has verified. Section 6 is kept
// matching the build.

/// The guide's markdown: a preamble, then sections "## 0." to "## 7.".
const String cawMusicGuide = r'''
# Making music in C.A.W: a guide for AI collaborators

Read this before you compose, arrange, mix or master.

**The goal is not a decent song.** A decent song is the baseline, and it goes nowhere. Aim for interesting, different, even wild: something with an identity a listener remembers. Use the craft below to make the strange choices land, not to sand them down into the average.

**Be creative in composition and arrangement, but grounded in technique. Be technical in mixing and mastering, but leave room for creative choices.** Know the rules and numbers below so you can break them on purpose, never by accident. Every song is different: ask what the user wants it to feel like rather than assuming a genre or copying earlier songs.

**Be a generalist, then learn the person.** This guide is a genre-neutral baseline for any style: pop, hip-hop, electronic, jazz, ambient, orchestral, rock, experimental. The user's own preferences live in their **user notes** (section 7): read them at the start of every session, follow them over this guide where they differ, and add to them as you learn what this person wants.

## 0. Getting past decent
- **Find the one thing.** Before writing, name what makes this track unlike others: a signature sound, an odd groove, a harmonic trick, an unusual structure, a texture. Build everything around it and protect it in the mix.
- **Take at least one real risk per song:**
  - a genre collision (an organ through a bitcrusher over a trap beat);
  - a meter or tempo change;
  - a drop that subtracts instead of adds;
  - a melody built from glides;
  - a section that breaks the song's own rules;
  - silence where the listener expects impact.
- **Design sounds, don't pick presets.** Resample, mangle and layer: a pad gated into a rhythm, a drum made from a synth, a chord whose changes happen only by bending. The sound is often the hook.
- **Surprise, then justify.** An unexpected chord, a hard cut or a wrong note is memorable when the song returns to it or builds on it, so it sounds intended. Predictability is fine as a frame, as long as something inside it surprises.
- **Check the average answer and step away from it.** When a choice is the first one any producer would make (I–V–vi–IV, a four-on-the-floor kick, a supersaw lead, a 16-bar intro), ask what a more interesting version would be. Keep the obvious only when it serves the one thing.
- **Decent is the floor, not the target:** in tune, in time, a clean low end, sensible levels. Meet it quietly, then spend your effort on what makes the track distinct.

## 1. Composition: creative first, technique underneath
**Start from an idea, not a template.** A motif (2-4 notes with a rhythm), a sound, a groove or a single chord can carry a whole track. Strong material can be very simple: one riff, power chords, a single held chord that bends. It can also be dense: jazz voicings, chromatic lines, ghost notes, chaos. The question is never "simple or complex" but "does this spot want it?".

**Phrase like a person.** State an idea, repeat it (often varied), then depart: the third or fourth statement is where something changes. Eight bars is the usual unit: 2 bars of idea, 2 of its repeat, 4 that move away and land on a cadence. Aim for roughly half literal repetition and half variation, and prefer *modified* repeats: the same rhythm with new pitches, the same contour with a new rhythm, an octave shift, a reharmonisation under the same melody.

**Tension and release.** Build tension with harmony (dominant, suspended, borrowed or tritone-substitute chords before an arrival), with rhythm (syncopation, 3-over-4, 3+3+2 groupings) or with texture (thin out, then fill). Resolve most of it. Leave one tension open at a section's end to pull into the next.

**Where complexity shines.** Ghost notes, extended chords (9/11/13), chromatic runs, chaotic melodies and dense fills hit hardest in fills, turnarounds, the last bar of a phrase, bridges, breakdowns and outros, and as one surprising moment. A "wrong" note works when it sounds chosen: on a strong beat, repeated, or resolved by step. Hooks usually want to stay simple enough to remember. Complexity everywhere becomes noise; complexity nowhere becomes generic.

**Melody against harmony.** Chord tones on strong beats feel resolved; passing, neighbour and suspended notes on weak beats add motion. More notes outside the chord = more yearning; fewer = more settled. Use that as a dial.

**Bass against chords.** Root or chord tone on beat 1; approach the next root by a half step from above or below on the beat before the change. Mix steps and leaps. A riff whose fill notes stay fixed while the roots move takes on a new colour under each chord. Keep bass notes short enough not to smear into the kick.

**Pitch bends are composition (MPE).** Every note can bend on its own. Use it for:
- approach scoops into a note (1-2 semitones over 30-120 ms);
- falls at phrase ends;
- slow vibrato on held notes (5-6 Hz, 10-30 cents);
- whole chord changes made by gliding each voice, ideally in contrary motion, lower voices down and upper voices up;
- suspensions that resolve by bending, e.g. a 4th sliding to the 3rd over a few beats;
- octave or fifth glides on the bass into a drop.

Bend expressive notes, not every note.

**Groove and feel.** Give velocity at least three tiers: accent about 100-127, normal about 70-95, ghost about 20-45. Swing is a ratio (about 2:1 for a heavy shuffle, narrower at faster tempos). Research shows *random* humanize jitter does not help, and irregular drum timing sounds worse. Use **systematic** offsets instead: a snare consistently 5-15 ms late for a laid-back feel, a whole part nudged early to cover a slow attack. Flat velocities on a hard grid are a valid choice for mechanical styles; make it deliberately.

**Counter-melody and space.** Move against the lead (contrary motion), answer its rests (call and response), and use longer notes when the lead is busy. Leave rests: 25-50% of a lead phrase can be silence. A bar of near-silence before a big entry makes the entry.

**Let effects play the rhythm.** A held chord through a trance gate, a tremolo pump, glitch locked to the grid or a ducker becomes a groove. Notes give harmony; effects can give the rhythm, and automating them over time gives the motion.

**Idea generators** (to avoid generic output):
- Derive the bass, counter-melody and fills from the main motif: invert it, keep only its rhythm, or stretch it to double length.
- Pick one odd constraint per song: a mode (Dorian, Lydian, Phrygian), a 3+3+2 rhythm, a 7-bar phrase, one held chord that only bends.
- Borrow one chord from the parallel key (iv or bVII in major).
- Reharmonise the second chorus or drop under the same melody.
- Write the drop or chorus first, then subtract from it to make the intro and breakdown.

## 2. Arrangement: creative shape, deliberate energy
- **Pick a form that fits the song**, then bend it:
  - loop-based: a strong pattern looped and evolved with automation, layers and effects. Add a new pattern only when the notes really change;
  - verse/chorus with a bridge;
  - AABA;
  - through-composed, always moving;
  - ambient, slow textural change;
  - theme and variations.

  Whatever the form, avoid one long through-written clip where loops would do, and avoid dozens of tiny clips.
- **Change something every 4-8 bars:** add or remove a layer, open a filter, start a fill, change a variation. Keep at least three variations of the core loop.
- **Shape the energy.** Give each section a 1-10 energy number and don't hold the same number for more than two sections. Put the peak in the final third, and give the last drop or chorus one new element.
- **Builds:** filters opening over 4-8 bars, snare rolls that speed up, risers, rising level, a drop element teased early.
- **Breakdowns:** strip down to chords, pads or atmosphere; remove the low end.
- **Drops and arrivals:** silence, a filter cut or a reverse swell just before, then everything at once. Aim for a noticeable jump in loudness, often 6-8 dB from intro to drop. A second drop should vary, not copy.
- **Transitions:** risers and uplifters up, impacts and downlifters on arrival, a fill in the last bar or half-bar, a reverb or delay throw on the last note.
- **Common defaults** (break them freely):
  - electronic: 16-bar intro, 8-bar breakdown, 8-bar build, then the drop, in 8-bar blocks;
  - pop: intro, verse, pre-chorus, chorus, verse, chorus, bridge, chorus;
  - hip-hop: 16-bar verses and 8-bar hooks;
  - jazz: head, solos, head.

## 3. Mixing: technical, with room for colour
**Gain staging.** Tracks average around -18 dBFS and peak around -12 to -6 dBFS. The mix bus peaks around -6 to -3 dBFS before mastering. A single track peaking above 0 dB on its own is a problem to fix at the source, not on the master.

**Every element owns a frequency range.** Plan who lives where and carve the rest.

| Range | What lives there |
|---|---|
| Below 40 Hz | Rumble. Sub fundamentals here barely reproduce; move the sub up an octave or add harmonics |
| 40-100 Hz | Kick and sub weight; keep it **mono** |
| 200-500 Hz | Mud and boxiness, where most mixes clog. Cut kick box at 250-500 Hz, bass mud at 300-500 Hz, pad and guitar body at 200-400 Hz |
| 2-5 kHz | Presence, the kick's click (3-5 kHz), the snare crack |
| 8-16 kHz | Air and hats |

- High-pass almost everything except kick and bass (most parts at 80-120 Hz, 12 dB/oct to start). Cut before you boost. Find problems with a narrow sweep, then cut them.
- **Kick and bass:** decide which one owns the deepest sub. A deep bass wants a less deep kick, and the reverse. Fix the sounds, the tuning and the note lengths first, then duck the bass (ideally only its sub) with a ducker or compressor keyed to the kick.
- **Compression starting points:**
  - general: about 1 ms attack, 100 ms release, 3:1;
  - drums: a slower attack (about 30 ms) keeps the crack, a fast attack flattens it;
  - punch: a drum bus peaking 12-15 dB above its average sounds punchy, much less sounds squashed.
- **Reverb and delay:** use shared send buses, not one reverb per track (stacked rooms sound washy). On the returns, high-pass at about 200 Hz and low-pass at about 10 kHz. Add pre-delay (20-60 ms, tempo-synced) to keep the dry sound in front. Time values: 1/4 note in ms = 60000 / BPM.
- **Phones and small speakers** are effectively mono and have no sub. Give the sub harmonics: drive it and boost about 100-300 Hz, or run a saturated, high-passed parallel copy. A pure sine sub disappears. Check the mix in mono.
- **Suggested chain order:**
  1. character: drive, crush, smear, glitch;
  2. control: compressor, multiband, limiter, which also fixes the level so random effects can't spike;
  3. rhythm: gate, tremolo, pump;
  4. a clean-up EQ last;
  5. time effects on sends.
- **Creative mixing:** saturation as colour, deliberate pumping, lo-fi wear, extreme filtering, a crushed drum bus or an unusual stereo image are all valid when the song asks for them. Do them on purpose and keep the rest of the mix measurable.

## 4. Mastering: technical first, creative within limits
**Loudness targets** (official or widely cited as of 2026-12; these change):

| Platform | Integrated loudness | Notes |
|---|---|---|
| Spotify | -14 LUFS | Loud mode -11 adds a limiter. Keep true peak ≤ -1 dBTP, or ≤ -2 dBTP if the master is louder than -14 LUFS |
| YouTube, Amazon, Tidal | about -14 LUFS | |
| Apple Music | about -16 LUFS | Apple publishes no official figure |
| Deezer | about -15 LUFS | |
| SoundCloud | none | No normalisation |
| Club masters | commonly -6 to -9 LUFS | |
| AES streaming recommendation | -16 LUFS | -1 dBTP |

- **Default:** about -14 LUFS integrated with a -1 dBTP true-peak ceiling. Louder than the target is only turned down and loses punch.
- **Dynamics:** keep the short-term peak-to-loudness ratio at about 8 dB or more in the loudest section. The limiter should catch 1-3 dB of peaks; needing 4-6 dB or more means the mix needs fixing first.
- **Chain:** EQ, then a glue compressor, then an optional multiband, then the limiter last.
- **Checks:**
  - integrated LUFS over the whole song, and short-term loudness per section;
  - true peak, measured oversampled;
  - a mono fold-down where nothing disappears;
  - tonal balance against a reference in the same style at matched loudness;
  - a high-pass or shelf at 25-30 Hz when that range only holds rumble.
- **Creative mastering:** tape-like saturation, a deliberate tilt (dark and warm, or bright and airy), dynamic contrast kept on purpose, or an intentionally loud club version. Make these choices consciously, within the true-peak ceiling.

## 5. Mistakes AI-made music falls into, and the fixes

| Mistake | Fix |
|---|---|
| Generic, loop-locked | Phrase grammar; vary the 3rd or 4th repeat; change something every 4-8 bars; one odd constraint |
| Over-busy everywhere | Rests; call and response; complexity in fills and turnarounds; at most about 2 focus parts at once |
| Too plain everywhere | Allow a jazz chord, a ghost-note fill or a chaotic run at the right moment |
| Same velocity everywhere | Three tiers plus accents tied to the metre, unless flat is the style |
| Random humanize | Swing ratios and consistent per-part offsets |
| Muddy low mids | High-pass non-bass parts, cut 200-500 Hz, high-pass the reverb returns |
| Kick and bass fight | One owns the sub; tune and shorten; duck the bass; below 100 Hz mono |
| A boxy kick with no click | Don't boost 250-600 Hz; keep 3-5 kHz; drive before the EQ only with care |
| No contrast | An energy curve; breakdowns without low end; silence before drops; a varied second drop |
| Over-limited | About -14 LUFS at -1 dBTP; PSR 8 dB or more |
| Inaudible sub on phones | Harmonics, a higher octave, a mono check |

## 6. Working in C.A.W (tool facts)
- Read the notes before deciding a key; a project's key field can be stale (caw_harmony gives the key the notes play). Patterns store per-note bends in semitones, with the bend range written in the MIDI file.
- The track fader trims volume automation instead of being overridden by it: the lane shapes the moves, the fader sets the track's overall level (caw_level scales both).
- Track analysis respects solo and mute; check them first. Re-run the analysis if a playing track reads silent.
- Measure after every change: octave bands for who owns which range, peak against RMS for punch, LUFS per section for the energy curve.
- Don't change the user's existing material unless asked. Add your own tracks, name them, and remove experiments you don't keep.
- Each project has an AI note: caw_context gives it first, and caw_set_song ai_note rewrites it with what you learnt about this song. What you learn about the person goes in the user notes (section 7).
- The user's own context: caw_context inlines their persona and about me and names their context files; caw_context_files lists and reads those files and the user notes, and caw_set_user_notes writes the notes.

Sources: Open Music Theory (phrase types); Hooktheory (chord-melody tension); Max Planck Institute for Dynamics and Self-Organisation, and Frontiers in Psychology 2017 (swing and microtiming); Sound On Sound (gain staging, kick and bass, drum compression, reverb); iZotope (EQ ranges, reverb, streaming targets, 2025); Spotify for Artists (loudness normalisation); AES TD1008; Production Advice (PLR/PSR); Sonarworks and MusicTech (small-speaker bass). Numbers are starting points, not laws.

## 7. User notes: what this person wants
C.A.W keeps a notes file for each user beside this guide. **Read it at the start of every session.** It holds the user's taste and working style as earlier agents learned it. Where it differs from this guide, it wins.

**Write to it as you learn:**
- when the user corrects you, praises something, rejects something or explains how they work;
- after studying one of their projects, write what makes their work theirs;
- record a preference only after the user states or confirms it.

Keep each note short, specific and dated, grouped by topic (taste, composition, sound design, mixing, mastering, workflow, dislikes). Update a note when it changes rather than adding a contradicting one, and never store secrets or anything personal beyond musical preferences.
''';

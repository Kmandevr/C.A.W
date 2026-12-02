# Handoff

Commit: e64eb4e
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 1.2.0, performance first (owner, 2026-11-27): every instrument and effect cheaper, same sound; play-ahead
that sounds and behaves like live, recomputing only what changed; nothing changes on its own for load (suggestions on
the Performance page instead). Claude merges and releases; asks the owner only about UI looks, one question at a time.

## Done and verified
- Released: alpha.11 (#309) per track; alpha.12 (#310) Performance page, live-first Benchmark, no shedding (API 51);
  alpha.13 (#311) routed/keyed/modulated tracks ahead in groups; alpha.14 (#312) per-device stages (API 52) and the
  ahead thread's core in `caw_audio_threads`; alpha.15 (#313) modulated groups form once, a modulation race fixed,
  the Benchmark check edits mid-step (API 53). Each PR's CI green, assets checked.
- Owner's S22+ Benchmark on alpha.12 (scratchpad bench-alpha12.json): live costs 3.5-6x DSP per frame, the AAudio
  callback on little/mid cores at 1.1-1.8 GHz, the DSP worker on the prime core; play-ahead is the fix.
- Owner decisions of 2026-12-01 are in AutoStacc-Hub docs/caw/decisions.md (per track, jumps, mute, behind-playhead
  cache, Performance page, Benchmark live first, modulators read the tempo map: yes).

## Open
- Not built: stages inside instruments, stages for groups, followers ahead, plug-ins and MIDI out ahead, jumps.
- Owner: the underrun hold-off; a Full Benchmark on alpha.15 (the ahead thread's fast_share, ahead_tracks).
- Usage is tight (7-day warning): one agent at a time.

## Next
1. From AutoStacc-Hub docs/caw/play-ahead-plan.md: stages for groups and inside instruments, followers ahead,
   parked copies and jumps, behind-playhead cache, third-party plug-ins ahead, MIDI out ahead, Undo-delete restore.
2. Paused work saved in the Hub's caw-wip/: G5 op undo, receives/Split rack, drum multi-out; 1.1.4 screens wait on
   Hub #35.

## Read first
- `docs/engine.md` (Play-ahead), `docs/decisions.md`, `docs/app.md` (Performance page, Benchmark)

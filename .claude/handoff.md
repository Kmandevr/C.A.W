# Handoff

Commit: dada249
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 1.2.0, performance first (owner, 2026-11-27): every instrument and effect cheaper, same sound; play-ahead
that sounds and behaves like live, recomputing only what changed; nothing changes on its own for load (suggestions on
the Performance page instead). Claude merges and releases; asks the owner only about UI looks, one question at a time.

## Done and verified
- 1.1.3-alpha.11 (#309): play-ahead per track, the live pass. alpha.12 (#310): Performance page, live-first
  Benchmark, shedding off (C API 51); every check on the PR green; release v1.1.3-alpha.12 has its APK and Windows zip.
- Owner decisions of 2026-12-01 are in AutoStacc-Hub docs/caw/decisions.md (per track, jumps, mute, behind-playhead
  cache, Performance page, Benchmark live first, modulators read the tempo map: yes).

## Open
- Routed/keyed/modulated play-ahead: worktree `.claude/worktrees/pa-routed` (branch pa-routed, from 7034e29), audio
  review fixes in 0b07520, modulators on the tempo map b3adb4b, transport LFOs ahead fdb9653, TSan 1ae194b; the agent
  is finishing (followers, full ctest). Backed up to the Hub branch caw-wip/in-flight/pa-routed.diff.
- Owner: the underrun hold-off (Hub open-questions), Benchmark details (dropout = over budget? Quick length).
- Phone data: the owner's next Benchmark and Medusa run on alpha.12.

## Next
1. When pa-routed reports: merge Main into it, audio-reviewer + code-reviewer, PR, release alpha.13.
2. Then from AutoStacc-Hub docs/caw/play-ahead-plan.md: per-device stages, parked copies and jumps, behind-playhead
   cache, third-party plug-ins ahead, MIDI out ahead, Undo-delete restore; restart/edit in the Benchmark's check.
3. Paused work saved in the Hub's caw-wip/: G5 op undo, receives/Split rack, drum multi-out; 1.1.4 screens wait on
   Hub #35.

## Read first
- `docs/engine.md` (Play-ahead), `docs/decisions.md`, `docs/app.md` (Performance page, Benchmark)

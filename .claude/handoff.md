# Handoff

Commit: d7d3587 on Main. 1.1.3 maintenance and groundwork merged on 2026-11-27: #288 changelog per change, #289
`scripts/worktree-tidy.js`, #290 and #293 per-build reference suites (`nightingale_overlap`, `curlew_tails`,
`stress_chaotic`; `x64_clang` for the ThreadSanitizer job), #291 `caw_collab` (G3), #292 stable instance ids (G1, G2);
Hub #34 marks G1-G3 built. 1.1.3-alpha.7 released 2026-11-27 (#294; app.yml run 46013321866). This branch: the release's log line. The owner (2026-11-26): Claude merges and
releases when ready, and takes its own recommended option for any question (docs/decisions.md). A 5-hourly
scheduled wake-up resumes this session. Standing rules: `.claude/rules/done.md`, docs/decisions.md 2026-11-25.
This session may push only `ccr-bd7ac4df-86w0bh` (in both repositories): bring agents' worktree commits onto it.

## Goal
Finish 1.1.3, then 1.1.4 (automation choices and VCA groups #210, receives/parallel/multi-out #217, MIDI out and
clock #211).

## Done and verified
- alpha.6: Curlew variants 6-8 (piccolo G5-A7, oboe B3-F6, tuba B1-D4), bassoon not built (decisions.md); all CI
  green on dd8846b and a10b18d.

## Open
- Owner: Hub #33 (rear Antiphonal stops, where the rock organ lives); otherwise my recommendations stand.

## Next
1. **Performance first (owner, 2026-11-27).** Done and released: the speed pass (1.1.3-alpha.8, #302) and play-ahead,
   on by default (1.1.3-alpha.9, #304, #305; docs/engine.md Play-ahead, A10). Next: the owner runs the Benchmark and
   Medusa unfrozen on the S22+ with alpha.9 (read ahead_underruns, ahead_load, mix_pooled_pct, util_clamp). Open:
   the Stop tail after the fade (not bit-exact), the 30/60 s underrun hold-off for the owner to confirm (Hub
   open-questions), the two-part CPU meter's look (UI, owner), adaptive ring depth, folders ahead, and tightening the
   provisional Arm64/Windows cost ceilings from CI's bench numbers.
2. **Paused (resume after the performance pass), saved for good as patches in AutoStacc-Hub `main`, `caw-wip/` (its README names each base commit; also local WIP commits in worktrees):** G5 op undo
   (`.claude/worktrees/collab-g5`, the review's seven fixes half done on 3ea0c4f), receives/@none/Split rack
   (`routing-receives-split`, started), drum multi-out (`drum-multi-out`, not started). #217 design: receives are a
   view over sends, `output: "@none"`, an `org.caw.rack.split` rack, drum out2..9 as route taps with a child layer
   `source`; choices taken: split modes full/LR/MS, children pre the drum fader, child latency compensated.
3. 1.1.4 screens wait on Hub #35 questions 1-9. Then G6, #217, 1.1.4 release.

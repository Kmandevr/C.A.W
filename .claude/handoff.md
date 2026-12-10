# Handoff

Commit: e201a79 on ccr-bd7ac4df-86w0bh (PR #361 open; Main = f47d0e1, #359; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it from origin/Main after a merge)

## Goal
C.A.W to 2.0 in the owner's order (Hub docs/caw/roadmap.md; night's order in Hub docs/caw/decisions.md). Now: 1.1.4 (collab, AI member), 1.1.5 (plug-in hosting), then the UI rework. Owner's S22+ test 2026-12-11 needs #361 (Play together). Ask the owner only about UI looks.

## Done and verified
- #361: AI tools fixes, G4/G5 ops and undo, Play together; App CI green. Arm64 cost rows over ceilings fixed by per-CPU-model CI ceilings (owner approved 2026-12-10; `kRunnerCeilings`, `CAW_RUNNER_CPU`; #362), pushed as e201a79, CI running.
- Local branch next-pr (worktree .claude/worktrees/next-pr, on 0ee1285; not pushed): idle CPU (silent work skipped bit for bit, idle threads sleep), little-core offload (A14), collab re-announce fix (#360), offload test fix, export gap fix (C API 58: renders borrow the live engine's loaded components; allow-list, withhold on Block, offline Isolated host cap 8; audio, security and code reviews passed, two rounds), plug-in hosting C2 (Isolated CLAP/VST3 in caw_plugin_host). Docs checks pass, flutter analyze clean; full engine ctest re-running in scratchpad/next-build.

## In progress
- Merge #361 when green (squash), recreate the session branch from origin/Main, put next-pr's commits on it, open the next PR (Closes #360), subscribe.
- Owner 2026-12-10: "if clap and VST support is built you should be able to use it": an agent turns CLAP/VST3 and Isolated hosting on in every build (worktree hosting-on, from next-pr); integrate after its report (licences checked, Android status reported).

## Next
1. Plug-in device page (look decided: plug-in UI plus C.A.W grouped-controls fallback, "Plug-in UI | C.A.W" toggle).
2. Alpha release.

## Open
- **Owner questions:** export voice cap (8 against playback's 32; left at 8); close the stopped output stream sooner than 30 s; the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap by ear; MIDI note effects; VCA fader trim; the small-clip edge gesture; the edit menu vs the ring setting; C2: partial loads of a file's plug-ins, notes/MIDI to isolated instruments.
- **Issues:** #362 (per-model ceilings; other runner models unknown), #363 (play-ahead clip edit test on Main), #360 (fix in next-pr).
- CI lessons: release notes ≤ 8000 characters; the handoff needs "Done and verified" and ≤ 40 lines; timing tests must not depend on host scheduling (offload test fixed with a test-only timing scale).

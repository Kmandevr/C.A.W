# Handoff

Commit: 8a0f7fb
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 1.2.0, performance first (owner, 2026-11-27). Claude merges and releases. Claude asks the owner only about UI looks, one question at a time. The owner delegated every open question (2026-12-02).
The current plan ends 11 Dec 2026 (owner, relayed 2026-12-02). Ship finished, released work in the order in AutoStacc-Hub docs/caw/decisions.md ("the current plan ends on 11 December"), and leave the project resumable.

## Done and verified
- alpha.19 (#319) merged 2026-12-03 as 7fe6671 with every check green (a re-run for two runner CPU ceilings and a cancelled slow shard); its release build was dispatched (check the assets). It includes the drop echo fix: a drop forgets what the producer rendered past the last frame heard (`AheadTrack::unheard`).
- This branch (Main 7fe6671 plus the earlier branch history merged in, no force push): several play-ahead producers (a test turn counts once every thread has turned) and the RAM budget (C API 54), with the code and audio reviews' fixes: Auto split play-ahead half up to 256 MB, plug-ins 20 %, the engine the rest, default total at least 1600 MB so the asset store keeps 1 GB; a resize allocates every ring before publishing; a ring swaps only while Free and not `serving`. Local: play_ahead 93/93, full ctest 31/31 (combined build), flutter analyze clean, RAM budget and settings tests pass. The Rook every-control case is split per kind (shard 10 was 49 min).

## Open
- The owner's lasting "echo" on 1.1.3-alpha.18 is not reproduced (scratchpad echo probe, Medusa older copy, forced stalls). Asked the owner for the project, its effects, the underrun count and a recording. Side lead: with play-ahead off, a jump to step 0 on that project renders ~15 dB quieter for 250 ms than its real start.
- Issues: #316 (first-callback timing test at its ceiling), #317 (a jump while playing clicks: no fade-out). CI's Linux x64 runner tripped three different CPU ceilings on 2026-12-03 (Duck, Preen Denoise, the first-callback ratio).
## Next
1. CI and an audio/code review of this branch's PR, merge, then the remaining 1.1.3 items: background re-render after an edit and time-ranged invalidation; then 1.1.3 final before 11 Dec.
2. Back up unmerged worktrees with the scratchpad safety-push loop (Hub caw-wip/in-flight); the merge113, pa-multi and ram-budget worktrees are on this branch now and can go.

## Read first
- `docs/engine.md` (Play-ahead), `docs/app.md` (Back, Motion and shape), AutoStacc-Hub docs/caw/decisions.md (2026-12-02 entries)

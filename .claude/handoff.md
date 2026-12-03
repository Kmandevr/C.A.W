# Handoff

Commit: 8a0f7fb
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 1.2.0, performance first (owner, 2026-11-27). Claude merges and releases. Claude asks the owner only about UI looks, one question at a time. The owner delegated every open question (2026-12-02).
The current plan ends 11 Dec 2026 (owner, relayed 2026-12-02). Ship finished, released work in the order in AutoStacc-Hub docs/caw/decisions.md ("the current plan ends on 11 December"), and leave the project resumable.

## Done and verified
- Released through alpha.17. alpha.18 (#318: cut corners, `SurfaceSlide` motion, `EdgeFade`, the folder button) merged 2026-12-02 as 206343c with every check green; its release build was dispatched (check the assets).
- alpha.19 (#319, open): play-ahead history (~17.6 s per ring, 256 MB), faster play-ahead after a seek, ring pages written ahead, the third audio review's fixes (`engine/src/engine_ahead_group.cpp` deep-ring retry, `engine/src/engine_ahead.cpp` starved hand-back and split floor), the sanitizer-only gating of the seek and moving-knob tests. Local Release ctest 31/31.
- On #319 too: a drop (jump while playing) now forgets what the producer rendered ahead (`engine/src/engine_ahead_return.cpp`, test `play_ahead_jump_never_plays_an_echo_of_a_note_not_heard`, failed before, passes after; play_ahead 89/89). Audio review and full ctest were running.

## Open
- The modulated-start test's sanitizer-only slowness (57 callbacks on one CI run, then green) is unexplained. The test now prints how its tracks went ahead.
- Issues: #316 (first-callback timing test at its ceiling), #317 (a jump while playing clicks: no fade-out).
- The owner's lasting "echo" on 1.1.3-alpha.18 (clears, only sometimes, on a jump to the start) is not reproduced: the scratchpad echo probe on their older project gives the same bits over 40 s, and forced stalls (`STALL=period,len` env) give only the expected cut-out and restart. Asked the owner for the project, its effects, the underrun count and a recording. Side lead: with play-ahead off, a jump to step 0 on that project renders ~15 dB quieter for 250 ms than its real start.
- Several producers (pa-multi): `play_ahead_several_producers_play_the_live_bits` underruns about 1 run in 15; an agent is finding the race. Do not merge before it is fixed.
## Next
1. Merge #319 when green and release alpha.19.
2. Items 3-6 of the jumps brief (background re-render after an edit, time-ranged invalidation, several producers, RAM budget bar with the owner's look), then 1.1.3 final before 11 Dec. Back up unmerged worktrees with the scratchpad safety-push loop (Hub caw-wip/in-flight).

## Read first
- `docs/engine.md` (Play-ahead), `docs/app.md` (Back, Motion and shape), AutoStacc-Hub docs/caw/decisions.md (2026-12-02 entries)

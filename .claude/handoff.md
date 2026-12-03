# Handoff

Commit: 4a3f977
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 1.2.0, performance first (owner, 2026-11-27). Claude merges and releases. Claude asks the owner only about UI looks, one question at a time. The owner delegated every open question (2026-12-02).
The current plan ends 11 Dec 2026 (owner, relayed 2026-12-02). Ship finished, released work in the order in AutoStacc-Hub docs/caw/decisions.md ("the current plan ends on 11 December"), and leave the project resumable.

## Done and verified
- alpha.19 (#319) merged 2026-12-03 as 7fe6671 with every check green (a re-run for two runner CPU ceilings and a cancelled slow shard); its release build was dispatched (check the assets). It includes the drop echo fix: a drop forgets what the producer rendered past the last frame heard (`AheadTrack::unheard`).
- #320 merged 2026-12-03 as 4a3f977 (every check green after one re-run of sanitizer shard 11): several play-ahead producers and the RAM budget (C API 54), with both reviews' fixes, and a group forms only over rings of one history length. Shard 11's `play_ahead_seek_goes_ahead_again_at_once_on_a_slow_callback` miss was not reproduced under a local ASan build: one producer and three recover alike (2-13 callbacks starved on one core), so likely a starved runner.
- Time-ranged invalidation (branch `tri`, worktree .claude/worktrees/tri, not pushed; backed up hourly to Hub caw-wip/in-flight): an edit past a track's frontier is taken by the producer between chunks instead of draining. Commits 226ab24 and 2c40315 (code and audio review fixes, 5 new tests). "Background re-render after an edit" is met from the playhead forward (10 ms quiet); history re-render behind the playhead stays [Not built] for 1.1.4.
## Open
- The owner's lasting "echo" on 1.1.3-alpha.18 is not reproduced (scratchpad echo probe, Medusa older copy, forced stalls). Asked the owner for the project, its effects, the underrun count and a recording. Side lead: with play-ahead off, a jump to step 0 on that project renders ~15 dB quieter for 250 ms than its real start.
- Issues: #316 (first-callback timing test at its ceiling), #317 (a jump while playing clicks: no fade-out). CI's Linux x64 runner tripped three different CPU ceilings on 2026-12-03 (Duck, Preen Denoise, the first-callback ratio).
## Next
1. The tri agent is fixing the audio review of 2c40315: a refused length edit at the old loop end re-attacks held notes (decide the offer before planTrack mutates), and a Lead refusal can read an empty ring. Then a final audio review, rebase tri onto Main 4a3f977, open its PR, merge, release alpha.20.
2. 1.1.3 final (version PR steps) before 11 Dec; what is unfinished moves to 1.1.4 with notes.
3. Disk is tight (~3 GB): keep one build at a time, delete it after.

## Read first
- `docs/engine.md` (Play-ahead), `docs/app.md` (Back, Motion and shape), AutoStacc-Hub docs/caw/decisions.md (2026-12-02 entries)

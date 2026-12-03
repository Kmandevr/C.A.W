# Handoff

Commit: 19065c2
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 1.2.0, performance first (owner, 2026-11-27). Claude merges and releases. Claude asks the owner only about UI looks, one question at a time. The owner delegated every open question (2026-12-02).
The current plan ends 11 Dec 2026 (owner, relayed 2026-12-02). Ship finished, released work in the order in AutoStacc-Hub docs/caw/decisions.md ("the current plan ends on 11 December"), and leave the project resumable.

## Done and verified
- alpha.19 (#319, 7fe6671) and its release; #320 (4a3f977): several producers and the RAM budget (C API 54); alpha.20 (#321, 19065c2, all checks green, release dispatched 07:46 UTC 2026-12-03): edits past the frontier keep a track ahead (three rounds of code and audio review), the version, the four version goldens, and #322's diagnostics. Every 1.1.3 item in the plan is in: background re-render after an edit (from the playhead forward), time-ranged invalidation, several producers, the RAM budget bar. History re-render behind the playhead stays [Not built] for 1.1.4.

## Open
- The owner's lasting "echo" on 1.1.3-alpha.18 is not reproduced (scratchpad echo probe, Medusa older copy, forced stalls). Asked the owner for the project, its effects, the underrun count and a recording. Side lead closed (2026-12-03, Main with the jump fade, play-ahead off): a jump back to step 0 is 15-23 dB quieter than a fresh start for about 250 ms, then within 1 dB. It is the tracks' dynamics carrying their state over the jump (the multiband, the tremolo's and trance gate's envelopes, their releases 150-350 ms): without the multiband the dip halves. Expected behaviour (nothing resets a device's state on a jump), not play-ahead, and not an echo.
- Issues: #316 (fixed in this branch's PR). CI's Linux x64 runner tripped three different CPU ceilings on 2026-12-03 (Duck, Preen Denoise, the first-callback ratio).
## Next
1. #317 merged (#323); 1.1.3-alpha.21 (build 37, the jump fade) released 2026-12-03; #324's hardening merged (#327; sanitizer shards back to two variants at a time, docs/decisions.md). This branch's PR fixes #316 (the first-callback test against the loop's start): merge when green.
2. #322 (sanitizer seek test: the group's measured cost under ASan splits it by design; reasons in #322) awaits the owner's go-ahead on the sanitized-only test change; it failed on #320, #321 and #323 (passed on #323's one re-run).
3. 1.1.3 final (version PR steps, `node scripts/changelog-join.js 1.1.3 <date>`) before 11 Dec, after the owner has had alpha.21; unfinished items go to 1.1.4 with notes.
4. Disk is tight (~3 GB): one build at a time, deleted after. A 3.5 GB folder of downloaded sample libraries sits in /tmp/claude-0/-home-user-C-A-W/.../scratchpad/dl (from 2026-11-24, re-downloadable).

## Read first
- `docs/engine.md` (Play-ahead), `docs/app.md` (Back, Motion and shape), AutoStacc-Hub docs/caw/decisions.md (2026-12-02 entries)

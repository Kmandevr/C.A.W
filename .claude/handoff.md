# Handoff

Commit: 2781dba (Main = #358; 1.1.4-alpha.7 released 2026-12-09; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it with a normal push after a merge deletes it)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md; the night's order is in Hub docs/caw/decisions.md "2026-12-09: The night's order"). Now: finish 1.1.4 (live collaboration, the AI member), then 1.1.5 (plug-in hosting), then the UI rework. Deadline 2026-12-11: the AI collaborator on the S22+ over mobile data. Ask the owner only about UI looks.

## Done and verified
- UI audit, Measure (#352); kit value field and one edit menu (#353; no screen uses them yet).
- Session text chat, protocol 1.2, the AI's caw_chat_read/caw_chat_send (#354).
- Scheduled play start, C API 56 `caw_engine_play_at_time` (#355).
- G10 (#356): caw_bench mode 603; a project update marks only changed components. The swap callback went from 3-5x to about 1x a normal one, bit-identical, with 38/38 CI checks and local ctest 31/31 passing. CI's Android arm64 row: typical edit control 1.5-1.9 ms, so `caw_engine_set_layer` stays an unbuilt proposal (engine-performance.md A12).
- Hub: collaboration design G1-G17 built (G4, G5 partly); chat and E1 now built.

## In progress
- 1.1.5 plug-in hosting wiring (B4; split in Hub plugin-hosting-plan.md). A1+A2 merged (#358). B1 (plugin_loader, C API 57; worktree b4-loader) and B2 (Isolated loading; worktree b4-isolated) built, reviewed, their builders fixing the review findings. Then merge both, one PR, merge when green.
- Recorded for stage C (before hosting ships): plug-in restart requests rebuild the chain; export engines see hosted plug-ins; play-ahead waits on the worker (C1); plug-ins inside the host (C2).

## Next
1. Play together's session side waits on the owner (does it stay in 1.1.4?).
2. After B: stage C1/C2, then B5 (Android host), B6 (Windows sandbox); B10 screens need the owner's looks.

## Open
- **Owner questions:** the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap by ear; MIDI note effects; VCA fader trim; the small-clip edge gesture; the edit menu vs the ring setting; whether play together stays in 1.1.4; the scheduled start's device-latency limit (up to about 1.3 ms).
- **Known:** collab_net_transport "never welcomed" is flaky on CI; the sample browser's search field can't take Space.
- CI lessons 2026-12-09: the crow sleeps 2-5 am (goldens fix its clock); sanitizer play-ahead bounds are measured; Arm64 cost ceilings can read 5-20 % high; release notes ≤ 8000 characters; the handoff needs "Done and verified" and ≤ 40 lines; an automation table handed back unchanged must not count as a swap (caw_rt_tests' first-callback-after-Play check).

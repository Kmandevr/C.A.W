# Handoff

Commit: 6622490 (Main, #371) on ccr-bd7ac4df-86w0bh; Flutter in the scratchpad's fl/flutter/bin (needs GIT_CONFIG safe.directory=*)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it from origin/Main after a merge)

## Goal
C.A.W to 2.0 in the owner's order (Hub docs/caw/roadmap.md; night's order in Hub docs/caw/decisions.md). Now: 1.1.5 (plug-in hosting, more formats), then the UI rework. Ask the owner only about UI looks.

## Done and verified
- #365 hosting everywhere, #367 effect browser (API 59), #368 offload late check, #369 exports (API 60), #370 plug-in restarts, #371 test fixes (#363).
- Formats researched and recorded (docs/decisions.md 2026-12-10; Hub decisions: one entry per plug-in across formats).
- #251: the Auto camera keeps a shot's keyframes (music_video_edit_test passes).

## In progress
- LV2 hosting in worktree .claude/worktrees/lv2-hosting (builder agent): per-format loader interface first, serd-only TTL model under scan/, trust hash over binary + TTL, "lv2." ids ≤ 256 bytes, vendor in load results; app/lib/model/plugin_versions.dart groups formats (CLAP > VST3 > LV2, fallback when unstable). Then audio/security review, PR.

## Next
1. AAP (Android plug-ins) after LV2, its exchange off the audio thread like Isolated.
2. Plug-in device page, version drop-down, unload, restart reasons (looks are the owner's).
3. Alpha release.

## Open
- **Owner questions:** VST2 via the BSD-3 clean-room headers (nothing built); how a CLAP file gets into the app on Android; export voice cap (8); stopped-stream close at 30 s; the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap; MIDI note effects; VCA trim; small-clip edge gesture; edit menu vs ring; C2 partial loads, notes/MIDI to isolated instruments.
- **Issues:** #362 (other runner models unknown), #271, #322.
- CI lessons: release notes ≤ 8000 characters; the handoff needs "Done and verified" and ≤ 40 lines; timing tests must not depend on host scheduling.

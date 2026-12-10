# Handoff

Commit: 054b2f8 (plugin-restart PR) on ccr-bd7ac4df-86w0bh above Main 213c006 (#369); Flutter in the scratchpad's fl/flutter/bin (needs GIT_CONFIG safe.directory=*)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it from origin/Main after a merge)

## Goal
C.A.W to 2.0 in the owner's order (Hub docs/caw/roadmap.md; night's order in Hub docs/caw/decisions.md). Now: 1.1.5 (plug-in hosting), then the UI rework. Ask the owner only about UI looks.

## Done and verified
- #365 hosting in every build, #367 plug-ins in the effect browser (C API 59), #368 isolation timing ctest + offload late check, #369 plug-ins in exports (C API 60; also the export-queue test race that turned Main's Dart 4/4 red).
- plugin-restart: CLAP request_restart and VST3 kIoChanged/kReloadComponent acted on behind `ProcessGate`; audio review findings 1,3,5,6,7 fixed (2 is a known click, documented; 4 holds: restarts only from idle work, lent instances only at settle). Merged with #369 locally: loader 31/0, vst3 23/0, clap 17/0, caw_tests export/lent/withh/foreign/plugin/process_gate all pass (Release); ASan/UBSan and TSan passed before the merge.

## In progress
- PR for plugin-restart: watch CI, squash-merge when green.

## Next
1. Android: a way to bring a CLAP file into the app's plug-ins folder (Files import; look is the owner's).
2. Plug-in device page ("Plug-in UI | C.A.W" toggle, decided), unloading from the app, restart reasons shown in the app.
3. Alpha release.

## Open
- **Owner questions:** how a CLAP file gets into the app on Android; export voice cap (8, left); stopped-stream close at 30 s (left); the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap; MIDI note effects; VCA trim; small-clip edge gesture; edit menu vs ring; C2 partial loads, notes/MIDI to isolated instruments.
- **Issues:** #362 (other runner models unknown), #363 (play-ahead clip edit test on Main).
- CI lessons: release notes ≤ 8000 characters; the handoff needs "Done and verified" and ≤ 40 lines; timing tests must not depend on host scheduling.

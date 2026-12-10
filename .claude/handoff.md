# Handoff

Commit: 6e1cf3a on ccr-bd7ac4df-86w0bh above Main f51bbe9 (#364); hosting PR being opened; Flutter /opt/fl/flutter/bin
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it from origin/Main after a merge)

## Goal
C.A.W to 2.0 in the owner's order (Hub docs/caw/roadmap.md; night's order in Hub docs/caw/decisions.md). Now: 1.1.5 (plug-in hosting), then the UI rework. Owner's S22+ test 2026-12-11 needs Play together (merged, #361). Ask the owner only about UI looks.

## Done and verified
- #361 merged (AI tools fixes, G4/G5, Play together, per-CPU-model CI ceilings #362). #364 merged (idle CPU, little-core offload, collab re-announce #360, export gap C API 58, Isolated CLAP/VST3 C2); all checks green.
- Session branch: plug-in hosting and the isolated host on by default on every platform (owner 2026-12-10 "if clap and VST support is built you should be able to use it"), with review fixes (Android syscalls by API level, Trusted→Isolated revocation, real-host test). Verified: Linux Release and ASan ctest, NDK and MinGW cross-builds, flutter analyze clean, Flutter tests 64 passing, docs-test --strict passes.

## In progress
- Hosting PR: watch the first Windows (clang-cl) and Android packaging checks in CI; squash-merge when green (owner's standing permission).

## Next
1. Plug-in screens: add a plug-in (look not yet decided: ask the owner) and the device page ("Plug-in UI | C.A.W" toggle, decided).
2. Alpha release.

## Open
- **Owner questions:** how adding a plug-in looks; Isolated with periods over 512 frames plays dry (warn, or add a delay); export voice cap (8, left); stopped-stream close at 30 s (left); the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap; MIDI note effects; VCA trim; small-clip edge gesture; edit menu vs ring; C2 partial loads, notes/MIDI to isolated instruments.
- **Issues:** #362 (other runner models unknown), #363 (play-ahead clip edit test on Main).
- CI lessons: release notes ≤ 8000 characters; the handoff needs "Done and verified" and ≤ 40 lines; timing tests must not depend on host scheduling.

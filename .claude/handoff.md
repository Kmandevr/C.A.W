# Handoff

Commit: 2e18f4b on ccr-bd7ac4df-86w0bh above Main 405ad5b (#365); plug-in listing PR; Flutter /opt/fl/flutter/bin
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it from origin/Main after a merge)

## Goal
C.A.W to 2.0 in the owner's order (Hub docs/caw/roadmap.md; night's order in Hub docs/caw/decisions.md). Now: 1.1.5 (plug-in hosting), then the UI rework. Owner's S22+ test 2026-12-11 needs Play together (merged, #361). Ask the owner only about UI looks.

## Done and verified
- #361, #364, #365 merged. #365 put plug-in hosting and the Isolated host in every build; Main's first APK and Windows app passed the host-packaging check (APK on its re-run after a Maven Central 429).
- Branch plugin-list (on the session branch): installed CLAP/VST3 plug-ins in the effect browser like built-ins (owner 2026-12-10), trust sheet on first add, project reload, idle pump only while used and in the foreground, Isolated-over-512 warning, C API 59 `caw_engine_load_plugin_expect` (security review: the approved hash reaches the engine). Code review findings 1-9 fixed. Verified: full flutter test 4229 pass, analyze clean, engine ctest all pass but #366 (a timing control under load), docs-test --strict passes.

## In progress
- PR for plugin-list: watch CI, squash-merge when green.

## Next
1. Android: a way to bring a a CLAP file into the app's plug-ins folder (Files import; look is the owner's).
2. Plug-in device page ("Plug-in UI | C.A.W" toggle, decided), unloading from the app, plug-ins in exports.
3. Alpha release.

## Open
- **Owner questions:** how a a CLAP file gets into the app on Android; export voice cap (8, left); stopped-stream close at 30 s (left); the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap; MIDI note effects; VCA trim; small-clip edge gesture; edit menu vs ring; C2 partial loads, notes/MIDI to isolated instruments.
- **Issues:** #362 (other runner models unknown), #363 (play-ahead clip edit test on Main).
- CI lessons: release notes ≤ 8000 characters; the handoff needs "Done and verified" and ≤ 40 lines; timing tests must not depend on host scheduling.

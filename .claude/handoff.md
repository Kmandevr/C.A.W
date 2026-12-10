# Handoff

Commit: 9ac43f2 (Main, #377) on ccr-bd7ac4df-86w0bh; Flutter at /opt/fl/flutter/bin (needs GIT_CONFIG safe.directory=*)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it from origin/Main after a merge)

## Goal
C.A.W to 2.0 in the owner's order (Hub docs/caw/roadmap.md). Now: the UI rework over every screen (owner, 2026-12-10: "I mean to look at everything"; Hub docs/caw/ui-audit.md), on the approved kit mockup (artifact "C.A.W control kit"). Ask the owner only about UI looks.

## Done and verified
- #375 startup test, #376 LV2 hosting + identity v2 + review fixes (API 61), #377 App settings on the kit (0 targets under 48 dp).
- Owner answers: Arrange toolbar on a phone keeps tools, View, Mixer, ⋮ More (Hub decisions 2026-12-10).

## In progress (worktrees from b37f761, builder agents, not pushed)
- .claude/worktrees/ui-addfx (4bfa795+): effect browser on the kit. Owner additions: effects first, instruments first on a track with no instrument, sort (Suggested, Name, Kind); titles are the bare name ("Bittern"), common names are tags; user tags on plug-ins (app state, shared across formats); automatic tags from VST3 categories, LV2 classes, CLAP features once loaded (never load to read tags).
- .claude/worktrees/ui-transport: transport at 48 dp, one Tempo and timing panel; BPM boost/turntable only if the engine already has a temporary rate. Also: project menu "Settings…" → "App settings…" in shell.dart.

## Next
1. One PR per area after each builder reports (screenshots to the owner first).
2. Then the Arrange toolbar, Files, menus (one edit menu), every other screen; MIDI effects screen; AAP; plug-in device page and version drop-down (looks are the owner's).

## Open
- **Owner questions:** VST2 via BSD-3 headers; Isolated instruments; UI audit questions 2–6; export voice cap; 30 s stream close; 808 attack; swing snap; VCA trim; C2 partial loads.
- The scratchpad's main-build/libcaw.so is API 59: use addfx-build/libcaw.so for engine tests.
- CI lessons: timing tests must not depend on host scheduling (startup reveal, collab door, roll tap fixed today).

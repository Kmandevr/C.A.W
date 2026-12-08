# Handoff

Commit: 4c4c7f4 on the branch; Main 63b2730 (Main: #339 G15, #340 G16, #341 G17, #342 collab telemetry; Telemetry #1 merged, NOT deployed; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories; restart it from Main after each merge, never force-push)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md, 2026-12-03): 1.1.4 live collaboration (phone hosting, bring-your-own AI), 1.1.5 plug-in hosting, 1.1.6 the Benchmark update and the headless engine, then 1.1.7-1.1.9. Claude merges and releases; asks the owner one question at a time, and always about UI looks.
## How to work (owner, 2026-12-03, to cut usage)
The main session coordinates only: plan, merge, record decisions, keep this file. Each sizeable piece goes to a sub-agent in its own worktree with a self-contained brief; only results come back. Refresh this file and compact at every merged PR. Don't spend turns re-reading state while CI runs.

## CI durations (measured 2026-12-03; schedule one wake-up near the expected end, check once more if late)
- app.yml on a PR about 7 min; engine.yml on a PR about 60 min (Arm64 about 25); app.yml release dispatch about 10 min.
- Sub-agents: routine work (docs, merges, version bumps, CI fixes) on Sonnet; engine, real-time, design and risky reviews on the strongest model.

## Done and verified
- Main: 1.1.3-alpha.22; #333 (G5, G9, G12); #334 (G6, G13, G14 + 10 security fixes); 1.1.4-alpha.1 released; #336 (G8, 15 review fixes).
- #337 G7, swipe-close, notification silence, MEDIA audio; #338 1.1.4-alpha.2; #339 G15 (LAN host refuses non-Wi-Fi, NSD flood limits; 2 security rounds).

## Owner decisions 2026-12-03 (recorded in AutoStacc-Hub docs/caw/decisions.md, ad23a10 / c4c61e9 on its ccr branch)
- UI: no mockup; fit the theme, all settings visible but digestible. Bring-your-own AI = a prompt the user pastes into their own AI.
- Copies: only the host and people explicitly granted one keep the song. Rights configurable per session: All rights reserved by owner (default, notice to joiners), Shared with credit, Each keeps own parts; this sets save/export rules.
- Telemetry: nothing of the song; session counts, device types, collaboration diagnostics (change C.A.W-Telemetry PLAN.md in the same session).
- Away (owner): raise Arm64 cost ceilings only (overshoot + margin, documented); release 1.1.4-alpha.N after each merged batch (collab UI hidden until done); if usage runs low, merge what's built first, then G15, then UI.

## In flight
- #343 merged by the owner (2026-12-04) + owner commits switching CAW_COLLAB on in app.yml's release builds; Main then red (flag test, sanitizer stress ramp) and the owner-made v1.1.4-alpha.3 release has no assets (title says 1.1.3-alpha.10).
- Fix on the branch (4c4c7f4, pushed): flag test checks only the two release builds pass it; stress ramp at 12 kHz under sanitizers; docs; changes/live-collaboration.md. PR creation denied by the classifier: owner opens it. Then merge, version PR 1.1.4-alpha.4 (alpha.3 tag taken), release.
- B3 (caw_plugin_host + IsolatedProcessor) on local worktree branch b3-host (head b8fbac9): review done, all 9 findings fixed, engine.yml builds CAW_ISOLATED_HOST=ON; 31/31, TSan/ASan 29/29. Merge into the session branch after the fix PR merges (only ccr may be pushed).

## Next
1. 1.1.5 batches (Hub plugin-hosting-plan.md "Build batches"): B3 host exe + IsolatedProcessor next, then B7 CLAP, B9 scan policy; B2 needs the owner's phone. One agent at a time (usage warning).
2. Owner questions: AI-prompt interface; peers' device types; removed assets served?; relay deploy (Telemetry #1 merged, not deployed); credit-mode copy after role change; how refused edits / reconnecting should look.
- Owner action: Play Console connectedDevice declaration; a two-device test of Windows discovery.

## Open
- Echo: appears after voice typing in another app, fades out by itself, survives swipe-away, not always force-stop; Rook measured clean. Likely phone audio processing; #337 switches to MEDIA and logs the audio mode. Owner to try: Sound → Battery and back while it echoes.


## Read first
- AutoStacc-Hub docs/caw/collaboration-design.md (Builder steps) and docs/caw/decisions.md (2026-12-03). Usage limit resets 2026-12-08 10:00 UTC.

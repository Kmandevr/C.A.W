# Handoff

Commit: c787c18 (PR #337 open: G7, swipe-close, notification silence, MEDIA audio; Main 2505259 has #334, #335 1.1.4-alpha.1 released, #336 G8)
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
- PR #337 (session branch): G7 revision log (7 review fixes), swipe-away closes, ducks ignored, Silence notification sounds via own AutomaticZenRule (7 security fixes), output MEDIA/MUSIC + input UNPROCESSED (owner chose music), audio mode in route snapshot. Kotlin compiled by an app.yml installables dispatch.

## Owner decisions 2026-12-03 (recorded in AutoStacc-Hub docs/caw/decisions.md, ad23a10 / c4c61e9 on its ccr branch)
- UI: no mockup; fit the theme, all settings visible but digestible. Bring-your-own AI = a prompt the user pastes into their own AI.
- Copies: only the host and people explicitly granted one keep the song. Rights configurable per session: All rights reserved by owner (default, notice to joiners), Shared with credit, Each keeps own parts; this sets save/export rules.
- Telemetry: nothing of the song; session counts, device types, collaboration diagnostics (change C.A.W-Telemetry PLAN.md in the same session).
- Away (owner): raise Arm64 cost ceilings only (overshoot + margin, documented); release 1.1.4-alpha.N after each merged batch (collab UI hidden until done); if usage runs low, merge what's built first, then G15, then UI.

## In flight
- g15-host worktree (from c787c18): G15 LAN discovery + SessionHostService (agent running).

## Next
1. #337 green (engine ~60 min, plus the APK dispatch) → merge → version PR 1.1.4-alpha.2 → release dispatch.
2. Review G15, PR; then G16 presence/blobs, G17 end-to-end test, the AI prompt, the session UI, the telemetry change.

## Open
- Echo: appears after voice typing in another app, fades out by itself, survives swipe-away, not always force-stop; Rook measured clean. Likely phone audio processing; #337 switches to MEDIA and logs the audio mode. Owner to try: Sound → Battery and back while it echoes.

"allowed_warning", resets 2026-12-08 10:00 UTC (get_session rate_limit_info).

## Read first
- AutoStacc-Hub docs/caw/collaboration-design.md (Builder steps) and docs/caw/decisions.md (2026-12-03). Usage limit resets 2026-12-08 10:00 UTC.

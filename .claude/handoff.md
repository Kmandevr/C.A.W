# Handoff

Commit: aa68468 (Main; the version PR 1.1.4-alpha.4 sits on top) (#344 merged: Main fix, B3 isolated host, B7 CLAP, B9 scan; Telemetry #1 merged, NOT deployed; Flutter /opt/fl/flutter/bin)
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
- UI: fit the theme, all settings visible but digestible (2026-12-08: the UI audit's kit, mockup first). Bring-your-own AI = a prompt the user pastes into their own AI.
- Copies: only the host and people explicitly granted one keep the song. Rights configurable per session: All rights reserved by owner (default, notice to joiners), Shared with credit, Each keeps own parts; this sets save/export rules.
- Telemetry: nothing of the song; session counts, device types, collaboration diagnostics (change C.A.W-Telemetry PLAN.md in the same session).
- Away (owner): raise Arm64 cost ceilings only (overshoot + margin, documented); release 1.1.4-alpha.N after each merged batch (collab UI hidden until done); if usage runs low, merge what's built first, then G15, then UI.

## In flight
- Version PR 1.1.4-alpha.4 (alpha.3 tag is the owner's empty release): merge when green, dispatch app.yml installables+release, confirm assets.
- Local branch integ-next (worktree .claude/worktrees/integ-next, not pushed: only the session branch may be) = B8 VST3 + A network groundwork + B port mapping + G MCP AI connector, each security-reviewed and fixed; 602 tests pass. Goes onto the session branch as the next PR after alpha.4.
- Agents in worktrees off integ-next: server-ck (caw-server, pairing, admin protocol, caw-mcp bridge, release assets, GHCR), wire-d (hosting across networks, STUN with consent, join by address, path switching), agent-member (AI as its owner's session member). Merge each into integ-next; security-review server-ck and wire-d.
- Owner priorities (2026-12-08, Hub decisions.md): 1) 1.1.4 AI and server work, 2) 1.1.5 plug-in hosting, 3) the UI rework (Hub docs/caw/ui-audit.md). Screens 1 and 2 need are built to the audit's kit. Kit mockup sent to the owner for review (an artifact from 2026-12-08); build none of the kit before the owner's OK.

## Next
1. After the three agents: Hub plan collab-network-plan.md batches L (live projects on the server), E (relay), N (no-server reach), O (tunnel), M (server engine), H (screens, after the kit OK), J (C.A.W-Telemetry PLAN.md diagnostics).
2. 1.1.5: B4 Isolated loader path; B2 needs the owner's phone.
- Owner action: Play Console connectedDevice declaration; a two-device test of Windows discovery; set the GHCR package public once it exists.

## Open
- Echo: appears after voice typing in another app, fades out by itself, survives swipe-away, not always force-stop; Rook measured clean. Likely phone audio processing; #337 switches to MEDIA and logs the audio mode. Owner to try: Sound → Battery and back while it echoes.

## Read first
- AutoStacc-Hub docs/caw/collab-network-plan.md and docs/caw/decisions.md (2026-12-08 entries).

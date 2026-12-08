# Handoff

Commit: c2e8703 (session branch, PR #347 over Main 45d2a27 = #346; 1.1.4-alpha.4 released; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories; restart it from Main after each merge, never force-push)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md, 2026-12-03): 1.1.4 live collaboration (phone hosting, bring-your-own AI), 1.1.5 plug-in hosting, 1.1.6 the Benchmark update and the headless engine, then 1.1.7-1.1.9. Claude merges and releases; asks the owner one question at a time, and always about UI looks.
## How to work (owner, 2026-12-03, to cut usage)
The main session coordinates only: plan, merge, record decisions, keep this file. Each sizeable piece goes to a sub-agent in its own worktree with a self-contained brief; only results come back. Refresh this file and compact at every merged PR. Don't spend turns re-reading state while CI runs.

## CI durations (measured 2026-12-03; schedule one wake-up near the expected end, check once more if late)
- app.yml on a PR about 7 min; engine.yml on a PR about 60 min (Arm64 about 25); app.yml release dispatch about 10 min.
- Sub-agents: routine work (docs, merges, version bumps, CI fixes) on Sonnet; engine, real-time, design and risky reviews on the strongest model.

## Done and verified
- Main through #346 (1.1.4 combined: network, server, AI connector, agent members, tunnel); 1.1.4-alpha.4 released.

## Owner decisions 2026-12-03 (recorded in AutoStacc-Hub docs/caw/decisions.md, ad23a10 / c4c61e9 on its ccr branch)
- UI: fit the theme, all settings visible but digestible (2026-12-08: the UI audit's kit, mockup first). Bring-your-own AI = a prompt the user pastes into their own AI.
- Copies: only the host and people explicitly granted one keep the song. Rights configurable per session: All rights reserved by owner (default, notice to joiners), Shared with credit, Each keeps own parts; this sets save/export rules.
- Telemetry: nothing of the song; session counts, device types, collaboration diagnostics (change C.A.W-Telemetry PLAN.md in the same session).
- Away (owner): raise Arm64 cost ceilings only (overshoot + margin, documented); release 1.1.4-alpha.N after each merged batch (collab UI hidden until done); if usage runs low, merge what's built first, then G15, then UI.

## In flight (2026-12-08, 20:00 UTC)
- Priority (owner): collaboration and the AI helper finished first; deadline 2026-12-11 for the AI collaborator on the S22+ over mobile data. Plan: AutoStacc-Hub docs/caw/ai-helper-plan.md; decisions there 2026-12-08 (incl. "one way to connect every AI, as the user sees it").
- PR #347 (session branch, head c2e8703): AI screens (kit, Settings › AI, AI helper sheet with "Let an AI in" and one link, permission sheet), the secret link, Origin fix, AI tools (landing rules with the new `structure` category, caw_context, caw_place, caw_render, caw_analyse), Windows play-ahead test fix. Last CI failures fixed (ai_words switch, tests assuming the old "reads" default, dock_shell Export scroll). Merge when green; then dispatch app.yml installables.
- Next: AI tools item 4 (caw_edit_notes, caw_set_clip, caw_set_tempo, caw_set_automation, sends) in app/packages/caw_collab/lib/mcp/more_tools.dart and app/lib/model/ai/ai_actions.dart; item 5 the catalogue coverage test; selected notes in caw_context; render placement undo. Then release 1.1.4-alpha.5 and send the owner phone test steps.
- Later: collab screens (worktree collab-ui; Live session sheet plus Settings › Collaboration), local branches, read-little tools, C++ build tool, own-key chat panel, other members' AIs waiting, plug-ins for the AI.
- UI-pass notes: "Edits and deletes" label now also covers new tracks; Let an AI in from the helper resets a LAN connector to this-device without asking; the help line's text size.

## Next
1. After the three agents: Hub plan collab-network-plan.md batches L (live projects on the server), E (relay), N (no-server reach), O (tunnel), M (server engine), H (screens, after the kit OK), J (C.A.W-Telemetry PLAN.md diagnostics).
2. 1.1.5: B4 Isolated loader path; B2 needs the owner's phone.
- Owner action: Play Console connectedDevice declaration; a two-device test of Windows discovery; set the GHCR package public once it exists.

## Open
- Echo: appears after voice typing in another app, fades out by itself, survives swipe-away, not always force-stop; Rook measured clean. Likely phone audio processing; #337 switches to MEDIA and logs the audio mode. Owner to try: Sound → Battery and back while it echoes.

## Read first
- AutoStacc-Hub docs/caw/collab-network-plan.md and docs/caw/decisions.md (2026-12-08 entries).

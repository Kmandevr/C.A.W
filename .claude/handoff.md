# Handoff

Commit: 39f24b9 (session branch = Main 6a3ec73 + handoff + G13/G14/G6 + caw_host wiring, pushed; no PR yet)
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories; restart it from Main after each merge, never force-push)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md, 2026-12-03): 1.1.4 live collaboration (phone hosting, bring-your-own AI), 1.1.5 plug-in hosting, 1.1.6 the Benchmark update and the headless engine, then 1.1.7-1.1.9. Claude merges and releases; asks the owner one question at a time, and always about UI looks.

## How to work (owner, 2026-12-03, to cut usage)
The main session coordinates only: plan, merge, record decisions, keep this file. Each sizeable piece goes to a sub-agent in its own worktree with a self-contained brief; only results come back. Refresh this file and compact at every merged PR. Don't spend turns re-reading state while CI runs.

## CI durations (measured 2026-12-03; schedule one wake-up near the expected end, check once more if late)
- app.yml on a PR (Dart analysis + 4 Dart test shards): about 7 min.
- engine.yml on a PR (Linux x64/Arm64, Windows, 14 sanitizer shards, TSan): about 60 min; Arm64 about 25 min.
- app.yml release dispatch (installables + GitHub release): about 10 min.
- Sub-agents: routine work (docs, merges, version bumps, CI fixes) o## Done and verified
- 1.1.3-alpha.22 released 2026-12-03. #333 merged (G5, G9, G12). G1-G4, G11 on Main before.
- Session branch 39f24b9 (pushed): G13 caw_host, G14 TLS WebSocket transport, G6 view sidecar, caw_host serving over NetHost with a persisted HostCertificate identity (full app suite 3208 passed, analyze clean, docs strict pass).

## Owner decisions 2026-12-03 (recorded in AutoStacc-Hub docs/caw/decisions.md, ad23a10 / c4c61e9 on its ccr branch)
- Collaboration UI: no mockup; build it to fit the theme, all settings visible but digestible.
- Bring-your-own AI = a prompt the user pastes into their own AI; the AI does the rest.
- Copies: only the host and people explicitly granted one keep the song. Rights configurable per session: All rights reserved by owner (default, notice to joiners), Shared with credit, Each keeps own parts; this sets save/export rules.
- Telemetry: nothing of the song; session counts, device types, collaboration diagnostics (change C.A.W-Telemetry PLAN.md in the same session).
- While the owner is away: raise Arm64 cost ceilings only (overshoot + margin, documented); release 1.1.4-alpha.N after each merged batch (collab UI hidden until done); if usage runs low, merge what's built first, then G15, then UI.

## In flight (worktrees under .claude/worktrees/, all from 39f24b9; agents commit as they go)
- integ-114b: fixes for the security review's 7 findings on G14 (knock bypass via Hello.invite, unauthenticated slot hold, pong queue memory, IPv6 /64 limits, knock slots per invite, collab/ keys excluded from Android backup, caw_collab pubspec.lock + --enforce-lockfile).
- g7-log: G7 revision log and checkpoints.
- g8-assets: G8 content-hashed assets.

## Next
1. When the fixes land: security re-review of the diff, fast-forward the session branch to integ-114b, push, open the PR (G6/G13/G14 + fixes), CI wake-up ~7 min app / ~60 min engine, merge, release 1.1.4-alpha.1.
2. Merge G7 and G8 onto the branch (after reviews), PR, release.
3. G15 phone hosting, G16, G17, the AI prompt bridge, then the session UI (consent/rights notice, session sheet, copy grants) and the telemetry change.

## Open
- Echo (owner, Rook drums, low end lost): engine live output = offline export = alpha.7 (scratchpad/echo/). Candidate: the project's drum EQ (+24 dB at 37 Hz) into a fast compressor; owner to test when back.
- Usage: 7-day limit at "allowed_warning", resets 2026-12-08 10:00 UTC.

"allowed_warning", resets 2026-12-08 10:00 UTC (get_session rate_limit_info).

## Read first
- AutoStacc-Hub docs/caw/collaboration-design.md (Builder steps) and docs/caw/decisions.md (2026-12-03 entries).

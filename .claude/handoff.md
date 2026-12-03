# Handoff

Commit: 6a3ec73 (Main, #333)
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories; restart it from Main after each merge, never force-push)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md, 2026-12-03): 1.1.4 live collaboration (phone hosting, bring-your-own AI), 1.1.5 plug-in hosting, 1.1.6 the Benchmark update and the headless engine, then 1.1.7-1.1.9. Claude merges and releases; asks the owner one question at a time, and always about UI looks.

## How to work (owner, 2026-12-03, to cut usage)
The main session coordinates only: plan, merge, record decisions, keep this file. Each sizeable piece goes to a sub-agent in its own worktree with a self-contained brief; only results come back. Refresh this file and compact at every merged PR. Don't spend turns re-reading state while CI runs.

## CI durations (measured 2026-12-03; schedule one wake-up near the expected end, check once more if late)
- app.yml on a PR (Dart analysis + 4 Dart test shards): about 7 min.
- engine.yml on a PR (Linux x64/Arm64, Windows, 14 sanitizer shards, TSan): about 60 min; Arm64 about 25 min.
- app.yml release dispatch (installables + GitHub release): about 10 min.
- Sub-agents: routine work (docs, merges, version bumps, CI fixes) on Sonnet; engine, real-time, design and risky reviews on the strongest model.

## Done and verified
- 1.1.3-alpha.22 (the complete 1.1.3) released 2026-12-03 (GitHub pre-release, 6 assets).
- #333 merged: G5 op-based undo, G9 ProjectTree adapter, G12 SyncClient (full app suite 3169 passed; each independently reviewed and fixed).
- Already on Main before: G1-G4, G11 host core.

## In flight (local worktrees under .claude/worktrees/, based on 45110e2 = the pre-squash #333 branch)
- g13-host (0b0bd36): G13 standalone host `caw_host` + HostTransport seam + Dockerfile + app.yml "Session host" job. Done, not yet reviewed.
- g6-sidecar: G6 per-person view sidecar (agent running).
- g14-net: G14 TLS WebSocket transport implementing HostTransport, pinned host cert, invites, knock-to-join (agent running).
## Next
1. Review G6/G13/G14 (one code-reviewer), merge them onto a branch from Main, full suite, one PR.
2. Then G15 (LAN discovery + Android host service = phone hosting), G7, G8, G16, G17, the agent bridge.

## Open
- Owner answers needed before collaboration is switched on: the look of the session screens (asked 2026-12-03, unanswered), privacy wording, contributions' rights, session telemetry.
- Echo (owner, Rook drums, low end lost): the engine's live output equals the offline export and alpha.7 (scratchpad/echo/). Leading candidate: the project's drum EQ (+24 dB at 37 Hz) into a fast compressor. Asked the owner to zero that band and to compare an export with live playback.
- Arm64 cost ctests run 2-25 % over their ceilings on some Arm64 runner hosts; green on re-run. Ask the owner before raising any ceiling.
- Usage: 7-day limit at "allowed_warning", resets 2026-12-08 10:00 UTC (get_session rate_limit_info).

## Read first
- AutoStacc-Hub docs/caw/collaboration-design.md (Builder steps) and docs/caw/decisions.md (2026-12-03 entries).

# Handoff

Commit: 8d6a633 (Main, #331) + the 1.1.3-alpha.22 version PR
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 2.0, release by release in the owner's order (AutoStacc-Hub docs/caw/roadmap.md, 2026-12-03): 1.1.4 live collaboration (with phone hosting and bring-your-own AI), 1.1.5 plug-in hosting, 1.1.6 the Benchmark update and the headless engine, 1.1.7, 1.1.8, 1.1.9 notation. Claude merges and releases; asks the owner one question at a time, and always about UI looks.

## Done and verified
- #328 (first-callback test, Benchmark save, #322, the Performance page with the Play-ahead switch) and #331 (WAV clip tracks ahead, held-stage catch-up; Closes #329, #330) merged 2026-12-03, CI green (Arm64 cost ctests green on one re-run; they had failed on Main d129347 too).
- 1.1.3-alpha.22 = the complete 1.1.3 (version PR; dispatch the release after merge).

## Open
- Echo (owner, drums/Rook, low end lost, every project with the owner's own simulated kick; present with play-ahead off): engine live = offline export bit for bit and = alpha.7 (scratchpad/echo/). Leading candidate: the project's drum EQ (+24 dB at 36.8 Hz in the starter) beating with the kick into a fast compressor. Asked the owner to zero that band, and to compare an export with live playback.
- Arm64 cost ceilings (instrument, Rook, Flock, voice, sampler, dynsplit) run 2-25 % over on some Arm64 runner hosts; ask the owner before raising any.
## Next
1. Merge the alpha.22 PR, dispatch app.yml (installables + release).
2. 1.1.4: G5 (worktree g5-undo, f6b6ac7, under review), G9 (g9-tree, eff722e + 3e581cc, review fixed), G12 (g12-sync, 346e5f9, review fixes in progress) -> merge the three into one PR (manual merges in caw_collab pubspec.yaml and the docs), then G6, G7, G8, G13-G17, phone hosting, the agent bridge. Owner questions before switch-on: privacy wording, contributions' rights, telemetry, the look (one at a time).

## Read first
- AutoStacc-Hub docs/caw/collaboration-design.md (Builder steps), docs/caw/decisions.md (2026-12-03 entries)

# Handoff

Commit: 88e91ea (session branch; Main at c7dfaf2 = #348, 1.1.4-alpha.5 released 2026-12-08; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories; never force-push)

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

## In flight (2026-12-09, 02:30 UTC; owner away for the night: "Do everything you can without me")
- **The owner's order:**
  1. finish all the current AI work and release 1.1.4-alpha.6;
  2. then the "APK stuff";
  3. then the UI audit (AutoStacc-Hub docs/caw/decisions.md, 2026-12-08: kit, mockup first);
  4. then onward on the roadmap.
- **Merged and pushed on the session branch:**
  - the AI tools: ai-music, plus ai-native up to the fader trim;
  - the activity panel (caw_note);
  - fader-ahead 4084e17;
  - the AI context (music guide, user notes, about me, persona, files);
  - smoothness (ai-smooth).

  Test APK: run 48211087351.
- **Agents running, each in .claude/worktrees/<branch>:**
  - **ai-native:** built-in presets broken through caw_set_device (HIGH); note-pick tolerance; caw_duplicate_project; the −200 dB render before the engine sync; low-pitch chroma; stereo per track; timing analysis; pre-roll; per-bar loudness; caw_duplicate_pattern; automation points.
  - **fader-ahead:** the review fixes are in 97e120c; its ctest re-run is pending.
  - **swing:** the owner wants a slider that moves notes live, per project or per selected tracks, clips, patterns or notes, with nothing baked. Off-grid notes default to snap for 1/8 swing; Rook's pads add on top.
  - **ai-tools3:** caw_cue, caw_batch, caw_arrange, other projects read-only, caw_audition, caw_modulate, caw_note_effects, caw_compare.
  - **ai-branches:** project branches with a merge back, and caw_bounce.
- **When each agent reports:** merge into the session branch, run flutter analyze and the AI tests, push.
- **When all have reported:**
  1. release 1.1.4-alpha.6: open a PR from the session branch to Main, merge when green, run the release flow;
  2. send the tester session (session_01E2ccbZEKd2DtvzNUtrCVn1) the new tools;
  3. tell the owner.
- **Known flaky:** collab_net_transport "never welcomed" (it passes locally). Issue #349: a clip grew by itself.
- **Owner questions still open:**
  - the 808 kick's attack;
  - transient shaper peaks;
  - whether AI user notes sync across devices;
  - whether swing's off-grid snap is right, by ear.

## Next
1. After the three agents: Hub plan collab-network-plan.md batches L (live projects on the server), E (relay), N (no-server reach), O (tunnel), M (server engine), H (screens, after the kit OK), J (C.A.W-Telemetry PLAN.md diagnostics).
2. 1.1.5: B4 Isolated loader path; B2 needs the owner's phone.
- Owner action: Play Console connectedDevice declaration; a two-device test of Windows discovery; set the GHCR package public once it exists.

## Open
- Echo: appears after voice typing in another app, fades out by itself, survives swipe-away, not always force-stop; Rook measured clean. Likely phone audio processing; #337 switches to MEDIA and logs the audio mode. Owner to try: Sound → Battery and back while it echoes.

## Read first
- AutoStacc-Hub docs/caw/collab-network-plan.md and docs/caw/decisions.md (2026-12-08 entries).

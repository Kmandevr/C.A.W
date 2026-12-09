# Handoff

Commit: 0b301ec (Main = #353; 1.1.4-alpha.6 released 2026-12-09 and sent to the tester session; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it with a normal push after a merge deletes it)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md; the night's order is in Hub docs/caw/decisions.md "2026-12-09: The night's order"). Now: finish 1.1.4 (live collaboration, the AI member), then 1.1.5 (plug-in hosting), then the UI rework. Deadline 2026-12-11: the AI collaborator on the S22+ over mobile data. Ask the owner only about UI looks.

## Done and verified
- 1.1.4-alpha.6 released (run 48261896999).
- UI audit, Measure (#352): the Layout fit workflow and fit-report script. The starting list is in Hub ui-audit.md.
- Kit value field and one edit menu (#353, merged 0b301ec). No screen uses them yet.
- Hub: collaboration design statuses checked against the code (74dadfa): G1-G17 built except G10, G4 and G5 partly; text chat and E1 were missing.

## In progress
- Text chat, worktree .claude/worktrees/collab-chat (branch collab-chat, first commit 4da55e6). Its builder is fixing the security and code review findings:
  - hidden Cf/tag characters;
  - the approval prompt showing the text, with the allow bound to it;
  - one rate bucket per owner;
  - a line-break cap;
  - agent refusals routed to the agent;
  - badge notify;
  - history not counted as unread;
  - history at most 200;
  - the bring() helper.
  Merge it once the fixes and tests pass.
- E1 `caw_engine_play_at_time`, worktree .claude/worktrees/play-at-time (branch play-at-time). The engine API, binding and tests, with an audio-reviewer.

## Next
1. Merge collab-chat and play-at-time into the session branch. Run flutter analyze, the collab_*, ai_* and mcp_* tests, and caw_tests; open one PR; merge when green.
2. Play together's session side: the clock offset pings, start(atStep, T) and its button. Ask the owner whether play together stays in 1.1.4.
3. docs/ui.md still heads "Live session (hidden behind the collaboration flag)", but app.yml builds with CAW_COLLAB=true: fix it after the chat merge.
4. G10: measure set_project in the engine benchmark.

## Open
- **Owner questions:**
  - the 808 kick's attack;
  - transient shaper peaks;
  - AI notes sync;
  - swing snap by ear;
  - MIDI note effects;
  - VCA fader trim;
  - the small-clip edge gesture;
  - the edit menu vs the ring setting;
  - whether play together stays in 1.1.4.
- **Known:** collab_net_transport "never welcomed" is flaky on CI; the sample browser's search field can't take Space.
- CI lessons 2026-12-09:
  - the crow sleeps 2-5 am (goldens fix its clock);
  - sanitizer play-ahead bounds are measured;
  - Arm64 cost ceilings can read 5-20 % high on a fast-reference runner;
  - release notes must be ≤ 8000 characters;
  - the handoff needs a "Done and verified" section (docs check).

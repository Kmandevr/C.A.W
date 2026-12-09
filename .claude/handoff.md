# Handoff

Commit: fe45d77 (Main = #350, 1.1.4-alpha.6 build 43 merged 2026-12-09; release run 48253597912 dispatched; session branch restarted from Main; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md). The owner's order for 2026-12-09:
1. finish all the current AI work, release 1.1.4-alpha.6 (merged as #350; release build running);
2. the "APK stuff";
3. the UI audit (kit, mockup first; Hub decisions 2026-12-08);
4. onward.

Deadline 2026-12-11: the AI collaborator working on the S22+ over mobile data. Ask the owner only about UI looks; record decisions in Hub docs/caw/decisions.md. Sizeable work goes to agents in .claude/worktrees/<branch>; when one reports, merge it, run flutter analyze and the AI tests, push.

## Done and verified
On the session branch, all merged (PR #350):
- AI tools: ai-native, ai-tools3, ai-branches and bounce, ai-context, ai-panel, ai-smooth.
- Swing as a live setting.
- Fader trims automation; engine references re-recorded (52baf01, proof: unity faders null at -132 dB).
- Play-ahead fader split (97e120c).
- Local checks: flutter analyze clean; full flutter test 4019 pass; docs-test pass.
- CI was green on 1ad6ce5 apart from 3 shards still running.

## Next
1. When release run 48253597912 finishes: send the APK link to the tester session (session_01E2ccbZEKd2DtvzNUtrCVn1) and the owner.
2. The "APK stuff": bugs from using the APK (#349 fixed in alpha.6; #20 Android keyboard Backspace; the small-clip edge gesture is an owner question).
3. The UI audit: mockup first, ask the owner about looks.

## Open
- **Owner questions:** the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap by ear; MIDI note effects; VCA fader trim (Hub open-questions).
- **Known:** collab_net_transport "never welcomed" is flaky on CI; #349, a clip grew by itself.
- A send_later check-in fires at 08:23 UTC (trig_01SGBzF3jejsh6MtiUiyD7sU).
- CI lessons 2026-12-09: the crow sleeps 2-5 am (goldens fix its clock); sanitizer play-ahead bounds are measured; Arm64 cost ceilings can read 5-20 % high on a fast-reference runner (one re-run passed).

# Handoff

Commit: 2a36580 (session branch; Main c7dfaf2 = #348, 1.1.4-alpha.5 released 2026-12-08; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md). The owner's order for 2026-12-09:
1. finish all the current AI work, release 1.1.4-alpha.6;
2. the "APK stuff";
3. the UI audit (kit, mockup first; Hub decisions 2026-12-08);
4. onward.

Deadline 2026-12-11: the AI collaborator working on the S22+ over mobile data. Ask the owner only about UI looks; record decisions in Hub docs/caw/decisions.md.

## How to work
The main session coordinates: it merges, records and releases. Sizeable work goes to agents in .claude/worktrees/<branch>. When an agent reports: merge it, run flutter analyze and the AI tests, push.

## Merged on the session branch (not yet released)
- AI tools: notes as text, harmony, analyse, presets, folders, native catalogue tools, caw_level, caw_master, caw_mix_check, the project AI note.
- Activity panel (caw_note).
- AI context: music guide, user notes, about me, persona, files.
- Smoothness.
- Fader trims automation.
- Play-ahead split (4084e17).

Test APK: run 48211087351.

## Agents running
- **ai-native:** first the HIGH item, broken built-in presets through caw_set_device. Then note-pick tolerance, caw_duplicate_project, −200 dB (render before the sync), low chroma, stereo per track, timing analysis, pre-roll, per-bar loudness, caw_duplicate_pattern, automation points.
- **fader-ahead:** the review fixes are in 97e120c; its ctest re-run is pending. Then merge.
- **swing:** a slider that moves notes live, for the project or the selected tracks, clips, patterns or notes, with nothing baked. Off-grid notes snap for 1/8 swing; Rook's pads add on top.
- **ai-tools3:** caw_cue, caw_batch, caw_arrange, other projects read-only, caw_audition, caw_modulate, caw_note_effects, caw_compare.
- **ai-branches:** project branches with a merge back; caw_bounce.

## Next
When all have reported:
1. Release alpha.6: open a PR from the session branch to Main, squash-merge it when green, run changelog-join, bump the version, re-record the 4 goldens, dispatch app.yml release.
2. Tell the tester session (session_01E2ccbZEKd2DtvzNUtrCVn1) and the owner.

## Open
- **Owner questions:** the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap by ear.
- **Known:** collab_net_transport "never welcomed" is flaky on CI; #349, a clip grew by itself.

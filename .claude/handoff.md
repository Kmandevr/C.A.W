# Handoff

Commit: 00e035e (Main = #351, 1.1.4-alpha.6 build 43; release run 48261896999 dispatched 08:33 UTC; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it with a normal push after a merge deletes it)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md). The owner's order for 2026-12-09:
1. the AI work and release 1.1.4-alpha.6 (done: #350, #351);
2. the "APK stuff" (#349 and #20 done in alpha.6);
3. the UI audit (Hub docs/caw/ui-audit.md, "Order of work"); the kit mockup is published and seen (claude.ai artifact "C.A.W control kit", 2026-12-08), so step 1 "Measure" comes now;
4. onward.

Deadline 2026-12-11: the AI collaborator working on the S22+ over mobile data. Ask the owner only about UI looks; record decisions in Hub docs/caw/decisions.md.

## In progress: UI audit step 1, Measure (uncommitted on the session branch)
- layout_fit_test.dart: tap-target check raised from 44 to 48 dp.
- New `.github/workflows/layout-fit.yml` (Main pushes touching app/lib/ui, or on demand) and `scripts/fit-report.js` (+ test, in app.yml's script tests): contact sheet `index.html`, `summary.md`, job summary.
- B13 doc fixes: the "Mix" preset gone from docs/ui.md and docs/app.md; shell.dart's "More" comment; pitch editor, routing and trust sheet no longer called UI-less (docs/app.md, docs/engine-build-status.md).
- Local run: `FIT_SHOTS=/tmp/claude-0/fit flutter test test/layout_fit_test.dart`, then `node scripts/fit-report.js /tmp/claude-0/fit`; record the starting list in Hub ui-audit.md and publish the contact sheet for the owner.

## Next
1. Release 48261896999: when it finishes, send the APK link and #20 test steps to the tester session (session_01E2ccbZEKd2DtvzNUtrCVn1) and the owner.
2. Commit Measure, open the PR, merge when green.
3. Audit step 3: build the kit pieces as shared widgets with goldens (app/lib/ui/kit/ has button, card, copy field, segmented, switch; the value field and the one edit menu are next).

## Open
- **Owner questions:** the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap by ear; MIDI note effects; VCA fader trim; the small-clip edge gesture (Hub open-questions).
- **Known:** collab_net_transport "never welcomed" is flaky on CI; the sample browser's search field can't take Space.
- CI lessons 2026-12-09: the crow sleeps 2-5 am (goldens fix its clock); sanitizer play-ahead bounds are measured; Arm64 cost ceilings can read 5-20 % high on a fast-reference runner (one re-run passed); release notes must be ≤ 8000 characters.

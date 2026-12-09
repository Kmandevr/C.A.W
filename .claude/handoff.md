# Handoff

Commit: 0dc1e64 (Main = #352; alpha.6 released, 1.1.4-alpha.6 build 43; release run 48261896999 dispatched 08:33 UTC; Flutter /opt/fl/flutter/bin)
Branch: ccr-bd7ac4df-86w0bh (the only branch to push, in both repositories; never force-push; recreate it with a normal push after a merge deletes it)

## Goal
C.A.W to 2.0 in the owner's order (AutoStacc-Hub docs/caw/roadmap.md). The owner's order for 2026-12-09:
1. the AI work and release 1.1.4-alpha.6 (done: #350, #351);
2. the "APK stuff" (#349 and #20 done in alpha.6);
3. the UI audit (Hub docs/caw/ui-audit.md, "Order of work"); the kit mockup is published and seen (claude.ai artifact "C.A.W control kit", 2026-12-08), so step 1 "Measure" comes now;
4. onward.

Deadline 2026-12-11: the AI collaborator working on the S22+ over mobile data. Ask the owner only about UI looks; record decisions in Hub docs/caw/decisions.md.

## Done and verified
- UI audit step 1, Measure (PR #352):
  - layout_fit_test.dart checks 48 dp targets;
  - `.github/workflows/layout-fit.yml` and `scripts/fit-report.js` (with its test) build a contact sheet and a summary;
  - B13 doc fixes.
- Local run: `FIT_SHOTS=/tmp/claude-0/fit flutter test test/layout_fit_test.dart` passed 430 tests in 3.5 min. `node scripts/fit-report.js /tmp/claude-0/fit` found 77 screens, 2616 targets under 48 dp, 340 truncated texts and 0 errors. This starting list is in Hub ui-audit.md (c164e0d).

## In progress (merged into the session branch, PR next)
- Kit value field (`kit_value_field.dart`) and one edit menu (`kit_edit_menu.dart`, on `showLongPressMenu`'s new `MenuLayout.sheetOrPopover`) merged from worktrees kit-value and kit-edit-menu. `flutter analyze` is clean. The kit tests plus the 17 test files that use the menu helper or glass pass (+321).

## Next
1. Release 48261896999: when it finishes, send the APK link and #20 test steps to the tester session (session_01E2ccbZEKd2DtvzNUtrCVn1) and the owner.
2. Open the kit PR and merge it when green (#352 merged as 0dc1e64).
3. Audit step 3: build the kit pieces as shared widgets with goldens (app/lib/ui/kit/ has button, card, copy field, segmented, switch; the value field and the one edit menu are next).

## Open
- **Owner questions:** the 808 kick's attack; transient shaper peaks; AI notes sync; swing snap by ear; MIDI note effects; VCA fader trim; the small-clip edge gesture (Hub open-questions).
- **Known:** collab_net_transport "never welcomed" is flaky on CI; the sample browser's search field can't take Space.
- CI lessons 2026-12-09: the crow sleeps 2-5 am (goldens fix its clock); sanitizer play-ahead bounds are measured; Arm64 cost ceilings can read 5-20 % high on a fast-reference runner (one re-run passed); release notes must be ≤ 8000 characters.

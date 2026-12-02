# Handoff

Commit: 8c92663
Branch: ccr-bd7ac4df-86w0bh (the only branch this session may push, in both repositories)

## Goal
C.A.W to 1.2.0, performance first (owner, 2026-11-27). Claude merges and releases. Claude asks the owner only about UI looks, one question at a time. The owner delegated every open question (2026-12-02).
The current plan ends 11 Dec 2026 (owner, relayed 2026-12-02). Ship finished, released work in the order in AutoStacc-Hub docs/caw/decisions.md ("the current plan ends on 11 December"), and leave the project resumable.

## Done and verified
- Released through alpha.16. alpha.17 (#315) merged 2026-12-02 with every check green. It has:
  - the small-room fix;
  - group-start/regroup spike fixes;
  - Android audio focus and media buttons;
  - Back goes back (`app/lib/ui/back_dispatcher.dart`);
  - the smoother startup;
  - the centred icon.
  Its release build was dispatched; check the assets (the APK compiles `app/android/app/src/main/kotlin/com/kmandevr/caw/MediaControls.kt` for the first time).
- alpha.18 (PR from this branch): cut corners plus the Corners choice, solid sliding motion (`SurfaceSlide`), `EdgeFade`, the REAPER-style folder button, larger editing cards. Code-review findings fixed; whole Dart suite passed (3075); goldens re-rendered.

## Open
- Play-ahead jumps (worktree `.claude/worktrees/pa-jumps`, from b4d2e84; snapshot in Hub caw-wip/in-flight):
  - fast re-ahead after a seek (aheadThreadShare);
  - ~17.6 s history per track (256 MB budget);
  - second-round audio-review fixes in progress.
  When merging it, re-apply the sanitizer-only gating of the seek and moving-knob tests (kSanitized; see 82bfecd).
- The modulated-start test's sanitizer-only slowness (57 callbacks on one CI run, then green) is unexplained. The test now prints how its tracks went ahead.
- Issues: #316 (first-callback timing test at its ceiling), #317 (a jump while playing clicks: no fade-out).
## Next
1. Release alpha.18 once its PR is green; then merge pa-jumps after its review fixes (alpha.19).
2. After the jumps: items 3-6 of the jumps brief (background re-render after an edit, time-ranged invalidation, several producers, RAM budget bar with the owner's look), then 1.1.3 final.

## Read first
- `docs/engine.md` (Play-ahead), `docs/app.md` (Back, Motion and shape), AutoStacc-Hub docs/caw/decisions.md (2026-12-02 entries)

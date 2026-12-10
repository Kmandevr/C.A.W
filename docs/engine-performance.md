---
title: Engine performance
summary: The CI bench suite (caw_bench SECONDS 500, the Bench workflow), its scenarios and targets, the baseline per target, and the speed phases' before/after tables (phases 1-5, A2-A11); what applying a whole project costs (caw_bench SECONDS 603, A12); what idle tracks and threads cost (caw_bench SECONDS 604, A13); the callback on a little core and the offload (A14).
covers: [engine/bench/, .github/workflows/bench.yml, engine/src/stress_scenarios.*]
updated: 2026-12-09
---

# Engine performance

The owner asked for a faster engine, measured first (2026-11-12, [decisions](decisions.md)). This note holds the measurement: the suite, where CI runs it, the baseline, and one before/after table per speed phase. How the rest of the engine and app are measured (callgrind counts, profiles, per-effect costs) is in [performance](performance.md); its 1.1.0 modes have ceilings that fail the run ([engine](engine.md#new-modes-110)).

## The suite

The modes' numbers are one list, `engine/bench/bench_modes.h` ([performance](performance.md)). `caw_bench SECONDS 300` (per-effect costs, with rows comparing merged devices' variants to the ids they replace) is in [performance](performance.md); `caw_bench SECONDS 323` times the drums' additions, 1.1.2's Acoustic kit per quality among them ([engine](engine.md#performance)). Long runs (`caw_bench SECONDS 600`) and per-track callback-size checks (`caw_bench SECONDS 601`) are in [engine](engine.md) ("Long runs and callback sizes"); where one-off slow callbacks come from (`caw_bench SECONDS 602`, and its `caw_spike_check` ctest) is in [performance](performance.md#playback-spikes-and-ui-load-111-2026-11-20).
`caw_bench SECONDS 321` (also the end of `300`) times 1.1.3's Starling (piano, guitar, harp), Nightingale, Curlew, Bittern and Woodpecker (Timber's models until Timber was removed in 1.1.3), against a ceiling each (Release ctest `caw_timber_cost`; [engine](engine.md#timber-removed-in-113)).
`caw_bench SECONDS 603` times applying a whole project (`caw_engine_set_project`), cold and for live collaboration's edits while playing ([A12](#a12-applying-a-whole-project-live-collaborations-edits-2026-12-09)).
`caw_bench SECONDS 604 [TRACKS] [stopped|empty|tails|wakeups]` times a project of 16 and 64 tracks playing nothing (stopped, empty clips, after every tail has died), each phase its own callgrind dump, and counts the engine's threads' wake-ups while idle ([A13](#a13-idle-projects-silent-tracks-and-idle-threads-2026-12-09)).
`caw_bench SECONDS 301` (also the end of `300`) times 1.1.0's MIDI effects, Meters, Lo-fi and Phase align against a ceiling each and exits 1 over one (Release ctest `caw_tools_cost`; [engine](engine.md#tools-meters-lo-fi-phase-align-110)).

`caw_bench SECONDS 500 [--frames N] [--runs N] [--only ID,ID] [--threads N|auto] [--mode always|auto] [--label TEXT] [--json PATH] [--md PATH]` (`engine/bench/caw_bench.cpp`, `runSuite`). Defaults: **256-frame callbacks at 48 kHz, a budget of 5,333 µs per callback**, 3 runs. `--only` may also name the Benchmark's feature scenarios (`benchmarkScenarios()`, 2026-12-02). Each run plays every scenario in turn on a fresh `Engine` (set the project, 0.25 s stopped so the project is applied, then Play) and times each `Engine::process` call. A scenario's result: the **median of the runs' means** (and p99s) and the **largest worst case of any run**, with the time after Play the worst case happened; load is time ÷ budget. `--json` writes every number, each run's mean and worst too (`format: 1`); `--md` writes a markdown table. The bench changes no engine code; it builds projects from built-in instruments and effects only. `--threads N` gives the mix graph N pool workers (0, the default: one thread; `auto`: `MixPool::defaultWorkers()`); with them `--mode always` (the default) hands the pool every level of two or more busy nodes, and `--mode auto` runs it as a live device does, `MixParallel::Auto` deciding from each callback's measured time (`Engine::reportLoad`), and says if the engine shed a layer. The projects are `engine/src/stress_scenarios.cpp`'s (moved there from the bench on 2026-11-13 unchanged: the same projects, renders and output), which the app's Benchmark plays too, so its numbers and CI's are of the same projects; `stress_test.cpp` keeps them from changing by accident ([engine](engine.md#the-benchmark)). The Benchmark's timed runs are not the suite's default: they run the pool on Auto (`MixPool::defaultWorkers()`, as `--threads auto --mode auto`) and time only after a 1.7 s untimed warm-up, so Auto has decided and settled; the suite's serial default is the old Benchmark's figure. **[Fact]** (Linux x64 VM, 4 vCPUs, 2 pool workers, GCC 13 Release, 2026-11-13; noisy) song32_heavy serial (`caw_bench 4 500 --runs 3`) mean 73.6 % and p99 132 % of the budget; the Benchmark's run (pool on Auto after the warm-up, 4 s, three runs) mean 50 to 74 %, p99 140 to 191 %; song16 serial 22.9 % / 38.4 %, Benchmark 24 to 25 % / 36 to 39 %. On this machine two workers barely pay; the phone's three fast cores are the measurement that matters.

| Id | Scenario |
|---|---|
| `first_loop` | The app's First loop, all six tracks unmuted (`caw_bench S 400 0`) |
| `three_tracks` | The owner's three-track project (`400 3`) |
| `song8` | The typical 8-track song: Drums, six Flagship tracks, percussion, reverb and delay buses, master EQ/compressor/limiter, two LFOs, a ducker (`400 1`) |
| `song8_extras` | The same with per-note FX, a stretched audio clip and a sampler (`400 2`) |
| `flagship_heavy` | One Flagship patch at its heaviest, **64 notes held (full polyphony)**: three oscillators at 16 unison copies (osc 1 through the fold warp, Per copy: 2x oversampled until #197, ADAA at the sample rate since), both filters with drive, all five effects, three LFO slots |
| `flagship_heavy16` | The same patch with 16 notes held |
| `drums_kit` | `org.caw.drums`, default kit with glue, drive, room and clipper on; all 16 pads of bank A in a 16th pattern, 3-4 hits a step, ratchets |
| `song16` | The typical song's tracks repeated to 16 |
| `song32_heavy` | 32 tracks, each with EQ, compressor and saturator or distortion, a reverb on every fourth and a delay on every third; two group buses (EQ, compressor, saturator); three send buses (reverb, delay, plate reverb + chorus + EQ): 37 layers |
| `tail_notes`, `tail_ringing`, `tail_silence` | A 2 s bar of chords (Flagship pad, release 1.5 s) and a pluck through an 8 s reverb, a feedback delay and a filter, sent to a reverb bus, then nothing for 30 s: the bar, the tail until the output stays below −100 dBFS, and the silence after it |
| `tail_floor` | The tail project playing with no notes at all: what a fully asleep project costs |

## Where CI runs it

`.github/workflows/bench.yml` (Bench), on Main and on pull requests that change engine code, or on demand (inputs: seconds per scenario, runs). Each target prints its table to the job summary and uploads JSON and markdown; a summary job puts all targets in one table.

- **Linux x64:** `ubuntu-24.04`, GCC 13.3 Release.
- **Linux arm64:** `ubuntu-24.04-arm`, GCC 13.3 Release.
- **Windows x64 (since 2026-11-13, A5):** `windows-2025` (the runner engine.yml tests Windows on), clang-cl Release since 2026-11-13 (Visual Studio's ClangCL toolset, Clang 22.1.3; `-O3`, the engine's fast-math subset and link-time optimisation), the Windows app's engine compiler (MSVC with `/fp:precise` before; [A5](#a5-cpu-features) has the change). Its CPU varies between runs (AMD EPYC 7763 and 9V74 seen), so compare its numbers within one run.
- **Android arm64:** `caw_bench` cross-compiled on `ubuntu-24.04` with **NDK 28.2.13676358**, the NDK the APK's engine is built with (app.yml), for `arm64-v8a`, `android-29`, `c++_static`, linked `-static`; then run on `ubuntu-24.04-arm`. **[Fact, run 43135752152, 2026-11-12]** the static bionic executable runs on the Linux arm64 kernel (`ELF 64-bit LSB executable, ARM aarch64, statically linked`; all scenarios ran).
  - **Why not an emulator:** arm64 Android images on x86 runners are translated, so their timings say little about a phone and vary widely. This target measures the Android compiler, libc++ and bionic on real Arm64 cores.
  - **What it is not:** the runner's cores are Neoverse-N2 server cores, not the S22+'s Cortex-X2/A710/A510, and there is no Android scheduler, thermal limit or audio thread priority. **[Assumption]** relative gains carry over to the phone; absolute numbers do not.
- **After the suite**, each target runs `caw_bench 2 603 --runs 3` ([A12](#a12-applying-a-whole-project-live-collaborations-edits-2026-12-09)) and adds its table to the job summary and its artifact (`set-project-<target>.md`); the Android arm64 binary's row is the Arm number for the S22+, which can't run it by hand.
- Shared runners are noisy (other tenants, frequency scaling): read worst cases as indicative and compare means. In the baseline run, each scenario's three means agreed within about 1%.

## Baseline (2026-11-12)

**[Fact, Bench run [43135752152](https://github.com/Kmandevr/C.A.W/actions/runs/43135752152), commit `098722b`, 10 s × 3 runs, 256 frames at 48 kHz, budget 5,333 µs]** Mean µs / worst µs / mean load. CPUs: Linux x64 Intel Xeon Platinum 8573C (4 vCPU); both arm64 rows Neoverse-N2 (4 vCPU). Android row: Clang 19.0.1 (NDK 28.2).

| Scenario | Linux x64 | Linux arm64 | Android arm64 |
|---|---:|---:|---:|
| First loop (6 tracks) | 155 / 1,267 / 2.9% | 174 / 880 / 3.3% | 163 / 1,009 / 3.1% |
| Three tracks | 285 / 710 / 5.4% | 289 / 613 / 5.4% | 271 / 673 / 5.1% |
| Typical song (8 tracks) | 880 / 1,540 / 16.5% | 891 / 1,267 / 16.7% | 859 / 1,379 / 16.1% |
| Typical song + extras | 1,149 / 1,973 / 21.6% | 1,203 / 1,585 / 22.6% | 1,199 / 1,732 / 22.5% |
| Flagship heavy, 64 voices held | 4,781 / 6,132 / 89.6% | 5,697 / 5,993 / 106.8% | 5,501 / 5,878 / 103.1% |
| Flagship heavy, 16 voices held | 1,210 / 1,585 / 22.7% | 1,464 / 1,576 / 27.4% | 1,425 / 1,591 / 26.7% |
| Drums kit, 16 pads busy | 355 / 736 / 6.6% | 372 / 541 / 7.0% | 339 / 472 / 6.4% |
| Song, 16 tracks | 1,558 / 3,295 / 29.2% | 1,669 / 2,421 / 31.3% | 1,609 / 2,660 / 30.2% |
| Song, 32 tracks + heavy FX | 5,102 / 7,856 / 95.7% | 5,525 / 8,153 / 103.6% | 5,311 / 6,179 / 99.6% |
| Tail: notes (2 s) | 225 / 319 / 4.2% | 210 / 264 / 3.9% | 215 / 264 / 4.0% |
| Tail: ringing out (13.9 s) | 134 / 282 / 2.5% | 132 / 226 / 2.5% | 137 / 241 / 2.6% |
| Tail: silence after (14.1 s) | 36 / 122 / 0.7% | 40 / 114 / 0.8% | 40 / 116 / 0.8% |
| Tail project, no notes | 26 / 73 / 0.5% | 31 / 67 / 0.6% | 29 / 72 / 0.5% |

What it shows (for the phases to act on):

- **Over budget:** the heavy Flagship at full polyphony and the 32-track heavy-FX song use about 90–107% of one core per callback on every target; both would drop out on a single audio thread.
- **Worst cases came at Play:** in most scenarios the worst callback was the first one after Play (worst at 0.00 s), 2–8 times the mean: two resets of every instrument and every parameter resolved for the first time (fixed in [A3](#a3-the-first-callback-after-play)).
- **Sleep mostly works:** the tail rang out for 13.9 s to −100 dBFS; the silence after it cost 36–40 µs a callback against 26–31 µs for a project that never played, but its p99 (about 100 µs) is three times the floor's (about 35 µs), so something still runs on some callbacks after the tail ends.
- **Android build:** on the same Arm64 cores the NDK's Clang build is 0–9% faster than the GCC build in most scenarios (3–4% in the heavy ones) and about 2% slower on the tail's notes.

No container numbers are recorded: the local run on 2026-11-12 shared 4 cores at a load average of 24, which made its timings meaningless.

## Before/after per phase

Each phase's pull request fills its table from the Bench workflow's summary on that pull request against this baseline (mean µs, Android arm64 unless a column says otherwise) and states the run id. The phases are in [decisions](decisions.md) (2026-11-12).

### 1. Free wins

**What changed (2026-11-12, branch `speed-free-wins`):** link-time optimisation by default for Clang (the Android build) and MSVC ([engine](engine.md)); Flagship's FM and fold warps read their tables in three passes as the unwarped copies do, its filters' drive runs two samples at a time (`lib::Saturator::process2`), and its reverb runs a block at a time (the Library's block form), all giving the same bits; silent work skipped in the master loudness and correlation meters, silent tracks, settled silent sends and settled buses (the same bits); the master DC blocker settles at 0 below −240 dBFS, so the master chain sleeps within a second of a tail; Eco renders Flagship's FM and fold warps without oversampling and runs the clipper's chosen factor one stage lower ([engine](engine.md)). Every reference render passes without re-recording, and every golden hash passed unchanged before the DC blocker's settling (the one change below the last bit, at −240 dBFS).

**[Fact, Bench run [43143114934](https://github.com/Kmandevr/C.A.W/actions/runs/43143114934), commit `05abbe1`, 10 s × 3 runs]** mean µs against the baseline above, on the arm64 targets (the same Neoverse-N2 cores both times). The Linux x64 runners differed between runs (baseline Xeon 8573C; this run EPYC 9V74), so its numbers are not compared.

| Scenario | Android arm64 before | after | change | Linux arm64 before | after | change |
|---|---:|---:|---:|---:|---:|---:|
| Typical song (8 tracks) | 859 | 854 | −0.6% | 891 | 901 | +1.1% |
| Typical song + extras | 1,199 | 1,187 | −1.0% | 1,203 | 1,224 | +1.7% |
| Flagship heavy, 64 voices held | 5,501 | 4,869 | −11.5% | 5,697 | 4,817 | −15.4% |
| Flagship heavy, 16 voices held | 1,425 | 1,264 | −11.3% | 1,464 | 1,249 | −14.7% |
| Drums kit, 16 pads busy | 339 | 336 | −0.9% | 372 | 373 | +0.3% |
| Song, 16 tracks | 1,609 | 1,600 | −0.6% | 1,669 | 1,690 | +1.3% |
| Song, 32 tracks + heavy FX | 5,311 | 5,250 | −1.2% | 5,525 | 5,694 | +3.1% |
| Tail: silence after | 40 | 19 | −53% | 40 | 20 | −51% |
| Tail project, no notes | 29 | 10 | −64% | 31 | 11 | −63% |

**[Fact, callgrind, 2026-11-12]** instructions per second of audio (M Ir/s) in `Engine::process`, `caw_bench 2 500 --runs 1`, Linux x64 GCC 13.3 Release (no LTO: GCC's default), base `3f75be6`; tail phases as fixed windows (notes 0–2 s, ringing 2–16 s, silence 16–30 s). Instruction counts don't depend on the machine's load, so they show changes of under 1% that the CI timings' noise hides.

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| First loop (6 tracks) | 245.9 | 246.1 | +0.1% |
| Three tracks | 399.1 | 400.3 | +0.3% |
| Typical song (8 tracks) | 1,150.9 | 1,147.8 | −0.3% |
| Typical song + extras | 1,551.7 | 1,548.9 | −0.2% |
| Flagship heavy, 64 voices held | 6,805.1 | 6,214.5 | −8.7% |
| Flagship heavy, 16 voices held | 1,786.1 | 1,637.9 | −8.3% |
| Drums kit, 16 pads busy | 399.4 | 400.2 | +0.2% |
| Song, 16 tracks | 2,049.3 | 2,045.1 | −0.2% |
| Song, 32 tracks + heavy FX | 6,549.7 | 6,542.3 | −0.1% |
| Tail: notes | 352.3 | 352.3 | 0.0% |
| Tail: ringing out | 241.3 | 239.2 | −0.9% |
| Tail: silence after | 79.9 | 38.9 | −51.3% |
| Tail project, no notes | 62.8 | 24.0 | −61.8% |

- **LTO:** with GCC 13 it adds instructions (on the base: song8 +1.9%, song32 +2.8%, Drums +3.2%), and the first Bench run with it on ([43142179871](https://github.com/Kmandevr/C.A.W/actions/runs/43142179871)) had Linux arm64's song32 at 5,660 µs; with Clang 18 it is neutral by callgrind (song8 −0.4%, song32 −0.6%, Flagship 16 voices −0.6%, Drums +0.8%). So it is on by default for Clang and MSVC only. **[Assumption]** Android's ThinLTO helps a little on the phone; the arm64 differences above are within the runners' noise for the scenarios it alone touches.
- **Typical song:** the phase gains under 5% on a typical song (−0.6% on Android, −0.3% by callgrind); it is kept, as every measured gain is ([decisions](decisions.md), 2026-11-12). The gains are in Flagship's FM and fold warps and drive (11–15% on arm64) and in silence (50–65%). The heavy song's +3% on Linux arm64 is noise: its instructions fell 0.1%, and its run-to-run worst cases differ by 20%.

### 2. Floating point

**What changed (2026-11-12, branch `speed-fp`, on phase 1's head with `speed-free-wins` a58f91e):** flush-to-zero in every `Engine::process` call and sample-pack render (`ScopedFlushDenormals`, x86 FTZ+DAZ, Arm64 FPCR.FZ), and the engine's own code built with `-ffp-contract=fast -fno-math-errno -fno-trapping-math -fno-signed-zeros -fassociative-math` (GCC and Clang; MSVC unchanged; `CAW::SDK` stays strict). Never `-ffinite-math-only`. Every reference render passes unchanged (the tightened comparators of `f151501`), on x86-64 GCC 13 and Clang 18 and Arm64 GCC 13 under qemu ([engine](engine.md), "Determinism").

**[Fact, Bench runs, 10 s × 3 runs, the same Neoverse-N2 cores in every run]** mean µs. Before: [43151692751](https://github.com/Kmandevr/C.A.W/actions/runs/43151692751) (commit `9642466`, phase 1 + a58f91e, strict flags). Per flag: [43153040577](https://github.com/Kmandevr/C.A.W/actions/runs/43153040577) (flush-to-zero alone) and [43153509392](https://github.com/Kmandevr/C.A.W/actions/runs/43153509392) (with `-ffp-contract=fast` only). After: [43152503064](https://github.com/Kmandevr/C.A.W/actions/runs/43152503064) (all). Linux x64 ran on different CPUs (AMD EPYC 9V45, Intel Xeon 8573C, EPYC 9V74), so it is not compared; its instruction counts are below.

| Scenario | Android arm64 before | FTZ | + FMA | after (all) | change | Linux arm64 before | after | change |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Typical song (8 tracks) | 855 | 856 | 800 | 789 | −7.7% | 894 | 809 | −9.6% |
| Typical song + extras | 1,192 | 1,188 | 1,103 | 1,089 | −8.6% | 1,212 | 1,080 | −10.8% |
| Flagship heavy, 64 voices held | 4,873 | 4,879 | 4,421 | 4,199 | −13.8% | 4,817 | 4,128 | −14.3% |
| Flagship heavy, 16 voices held | 1,265 | 1,265 | 1,145 | 1,091 | −13.7% | 1,247 | 1,072 | −14.0% |
| Drums kit, 16 pads busy | 337 | 336 | 301 | 296 | −12.0% | 374 | 324 | −13.3% |
| Song, 16 tracks | 1,609 | 1,600 | 1,506 | 1,484 | −7.7% | 1,681 | 1,525 | −9.3% |
| Song, 32 tracks + heavy FX | 5,367 | 5,287 | 5,016 | 4,782 | −10.9% | 5,563 | 5,009 | −10.0% |
| Tail: ringing out | 134 | 133 | 123 | 120 | −9.8% | 130 | 114 | −12.5% |
| Tail: silence after | 19 | 19 | 18 | 18 | −6.2% | 20 | 18 | −7.4% |
| Tail project, no notes | 10 | 10 | 10 | 10 | −0.7% | 11 | 11 | +0.3% |

The 64-voice Flagship and the 32-track song, over budget in the baseline (about 100% of a core), now take 79% and 90% on Android arm64. Worst cases fell with the means (Android song32 8,824 → 5,627 µs; Flagship heavy 5,235 → 4,459 µs).

**[Fact, callgrind, 2026-11-12]** M Ir/s in `Engine::process` (the method of phase 1: `caw_bench 2 500 --runs 1 --only ID`; tail phases as fixed windows: notes 0–2 s, ringing 2–16 s, silence 16–30 s), Linux x64 GCC 13.3 Release, `9642466` against `8bce5ab`. Per flag, cumulative, on `7678418` (the same engine code but a58f91e's 11 lines): flush-to-zero 0.00% everywhere; `-ffp-contract=fast` 0.00% (no FMA in the x86-64 baseline); `-fno-math-errno` Drums −0.8%, others within ±0.05%; `-fno-signed-zeros` about −1% (Flagship +1.5%); `-freciprocal-math` within ±0.1% of that (dropped); `-fassociative-math` a further 1–3%. Clang 18 on the same code, strict against the chosen flags: song8 −1.9%, Drums −3.6%, Flagship heavy −0.6%, song32 −1.8%.

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| First loop (6 tracks) | 246.3 | 234.1 | −5.0% |
| Three tracks | 400.5 | 384.2 | −4.1% |
| Typical song (8 tracks) | 1,148.5 | 1,124.2 | −2.1% |
| Typical song + extras | 1,549.6 | 1,511.3 | −2.5% |
| Flagship heavy, 64 voices held | 6,216.8 | 6,266.3 | +0.8% |
| Flagship heavy, 16 voices held | 1,638.5 | 1,645.0 | +0.4% |
| Drums kit, 16 pads busy | 400.3 | 382.8 | −4.4% |
| Song, 16 tracks | 2,046.4 | 2,009.0 | −1.8% |
| Song, 32 tracks + heavy FX | 6,544.8 | 6,438.1 | −1.6% |
| Tail: notes | 353.1 | 340.8 | −3.5% |
| Tail: ringing out | 239.8 | 228.9 | −4.6% |
| Tail: silence after | 39.4 | 38.0 | −3.6% |
| Tail project, no notes | 24.1 | 24.2 | +0.4% |

- **Typical song:** −7.7% on Android arm64 (−9.6% Linux arm64); most of it is fused multiply-adds (−6.5%), which only Arm64 has, so x86-64 gains only the 2% the fast-math subsets give.
- **Flush-to-zero** costs nothing measurable and gains little in these scenarios (−1.5% on the 32-track song, else within ±0.6%): the kernels' own guards already settle decays at 0, so the bench meets few subnormals. It is kept for what the guards miss (third-party components, new code) at a few cycles per callback; the guards stay ([engine](engine.md), "Determinism").
- **After the audio review (2026-11-12):** sample positions are computed strictly out of line (`src/sample_time.*`), `detmath`'s range reduction is kept from reassociation, `wrap01` normalises −0 in its bits and the flush guard is ordered ([engine](engine.md), "Determinism"). **[Fact, callgrind, x86-64 GCC 13.3 Release, 2 s of playback (a 3 s run minus a 1 s run of `caw_bench S 500 --runs 1 --only ID`), `6717492` against the fixes]** song8 2,394 → 2,403 M (+0.4%), Flagship heavy 16 voices 3,291 → 3,292 M (+0.03%), Drums kit 896 → 891 M (−0.6%). Contraction stays everywhere else, so the Arm64 gain above should hold; the Bench tables were measured before these fixes and are not re-run yet.
- **Flagship on x86-64 GCC:** +0.4–0.8% instructions, all in its unison oscillator loop (`addTwice<6, false>`, +4.3%, GCC's code after reassociation), while its filter and the rest fall. Not acted on: on Arm64, where it ships, Flagship gains 14%.

### 3. Maths

**What changed (2026-11-12, branch `speed-maths`, on phase 2's head `82ee8fe`):** the measured cost of `detmath` itself was small (callgrind, x86-64, song8: about 4% of `Engine::process` inlined from `detmath.hpp`, most of it `finiteOr0`; the Library's `fastmath.hpp` curves 6.6%), so the phase went after the per-sample curves as much as the control-rate calls.

- **Audio rate:** a new `lib::tanhApprox` (a rational fit, within 5e-9 of tanh, about half `fastTanh`'s cost, no branch) for every per-sample tanh in the built-ins: the saturator's curves (`builtin_effects_saturator.cpp`, `curve`), Delay Pro's feedback drive (`builtin_effects_space.cpp`, `DelayPro::run`), the drum drives, shapers and sub (`builtin_drums.cpp` and its `drums/*.inc`), the filter drives (`builtin_fx_filters.cpp`), the analog drive, kit, freqshift, rotary and reverb loops; the `Saturator`'s `processApprox`/`process2Approx` for Flagship's voice-filter drive and distortion (`flagship/voice_filter.inc`, `VoiceFilter`; `flagship/render.inc`, `distortInPlace`) and the distortion component (`builtin_components.cpp`).
- **Control rate, cheaper:** Flagship's voice filters set their SVF and ladder with `setApprox` (`tanApprox`: two `fastSinCycles` instead of `detTan`'s two `detSin`; `flagship/voice_filter.inc`, `VoiceFilter::configure`).
- **Control rate, only on a change (the same bits):** the compressor's attack and release coefficients (`builtin_effects_dynamics.cpp`, `Compressor::control`), the saturator's drive and output gains and its bit depth's `detPow` (`Saturator::control`), the Ensemble's per-voice pans and its mix's sin and cos (`builtin_fx_space_mod.cpp`, `Ensemble::control`).
- **Per sample, hoisted (the same bits):** an LFO on an exponential parameter computed `detLog(max / min)` (and a libm `frexp`) every sample; `denormalizeOffsets` (`params.cpp`) takes it once per block (`component_chain.cpp`, `modulated`). Its `detExp` stays: `note_fx_test.cpp`'s block-split test holds this path to `denormalizeParameter`'s bits (a `fastExp` there failed it).
- **Kept exact:** `detmath`'s functions, every older Library function and `caw_exact_tests`; bit operations, seeded random and hashes untouched. Every reference render passes unchanged: worst stable null −128.9 dBFS (Shimmer busy; most stay at the −132.5 dBFS storage floor) on x86-64 GCC 13 Release and on Arm64 GCC 13 with the engine's flags under qemu.

**[Fact, Bench runs, 10 s × 3 runs, Neoverse-N2 cores both times]** mean µs. Before: [43197482949](https://github.com/Kmandevr/C.A.W/actions/runs/43197482949) (`d6cbd65`: phase 2's head with only the Bench trigger). After: [43199779899](https://github.com/Kmandevr/C.A.W/actions/runs/43199779899) (`727c95d`).

| Scenario | Android arm64 before | after | change | Linux arm64 before | after | change |
|---|---:|---:|---:|---:|---:|---:|
| First loop (6 tracks) | 150.7 | 145.1 | −3.7% | 157.1 | 152.2 | −3.1% |
| Three tracks | 248.1 | 234.7 | −5.4% | 259.5 | 246.1 | −5.2% |
| Typical song (8 tracks) | 789.7 | 761.8 | −3.5% | 815.2 | 778.4 | −4.5% |
| Typical song + extras | 1,088.2 | 1,033.8 | −5.0% | 1,092.7 | 1,035.3 | −5.3% |
| Flagship heavy, 64 voices held | 4,194.2 | 3,960.8 | −5.6% | 4,143.2 | 3,920.9 | −5.4% |
| Flagship heavy, 16 voices held | 1,089.7 | 1,028.7 | −5.6% | 1,070.7 | 1,017.3 | −5.0% |
| Drums kit, 16 pads busy | 294.6 | 280.9 | −4.7% | 322.7 | 311.4 | −3.5% |
| Song, 16 tracks | 1,488.0 | 1,446.1 | −2.8% | 1,547.5 | 1,478.7 | −4.4% |
| Song, 32 tracks + heavy FX | 4,832.0 | 4,623.7 | −4.3% | 5,061.3 | 4,771.2 | −5.7% |
| Tail: notes | 197.7 | 192.5 | −2.6% | 188.6 | 184.3 | −2.3% |
| Tail: ringing out | 120.8 | 118.2 | −2.2% | 114.3 | 112.0 | −2.0% |
| Tail: silence after | 17.7 | 17.8 | +0.6% | 18.0 | 18.0 | 0.0% |
| Tail project, no notes | 10.3 | 10.3 | 0.0% | 11.4 | 11.4 | 0.0% |

**[Fact, callgrind, 2026-11-12]** M Ir per second of audio in `Engine::process`, x86-64 GCC 13.3 Release: a 3 s run minus a 1 s run of `caw_bench S 500 --runs 1 --only ID`, divided by 2 (the tail: its whole 30 s run, the phases together), `82ee8fe` against the changes.

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| First loop (6 tracks) | 250.3 | 246.4 | −1.6% |
| Three tracks | 389.8 | 380.2 | −2.5% |
| Typical song (8 tracks) | 1,201.3 | 1,170.3 | −2.6% |
| Typical song + extras | 1,663.2 | 1,611.0 | −3.1% |
| Flagship heavy, 64 voices held | 6,269.4 | 6,109.6 | −2.5% |
| Flagship heavy, 16 voices held | 1,646.0 | 1,603.8 | −2.6% |
| Drums kit, 16 pads busy | 445.3 | 441.5 | −0.8% |
| Song, 16 tracks | 2,157.2 | 2,107.3 | −2.3% |
| Song, 32 tracks + heavy FX | 6,869.8 | 6,665.5 | −3.0% |
| Tail (30 s: notes, ringing, silence) | 146.0 | 145.2 | −0.5% |
| Tail project, no notes | 24.2 | 24.2 | 0.0% |

- **Typical song:** −3.5% on Android arm64 (−4.5% Linux arm64); kept, as every measured gain is ([decisions](decisions.md), 2026-11-12). The heavy scenarios gain 4–6% on Arm64; the 32-track song is now at 87% of the budget on Android arm64.
- **Arm64 gains more than x86-64:** the rational tanh is multiply-adds and one divide, which Arm64 fuses (phase 2's contraction); on x86-64 without FMA it saves fewer instructions (Drums −0.8%: its tanh calls are out of line there).
- **What is left:** the remaining maths in song8 is the compressor's per-sample dB detection (`fastLog`, `fastExp`, about 0.8%), the delay's and saturator's curves, the modulation path's `detExp` (0.6%, held to its bits) and Drums' sines (`fastSinCycles`, 4% of the Drums kit); the rest of the cost is filters, delay lines, oversamplers and mixing, the subject of phase 4.

### 4. Precision and layout

**What changed (2026-11-12, branch `speed-layout`, on phase 3's head `d636c1e`):** callgrind on phase 3's head showed the remaining cost spread over filters, delay lines, oversamplers and mixing, each run sample by sample with its state loaded and stored per sample and its two sides one after the other. The phase stages those loops over the run (each stage over the whole run, its state in registers) and runs a stereo pair's two sides as one two-wide double vector (`src/stereo_pair.h`: `Pair`, SSE2 or NEON on GCC and Clang, a plain struct elsewhere; the filters' former `filters::Pair` moved there). Each sample meets each side's operations in the scalar order; the engine's flags let the compiler fuse multiply-adds (Arm64) and reassociate, so the vector and scalar code may differ in the last bits.

- **EQ** (`builtin_effects_eq.cpp`, `Eq::run`, `runMono`, `runStereo`): band by band over the run, each band's channel and fade worked out once per run; a stereo band's SVF stages two-wide (`EqFilter::stage`, `scale` added to `eq.hpp`).
- **Delay Pro** (`builtin_effects_space.cpp`, `DelayPro::run`): both sides as one vector: the time glide, the Hermite read, the tone filters (`Svf` accessors added to `filter.hpp`) and the feedback drive (`tanhApproxPair`).
- **Saturator** (`builtin_effects_saturator.cpp`, `runBlock<M>`): staged over the run per mode (ramps, drive and bias, oversampler up, the curve over every oversampled value, down, tape and DC filters, tone, dynamics, mix); the crusher and a mode change keep the per-sample path. The Library's `Oversampler2x` gained `upBlock` and `downBlock` (`oversample.hpp`: `up()`/`down()` over a block, state in registers).
- **Sends** (`engine.cpp`, `Engine::runRoutes`): a send's sum into its destination in float (`routeAdd`; a float sum of two floats is the double sum's rounding, the same bits). The send's and track's gains stay double: rounded to float they moved the mix reference's master crusher's steps (−77 dBFS residual against −120).
- **Kept double:** phase accumulators, the feedback filters (EQ, Delay Pro's tone, the DC blockers, the oversampler's allpasses), delay-line positions and the gains above. Flagship, Drums and the reverbs are unchanged in this phase.
- **Vectorised, checked with `-fopt-info-vec-optimized` and Arm64 disassembly (GCC 13, the engine's flags):** the EQ's per-run loops (`builtin_effects_eq.cpp` lines 142–205: 16-byte vectors on both targets), the send's float sum and settled gain (`engine.cpp`), the Saturator's staged loops (15 loops in `runBlock`); the two-wide code is NEON on Arm64 (instructions on `.2d` vectors: `Eq::run` 287, `DelayPro::run` 161, each `Saturator::runBlock<M>` 148–549, `Oversampler2x::block` 60–65).
- **Every reference render passes unchanged:** worst stable null −128.9 dBFS (Shimmer busy, as before; the EQ, Delay Pro and Saturator references at −131.4 to −132.5 dBFS) on x86-64 GCC 13 Release, Debug with sanitizers, and Arm64 GCC 13 with the engine's flags under qemu.

**[Fact, Bench runs, 10 s × 3 runs, Neoverse-N2 cores both times]** mean µs. Before: [43199779899](https://github.com/Kmandevr/C.A.W/actions/runs/43199779899) (`727c95d`, the code of `d636c1e`). After: [43237437033](https://github.com/Kmandevr/C.A.W/actions/runs/43237437033) (`f6f2d00`).

| Scenario | Android arm64 before | after | change | Linux arm64 before | after | change |
|---|---:|---:|---:|---:|---:|---:|
| First loop (6 tracks) | 145.1 | 145.2 | +0.1% | 152.2 | 153.3 | +0.7% |
| Three tracks | 234.7 | 220.7 | −6.0% | 246.1 | 227.0 | −7.8% |
| Typical song (8 tracks) | 761.8 | 717.9 | −5.8% | 778.4 | 722.4 | −7.2% |
| Typical song + extras | 1,033.8 | 969.6 | −6.2% | 1,035.3 | 958.6 | −7.4% |
| Flagship heavy, 64 voices held | 3,960.8 | 3,970.7 | +0.2% | 3,920.9 | 3,937.3 | +0.4% |
| Flagship heavy, 16 voices held | 1,028.7 | 1,029.1 | 0.0% | 1,017.3 | 1,019.1 | +0.2% |
| Drums kit, 16 pads busy | 280.9 | 279.0 | −0.7% | 311.4 | 311.4 | 0.0% |
| Song, 16 tracks | 1,446.1 | 1,368.3 | −5.4% | 1,478.7 | 1,366.0 | −7.6% |
| Song, 32 tracks + heavy FX | 4,623.7 | 4,201.6 | −9.1% | 4,771.2 | 4,211.8 | −11.7% |
| Tail: notes | 192.5 | 188.6 | −2.0% | 184.3 | 183.0 | −0.7% |
| Tail: ringing out | 118.2 | 115.6 | −2.2% | 112.0 | 111.3 | −0.6% |
| Tail: silence after | 17.8 | 17.6 | −1.1% | 18.0 | 18.0 | 0.0% |
| Tail project, no notes | 10.3 | 10.3 | 0.0% | 11.4 | 11.4 | 0.0% |

**[Fact, callgrind, 2026-11-12]** M Ir per second of audio in `Engine::process`, x86-64 GCC 13.3 Release, measured as in phase 3; before is phase 3's after column (the unchanged scenarios, First loop, Flagship and Drums, count the same to the decimal).

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| First loop (6 tracks) | 246.4 | 246.4 | 0.0% |
| Three tracks | 380.2 | 358.1 | −5.8% |
| Typical song (8 tracks) | 1,170.3 | 1,084.0 | −7.4% |
| Typical song + extras | 1,611.0 | 1,500.2 | −6.9% |
| Flagship heavy, 64 voices held | 6,109.6 | 6,109.6 | 0.0% |
| Flagship heavy, 16 voices held | 1,603.8 | 1,603.8 | 0.0% |
| Drums kit, 16 pads busy | 441.5 | 441.5 | 0.0% |
| Song, 16 tracks | 2,107.3 | 1,955.5 | −7.2% |
| Song, 32 tracks + heavy FX | 6,665.5 | 5,896.1 | −11.5% |
| Tail (30 s: notes, ringing, silence) | 145.2 | 142.0 | −2.2% |
| Tail project, no notes | 24.2 | 24.2 | 0.0% |

- **Typical song:** −5.8% on Android arm64 (−7.2% Linux arm64); the effect-heavy 32-track song −9.1% (−11.7%), now at 79% of the budget on Android arm64.
- **What is left (callgrind, song8 after):** the reverbs (`lib::Reverb::process` 6.9%, `ReverbPro`), Flagship's voice filters (6.8%) and oscillators (`addStackWarp` 4.8%), the effects' silence scan in `EffectBase::process` (3.9%), the EQ's control-rate parameter reads (`Eq::control`, 3.3% inclusive) and Delay Pro (3.0%). Flagship's filters are high-Q feedback filters, which stay double; the parallel mixer (phase 5) is the next step.

### 5. Parallel mixer

The architect's plan (2026-11-12; 5a to 5d built, 5e still **[Proposal]**): run the mix graph's independent nodes on several cores, summing in a fixed order so the output keeps its bits.

- **5a, per-task scratch and pull routes (built, serial, bit-identical):** every slot node has its own scratch (the signal through its inserts, a crossfade's old output) instead of the Engine's shared buffers; the track gain glide's factor is set when the Engine is made, not on first use; sends and sidechain keys are pulled: a source writes each route into a buffer of its own route table (`SendTable::Route::outL/outR`, its key notes in the table), and the destination sums its routes when it runs (`Engine::pullRoutes`) in the old push order (its sources in the order they run, each one's routes by index; the float sums of phase 4), so no node writes another's state; `ModulationHost::forChain` has an output per slot and the master's (the values and samples scratch it points to is still the plan's, used by one chain at a time: per-worker in 5c); what a node retires waits in its own list (at most 8 a chunk) and the callback thread pushes the lists after the graph has run (`flushRetires`), `canRetire` counting what the lists hold.
- **5b, levels (built, still serial):** `GraphExecutor::setRouting` takes order-only dependencies (each send and key) and sorts the order into dependency levels, a stable counting sort, with the output node (the master) alone and last; `processValidated` runs level by level. No node of a level reads another of the same level.
- **5c, `mix_pool` (built, same bits):** `engine/src/mix_pool.{h,cpp}`, portable (`std::thread`, `std::atomic`). Worker threads are made and joined on the control thread (`Engine::startMixPool`; the platform's `startLiveMixPool` before the device starts, `stopLiveMixPool` after it stops). For a level with two or more nodes that may run in parallel, `GraphExecutor` hands them to `MixPool::run`: it publishes the level through an epoch in one 64-bit claim word (epoch, task count, next index, so a late claim can't take an index of the next level), claims tasks itself and spins until the level's done count is reached; it never waits on a sleeping worker and makes no system call unless one sleeps. Workers spin about 50 µs (a pause or yield instruction), then sleep in `std::atomic<uint32_t>::wait` on the epoch; `notify_all` only while the sleepers count is set; parked (no spin) while nothing plays. Each worker holds `ScopedFlushDenormals`. Every node writes only its own buffers and every sum happens at its destination in the fixed order, so the output is the same bits as on one thread. Hardened first (the 5a/5b audio review): each node's retire list gets its share of the queue's room before the graph runs (`assignRetireBudgets`, `canRetireNode`; no shared count, no push mid-graph), the pull tables are staged and swapped in only when `setRouting` accepts, a freed bus flags its own slot (ORed into `routingDirty_` after the graph), the modulation values and samples scratch is per lane (`MixPool::lane()`), and `feedDeviceMidi` reads only its own slot's flags. **Only nodes without parameters and typed ports run in parallel** (their parameter resolution shares the executor's automation scratch and merge counter; the mixer's nodes have none). A node whose chains hold a third-party native component, or that is silent or idle this chunk, runs on the callback thread first. When: `MixParallel::Auto` (live) once the measured load stays above 0.4 for 0.5 s, back to one thread once it stays below 0.08 for 5 s; offline renders `Always` unless a live device runs; never while the bench profiles components. Workers: `MixPool::defaultWorkers()` = min(hardware threads − 1, 3); `caw_bench --threads N`.
  - **[Fact, 2026-11-12, local test]** Android NDK r30's libc++ (Clang 21) defines `__cpp_lib_atomic_wait` (201907) and a static arm64 executable using `std::atomic<unsigned>::wait`/`notify_all` links (`__libcpp_atomic_wait`, `__cxx_atomic_notify_all` from libc++_static) and runs under qemu. **[Fact, Bench run [43258432456](https://github.com/Kmandevr/C.A.W/actions/runs/43258432456), 2026-11-12]** NDK 28.2.13676358 (the APK's) builds `mix_pool.cpp` into the static `android-29` arm64 `caw_bench`, and its `--threads 3` run uses the pool on the Arm64 runner. No futex or WaitOnAddress wrapper was needed.
  - **Checked** (2026-11-12): all 164 reference renders' raw-bit digests the same on 0, 1, 2, 3 and 4 workers (x86-64 GCC 13 Release; Arm64 fast flags under qemu, 0 against 3 workers), and CTest checks it on every CI target (`caw_parallel_identity`: each shard again with `--mix-threads 3`); 200 random routed mixes the same bits as 5a/5b on 0, 1, 2, 3 and 4 workers; `engine/tests/mix_pool_test.cpp`; ThreadSanitizer (Clang 18, `CAW_TSAN`) clean on the pool tests with a 10,000-callback stress run (CI's ThreadSanitizer job, which since the audio merge also runs the input bridge's and the device FIFO's tests) and on the whole `caw_tests` suite with `--mix-threads 3`.
- **5d, platform thread tuning and the 5c audio review (built):** `engine/src/thread_tuning.{h,cpp}` with the platform parts in `engine/platform/thread_tuning_{posix,win,none}.cpp`, as the architect planned (details and dated facts in [engine](engine.md), "Audio threads"; choices in [decisions](decisions.md)). The pool (`Kind::Live` for a device) wakes its workers at the callback's start, before the first chunk's planning, when the last callback used the pool (else the first level published wakes them), and they spin through the callback (levels and chunks) and 50 µs after it, yielding the core every 64 pauses and at most 3 ms without work, then sleep; a level's parallel nodes are published first and longest first (each node's time in the last chunk), its serial nodes run on the callback while the workers start, then the callback claims what is left; each worker touches 64 KB of stack before it serves; the wake word and the run epoch are separate (a restarted pool's workers sat out its first run); a failing node has one rule with and without the pool (its level runs, then the graph stops); the retire room is shared evenly with the remainder going round; an offline render's pool steps aside each callback while a live device runs; Auto measures the callback's wait for workers (`MixPool::takeTimes`) and drops workers, or goes serial for 10 s, while the pool costs more than it gives; workers tune themselves to the callback (never above its priority), keep to the fast cores of a hybrid CPU, and an Android performance hint covers them all; `caw_audio_threads` (C API 24 on its branch, in the library from 28) reports it. Pool size: `MixPool::defaultWorkers()` = the fast cores less one, at most cores − 2 on 4 or fewer cores, at most 4 (2 on the 4-vCPU runners, 3 on an S22+-like 4 big + 4 little phone). `caw_bench --threads auto` uses it.
- **5e, load and battery policy:** how many workers to use for a project's load, and when one core is enough (5d's Auto already drops workers the callback waits on; a battery-aware count is still to do).
- **Native components:** third-party native components run in a serial lane until the module format can declare a component parallel-safe ([decisions](decisions.md)).

**5a and 5b, measured** (2026-11-12, x86-64 GCC 13 Release, the engine's fast flags; callgrind instructions inside `Engine::process` for `caw_bench 2 500 --runs 1 --only ID`; before = `speed-layout` 05f5065, after = this branch merged with it):

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| Typical song (`song8`) | 2,030.2 M | 2,026.4 M | −0.19% |
| 32 tracks + heavy FX (`song32_heavy`) | 11,043.7 M | 11,024.0 M | −0.18% |

The same bits: every reference render's raw float digest (164 renders across the four `caw_tests` shards) and 200 random routed mixes (buses nested, sends, keys into duckers, notes and audio keys, latency compensation, a live send change, a mute, a bus removed and a stop and play) match the old code bit for bit. `engine/tests/mix_graph_test.cpp` checks the levels over random graphs and that level-by-level output is the same bits as the old order.

**5c, measured** **[Fact, Bench run [43258432456](https://github.com/Kmandevr/C.A.W/actions/runs/43258432456), commit `dd50ac7`, 10 s × 3 runs, 256 frames at 48 kHz, budget 5,333 µs, Neoverse-N2 (4 vCPU) for both]** mean µs / worst µs, the mix graph on one thread (`--threads 0`) against 3 pool workers (`--threads 3`, `Always`: every level of two or more busy nodes on the pool, whatever the load). An earlier run on `44f7382` (run [43254413064](https://github.com/Kmandevr/C.A.W/actions/runs/43254413064)) gave means within 3%.

| Scenario | Android arm64, 1 thread | Android arm64, 3 workers | Linux arm64, 1 thread | Linux arm64, 3 workers |
|---|---:|---:|---:|---:|
| First loop (6 tracks) | 146 / 1,038 | 82 / 813 | 154 / 901 | 84 / 1,190 |
| Three tracks | 222 / 550 | 127 / 700 | 227 / 523 | 127 / 794 |
| Typical song (8 tracks) | 719 / 1,147 | 292 / 1,936 | 726 / 1,029 | 291 / 1,399 |
| Typical song + extras | 978 / 1,496 | 414 / 3,010 | 964 / 1,374 | 410 / 3,501 |
| Flagship heavy, 64 voices held | 3,964 / 4,219 | 3,967 / 4,210 | 3,946 / 4,302 | 3,957 / 4,230 |
| Flagship heavy, 16 voices held | 1,029 / 1,127 | 1,029 / 1,129 | 1,021 / 1,144 | 1,020 / 1,119 |
| Drums kit, 16 pads busy | 284 / 446 | 284 / 418 | 312 / 459 | 312 / 463 |
| Song, 16 tracks | 1,369 / 2,345 | 453 / 3,606 | 1,374 / 2,096 | 457 / 4,582 |
| Song, 32 tracks + heavy FX | 4,208 / 5,321 | 1,251 / 3,977 | 4,234 / 4,919 | 1,268 / 4,891 |
| Tail: notes (2 s) | 189 / 223 | 150 / 224 | 184 / 235 | 145 / 222 |
| Tail: ringing out | 116 / 236 | 104 / 252 | 112 / 213 | 100 / 267 |
| Tail: silence after | 17 / 108 | 21 / 234 | 18 / 94 | 22 / 154 |
| Tail project, no notes | 10 / 52 | 15 / 79 | 11 / 71 | 16 / 75 |

What it shows:

- **Means:** the multi-track songs run 2.5–3.4 times faster (the 32-track heavy song from 79% of the budget to 23%); one-track scenarios (Flagship, Drums) are unchanged, as their levels have one busy node.
- **Typical song headroom:** on Android arm64 the baseline's 859 µs (6.2 times the budget) is now 292 µs: **18.3 times the budget**, 2.9 times the baseline's headroom (the owner's target was about 3–4 times). On one thread, with phases 1 to 5b, it is 719 µs (7.4 times).
- **The light scenarios cost a little more on the pool** (the tail's silence and the empty project: +4–5 µs, the claim and wake-up per level): the Auto mode keeps them on one thread (their load is far under 0.4).
- **Worst cases are higher on the pool** in several songs (the 16-track song's 2,345 → 3,606 µs on Android, 2,096 → 4,582 µs on Linux arm64), while the means and p99s fall: a worker preempted in the middle of a node makes the callback spin until it resumes. The runner's 4 vCPUs are fully taken by the callback and 3 workers, with no thread priorities. 5d (below) answers with the 5c review's fixes, 2 workers on 4 cores and the platform tuning; on the runners the worst case where Auto uses the pool is now under the serial one, below Auto's threshold it can still exceed it.
- **[Assumption]** the runner's Neoverse-N2 cores are all the same kind; the S22+'s Cortex-X2/A710/A510 are not, so a worker on a little core can hold a level back. The relative gains are an upper bound for the phone.
- Linux x64 (Xeon 8573C, 4 vCPU, likely two cores with two hyperthreads each): typical song 819 → 466 µs, 32-track song 4,292 → 1,842 µs (run 43254413064).

**5d, measured** **[Fact, Bench runs [43258432456](https://github.com/Kmandevr/C.A.W/actions/runs/43258432456) (5c, `dd50ac7`) and [43279565610](https://github.com/Kmandevr/C.A.W/actions/runs/43279565610) (5d, `156fcf1`), 2026-11-12, 10 s × 3 runs, 256 frames at 48 kHz, budget 5,333 µs, 4-vCPU runners (Neoverse-N2 for the arm64 ones)]** mean / p99 / worst µs; `--threads auto` is `MixPool::defaultWorkers()`, 2 on these 4-core runners (the count a live device gets there). The pool runs `Always` in the bench (every level of two or more busy nodes), and the bench's pool is offline: no thread priority, affinity or hint (an unprivileged runner can't raise priorities anyway), so these numbers measure the 5c review's fixes and the size rule, not 5d's platform tuning.

Android arm64 (static bionic `caw_bench` on the Arm64 runner):

| Scenario | 5c, 1 thread | 5c, 3 workers | 5d, 1 thread | 5d, 2 workers (auto) | 5d, 3 workers |
|---|---:|---:|---:|---:|---:|
| First loop (6 tracks) | 146 / 192 / 1,038 | 82 / 122 / 813 | 146 / 192 / 972 | 73 / 92 / 611 | 68 / 91 / 608 |
| Three tracks | 222 / 278 / 550 | 127 / 155 / 700 | 222 / 278 / 542 | 123 / 152 / 430 | 124 / 153 / 454 |
| Typical song (8 tracks) | 719 / 834 / 1,147 | 292 / 342 / 1,936 | 719 / 831 / 1,164 | 329 / 386 / 1,178 | 293 / 338 / 2,941 |
| Typical song + extras | 978 / 1,154 / 1,496 | 414 / 506 / 3,010 | 976 / 1,151 / 1,517 | 430 / 515 / 974 | 410 / 473 / 2,825 |
| Flagship heavy, 64 voices held | 3,964 / 4,005 / 4,219 | 3,966 / 4,019 / 4,210 | 3,969 / 4,018 / 4,236 | 3,963 / 3,999 / 4,244 | 3,960 / 3,999 / 4,229 |
| Flagship heavy, 16 voices held | 1,029 / 1,040 / 1,127 | 1,029 / 1,043 / 1,129 | 1,029 / 1,041 / 1,151 | 1,029 / 1,040 / 1,258 | 1,032 / 1,043 / 1,147 |
| Drums kit, 16 pads busy | 284 / 374 / 446 | 284 / 375 / 418 | 284 / 376 / 423 | 285 / 377 / 429 | 284 / 377 / 429 |
| Song, 16 tracks | 1,369 / 1,592 / 2,345 | 453 / 530 / 3,606 | 1,360 / 1,580 / 2,411 | 568 / 660 / 1,340 | 471 / 584 / 3,526 |
| Song, 32 tracks + heavy FX | 4,208 / 4,742 / 5,321 | 1,251 / 1,502 / 3,977 | 4,176 / 4,711 / 6,957 | 1,625 / 1,941 / 2,745 | 1,247 / 1,470 / 5,375 |
| Tail: notes (2 s) | 188 / 215 / 223 | 150 / 173 / 224 | 189 / 217 / 286 | 150 / 176 / 197 | 150 / 174 / 269 |
| Tail: ringing out | 116 / 188 / 236 | 104 / 158 / 252 | 115 / 188 / 247 | 105 / 159 / 239 | 105 / 158 / 187 |
| Tail: silence after | 17 / 90 / 108 | 21 / 92 / 234 | 17 / 90 / 96 | 23 / 92 / 105 | 24 / 92 / 124 |
| Tail project, no notes | 10 / 12 / 52 | 15 / 17 / 79 | 10 / 12 / 49 | 16 / 19 / 66 | 16 / 18 / 88 |

Linux arm64:

| Scenario | 5c, 1 thread | 5c, 3 workers | 5d, 1 thread | 5d, 2 workers (auto) | 5d, 3 workers |
|---|---:|---:|---:|---:|---:|
| First loop (6 tracks) | 154 / 204 / 901 | 84 / 126 / 1,190 | 155 / 207 / 846 | 77 / 97 / 483 | 70 / 96 / 4,139 |
| Three tracks | 227 / 290 / 523 | 127 / 162 / 794 | 228 / 291 / 574 | 124 / 159 / 431 | 124 / 159 / 435 |
| Typical song (8 tracks) | 726 / 843 / 1,029 | 291 / 349 / 1,399 | 726 / 843 / 1,080 | 328 / 391 / 616 | 295 / 348 / 1,011 |
| Typical song + extras | 964 / 1,139 / 1,374 | 410 / 519 / 3,500 | 965 / 1,141 / 1,348 | 418 / 511 / 829 | 394 / 467 / 1,162 |
| Flagship heavy, 64 voices held | 3,946 / 3,984 / 4,302 | 3,957 / 3,993 / 4,230 | 3,941 / 3,984 / 4,264 | 3,942 / 3,982 / 4,195 | 3,955 / 3,997 / 4,323 |
| Flagship heavy, 16 voices held | 1,020 / 1,033 / 1,144 | 1,020 / 1,032 / 1,119 | 1,020 / 1,035 / 1,117 | 1,019 / 1,037 / 1,124 | 1,020 / 1,036 / 1,115 |
| Drums kit, 16 pads busy | 312 / 410 / 459 | 312 / 411 / 463 | 313 / 414 / 463 | 314 / 412 / 462 | 313 / 412 / 467 |
| Song, 16 tracks | 1,374 / 1,598 / 2,096 | 457 / 559 / 4,582 | 1,378 / 1,616 / 2,128 | 584 / 689 / 1,364 | 478 / 576 / 3,505 |
| Song, 32 tracks + heavy FX | 4,234 / 4,785 / 4,919 | 1,268 / 1,546 / 4,891 | 4,261 / 4,842 / 5,589 | 1,643 / 1,885 / 2,300 | 1,276 / 1,445 / 5,194 |
| Tail: notes (2 s) | 184 / 213 / 235 | 145 / 172 / 222 | 185 / 218 / 288 | 146 / 170 / 209 | 146 / 170 / 206 |
| Tail: ringing out | 112 / 184 / 213 | 100 / 154 / 267 | 112 / 185 / 215 | 101 / 155 / 173 | 101 / 155 / 183 |
| Tail: silence after | 18 / 87 / 94 | 22 / 88 / 154 | 18 / 87 / 100 | 24 / 88 / 131 | 24 / 89 / 147 |
| Tail project, no notes | 11 / 13 / 71 | 16 / 18 / 75 | 11 / 14 / 46 | 17 / 21 / 93 | 17 / 21 / 70 |

Linux x64 (4 vCPU, two cores with two hyperthreads each **[Assumption]**):

| Scenario | 5c, 1 thread | 5c, 3 workers | 5d, 1 thread | 5d, 2 workers (auto) | 5d, 3 workers |
|---|---:|---:|---:|---:|---:|
| First loop (6 tracks) | 133 / 177 / 1,015 | 101 / 145 / 727 | 90 / 118 / 520 | 57 / 78 / 332 | 55 / 82 / 342 |
| Three tracks | 226 / 296 / 588 | 170 / 214 / 765 | 152 / 193 / 369 | 105 / 132 / 297 | 107 / 135 / 1,019 |
| Typical song (8 tracks) | 693 / 824 / 1,176 | 398 / 462 / 1,465 | 476 / 551 / 1,566 | 265 / 304 / 518 | 251 / 283 / 3,334 |
| Typical song + extras | 900 / 1,077 / 1,673 | 568 / 654 / 1,674 | 602 / 702 / 883 | 354 / 399 / 569 | 352 / 393 / 3,297 |
| Flagship heavy, 64 voices held | 3,426 / 3,932 / 6,202 | 3,424 / 3,648 / 6,288 | 2,465 / 2,588 / 4,795 | 2,464 / 2,506 / 3,254 | 2,468 / 2,512 / 3,086 |
| Flagship heavy, 16 voices held | 867 / 928 / 1,167 | 872 / 941 / 1,158 | 624 / 650 / 994 | 623 / 638 / 738 | 622 / 639 / 729 |
| Drums kit, 16 pads busy | 289 / 372 / 461 | 298 / 395 / 576 | 200 / 259 / 312 | 201 / 258 / 298 | 200 / 258 / 298 |
| Song, 16 tracks | 1,256 / 1,500 / 2,644 | 615 / 720 / 3,789 | 844 / 974 / 1,516 | 423 / 485 / 882 | 380 / 444 / 1,100 |
| Song, 32 tracks + heavy FX | 3,859 / 4,561 / 6,898 | 1,650 / 2,130 / 5,574 | 2,436 / 2,752 / 3,671 | 1,144 / 1,291 / 1,984 | 1,025 / 1,163 / 5,049 |
| Tail: notes (2 s) | 190 / 229 / 273 | 199 / 236 / 267 | 130 / 148 / 156 | 129 / 148 / 154 | 132 / 150 / 154 |
| Tail: ringing out | 115 / 189 / 226 | 135 / 213 / 1,152 | 76 / 128 / 144 | 87 / 135 / 145 | 89 / 138 / 514 |
| Tail: silence after | 17 / 89 / 117 | 28 / 118 / 143 | 12 / 58 / 67 | 16 / 76 / 94 | 17 / 77 / 87 |
| Tail project, no notes | 10 / 15 / 58 | 19 / 27 / 80 | 7 / 10 / 28 | 10 / 17 / 39 | 11 / 18 / 62 |

What it shows:

- **The worst case where Auto turns the pool on** (a serial mean above 0.4 of the budget, 2,133 µs: the 32-track heavy song and the 64-voice Flagship): on 2 workers the 32-track song's worst is 2,745 µs on Android (serial 6,957), 2,300 on Linux arm64 (serial 5,589) and 1,984 on Linux x64 (serial 3,671), and it stayed far under the serial worst in all five 5d runs (also [43267636589](https://github.com/Kmandevr/C.A.W/actions/runs/43267636589), [43270636251](https://github.com/Kmandevr/C.A.W/actions/runs/43270636251), [43271679940](https://github.com/Kmandevr/C.A.W/actions/runs/43271679940) and [43273127862](https://github.com/Kmandevr/C.A.W/actions/runs/43273127862), each a step of the code above). The 64-voice Flagship never hands the pool a level (one busy node per level) and its workers stay asleep, so it runs the serial path: here 4,244 against 4,236 µs on Android, 4,195 against 4,264 on Linux arm64, 3,254 against 4,795 on x64; across the runs the two differ by −7% to +5% on arm64, where the 1-thread worst alone ranged 4,172–4,522 µs, and once by +63% on a noisy x64 runner (run 43273127862). **So the rule holds on these runners where Auto would use the pool, and Auto stays on.**
- **Below Auto's threshold**, in this run the multi-track songs' 2-worker worst cases are under the 1-thread ones (the 16-track song 1,340 against 2,411 µs on Android, 1,364 against 2,128 on Linux arm64) but Android's typical song (1,178 against 1,164); the rest above serial are scenarios that hand the pool nothing or little (the 16-voice Flagship and Drums, within 10%) and the near-silent tail (+9 to +47 µs, far under the budget). Earlier runs had spikes above serial there (Linux arm64 16 tracks 2,492 against 2,371 and the typical song 1,783 against 1,087 in run 43273127862; 4,578 against 2,443 in run 43270636251, before the yield): a worker the system preempts in the middle of a node still holds its level back, and these runners give no thread priority. Auto does not use the pool for these (their load is 14–26%); on a slower phone the same projects could pass 0.4. **[Assumption]** the phone's urgent-audio workers, its big cores and the ADPF hint keep such spikes down; the owner checks on the S22+.
- **3 workers on 4 vCPUs** (`--threads 3`, no longer the default on 4 cores): with the workers spinning through the callback, every vCPU was busy and the worst cases rose (Android 32 tracks 7,395 µs, run 43271679940); since a spinning worker yields its core every 64 pauses the system's threads run there instead of preempting a node (Android 32 tracks 5,375 here, 16 tracks 3,526), still above serial in places: the cores − 2 rule is why the default is 2 there.
- **Means:** on arm64, 2 workers are 2.6 times faster than one thread on the 32-track song and 2.4 times on 16 tracks (3 workers 3.3 and 2.9); on Linux x64 2.1 and 2.0. 5d's 3-worker means match 5c's within 5%. The light scenarios cost 6–7 µs more on the pool (the wake and claim per level), which Auto keeps on one thread. The wake fix (run 43270636251) took back a 20% mean loss on Linux x64's Flagship that idle workers spinning on hyperthread siblings caused in the first 5d run.

**After the audio merge, measured** (2026-11-13, the device FIFO, shedding's recovery and the capture bridge merged with 5a–5d, C API 28). **[Fact, this container: Xeon 2.1 GHz, 4 vCPU, shared with other work, Linux x64 GCC Release, `caw_bench 10 500 --runs 1`, five runs interleaved serial / Auto / Always, 2 workers (`--threads auto`)]** median mean / median p99 / median worst µs, and the worst's range over the runs:

| Scenario | 1 thread | Auto (`--mode auto`) | Always |
|---|---:|---:|---:|
| Typical song (8 tracks) | 677 / 942 / 2,555 (1,777–13,303) | 675 / 1,040 / 2,593 (1,585–3,894) | 349 / 489 / 1,292 (1,061–6,443) |
| Typical song + extras | 901 / 1,158 / 2,458 (1,879–3,595) | 892 / 1,136 / 1,966 (1,867–4,043) | 468 / 804 / 1,660 (1,276–4,487) |
| Flagship heavy, 64 voices held | 2,956 / 4,778 / 6,673 (5,526–10,218) | 2,919 / 4,637 / 6,285 (5,108–12,796) | 2,922 / 4,042 / 6,079 (4,838–17,134) |
| Song, 16 tracks | 1,200 / 2,003 / 3,012 (2,518–3,502) | 1,226 / 2,150 / 3,277 (2,705–6,715) | 603 / 1,006 / 4,757 (1,540–20,622) |
| Song, 32 tracks + heavy FX | 3,903 / 6,342 / 7,282 (6,765–9,300) | 1,722 / 3,853 / 6,757 (6,128–7,373) | 1,569 / 2,257 / 4,409 (3,328–7,768) |

- **Where Auto uses the pool** (a serial load above 0.4: here the 32-track song) the worst case is under the serial one in the median and the range (6,757 against 7,282 µs; at most 7,373 against 9,300), and the mean falls 56%. Its p99 and three of its five worst cases are the serial half-second before Auto turns on (the worst at the first callback after Play).
- **Where Auto stays serial** (the songs under 0.4 here) or the pool gets no level (the 64-voice Flagship: one busy node per level, so its workers sleep; `user` time equals real time), Auto runs the one-thread path: in callgrind, `Engine::process` for 2 s of the 64-voice Flagship is 11,338.1 M instructions on one thread and 11,338.3 M with the pool started (+0.002%). Its worst cases differ from serial both ways by this container's noise: in six more interleaved pairs, Flagship 5,929 against 6,665 µs (serial up to 9,942, Auto up to 15,746, which a 0.002% difference in work can't make) and the 16-track song 3,786 against 2,984. So the rule holds: Auto is never worse than serial, it uses the pool only where its worst case is lower, and it falls back to one thread below 0.08 of load or while the pool costs more than it gives (5d).
- **After the audio review's fixes** (the same day: shedding by the played deadline, Auto turned off before a shed it may cause, a 0.7 s settle), two more sets of five interleaved pairs, measured while another worktree's build and tests kept this container's 4 vCPUs busy (load average 6–9) **[Fact]**: the 32-track song's Auto mean stayed under serial (2,319 and 2,954 against 4,197 and 3,949 µs), but its worst and p99 were above serial in one set (worst median 11,025 against 8,610 µs, p99 7,107 against 6,102) and below in the other (9,483 against 12,076). With no core free, a worker the system preempts mid-node holds its level back, and the 5d fallback goes by the mean wait, not the tail, so it stayed on. The 64-voice Flagship (the serial path either way) differed by noise both ways (worst median 9,018 against 7,594, then 6,011 against 7,140).
- **Auto's tail guard (built 2026-11-13, Claude's choice for the owner to confirm; [engine](engine.md), "Overload, and coming back"):** Auto now also goes serial for `kMixRetrySeconds` when late callbacks (a missed played deadline, raw load 1 or more) take a clearly larger share of the time on the pool than serial: more than 2 percentage points (`kMixTailMargin`) for 1 s, each share a 2 s average (`mix_pool_auto_goes_serial_when_the_pool_makes_late_callbacks`: one pooled callback in 20 late, with a worker really held 6 ms in it, turns Auto off before the wait rule drops a worker; the lateness is reported rather than timed, so a sanitizer or loaded build gives the same result). **[Fact, this container, Linux x64 Release, on `tail-guard` (Main 8b67c19 and the guard), 2026-11-13]** with the guard on the deadline, five interleaved pairs at a load average of 0.7–1.2 (the bench itself): the 32-track song kept Auto on in every run, with no guard fallback and nothing shed: mean 1,782 against 4,145 µs serial, p99 4,050 against 6,396, worst median 4,873 (4,450–6,517) against 20,359 (7,550–23,939). An earlier version that counted callbacks over 0.85 rather than missed deadlines went serial in one of five runs at a load average of 1.0–1.9, and the song, at 80% of the budget on one thread, then shed a layer: why the guard counts missed deadlines. Under heavy outside load (a load average of 4–9 from other builds and tests) the guard went serial in every run, as meant: there the pool's worst case was 75–326 ms against serial's 10–79 ms. **[Assumption]** the phone, with nothing else running and its urgent-audio workers, behaves as these quiet runs; the guard covers it if not.
- **Always below Auto's threshold** still spikes over serial in places (the 16-track song up to 20,622 µs): why Auto, the default, does not use it there. No layer was shed in the Auto runs (the bench says so when one is).

### A2. Flagship voices side by side

**What changed (2026-11-12, branch `speed-flagship`, on `b0f8e08`: phases 1–4 merged; beta readiness plan item A2):** callgrind on `b0f8e08` (`caw_bench 2 500 --runs 1 --only flagship_heavy16`, instructions in `FlagshipInstrument::render`, 3,136 M) put the fold warp's oversampled stack at 50% (`addTwice`, its two decimators alone 10%), the other two oscillators' unwarped copies at 25% (`addStack`) and the voice filters with their drive at 12%. The filters are few instructions but a long chain of dependent operations per sample, so their share of the time is larger than their share of the instructions.

- **The fold decimators** (`flagship/osc_stack.inc`, `Decimator2x`): a block at a time with the state in registers, and a stereo voice's left and right decimators in one loop (four all-pass chains: two two-wide vectors, each lane `lib::AllpassChain`'s arithmetic), instead of each side sample by sample with its state loaded and stored per stage. Callgrind: `addTwice` 1,580 → 1,265 M.
- **Fixed-length loops for a whole period** (`addTwice<W, Morph, N>`, `addTwiceWarp`): the usual 16-frame piece gets loops of a known length. The same for `addStack` made GCC vectorise its fixed-point phases worse (+66 M), so it stays at a run-time length.
- **Several voices' filters side by side** (`FlagshipInstrument::startVoice`, `finishVoices`, `filterStereo`, `filterMono`; `VoiceFilter::stereoSideBySide`, `monoSideBySide`; the Library's new `MultiLadder::processPairs<Mode, K>` and `Svf::lowpassPairs<K>` in `filter.hpp`, which `processPair` now calls): each voice's oscillators go into its own buffers and wait in a queue of up to 8 voices; voices whose filter 1 (then filter 2) is the same ladder or SVF low-pass run in one loop, K stereo pairs (two centred voices share one two-wide vector), and every voice's level and sum are then added in the voices' order, as the one-voice path adds them. A voice that ends in `finishVoices` (after the pool's walk has kept it in its list) is dropped from the list at the end of the period (`VoicePool::dropSilent`, audio review of A2, 2026-11-12). K is 4 on x86-64 and 2 on Arm64 (measured below; four voices' ladder state spills on Arm64: 62 q-register stack loads and stores in `processPairs<LowPass, 4>` against 15 for 2).
- **Measured and not kept (no gain):** the copies' high-rate frame offsets worked out once for every copy (`addTwice` 1,082 → 1,083 M), and two unison copies summed into the high-rate buffers in one pass (1,082 → 1,093 M). The unwarped and folded copies' per-sample work (indices, the table reads, which neither SSE2 nor NEON can gather, the interpolation and the fold) is already four-wide float; what is left there is the work itself.
- **Kept double:** the ladder and SVF states (resonant, low-cutoff feedback), the decimators' all-passes and the oscillators' 32-bit fixed-point phases. No float lanes were added.
- **Vectorised, checked:** GCC 13 for Arm64 with the engine's flags (`-fopt-info-vec-optimized`): `addCopy`'s passes (lines 819, 841) and `addTwice`'s (927, 952, 958) are vectorised loops; in the Arm64 disassembly `MultiLadder::processPairs<LowPass, 2>` has 69 instructions on `.2d` vectors, `Svf::lowpassPairs<2>` 23, `Decimator2x::downBlock<true>` 41 and `addTwice<Fold, false, 16>` 256 on `.4s`. Clang 18 for Arm64 (`-Rpass=loop-vectorize`) vectorises the same `addCopy` and `addTwice` loops.
- **The same within the tolerance tests; bit-identical on the builds checked:** the engine builds with `-ffp-contract=fast -fassociative-math`, so the scalar `Svf::lowpass` and the paired vector `step`, the ladder's `Lane::step` and `processPairs`, and `addTwice` with N = 16 and N = 0 where a block splits a period may be fused or reordered differently (about 1 ulp under FMA): the identity holds by the compiler's code generation, not by construction. Perceptual identity is the rule (owner, [decisions](decisions.md), 2026-11-12). `caw_exact_tests` checks `processPairs<Mode, K>` and `lowpassPairs<K>` (K = 2 and 4) bit for bit against 2K filters one at a time, built strict; `caw_tests` checks the same within one float step plus 1e-12 of the peak under the engine's flags, and that twelve Flagship notes played together (centred ladders two to four side by side, a stereo SVF pair, a lone ladder high-pass, an SVF high-pass, filter off, mono and stereo, notes starting and ending mid-period, uneven blocks) null below −120 dBFS against the sum of each note played alone (`flagship_test.cpp`; a primer voice from frame 0 in every run, since the instrument volume rises from 0 over the first period after a reset and so is not the same for a note that starts an instrument and one that joins it). On the builds checked: a scratch render of 15 Flagship patches (the heavy patch at 16 and 7 voices, the default, mixes below 1, parallel routing with ladder BP and SVF HP, ladder HP and SVF LP at mix 0.5, centred ladder and SVF voices, the shared SVF, stereo SVF, bypass, quantize, 2x FM, Osc FM with fold; uneven blocks, staggered notes and releases) gives bit-identical output against `b0f8e08` on x86-64 GCC 13 and on Arm64 GCC 13 with the engine's flags (FMA contraction on) under qemu. Every reference render passes unchanged on x86-64 GCC 13 Release, Debug with sanitizers, and Arm64 GCC 13 with the engine's flags under qemu.

**[Fact, Bench runs, 10 s × 3 runs, Neoverse-N2 cores both times]** mean µs (worst % of the budget). Before: [43260646583](https://github.com/Kmandevr/C.A.W/actions/runs/43260646583) (`b0f8e08`). After: [43267697713](https://github.com/Kmandevr/C.A.W/actions/runs/43267697713) (`49dca71`).

| Scenario | Android arm64 before | after | change | Linux arm64 before | after | change |
|---|---:|---:|---:|---:|---:|---:|
| Flagship heavy, 64 voices held | 3,960.3 (78.9%) | 3,173.9 (67.2%) | −19.9% | 3,941.9 (79.0%) | 3,424.7 (69.6%) | −13.1% |
| Flagship heavy, 16 voices held | 1,028.1 (21.5%) | 832.5 (18.1%) | −19.0% | 1,019.4 (21.2%) | 891.0 (18.6%) | −12.6% |
| Typical song (8 tracks) | 711.8 | 687.5 | −3.4% | 715.4 | 703.4 | −1.7% |
| Typical song + extras | 966.8 | 949.2 | −1.8% | 950.4 | 940.3 | −1.1% |
| Song, 16 tracks | 1,342.1 | 1,301.8 | −3.0% | 1,359.4 | 1,341.0 | −1.4% |
| Song, 32 tracks + heavy FX | 4,107.3 | 4,067.3 | −1.0% | 4,177.8 | 4,222.5 | +1.1% |

The other scenarios have no Flagship and moved within the runners' noise. The filters' group size, timed in one Bench run ([43266125720](https://github.com/Kmandevr/C.A.W/actions/runs/43266125720), 10 s, two runs each, Flagship heavy 64 voices, mean µs): one voice at a time (the decimators and fixed loops only) 3,319 / 3,590 / 3,594 on Android arm64 / Linux arm64 / Linux x64; two voices 3,171–3,194 / 3,407–3,420 / 3,329; four 3,178–3,186 / 3,425–3,428 / 3,249–3,260. So most of the gain is the decimators, and side by side adds 4–5% on Arm64 and 10% on x86-64.

**[Fact, callgrind, 2026-11-12]** M Ir per second of audio in `Engine::process`, x86-64 GCC 13.3 Release (`caw_bench 2 500 --runs 1 --only <scenario>`, divided by 2):

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| Flagship heavy, 64 voices held | 6,108.4 | 5,666.6 | −7.2% |
| Flagship heavy, 16 voices held | 1,603.6 | 1,493.4 | −6.9% |

- **What is left (callgrind, flagship_heavy16 after):** the fold stack (`addTwice` with its table reads, 43%), the unwarped copies (`addStack`, 25%), the filter drive (`VoiceFilter::begin`, 5%) and the ladders (4%). The next step taken was a fold at the sample rate with half the table reads ([A6](#a6-flagship-fold-and-drive-197)).

### A3. The first callback after Play

**What changed (2026-11-13, branch `engine-a345`, on `d932771`; beta readiness plan A3):** callgrind of the first callback after Play (the bench's way: the project set, 0.25 s stopped, then Play; 256 frames) against the steady mean found two kinds of first-time work, both on the audio thread:

- **Two resets of every instrument:** `startPlay` reset each track's instrument, then its first `runInstrument` reset it again (`instrumentIdle`). For `org.caw.drums` that clears every voice and its room reverb (`DrumsProcessor::reset`, 6.6 M of song8's 12.2 M instructions). Now `ComponentChain::reset` is a no-op when nothing has run since the last one (`clean_`, set by `reset`, cleared by `process` and `runModulator`), and an instrument chain of built-ins is reset once when it is built, on the control thread (`ComponentChain::make`), so the audio thread's resets at Play find it clean. A component's `reset` puts it back as `activate` left it, so nothing heard changes. A chain holding a loaded (Trusted) component is not reset at build: the native ABI says nothing about which thread may call `reset`, and another instance may be running on the audio thread, so its reset stays on the audio thread (audio review, 2026-11-13). Every path that runs a processor clears `clean_` first; a debug assert at the call sites checks it.
- **Every parameter resolved for the first time:** a chain's first block resolved each component's every parameter (`resolveEntry`: song8's drums alone have thousands; 21,645 resolves, 2.3 M instructions in First loop's first callback). Now each component's values are resolved when the chain is built, and a block where only the play state changed (a Play, or stopped to playing) and no lane drives the component keeps its values, as the full pass would give them; a Play still ends knob overrides (`anyTouched`). `ComponentAutomation::anyLane` says which components a lane drives.

**[Fact, callgrind, 2026-11-13]** instructions in `Engine::process`, x86-64 GCC 13.3 Release, the first callback after Play and the mean of callbacks 40–139:

| Scenario | First callback before | after | Steady mean |
|---|---:|---:|---:|
| First loop (6 tracks) | 10.38 M | 1.45 M | 1.23 M |
| Typical song (8 tracks) | 12.23 M | 3.17 M | 5.26 M |

**[Fact, Bench runs, 10 s × 3 runs]** worst callback µs (worst ÷ mean; when not 0.00 s, the worst is no longer the first callback). Before: [43348511989](https://github.com/Kmandevr/C.A.W/actions/runs/43348511989) (`72724e6`, `d932771`'s engine). After: [43349254446](https://github.com/Kmandevr/C.A.W/actions/runs/43349254446) (`eb2b111`). Means moved within ±1% on the arm64 targets.

| Scenario | Android arm64 before | after | Linux arm64 before | after | Linux x64 before | after |
|---|---:|---:|---:|---:|---:|---:|
| First loop (6 tracks) | 996 at 0.00 s (6.8×) | 251 at 0.00 s (1.7×) | 847 at 0.00 s (5.5×) | 272 at 2.67 s (1.8×) | 866 at 0.00 s (6.8×) | 271 at 8.43 s (2.1×) |
| Three tracks | 559 at 0.00 s (2.6×) | 309 at 0.00 s (1.5×) | 515 at 0.00 s (2.4×) | 379 at 5.34 s (1.7×) | 471 at 0.00 s (2.4×) | 333 at 1.44 s (1.7×) |
| Typical song (8 tracks) | 1,170 at 0.00 s (1.7×) | 856 at 8.66 s (1.2×) | 1,072 at 0.00 s (1.6×) | 872 at 5.33 s (1.3×) | 1,043 at 0.00 s (1.7×) | 1,421 at 1.09 s (2.3×) |
| Typical song + extras | 1,544 at 0.00 s (1.6×) | 1,263 at 3.91 s (1.3×) | 1,353 at 0.00 s (1.5×) | 1,398 at 8.86 s (1.5×) | 1,374 at 0.00 s (1.7×) | 1,142 at 9.62 s (1.4×) |
| Song, 16 tracks | 2,323 at 0.00 s (1.8×) | 1,607 at 8.36 s (1.2×) | 2,020 at 0.00 s (1.5×) | 1,600 at 9.58 s (1.2×) | 2,254 at 0.00 s (2.1×) | 2,117 at 2.86 s (2.0×) |
| Song, 32 tracks + heavy FX | 5,690 at 0.00 s (1.4×) | 5,850 at 4.81 s (1.4×) | 4,767 at 3.91 s (1.2×) | 4,872 at 5.81 s (1.2×) | 5,493 at 0.00 s (1.7×) | 6,133 at 5.78 s (1.9×) |

- After the change the first callback is the worst only on Android arm64's two smallest projects, at 1.5–1.7× the mean (the first block's note-ons), and nowhere on Linux; the worst cases left come mid-play and move between runs (the shared runners' noise; Linux x64's song8 worst rose with no change in its mean). The Flagship-only scenarios were already at about 1.1× (Flagship's reset is cheap) and are unchanged.
- **Test:** `the_first_callback_after_play_allocates_nothing_and_costs_about_the_mean` (`caw_rt_tests`, `engine_rt_test.cpp`): drums with glue and room plus a Flagship through a chorus, set and left stopped for 0.25 s, then Play; the first callback allocates nothing and, the best of 7 fresh engines, costs at most 2× the callbacks that start the loop again (1–4 bars on, the same beat-1 notes; until 2026-12-03 the mean of callbacks 20–120, where the beat's own work read as start-up cost: 1.90–2.26× locally and 2.02–2.19× on CI's runner against 1.02–1.27× now, #316). It failed before the change (2.4× and 3.5× in two runs) and passes after (1.3×).
- Every reference render and golden passes unchanged (Release and Debug with sanitizers, x86-64 GCC 13).

### A4. Per-callback loops over the slots in use (#133)

**What changed (2026-11-13, branch `engine-a345`):** #133's item 2 (`c31b95c`, 2026-11-11) had already moved the per-chunk loops (`planChunk`, `updateSolo`, the preview and overload scans, routing) onto the ascending in-use list (`live_`). What still scanned the whole capacity: `startPlay`'s three loops, with `updateSolo` called once per active slot inside one of them (slots × in-use list), and `wakeMonitors`, which runs every stopped callback while input monitoring is wanted. They now walk `live_` (an active slot is always listed: Install and ConfigureBus list it, and a slot leaves only when inactive), and solo is worked out once per Play; a slot that leaves the list clears its tail flags, which `startPlay` used to clear for every slot. Still over the capacity, once per event and not per callback: `endPlayback` (Stop's fade end), the tempo change's note release, `ClearOverload` (the overload shedding work on branch `bt-clicks`), a device's all-notes-off and the previews' release-all.

**[Fact, callgrind, 2026-11-13]** M Ir per second of audio in `Engine::process`, x86-64 GCC 13.3 Release, `caw_bench 2 500 --runs 1 --only ID` divided by 2, `d932771` against `410f700` (A3 and A4 together; the difference is the first callback's, A3, since these scenarios run at capacity 64 with every per-chunk loop already bounded):

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| Typical song (8 tracks) | 1,031.1 | 1,026.0 | −0.5% |
| Song, 32 tracks + heavy FX | 5,585.7 | 5,564.0 | −0.4% |
| Tail project, no notes | 24.3 | 24.1 | −0.8% |

### A5. CPU features

**What each build enables (checked 2026-11-13 in `engine/CMakeLists.txt`, `bench.yml`, `engine.yml` and `app/android/app/build.gradle.kts`):** no build passes `-march`, `-mcpu` or `/arch`. Linux x64 (GCC 13) and Windows x64 (MSVC then; clang-cl since 2026-11-13) therefore target the x86-64 baseline: SSE2, no AVX and no FMA (MSVC's default `/arch:SSE2`, clang-cl's `x86_64-pc-windows-msvc` default). Linux arm64 (GCC 13) and Android (NDK 28.2 Clang, `arm64-v8a` only, the app's single ABI) target Armv8-A, where NEON (Advanced SIMD) and fused multiply-add are part of the baseline, so they already have both (phase 2's contraction uses them). The two-wide `Pair` code (`src/stereo_pair.h`) is SSE2 on x86-64 and NEON on Arm64.

**Measured: the whole engine built for x86-64-v3 (AVX2, FMA) against the baseline, on one runner, alternating, 3 runs each.** **[Fact, Bench run [43349254446](https://github.com/Kmandevr/C.A.W/actions/runs/43349254446), temporary jobs since removed; mean µs, the median of 3]**

| Scenario | GCC 13 baseline | `-march=x86-64-v3` | change | MSVC default | `/arch:AVX2` | change |
|---|---:|---:|---:|---:|---:|---:|
| Typical song (8 tracks) | 439.1 | 371.3 | −15.4% | 802.2 | 817.2 | +1.9% |
| Flagship heavy, 64 voices held | 2,013.4 | 1,428.8 | −29.0% | 6,273.2 | 6,194.1 | −1.3% |
| Drums kit, 16 pads busy | 202.8 | 166.3 | −18.0% | 312.8 | 314.4 | +0.5% |
| Song, 32 tracks + heavy FX | 2,322.6 | 1,932.7 | −16.8% | 4,344.7 | 4,413.3 | +1.6% |

GCC on AMD EPYC 9V45 (run 43349254446; an earlier run, [43337163191](https://github.com/Kmandevr/C.A.W/actions/runs/43337163191), on another x64 runner, gave −15%, −25%, −17% and −15%); MSVC on AMD EPYC 9V74. Every test, reference renders included, passes with `-march=x86-64-v3` (x86-64 GCC 13 Release, 2026-11-13).

- **GCC gains 15–29%** from AVX2 and FMA together (with `-ffp-contract=fast`, x86-64-v3 brings phase 2's fused multiply-adds to x86-64), spread over the whole engine rather than a few kernels.
- **MSVC gains nothing** from `/arch:AVX2` (±2%): it keeps `/fp:precise` (no contraction) and its vectoriser leaves the same loops scalar.
- **MSVC is the slow x86-64 build:** on the same CPU model in one run (EPYC 9V74, 43349254446), Windows x64 took 797 µs for the typical song against GCC's 615, and 6,274 µs for the heavy Flagship against 2,716 (2.3×).
**Windows engine on clang-cl (owner, 2026-11-13, #199; built on branch `b1-extras`):** the same runner, alternating, two rounds of `caw_bench 10 500 --runs 3 --threads 0` each, the means averaged. **[Fact, Bench run [43507245072](https://github.com/Kmandevr/C.A.W/actions/runs/43507245072), AMD EPYC 9V74, a temporary step since removed]** Mean callback (µs):

| Scenario | MSVC 19.51 (`/fp:precise`) | clang-cl 22.1.3 (engine flags) | change |
|---|---:|---:|---:|
| First loop (6 tracks) | 158.9 | 132.1 | −16.9% |
| Three tracks | 246.0 | 211.4 | −14.1% |
| Typical song (8 tracks) | 796.4 | 663.1 | −16.7% |
| Flagship heavy, 64 voices held | 5,583.2 | 3,097.5 | −44.5% |
| Drums kit, 16 pads busy | 313.4 | 277.0 | −11.6% |
| Song, 16 tracks | 1,420.2 | 1,246.4 | −12.2% |
| Song, 32 tracks + heavy FX | 4,280.3 | 3,762.4 | −12.1% |

The two rounds of each agree within 5%. Every engine test passes with it on Windows (Engine run [43505893182](https://github.com/Kmandevr/C.A.W/actions/runs/43505893182)); the x86-64 baseline is unchanged (no AVX2), so x86-64-v3 for clang-cl is still to measure. Bench runs before 43505897645 timed MSVC on Windows; compare Windows numbers across that line only with this table.

- **Not built (no gain where it would ship):** runtime dispatch only pays on x86-64, whose shipped build was the Windows app's MSVC, where the wider instruction set measured no gain (clang-cl, shipped since 2026-11-13, is not yet measured at x86-64-v3). GCC/Clang `target_clones` on a few kernels would not reach the engine-wide gain above (callees not inlined stay baseline) and does not exist in MSVC; a second AVX2 copy of the whole engine compiled into one binary breaks the one-definition rule (the linker may give baseline code an AVX2 copy of an inline Library function). Arm64 needs none: NEON and FMA are its baseline. The Windows engine DLL is built with clang-cl and the engine's GCC/Clang flags since 2026-11-13 (above). **[Proposal]** for the owner: measure x86-64-v3 for it, shipped either as a second DLL chosen at load by a CPU check or as the minimum Windows CPU (AVX2: Intel Haswell 2013, AMD Excavator 2015 and later); both change the Windows build, so neither is done here.


### A6. Flagship fold and drive (#197)

**What changed (2026-11-13, branch `flagship-speed`, on `e816cbc`; owner's approval on GitHub issue #197, [decisions](decisions.md)):** callgrind of `flagship_heavy` had the fold stack at 46% (`addTwice<Fold, …, 16>`: osc 1's 16 copies × 64 voices at twice the rate, a fold per copy per half-sample), the unwarped copies at 27.5% and the drive at 6.7% (`VoiceFilter::begin`, `Saturator::process2Approx` in double).
- **ADAA fold at the sample rate** (`addFold`, `foldAdaa`, `sincNear`, `sinCyclesFine` in `flagship/osc_modes.inc`): one table read a copy a sample instead of two, no decimators; each copy read as an unwarped copy is (`readCopy`, the fixed-point phase). The fold's run is a vectorised loop kept from being unrolled (`CAW_NO_UNROLL`: unrolled four times over, GCC's straight-line code spilled x86-64's 16 registers, +20% instructions), the run's largest step decides once whether the far half of the sinc is needed (it gives the same bits either way), and a voice's copies sum into local buffers first.
- **Whole stack** (`oscN_fold_mode` 1): two folds a voice-sample instead of one a copy.
- **The hybrid (owner, 2026-11-13, after the aliasing below):** notes whose f × (drive + 2) exceeds 10 kHz fold on the 2x path again (`addFoldTwice`, both modes, chosen when the voice starts: `foldTwiceAtStart`, `foldTwiceFor`); the rest keep ADAA. In `flagship_heavy` (drive 3.8) that is the top three of the 64 voices, G6 to A6; `flagship_heavy16` has none.
- **Float drive** (`Saturator::processApproxFloat`, `fastmath.hpp`): four floats a vector (SSE, NEON) instead of two doubles.
- **Tried, not kept:** the same no-unroll hint on the unwarped copies (`addCopy`): +9% instructions there.

**[Fact, aliasing sweep, 2026-11-13]** The power between the harmonics over the power on them (the aliasing test's measure, Blackman-Harris, 16384 points, below 20 kHz), a sine (Classic, frame 0) folded, A4..A7 (MIDI 69..105) a semitone apart at warp amounts 0.2, 0.4, 0.6, 0.8 and 1 (drive 2.4 to 8), from scratch builds forcing one path (`-DCAW_FOLD_FORCE=0` or `1`) and the 2x fold before #197 (`e5efb7b`). The worst note over A#4..A7 (MIDI 70 and below excluded: there 48 kHz is a near multiple of the note and the measure cannot see the aliases), in dB:

| Amount | One copy: before #197 / ADAA / hybrid | 7 copies per copy: before / ADAA / hybrid | 7 copies Whole stack: ADAA / hybrid |
|---|---|---|---|
| 0.2 | −69.3 / −64.3 / −70.5 | −70.6 / −71.6 / −71.9 | −54.4 / −75.0 |
| 0.4 | −63.6 / −33.6 / −67.7 | −65.3 / −47.4 / −66.5 | −22.6 / −70.1 |
| 0.6 | −62.4 / −15.4 / −66.9 | −63.0 / −28.6 / −65.6 | −6.0 / −65.7 |
| 0.8 | −57.6 / −3.2 / −59.4 | −56.3 / −16.2 / −59.3 | −6.1 / −64.6 |
| 1.0 | −52.5 / −4.2 / −53.9 | −51.9 / −15.5 / −53.1 | −7.6 / −60.2 |

Single notes, one copy (before / ADAA / hybrid): A5 at full drive −62.0 / −67.0 / −67.0 (ADAA); A6 at full drive −63.1 / −38.7 / −68.9 (2x), at 0.6 −72.9 / −74.3 / −80.2 (2x); A7 at full drive −54.9 / −6.9 / −56.5. ADAA stays below −60 dB while f × (drive + 2) is under about 14 kHz for one copy or 7 per copy and about 12 kHz for a whole 7-copy stack (the sum of the copies folds harder), then gives way within a few semitones; the crossover at 10 kHz keeps 3.5 semitones or more of margin. Below it ADAA is sometimes several dB worse than 2x at a given note (B4 and C5 at full drive: −66 against −79 dB) but never above −60 dB. The 2x path now folds with ADAA's fine sine instead of the parabola, which is why it is 1–5 dB cleaner than before #197.

**[Fact, callgrind, 2026-11-13]** M Ir per second of audio in `Engine::process`, x86-64 GCC 13.3 Release, `caw_bench 3` minus `caw_bench 1` `500 --runs 1 --only <scenario>`, halved. Before: the Flagship of `e5efb7b` (as `e816cbc`); ADAA only: the hybrid's code with `-DCAW_FOLD_FORCE=0` (as `d34e9a6`); hybrid: this branch. Whole stack is the same builds with `osc1_fold_mode` 1 in the scenario (a scratch copy; the suite's projects are unchanged).

| Scenario | Before | ADAA only | Hybrid | Change | Whole stack, ADAA only | Whole stack, hybrid | Change |
|---|---:|---:|---:|---:|---:|---:|---:|
| Flagship heavy, 64 voices held | 5,670.5 | 5,139.2 | 5,232.1 | −7.7% | 3,866.6 | 3,916.4 | −30.9% |
| Flagship heavy, 16 voices held | 1,494.5 | 1,361.7 | 1,361.7 | −8.9% | 1,043.5 | 1,043.5 | −30.2% |
| Typical song (8 tracks) | 1,101.5 | 1,101.7 | 1,101.6 | 0.0% | – | – | – |

(Change: the hybrid against before.) The hybrid keeps about 82% of ADAA's saving on the 64-voice patch per copy and 96% at Whole stack: three voices of 64 on the 2x path cost 93 M/s and 50 M/s. In `flagship_heavy16` (0.5 s), ADAA took the fold stack from 664 to 530 M/s (`addFold`) and the float drive the drive from 96 to 50 M/s.

**[Fact, wall time, 2026-11-13]** `caw_bench 5 500 --runs 3 --only <scenario>`, mean µs per 256-frame callback, the same Linux x64 container (4 vCPUs shared with other work), two rounds, before / ADAA only / hybrid / Whole stack ADAA only / Whole stack hybrid:

| Scenario | Round 1 | Round 2 |
|---|---|---|
| Flagship heavy, 64 voices held | 2,817 / 2,492 / 2,524 / 1,751 / 1,817 | 2,902 / 2,521 / 2,571 / 1,778 / 1,842 |
| Flagship heavy, 16 voices held | 728 / 708 / 696 / 554 / 534 | 757 / 677 / 671 / 522 / 537 |
| Typical song (8 tracks) | 694 / 690 / 679 / – / – | 673 / 750 / 698 / – / – |

So about 10–12% off the heavy patch at Per copy and 35–37% at Whole stack, the hybrid within 1–4% of ADAA only; the 16-voice and song rows are within this container's noise. **[Assumption]** Arm64 (NEON's three-operand form and 32 registers) gains at least as much; the Bench workflow measures it on the next run.

### A7. Where the time goes: engine parts (#197)

The Benchmark's profile runs split `Engine::process` by engine part ([engine](engine.md#the-benchmark)). **[Fact]** (Linux x64 VM, 4 vCPUs, GCC 13 Release, one 1 s profile each at 256 frames, serial, 2026-11-13; shares move by a few points run to run) the mean callback and its three largest parts:

| Scenario | Mean µs | Largest parts (% of process time) |
|---|---|---|
| song8 | 706 | devices 82, master 5, automation 4 |
| song32_heavy | 4,651 | devices 88, sends 3, automation 3 |
| flagship_heavy | 2,478 | devices 99 |
| empty | 4 | master 66, other 12, mix 9 |
| single_sampler | 42 | samples 59, metering 22, mix 9 |
| folders_deep | 124 | routing 50, metering 19, mix 13 |
| sends_many | 106 | sends 41, mix 16, devices 15 |
| sends_chained | 177 | routing 26, sends 21, mix 20 |
| automation_dense | 809 | devices 42, automation 28, mix 27 |
| modulation_dense | 555 | mix 53, devices 24, automation 20 |
| voice_storm | 406 | devices 95 |
| sample_stream | 108 | samples 55, mix 17, metering 14 |
| resample | 69 | samples 37, mix 25, metering 20 |
| every_effect | 1,180 | devices 95 |
| metering_heavy | 394 | devices 48, mix 23, metering 12 |
| worst_all | 4,494 | devices 75, mix 9, automation 6 |

What it says: instruments and effects are where a real song's time goes (four fifths and more); the engine's own work shows only in projects built to stress it. A track's fader moved per sample (project modulation of volume) makes `mix` the largest part of `modulation_dense`, since the fader then runs its per-sample path; the meters (peaks, scopes, correlation) are the next largest engine part in small projects. These are this VM's shares, not a phone's.

Per-device costs and ceilings are in [engine](engine.md) and [performance](performance.md) (Timber's Simulated piano added 2026-11-20).

### A8. Kestrel's oscillator reads and ramping knobs (2026-11-27)

**Why (owner, 2026-11-27):** Kestrel (`org.caw.synth.flagship`) was 34 % of a typical song on the S22+, and the owner's Medusa project ran badly unfrozen: Track 2's Kestrel (osc 1 seven copies with the Sync warp, osc 2 three copies with the FM warp at 2x, a driven ladder, a 10 s release, an automated cutoff) piled up voices. The rule: much faster, with no change to the sound; bit-identical first, then vectorization only where it nulls below −120 dBFS.

**What changed (all bit-identical):**
- **Table reads four at a time** (`flagship/osc_stack.inc`: `read4`, `readFixed`, `readAt`; `addCopy`, `addStack`, `addTwice`, `readCopy`, and `addBank` in `osc_modes.inc`). Each read loads a table pair `A[k], A[k + 1]` with one 8-byte load and splits four of them apart in registers (`simd4::pairs`; on SSE2 each pair is copied into a double with `std::memcpy`, since an odd index is only 4-byte aligned and a read through a `double*` is undefined behaviour the sanitizer build stops at: audio review, 2026-11-27), so the pairs are never stored and loaded back (the old three passes' gather); the interpolation, the morph and the sums run four samples to a vector. The warped stacks (Bend, Sync, Mirror, Quantize, FM at Eco, Osc FM) had one loop with the table reads inside, which no compiler vectorized; their phases and warps now get a loop of their own, which GCC and Clang vectorize, and a whole period (16 frames) runs with fixed-length loops. Each warped index is held to its table (0 to size − 1): a warp's phase is in 0..1, so this changes no bits, and a NaN or a warp's bug can no longer read past the table. The wrapper is `engine/src/simd4.h` ([decisions](decisions.md)).
- **The FM and fold decimators** (`Decimator2x::downBlock`): both sides use one coefficient set (every decimator is set from the one design), so x86-64's 16 vector registers stop spilling, and the flush tests `|o| < 1e-25` (the same as `o < 1e-25 && o > -1e-25` for every `o`, NaN included).
- **A ramping knob reworks only its section** (`flagship/modulation.inc`, `rampMoved_`): before, any ramp (an automation lane) made every control rework every section of every voice. A ramp on an oscillator, filter, routing or envelope knob that no slot moves marks only that section (since A11 every knob, ramping or turned by hand, marks only what reads it). An oscillator's octave, semitones or fine marks all three oscillators, by a ramp or a slot: Osc FM's ratio is its modulator's tuning against its own (the audio review found the carrier's ratio left stale; the slot path had the same gap before this pass, so a slot on a modulator's tuning under Osc FM now sounds as a full rework does, up to −29 dBFS from 1.1.3's render). Tested by `the_flagship_s_ramping_knobs_rework_only_their_section_with_the_same_bits` (with Osc FM ramps and a slot on the modulator's tuning).

**[Fact, null against the previous build, 2026-11-27]** `builtin_flagship.cpp` is built strict (`_caw_fp_strict`), and every vector lane runs the scalar loop's IEEE operations in its order, so the renders are unchanged. 655 renders (every preset; every warp at two amounts; every filter type as filter 1, as filter 2 in parallel and as a centred mono voice; Whole stack, Eco and High; 16 copies; LFO and pitch slots; the shared SVF; mono legato; every effect; Medusa's two Kestrel patches; ten automation ramps, the chorus on during one) at 44.1, 48 and 96 kHz, in 64-frame blocks, in 1/37/64/512 and with 24 voices at 48 kHz, were compared sample by sample: **all 655 bit-identical** on x86-64 GCC 13 Release, on x86-64 Clang 18 (the file alone), with the wrapper's scalar fallback (`-DCAW_SIMD4_SCALAR`, 450 of the 655 before the disk filled), and on Arm64 (`aarch64-linux-gnu-g++` 13, static, `qemu-aarch64`: 655 of 655). **[Fact, after the audio review's fixes, 2026-11-27, x86-64 GCC 13]** The sweep with four Osc FM cases added (ramps on the modulator's fine, semitones, and octave with the cutoff; a slot on its fine), 675 renders against Main: 670 bit-identical, the other 5 the slot case's intended fix above; the ASan+UBSan Debug build passes every Kestrel test.

**[Fact, x86-64 VM, GCC 13 Release, 2026-11-27; a shared 4-vCPU machine at a load average of 10-20, so best of several runs]** Before / after:

| Case | Before | After | Change |
|---|---:|---:|---:|
| Medusa unfrozen, Track 2's Kestrel (µs per 256-frame callback, mean, 86 s, fastest of 3 per callback) | 293.5 | 189.2 | −36 % |
| Medusa unfrozen, the whole project: mean / p99 (µs) | 490.9 / 826.3 | 383.7 / 654.4 | −22 % / −21 % |
| Medusa's Track 2 patch, 8 voices held (µs per 256-frame block, the instrument alone) | 243 | 164 | −33 % |
| Medusa's Track 2 patch, 32 voices releasing | 958 | 640 | −33 % |
| Default patch (Init), 4 / 16 / 64 voices held | 34 / 135 / 533 | 34 / 135 / 536 | 0 % |
| `flagship_heavy` / `flagship_heavy16` (callgrind, instructions in the instrument, 0.5 s) | 7.75 G / 1.98 G | 6.96 G / 1.79 G | −10 % / −10 % |
| `caw_bench 0.5 320` (µs/s against the reference): default patch, Osc sync, Formant x7, `flagship_heavy16` | 11,550-11,770, 5,090-5,330, 9,470-9,730, 131,800-136,000 | 11,190-11,270, 4,970-5,210, 7,580-7,680, 130,100-130,900 | −3 %, −2 %, −21 %, −3 % |

- **Where it pays:** the warped stacks (Medusa's Sync and Mirror warps: about 3x fewer instructions a copy), the FM warp at 2x and the spectral banks. The default patch's unwarped copies were already vectorized and its time goes to the ladder (35 % of its render, `filterStereo`), so it does not move.
- **Arm64 [Fact, qemu, relative]:** qemu times every float operation in software per lane, so a change that packs the same operations into vectors reads the same there (Medusa's patch 9,400 against 9,600 µs, Init within ±3 %), as expected; the Arm64 build's hot loops are vectorized as x86-64's are (`addStack<2>`: NEON `fcvtzs`/`scvtf` on four lanes, checked in the object). **[Assumption]** the S22+ gains about what x86-64 does; the Bench workflow measures it.
- **The cost ceilings** (`caw_raven_cost`, [engine](engine.md)), per platform:
  - **Linux x64, measured [Fact, local x86-64 VM, 2026-11-27]:** about 1.4 times the highest of four local runs after the pass, rounded up to 500 (default patch 17,000, two oscillators 4,500, Osc sync 7,500, `flagship_heavy16` 185,000), so a regression of a third fails. They passed three local runs at a load average of 19.
  - **Arm64 and Windows clang-cl, provisional [Assumption, until the first CI run on each runner]:** Main's ceilings before the pass (default patch 26,000, two oscillators 12,000, `flagship_heavy16` 600,000), which passed on those runners; nothing in the pass is slower there (clang-cl's decimators take the unchanged scalar path, Arm64's reads are NEON). No local figure exists for either (qemu times Arm64 per lane; there is no Windows machine), so they are to be tightened from CI's numbers.

**B (vectorization that changes bits), tried:**
- **The ladder in float, four ladders to a vector** (two voices' stereo pairs; scratch, not kept): **worst null −113.4 dBFS peak** (`flt1_type` 2, band-pass, resonance 0.7, drive 2.5, 24 voices at 48 kHz), over the −120 dBFS rule; the float state rounds in the resonant feedback. It gained 4-5 % on the default patch and 1 % on Medusa. **Not kept.**
- **A reciprocal instead of the ladder's division:** not built. SSE2 has no double-precision reciprocal estimate (a float `rcpps` and two Newton steps in double is a longer dependent chain than `divpd`'s latency on a latency-bound loop), and on NEON `frecpe` with three `frecps` steps is likewise longer than `fdiv`; **[Inference]** no gain.
- **Copies across lanes** (four copies in one vector instead of four frames): not built. After the reads above, each copy's sum into the voice is one vector add per four frames; across copies the four lanes must still be summed into each frame (a transpose or horizontal adds), more operations, and the sum order changes the bits. **[Inference]** no gain over the bit-identical change.
- So the speed pass changed **no golden or reference render**; the chorus fix below re-records `stress.cawref` (no per-build set).

**C (changes the sound): tried on the owner's go-ahead (2026-11-28, "only if it can't be heard"), none shipped.** Measured on Medusa unfrozen (Track 2's Kestrel, mean µs per 256-frame callback):

- **End a released voice at −96 dB instead of −120 dB:** a plain cut was −10 % but left up to −73 dBFS out (24 loud voices releasing together into the drive). Bounded so that everything left out stays under −96 dBFS at the instrument's output (each voice's loudest output per unit of envelope, a decaying sum of the tails already cut, times what the effects can raise), it was −5 %. An audio review then found the bound broken by the bitcrusher (not Lipschitz), a resonant shared filter, effect knobs raised after the tails were cut, the reverb's long decays and level modulation during a release. Covering those left **−1 %** (244 of 280 test renders no longer ended any voice early), while a hand-turned knob after the cut could still lift a cut tail to about −70 dBFS. Dropped; the code was reverted.
- **FM warp at 1× under a crossover (up to −30 %):** an aliasing sweep (MIDI 24–108, FM ratios 1–16, amounts 0.2–1.0, Kaiser β20, off-harmonic power against the 2× path) found the 1× path adding more than −96 dBc on the sine above MIDI 50–72 at ratio 1 (35–49 from ratio 5) and on the Basic table at every note from MIDI 36, which Medusa's FM oscillator reads. No crossover is inaudible; dropped.
- **End a voice relative to the instrument's output (−4 %):** not built.

**The chorus's sweep (fixed 2026-11-27, an intended change of sound; owner informed):** Kestrel's chorus advanced its sweep only in `lib::Chorus::control()`, which `configureEffects` called only when a knob, the tempo or the quality moved, a slot moved an instrument-wide knob, or a knob ramped. With every knob still the sweep's last step ran on (`step()` adds `stepL_` each frame), so the delay drifted in a straight line until `read()` held it at the line's end, and the chorus stopped sweeping. `control()` now moves the sweep on every control period while the chorus is on, whatever else moved (`flagship/modulation.inc`), and the effects are configured only when something they read moved (the ramp workaround is gone). It changes every render with Kestrel's chorus on and its knobs still: of the 675 null renders, the 35 of `all_fx` and the presets with the chorus on (Additive organ, Comb choir, Macro sweep keys, Noise breath pad, Smeared air pad, Tonewheel organ), peak differences up to +12 dBFS (Tonewheel organ, a full wet chorus now sweeping). Ramps with the chorus on (`ramp_medusa2_cutoff_chorus`) render as before. Re-recorded: `stress.cawref` (`flagship_heavy`, `flagship_heavy16`: every effect on; loudness moved 0.13 and 0.19 dB). No per-build reference set changed: `stress_chaotic`, `curlew_tails` and `nightingale_overlap` pass unchanged on x64, so the Reference sets workflow need not run. The Chorus effect (`org.caw.chorus`, `builtin_components.cpp`) calls `control()` every 16 frames itself and never had the bug. Tested by `the_flagship_s_chorus_sweeps_with_its_knobs_still`.

### A9. Effects pass (2026-11-27)

Every built-in effect and Rook's effect path made cheaper without changing their bits on x86-64 (one class-B change in the EQ, below −379 dBFS), in two-lane vectors where a stereo pair's channels run the same arithmetic (`engine/src/simd_fx.h`). Medusa unfrozen: the effects' time −28 % per callback, the callback's mean −11 %; frozen −17 % and −11 %; instructions inside `Engine::process` −9.0 % and −8.1 %, every_effect −2.5 %, song8 −2.6 %. The changes, the null depths (x86-64 and Arm64 at 44.1, 48 and 96 kHz), the per-effect table and the new ceilings (`caw_bench 0.5 324`) are in [performance](performance.md#effects-pass-2026-11-27).

**Which ceilings are measured:** `caw_fx_pass_cost` (`caw_bench 0.5 324`) and Shape's row in `caw_dynsplit_cost` are measured on Linux x64 only (about 1.4 times this VM's figure, 2026-11-27). Arm64 (NEON, fused multiply-adds, its own converts in `dbToGainPair`) and Windows clang-cl (where `Pair` is a scalar struct) run other code, so their ceilings are **provisional** until the first CI run on each runner (`bench/caw_bench.cpp`'s `kFxPassProvisional`, `bench/dynsplit_cost.cpp`'s `kShapeCeiling`): about 2.5 times the Linux x64 figure for the new mode, and Main's pre-pass 8,000 for Shape. Tighten each from that run's figures (1.4×) and mark it measured here. A CI CPU model that reads over a shared ceiling on any row gets its own ceiling there, from its readings (`bench/reference_cost.h`'s `kRunnerCeilings`, keyed by `CAW_RUNNER_CPU` from `engine.yml`; Neoverse-V3's, 2026-12-09, are in [performance](performance.md#cost-ceilings-against-a-reference-2026-11-19)).

### A10. Play-ahead (2026-11-28)

The first slice of play-ahead ([engine](engine.md#play-ahead-api-49-50)): untouched tracks render on their own thread ahead into rings (1 s deep in these first runs, 300 ms since the second slice: below) and the callback mixes them. **[Fact, 2026-11-28, x86-64 GCC 13 Release, this 4-vCPU VM]** Measured on the owner's Medusa project as the engine gets it (the app's conversion from the 1.1.3-alpha speed pass; not in the repository), with a scratch harness that plays it in real time: each callback waits for its deadline (`sleep_until`), so the ahead thread has the time between callbacks as on a device; 5 s untimed (3 s untouched, then the lead), 40 s timed from bar 0, one run per row, shedding off, the mix pool off. "2 cores" pins the callback and the ahead thread to two vCPUs (`taskset -c 0,1`), so they compete as on a phone's busy cluster.

**Unfrozen** (Track 2 is Kestrel with trancegate, Shape, EQ and multiband and its three automation lanes; all three tracks go ahead):

| Buffer | Cores | Off: mean µs (%) | p99 µs (%) | worst µs (%) | On: mean µs (%) | p99 µs (%) | worst µs (%) | ahead_load µs/s |
|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 1024 | 4 | 1,462 (6.9) | 3,579 (16.8) | 5,731 (26.9) | 107 (0.50) | 231 (1.08) | 3,070 (14.4) | 62,203 |
| 1024 | 2 | 1,388 (6.5) | 3,806 (17.8) | 8,494 (39.8) | 101 (0.47) | 207 (0.97) | 2,555 (12.0) | 62,369 |
| 256 | 4 | 364 (6.8) | 784 (14.7) | 9,400 (176) | 34 (0.64) | 77 (1.43) | 3,111 (58.3) | 59,326 |
| 256 | 2 | 400 (7.5) | 1,112 (20.9) | 4,212 (79.0) | 35 (0.66) | 69 (1.29) | 2,927 (54.9) | 62,951 |
| 192 | 4 | 316 (7.9) | 704 (17.6) | 6,332 (158) | 34 (0.86) | 85 (2.13) | 2,967 (74.2) | 61,526 |
| 192 | 2 | 293 (7.3) | 693 (17.3) | 6,081 (152) | 30 (0.75) | 67 (1.67) | 3,883 (97.1) | 62,217 |

**Frozen** (as the app sends it: Track 2 is an audio clip, which stays live because the audio-track player is an input user; Rook and Track 3 go ahead), 4 cores:

| Buffer | Off: mean µs (%) | p99 µs (%) | worst µs (%) | On: mean µs (%) | p99 µs (%) | worst µs (%) | ahead_load µs/s |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1024 | 288 (1.35) | 1,177 (5.52) | 3,224 (15.1) | 134 (0.63) | 269 (1.26) | 1,926 (9.0) | 8,572 |
| 256 | 92 (1.72) | 371 (6.95) | 3,431 (64.3) | 48 (0.90) | 93 (1.73) | 2,041 (38.3) | 8,541 |

- **What moves:** the callback's mean falls 11–14 times unfrozen and about 2 times frozen, and the p99 7–16 times and 4–5 times: with every heavy track ahead the callback only mixes rings, its master and the live tracks. The work does not go away: `ahead_load` (the thread's render time per second played, every ahead track together) is about 62 ms/s unfrozen, close to what the callback spent before (1,462 µs per 21.3 ms is 69 ms/s, the mix tail and master included), but it is spread over the ring's depth instead of each callback's deadline, so a kick's wake or a voice pile-up is absorbed by the ring.
- **No underrun** in any run (`ahead_underruns` 0), including the two-core runs.
- **After the audio review's fixes** (the same day: smallest-ring-first batches, the thread polling instead of being woken, one lead at a time spread over callbacks), unfrozen, 4 cores: 1024 frames off 1,402 / p99 3,362 µs, on 93 / p99 215 µs; 256 frames off 379 / p99 1,028 µs, on 32.5 / p99 63 µs; `ahead_load` about 66,000 µs/s, no underrun. The means and p99s are the table's within this VM's noise; the worsts (3–19 ms off and on) are its scheduling.
- **At 300 ms (the second slice's depth, 2026-11-28, the same VM and harness, `Engine::setPlayAheadDepthForTest(0.3)`; lead 3,600 frames), unfrozen, 40 s each, one run per row** (the 4-core 256-frame pair rerun on an idle VM; the first pair overlapped a Dart test and read 388 / 34.4 µs, p99 955 / 68, also with no underrun):

| Buffer | Cores | Off: mean µs (%) | p99 µs (%) | On: mean µs (%) | p99 µs (%) | ahead_underruns | ahead_load µs/s |
|---:|---|---:|---:|---:|---:|---:|---:|
| 256 | 4 | 390 (7.31) | 902 (16.9) | 32.8 (0.61) | 62.9 (1.18) | 0 | 71,515 |
| 256 | 2 | 393 (7.38) | 982 (18.4) | 37.9 (0.71) | 109 (2.05) | 0 | 67,170 |
| 192 | 4 | 297 (7.41) | 721 (18.0) | 26.8 (0.67) | 43.1 (1.08) | 0 | 66,951 |
| 192 | 2 | 310 (7.75) | 686 (17.2) | 26.0 (0.65) | 47.4 (1.18) | 0 | 62,581 |

  No underrun at any row, so 300 ms needs no deeper ring; the means and p99s are the 1 s rows' within this VM's noise (the 2-core 256-frame p99 is the highest, 2 % of the budget). Worsts 2.4–9.8 ms off and on, this VM's scheduling as below.
- **Worst cases:** the worst callbacks off and on (2–9 ms) are this VM's scheduling (a callback woken late or preempted; the same jitter the 1.1.3 pass saw in single runs), not engine work; the method (one real-time run, no fastest-of-N filter, which play-ahead's thread can't be replayed under) cannot separate them. [Inference] On the phone, the gain at the peaks is the larger one: the S22+'s live spikes were the callback's own peaks on a low clock.
- **Bits:** the same project's live render and its play-ahead render (rings filled on the callback) are bit for bit the same over 30 s at 1024 frames (2,879,488 samples, scratch check); `caw_play_ahead_identity` checks every reference render.
- **Not measured:** the phone itself (the app does not turn play-ahead on yet); the ahead thread's placement on a big core; the lead's cost in the callback (about twice the track's own for 85 ms once per handover).
- **Per track, while editing (2026-12-01, the per-track slice; x86-64 GCC 13 Release, this 4-vCPU VM with another job's emulator busy on one core).** Medusa unfrozen at 256 frames, play-ahead on, in real time, through a 50 s editing session from a control thread as the app's (a scratch harness, not in the repository): knob edits under a hold, a device page open 1.5 s, mute and unmute, another track's edit, a track added (a copy of Track 3) with a rename, a send Track 2 → Track 3, the added track deleted and restored (as an undo), the loop 32 → 48 bars, Stop and Play, two jumps. Timed from 6 s on (8,250 callbacks), two runs each; before is Main at 1.1.3-alpha.10 (18001d9):

| Build | mean % | p99 % | worst % | callbacks over | tracks ahead after the add, send, delete, undo and loop change |
|---|---:|---:|---:|---:|---|
| before (alpha.10) | 3.4, 3.4 | 11.3, 11.6 | 25.8, 130.8 | 0, 2 | 0, 0, 0, 1, 0: every update dropped every ring, then 3 s live |
| after | 0.9, 1.0 | 6.7, 7.4 | 16.4, 132.6 | 0, 1 | 4, 3, 2, 3, 3 |

  The counters (after, per step): knob edits `edit` 1 (Track 2 only), the page `hold` 1, mute `mute` 1 (218 ms of its ring never heard: the fader reached silence), another track's edit `edit` 1, the added track nothing (it went ahead itself), the send `project` 1 (Track 3, the receiver), the delete `project` 1 (the deleted track), the undo nothing, the loop change `project` 3 (each arranged track's compiled arrangement is rebuilt for the new length, so it drains, staggered: [Not built yet] keeping it when the notes in its ring are the same), Stop `stop` 3, each jump `seek` 3 (about 850 ms rendered and never heard); no underrun, no `loop`, `tempo` or `inbox_full`. After Play and each jump the three tracks were ahead again within about 30 callbacks (one lead at a time). The 130 % worsts, one callback in a run on both builds, are the VM's scheduling (the emulator beside it), as in the rows above. [Inference] the phone's instability while editing (Medusa about 4 % and stable otherwise) was mostly every track going live for 3 s after each project update; this slice keeps the tracks the edit did not touch ahead.

### A11. Live play: only what a moved knob reads (2026-12-01)

**Why (owner, 2026-12-01):** play-ahead does not excuse slow devices: a touched or played track runs live, and "the goal is to only recalculate things that need to be recalculated". The S22+'s Benchmark (1.1.3-alpha.9, the callback on the little cores at about 1.8 GHz): Kestrel 35 % of a typical song, `flagship_heavy` mean 80 %, every_effect mean 55 % / p99 132 % / worst 254 %, live Low latency (96 frames) worst 324-490 %. Class A only (the same bits); nothing here changes a render.

**Where the time goes now [Fact, x86-64 VM, GCC 13 Release, the report's harness, 256-frame callbacks, Main `18001d9`, 2026-12-01]:** song8 530 µs a callback: Kestrel 32 %, host 12 %, reverb 11 %, Rook 7 %, delay 7 %, drive 7 %, EQ 6 %, chorus 4 %, compressor 4 %. every_effect 2,200 µs: Kestrel 22 %, reverb 11 %, host 6 %, drive 5 %, Preen 5 %, chorus 4 %, convolver 4 %, EQ 4 %. `flagship_heavy` 2,070 µs: Kestrel 99 % (perf: the fold `addFold` 39 %, the unwarped stacks `addStackWarp<0>` 25 %, `filterStereo` 11 %, the per-period configuration about 7 %; the oscillator loops were already vectorized by A6/A8, so what is left in them is B or C). Arm64 (qemu, relative only) ranks every_effect alike: Kestrel 24 %, host 11 %, reverb 7 %, drive 5 %, Preen 4 %, chorus, convolver and EQ about 3.5 % each. At 96 frames every_effect's worst callbacks are all the Convolver's 4,096-frame boundary (two 8,192-point transforms in one callback, about 400 µs, every 43 callbacks), then Preen's hops (about 130 µs); song8's worst is 1.4 times its median.

**The audit (every built-in, each continuous knob alone ramping, µs added per 64-frame block; scratch harness):** most devices already recomputed only the part a knob reads (the EQ bands, the compressor, the drives, the delays, the instruments' shared knobs). Moving a knob costs more where it should (Starling's stretch retunes every string, the vocoder's range moves every band, EQ Linear and Match design a new FIR, a knob that switches work on: Space from 0 turns the room on). What recomputed more than its own part, now fixed:

- **Kestrel:** any knob outside an oscillator, filter, routing or envelope (a macro, an effect's knob, volume, velocity, an LFO's rate, a slot's amount) reworked every section of every voice at every control, ramping or **turned by hand** (a plain value per block took the same path). `knobSection` (`flagship/modulation.inc`) now marks only what reads the knob: the effects (`configureEffects`); the voices' LFO section and the free LFOs; nothing for the levels and macros (each control reads them); for a slot's amount the matrix again, and everything only when a slot comes or goes (`matrixAmounts`). Knobs a slot moves, a slot's source, target, via or polarity, an LFO's mode, the voice mode and glide still rework everything. The voices also share an oscillator's unison layout and pan gains (`sharedLayout_`: one voice works them out, the others copy them), and a level alone moves only the gains. Eight voices of the default patch (12.2 µs a block still): a macro +1.57 → +0.04, an effect's mix +1.88 → +0.06, volume +1.76 → 0, an LFO's rate +1.99 → +0.09, a slot's amount +2.18 → +0.55, osc 1's detune +8.1 → +4.0, its detune curve +15.3 → +4.7, pan +7.5 → +3.2, osc 3's detune +7.7 → +0.2; the median over its 106 knobs +1.63 → +0.64.
- **Resonator:** its mix or output rebuilt the 24-mode bank: +4.2 → 0.
- **EQ Graphic:** each band's `tan` once at `prepare`, and the display's filters only when the display is read: a slider +4.5 → +3.4 (the rest is the gains' solve, which every slider moves).
- **The reverb (`lib::Reverb::set`, the Reverb effect, Kestrel's, the instruments' rooms):** the lines' gains (eight `detPow`) only when size, decay or freeze move, the damping only when it or freeze does: Hall's median knob +1.0 → +0.4.
- **`lib::Fft` (the convolvers of the Convolver, the IR reverbs and EQ Linear and Match; Preen; table builds):** each stage's twiddles side by side and read in order, so each stage vectorizes; the same twiddle values and butterflies. 8,192 points 134 → 100 µs, 1,024 points 10.7 → 5.9 µs (Clang 18: 118 → 80, 7.3 → 4.5). The Convolver's mean 14.1 → 11.2 µs a 64-frame block, its boundary block 420 → 313 µs; Preen Denoise 9.8 → 7.5 (worst 95 → 80), De-reverb 9.3 → 7.2, EQ Linear 4.0 → 3.1, Match 3.5 → 2.7.

**[Fact] The same bits, 2026-12-01:** every effect variant, preset and moving-knob case (847, the A9 harness) at 44.1 and 48 kHz and Kestrel's 831 renders (A8's 655 plus 176 with effect, level, macro, LFO, slot-amount, unison and level knobs ramping or turned by hand between blocks, against renders without them so each is heard) hash the same as Main on x86-64 GCC 13 and, at 48 kHz, on Arm64 (`aarch64-linux-gnu-g++` 13, static, `qemu-aarch64`). The FFT alone is also bit-identical under Clang 18. `the_flagship_s_ramping_knobs_rework_only_their_section_with_the_same_bits` now also moves those knobs by ramp and by hand against a full rework (a mutation that skipped the effects failed it).

**[Fact] Before / after (x86-64, this VM; instructions by callgrind inside `Engine::process`, 1 s plus 1 s warm-up):** every_effect 7.087 G → 6.692 G instructions (−5.6 %); song8 and `flagship_heavy` unchanged (+0.06 %, 0.00 %: nothing moves in them), their times within this VM's noise (song8 530 → 520 µs a callback). qemu times Arm64 per lane, so the FFT's vectors read the same there (every_effect 59.5 → 61.3 ms a callback under qemu, its noise); the skipped work (the knob sections, the Resonator, Graphic EQ and reverb parts) is fewer operations on any core. **[Assumption]** the S22+ gains about what x86-64 does; the Bench workflow measures it. The pass pays where knobs move and in the transform users; a held, untouched patch costs what it did. At 96 frames the Convolver's boundary still lands in one callback: its two transforms need the whole block that has just ended, so they cannot be spread without a block more latency or a different partitioning, which changes bits (B; not done).

**Bench ceilings:** `caw_bench 0.5 325` (ctest `caw_live_knobs_cost`, `engine/bench/live_cost.cpp`) times knobs moving on Kestrel (8 voices: a macro, the reverb's mix and volume; a slot's amount and an LFO's rate; osc 1's detune and level), the Resonator's mix, a Graphic EQ band, the Hall's width, the Convolver and Preen Denoise against the reference (µs per second of audio, Main → after, the higher of two runs each): Kestrel 19,400 → 18,700, 19,600 → 19,600, 21,500 → 18,800; Resonator 7,200 → 2,550; Graphic 8,050 → 6,000; Hall 8,200 → 7,150; Convolver 11,500 → 9,650; Preen 9,300 → 6,950. Ceilings: Linux x64 measured, about 1.4 times the highest run after, rounded up to 500 (26,500, 27,500, 26,500, 4,000, 8,500, 10,000, 13,500, 10,000); Arm64 and Windows clang-cl provisional (about 2.5 times; `kProvisional`) until the first CI run on each runner measures them.

**Not done, and why:** the Match EQ's output still designs a new FIR (skipping it changes the crossfade's rounding: B); the oscillator, fold and ladder loops (B, as A8 measured); the convolver's boundary (above); the engine's per-callback parts (mix, automation, master in `engine.cpp`), outside this pass.

### A12. Applying a whole project: live collaboration's edits (2026-12-09)

In a live session every remote edit re-sends the whole project through `caw_engine_set_project`. The question was whether that is cheap enough, or whether a per-layer call (`caw_engine_set_layer`) is needed. The rule proposed for it: add one if a typical project costs over 3 ms.

**Where it runs [Fact, app code, 2026-12-09]:** the app's `Engine.setProject` hands the JSON to the native worker pool (`NativeEngineWorkPool.submitProject`, `engine/src/worker_api.cpp`), one call at a time. So `caw_engine_set_project` blocks a native worker, not the UI isolate. On the UI isolate is only the JSON encode (`_engineJson`, `app/lib/model/app_state/engine_sync.dart`), which this mode does not time.

**The mode:** `caw_bench SECONDS 603 [--frames N] [--runs N] [--rate EDITS_PER_SECOND] [--same-thread on] [--hash on] [--label TEXT] [--md PATH]` (`engine/bench/set_project_cost.cpp`; defaults 256 frames, 3 runs, 20 edits a second; `--hash on` prints a hash of every output sample per row, for a change that must not move one).
- **Projects.**
  - Small: `three_tracks` with two volume lanes and one effect lane (3 tracks, 8 components, 4 KB of JSON).
  - Typical: `song16` with a volume lane on every track and eight effect lanes (16 tracks, two buses, 65 components, 24 lanes, 20 KB).
  - Large: song16's tracks repeated to 64, with an EQ more on every fourth track (255 components; the engine runs at most 256), a volume lane on each and 32 effect lanes (66 KB).
- **The JSON.** The engine has no project writer, so the bench writes the JSON. The mode checks that each project's JSON plays sample-identical to the spec it came from.
- **What it times.**
  - `parseProject` alone.
  - A cold load: a fresh engine's first set_project, and its first callback, stopped.
  - Edits while playing, 20 a second (one every 2,400 frames), each changing the project the last edit left. Four kinds: *unchanged* (the same project again); *knob* (one effect value on one track, tracks in turn); *note* (a note added to or removed from one pattern); *device* (an EQ added to one track, then taken off).
  - *Control* is each set_project. It runs on its own thread, as in the app, while the audio loop spins: on the audio loop's own core (`--same-thread on`) it would empty that core's caches before the swap. *Swap* is the callback right after it.
- The mix graph runs serially.

**[Fact] Linux x64 VM (4 vCPUs, Intel Xeon 2.1 GHz, shared and noisy), GCC 13.3 Release, 2026-12-09, `caw_bench 3 603 --runs 3`.** *Before* is `552c571`, where every project update marked every kept component. *After* is the change below, where an update marks only the components it changes. Times in µs, median / max; the budget is 5,333 µs. The no-edit callback median is the baseline each swap callback is compared with (before / after).

| Project | Edit | Control before | Control after | Swap callback before | Swap callback after |
|---|---|---:|---:|---:|---:|
| small (no edits: 280 / 290) | unchanged | 626 / 6,911 | 533 / 5,514 | 882 / 5,470 | 378 / 1,176 |
| | knob | 681 / 7,947 | 524 / 1,247 | 1,101 / 2,720 | 314 / 1,139 |
| | note | 792 / 3,801 | 581 / 3,867 | 1,238 / 3,599 | 290 / 729 |
| | device | 1,097 / 3,026 | 1,016 / 3,669 | 683 / 8,597 | 322 / 1,236 |
| typical (no edits: 1,458 / 1,826) | unchanged | 2,523 / 8,816 | 2,325 / 10,095 | 4,182 / 7,935 | 1,670 / 3,640 |
| | knob | 3,141 / 6,919 | 2,519 / 12,028 | 5,860 / 11,835 | 1,911 / 4,921 |
| | note | 3,392 / 7,044 | 2,864 / 9,297 | 6,793 / 9,568 | 2,316 / 4,475 |
| | device | 3,655 / 9,712 | 3,069 / 10,751 | 6,234 / 10,724 | 2,030 / 5,727 |
| large (no edits: 7,496 / 7,807) | unchanged | 9,471 / 22,582 | 7,937 / 23,011 | 26,843 / 38,108 | 7,941 / 13,795 |
| | knob | 9,878 / 20,500 | 8,272 / 13,813 | 25,744 / 41,138 | 7,727 / 15,538 |
| | note | 10,114 / 18,544 | 7,969 / 17,074 | 23,952 / 38,431 | 7,596 / 20,574 |
| | device | 11,034 / 22,450 | 7,626 / 18,345 | 23,736 / 36,825 | 6,487 / 13,528 |

The change leaves these the same: parse (small 124-146 µs, typical 489-577, large about 1,520) and cold load (small 26-27 ms, typical 76-80 ms, large 260-267 ms). A cold load's first callback is cheap (small about 18 µs, typical about 50, large 163-176): chains are built and reset on the control thread. The large project is over the budget serially even without edits; it is in the table for scale. The maxima move a lot between runs on this shared VM (typical with no edits read 25 ms and 19 ms once), so compare medians.

**What the audio thread paid, and the change.**
- **Before.** The swap callback was 3 to 5 times a normal one, for every edit, even an unchanged resend: typical 4.2–6.8 ms, over the budget for knob, note and device edits; large 24–27 ms. **[Fact, source and perf]** `Engine::setProjectImpl` calls `ComponentChain::setValues` on every chain it keeps, and `setValues` marked every component (bumped the generation the audio thread checks) even when no value changed. So the next callback's `resolveEntry` re-resolved every parameter of every component in the project. `ParameterResolver::resolve` was 19 % of all samples.
- **After (2026-12-09, [decisions](decisions.md)).** `setValues` stores and marks only a component whose values or host data changed. `planValues` works each value out once, replacing the separate `firstValueChange` and `setValues` passes. The swap callback is now within this box's noise of a normal one: typical 1.7–2.3 ms against a 1.8 ms median, large 6.5–7.9 ms against 7.8 ms.
- **Nothing heard changed [Fact].** `caw_bench 603 --hash on` hashes every output sample of each project and edit kind. All 15 rows hash the same before and after (1 s × 2 runs and 3 s × 1 run). The full ctest, with its reference renders and compat tables, passes with no file changed. `engine/tests/chain_values_test.cpp` checks three things: a resend marks nothing; a changed knob ramps with no step, and resends before or during its ramp change no sample; and an engine with a volume lane, an effect lane and an LFO link plays the same samples whether its project is resent every third callback or not.

**Control thread.** A typical edit now costs 2.3–3.1 ms (median by kind) and up to about 12 ms. Parsing is about 0.5 ms of that. **[Inference, perf flat profile, x86-64, before the change]** most of the rest goes on re-checking every kept chain's values and rebuilding the per-layer state that `setProjectImpl` diffs.

**Against the 3 ms threshold.** On this box a typical project's knob and note edits are now under 3 ms (2.5 and 2.9 ms), and device edits are at it (3.1 ms). **[Assumption]** The S22+'s cores are slower, so the phone pays more; CI's Android arm64 row gives an Arm figure. The audible part is fixed. What remains is control-thread time on the native worker, which blocks neither the UI isolate nor the audio thread: 20 edits a second at 3 ms is about 6 % of one core.
- **CI's Arm numbers [Fact, Bench (Android arm64 binary) on #356's head 5e3fd9a, 2026-12-09]:** the static Android binary on the `ubuntu-24.04-arm` runner, not a phone. Medians: typical control 1.5–1.9 ms (unchanged 1,549, knob 1,576, note 1,657, device 1,892 µs), swap callback 1,455–1,488 µs against a normal callback's 1,425–1,456; large control 6.3–6.9 ms, swap callback 5,622–5,734 µs against 5,541–5,671; small control 0.34–0.55 ms. Every typical edit is under 3 ms, and the swap callback costs what a normal one does.
- **[Proposal, not built]** `caw_engine_set_layer` would skip re-checking the other layers, which is most of the remaining control cost. Not needed now: on CI's Arm runner every typical edit is under the 3 ms threshold. Revisit only if a phone measurement puts a typical edit over it.

### A13. Idle projects: silent tracks and idle threads (2026-12-09)

The owner: "We're running extra heavy on empty projects. When they have a lot of tracks but are not playing any audio … CPU should be as low as possible and it shouldn't do anything if it's not supposed to be doing anything", and, of the S22+, "My phone kind of does feel like it's going to melt."

**The mode:** `caw_bench SECONDS 604 [TRACKS] [PHASE]` (`engine/bench/idle_cost.cpp`). The project is `bigSong(N)` (the 16-track song's instruments, effects, sends, two buses, a keyed ducker, two LFOs and a master chain, repeated to N tracks). Phases: *stopped*; *empty*, playing with every pattern empty; *tails*, each clip's first bar once, then silence after its tails die (below −100 dBFS for 1 s). 256-frame callbacks at 48 kHz. Under valgrind each phase's window is its own dump (`CALLGRIND_ZERO_STATS` and `CALLGRIND_DUMP_STATS_AT`). *wakeups* builds the engine with play-ahead on and the live mix pool started, then counts the context switches of every thread but the calling one (`/proc/self/task/*/status`) with no callbacks (the device closed), then with callbacks paced in real time (open and stopped). It does this twice: once with the producers' 5 ms naps as before (`PlayAhead::coldOffForTest`), once as now.

**What ran per silent track before [Fact, callgrind, 16 tracks, empty]:** latency-compensated routes looped every sample (`runRoutes`, 18 % of instructions); every chain resolved and skipped each sleeping entry (`processRange`, 15 %); the graph summed every silent output (`GraphExecutor::runNode`, 15 %); the chorus never sleeps (8.5 %); keys and sends were pulled (7.5 %); the track and bus fader loops, the correlation meters, the fader's latency line and the scope ran on +0.

**What is skipped now:** see [engine](engine.md) ("Silence costs little", *Idle tracks*). Every skip gives the bits the full work gives: every golden hash and reference render is unchanged, and `idle_skips_leave_every_bit_as_the_full_work_does` compares a render with the skips on and off.

**[Fact] Linux x64 VM (4 vCPUs, shared), GCC 13 Release, 2026-12-09, `valgrind --tool=callgrind caw_bench 2 604 N PHASE`, instructions per second of audio (the 2 s window's total ÷ 2).** *Before* is the branch's base, `46db4b4`.

| Phase | 16 tracks before | 16 after | 64 tracks before | 64 after | Each track more, before → after |
|---|---:|---:|---:|---:|---:|
| stopped | 0.90 M | 0.88 M | 1.45 M | 1.33 M | 0.01 M → 0.01 M |
| playing, empty | 163.3 M | 65.4 M (−60 %) | 550.3 M | 169.7 M (−69 %) | 8.06 M → 2.17 M |
| after tails | 170.3 M | 72.8 M (−57 %) | 564.4 M | 184.5 M (−67 %) | 8.13 M → 2.33 M |

**[Fact] Timed, the same machine (load average about 10 from other jobs), `caw_bench 3 604`, the lower mean per callback of two runs each:** 16 tracks playing empty 80.5 → 34.3 µs, after tails 81.7 → 38.9 µs; 64 tracks playing empty 276.6 → 99.2 µs, after tails 316.9 → 103.2 µs; stopped 0.2 and 0.4 µs both before and after. The budget is 5,333 µs.

Not flat yet: a silent track still costs about 2.2 M instructions a second. **[Inference, callgrind's per-function counts]** That is mostly the per-chunk bookkeeping around the sleep check (`runTrackNode`, `runInstrument` with its note and modulation set-up, `forChain`, `runInserts`), the chorus's sweep (`lib::Chorus::control`: its delay accumulates every step, so skipping it would change later bits), and the routes' and graph's per-source checks. A whole-track skip, before the instrument's set-up, is the next step; it is not built.

**Threads while idle [Fact, same machine, `caw_bench 5 604 N wakeups`, 2026-12-09]:**

| | Device closed, stopped | Device open, stopped |
|---|---:|---:|
| Before (play-ahead's producers nap 5 ms) | 404 wake-ups/s | 405 wake-ups/s besides 187.6 callbacks/s |
| Now (producers' cold sleep) | 28 wake-ups/s | 28 wake-ups/s besides 187.6 callbacks/s |

There are five threads besides the caller, the same for 16 and 64 tracks: two play-ahead producers (200 wake-ups/s each before, 4 each now), two mix pool workers (parked while stopped: no wake-ups), and the Flagship's wavetable bank worker. The bank worker waits 50 ms at a time (20 wake-ups/s, process-wide, `flagship_banks.cpp`). The audio thread asks it for banks, and it cannot be woken without a system call, so it still polls; that is not changed here. While the output stream is open and stopped, its callback runs 187.5 times a second (at 256 frames) and costs about 1 µs of engine work each (*stopped* above). The app closes the stream after 30 s stopped and settled ([app](app.md)). Closing it sooner would make more first notes wait for the device to open. That is [an open question for the owner](decisions.md#2026-12-09-idle-projects-skip-their-silent-work-and-idle-threads-sleep).

**The owner's "we've gotten a little heavy" [Fact, the Benchmark JSONs of 2026-12-03 and 2026-12-09, Galaxy S22+, 1.1.4-alpha.7]:** on 2026-12-09 the phone was hot for the whole run: thermal status 3 (severe) on every row and 4 (critical) on the last rows, headroom 1.11–1.18, against 0 and about 0.83 on 2026-12-03. The DSP step's fast core started at 1.29 of its 2.99 GHz, against 2.63 before, so every raw time about doubled (song8 682 → 1,387 µs). At top clock the DSP rows are unchanged: song8 11.2 → 11.2 %, flagship_heavy 49.4 → 49.4 %, every_effect 19.8 → 19.7 %. The live rows ran on the little cores at 0.25–0.76 of their clock. So the "heavier" reading was throttling, not engine cost; an app that works while idle keeps the phone warm, which is what the changes above cut.


### A14. The callback on a little core (2026-12-09)

**Why (owner, 2026-12-09):** the biggest real-time gap on the Galaxy S22+ (Snapdragon 8 Gen 1: 1 × X2 and 3 × A710 big, 4 × A510 little), measured first. Heat counts as much as dropouts ("my phone feels like it's going to melt").

**[Fact] The owner's Benchmarks** (`caw-benchmark_1.json` of 2026-12-03; 2026-12-09 cool: thermal 0, on AC and charging, the best case; 2026-12-09 hot: thermal 3, severe):
- The DSP step (a time-sharing thread on the X2 at 2.99 GHz) is unchanged per clock: song8 619-682 µs, 11.6 % of a 256-frame budget at most (cool, 2026-12-09: 619 µs; hot, at 1.29 GHz: 1,387 µs).
- The live rows run in AAudio's `SCHED_FIFO` callback (nice −16, 1024 frames, a 21.3 ms budget). In the cool run every live row's `core_kind` read little (A510, 1.79 GHz at most). On 2026-12-03 several of the same rows read big.
- The same work costs far more on a little core: `flagship_heavy16` (one track of 16 Kestrel voices; the pool not used) 8,059 µs on a big core at 1.32 GHz, 20,302 µs and 39 dropouts on a little one at 1.79 GHz (hot: 22,821 µs and 187 dropouts); `sends_many` 670 µs big, 4,981 µs little; song8 live about 8.7 ms on a little core against an X2-equivalent of about 2.5 ms.
- The ADPF hint is unsupported (`hint_state` `unsupported`, `is_feature_supported` 0, `preferred_rate_ns` −1), and the workers' utilization clamp is refused (`EPERM`, errno 1); the callback's is not asked (it is real-time).
- `callback_tuning: []` is expected: C.A.W changes nothing on AAudio's callback thread on Android (`describeCallbackThread` only reads it). `core_kind` is the kind of `callback_cpu`, which the pool sampled every 32 callbacks (about 0.7 s at 1024 frames) and `caw_audio_threads` read once, at the timed span's end; the kinds themselves are read once per process. So it is a snapshot, not a share: in 30 of the 42 live rows of the three runs the scenario's `callback_core` (another sample) and `audio_threads.callback_cpu` differ, and in 17 one is a big core (4-7) and the other little (0-3). The callback moves between little and big cores within a run.
- `mix_pooled_pct` 0 for `flagship_heavy16`, `sends_many`, `drums_kit`: their levels have one busy node each (a level needs two parallel nodes for the pool), so Auto's pool never helps one heavy track. Its 200 % on other rows was a count against device callbacks while the engine runs two 512-frame chunks a 1024-frame callback (fixed: per process() call now).
- **[Inference]** where the work runs, not how much of it, is the gap: the same work takes 2.5 to 7 times as long on a little core (about 3.4 times per clock for `flagship_heavy16`), and the callback lands there by the system's choice, with no lever left to move it (no hint, no clamp; 1.1.2 decided against affinity).

**Built: the little-core offload** ([engine](engine.md) "Audio threads", [decisions](decisions.md)). While the callback is on a little core (now sampled every 8 callbacks) and heavy, Auto hands every level with a parallel node to the pool's workers, one heavy track's too, and the callback spins until they are done; a trial keeps it only if it pays. Same bits: the nodes run as they do on the pool, checked by `caw_parallel_identity` with every other callback offloaded.

**[Fact] Measured on Linux (x64 VM, 4 shared vCPUs, Xeon 2.1 GHz, load average 4-7 from other jobs, GCC 13 Release, 2026-12-09).** No little core here, so the pool's test hooks stand in for one: the callback is reported little (`setCallbackKindForTest`) and made three times slower than the workers (`setCallbackSlowForTest(3)`: it spins twice its own time at each callback's end). Noisy box: one run each, read for size, not decimals.
- `caw_bench 20 500 --frames 1024 --runs 1 --only flagship_heavy16 --threads 3 --mode auto --little 3`: one track of 16 Kestrel voices, serially 3,561 µs at full speed (`--threads 3 --mode auto` without `--little`), so about 10.7 ms on the "little" callback; with the offload on for 96.5 % of the timed callbacks the mean is 4,321 µs (the trial's gain, offloaded over serial load, 0.24). With one worker (`--threads 1`): 85.4 % offloaded, mean 4,619 µs, gain 0.23.
- `caw_bench 6 500 --frames 1024 --runs 1 --only song8,flagship_heavy16,song16,sends_many --threads 3 --mode auto --little 3`: song8 (about 0.48 of the budget when three times slower) and sends_many stay on the callback (`offload_pct` 0: under the 0.5 load at which it starts, by design: a light song stays on the cheap core); flagship_heavy16 and song16 start it after about 2.5 s (gains 0.31 and 0.40). every_effect (20 s): 96.5 %, gain 0.42; 397 tasks taken back by the callback after a stall (3 workers and the callback on 4 shared vCPUs: a worker preempted).
- The handoff's cost, from `mix_pool_engine_offload_pays_on_a_slow_callback_and_backs_off_on_a_fast_one` (one heavy track, 512-frame callbacks, one worker, three runs): with the callback three times slower, 802-904 µs serial against 377-396 µs offloaded (0.43-0.48); with a callback as fast as the worker, 265-285 µs serial against 328-366 µs offloaded (+63-81 µs a callback: 8 chunks of two levels each, about 4-5 µs a handoff, the workers woken from sleep at each callback's start included), so the trial is not kept and the engine waits.

**Heat.** The offload starts only over half the budget on a little core and stops once the serial estimate is under 0.3 for 5 s (then waits 10 s before another trial, so a song near the line can't cycle); while on, one worker spins per task a level has (a lone heavy track: one). The callback spins on its little core while the workers run its levels: a power cost the trial does not weigh (it measures time, not energy), on top of the big core's. A pool that is not offloading behaves as before.

**[Fact, bionic main's `libc/bionic/sched_getcpu.cpp` and Linux's `arch/arm64/kernel/vdso/vdso.lds.S`, read 2026-12-09]** `sched_getcpu` on Android arm64 is the `getcpu` system call: bionic calls its `__getcpu` stub, and the arm64 vDSO exports only `rt_sigreturn`, `gettimeofday`, `clock_gettime`, `clock_getres` and `getrandom`. So the callback reads its core every 8 callbacks, not each one (the rule's shares average over a second anyway), and a worker reads its after an offloaded task is done, so the level never waits for it.

**Review fixes (2026-12-09, before merge).** The rule also stops an offload (On) whose load, averaged over a second, stays above the trial's serial baseline for 1.5 s (the big cores throttled or busy), and Auto's own fallbacks (one thread, then shedding) are free again once it stops; a task the callback takes back after a stall counts as not fast, so an offload whose tasks the callback mostly takes back stops too. A task a worker has claimed cannot be taken back (the level needs its output), and on Android the workers are time-sharing (1.1.2): so once a callback waiting on one passes its frames' budget it is late, the rest of it runs as the pool does, and a late callback stops a trial or an offload at once (`"late"` in `"offload"`). A trial whose callback leaves the little core meanwhile goes back to off with no wait; every way into off starts the serial average again; shedding is held off for the whole trial (1.3 s), and the rule starts again when the mix mode changes. While offloading, a playing track whose instrument and inserts are asleep stays on the callback (a note that wakes it runs there once), so silent tracks don't wake workers.

**Only on the phone:** whether the workers really run on big cores while the callback is on a little one (`"offload"`'s `worker_fast_share`; the scheduler places them: no affinity), the handoff's cost there (each worker reads its core after an offloaded task: the `getcpu` system call, above), whether `flagship_heavy16` and song16 drop their dropouts on a little callback, how the trial behaves when the callback moves cores within a stream (`little_share`), and the heat: the next Benchmark's `offload_pct`, `audio_threads.offload` and thermal readings answer them.

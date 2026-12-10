---
title: Performance
summary: How C.A.W is measured for low-end devices, the audit's ranked bottlenecks with evidence, and fixes with before/after numbers; what remains is kept privately.
covers: [engine/bench/, engine/src/simd_fx.h, engine/src/meters.cpp, engine/src/load_stabilizer.h, engine/src/buffer_tuner.h, app/lib/model/freeze_hint.dart, app/lib/ui/capped_ticker.dart, app/lib/model/poller.dart, app/lib/model/settings.dart, app/lib/ui/motion.dart, app/lib/ui/devices/kit/param_watch.dart, app/lib/ui/devices/kit/repaint.dart, app/test/poller_test.dart, app/test/rebuild_test.dart, app/test/perf_*, app/test/music_video_profile_test.dart]
updated: 2026-12-10
---

# Performance

The owner's requirement (2026-10-28): run as light as possible, down to low-end phones ([UI design](ui.md#light-on-cpu-and-ram)). This note records how performance is measured and what the audit found. The first native runtime slice now processes zero-parameter stereo effects on the live master path. The host uses fixed preallocated stereo stages, performs no host allocation/locking in the callback, sanitizes component output and keeps the safety limiter after native code; old chains are reclaimed off-thread. This path has not yet been benchmarked on low-end Android, and plugin-internal allocations/CPU remain the component author's responsibility and are not yet reported by ABI v1.

## Host and scheduling pass (2026-11-27)

The owner (2026-11-27): the S22+ cannot run a typical song live (song8 p99 134 % at 192 frames, the callback on little cores at about 43 % clock, ADPF refused); cut the cost without changing the output. This pass is the host's share; the private profiling report of the same day ranked the opportunities. Bits: unchanged (below).

**Method.** x86-64 VM (4 vCPU Xeon, shared and noisy), Release with the engine's flags, a scratch harness (not in the repo) linking `libcaw_core.a`: 48 kHz, 1 s of warm-up, then 20 s (song8, song16, every_effect, single_synth, single_audio) or 60 s (the owner's Medusa project, converted by the app's own `toEngineJson`; frozen as the app sends it, with a stand-in WAV, and live with Track 2 unfrozen), each callback's fastest of 5 runs. "Before" is `origin/Main` at `d7d3587`, "after" this branch; each pair ran back to back. Means and p99 are µs per callback (% of the budget: 4,000 µs at 192 frames, 5,333 µs at 256).

**Serial (pool off), before → after: the sleeping master meter.**

| Project | 192 frames: mean / p99 / worst | 256 frames: mean / p99 / worst |
|---|---|---|
| song8 | 547.9 / 628.2 / 688.3 → 536.5 / 617.1 / 680.8 | 730.4 / 831.9 / 894.5 → 714.7 / 814.2 / 880.4 |
| song16 | 981.3 / 1,140.8 / 1,287.9 → 971.5 / 1,125.2 / 1,238.8 | 1,304.1 / 1,500.0 / 1,580.6 → 1,291.6 / 1,500.8 / 1,584.1 |
| every_effect | 1,963.0 / 2,570.6 / 2,808.5 → 1,929.6 / 2,517.2 / 2,726.9 | 2,612.1 / 3,271.8 / 3,698.5 → 2,588.6 / 3,244.9 / 3,456.8 |
| single_synth | 74.2 / 92.1 / 100.5 → 63.3 / 79.6 / 95.3 | 99.3 / 122.6 / 143.2 → 84.4 / 105.7 / 115.8 |
| single_audio | 18.8 / 19.2 / 26.1 → 7.7 / 8.0 / 9.0 | 25.0 / 25.7 / 32.9 → 10.2 / 10.6 / 14.6 |
| Medusa frozen | 62.8 / 186.0 / 239.2 → 57.5 / 186.5 / 255.8 | 83.4 / 246.8 / 315.3 → 76.8 / 249.5 / 310.9 |
| Medusa live | 350.0 / 606.6 / 669.9 → 344.0 / 607.3 / 661.8 | 468.5 / 812.7 / 917.1 → 461.6 / 813.4 / 914.1 |

- **The meter** (asleep until read, [engine](engine.md)): 11 µs a callback at 192 frames, 15 at 256, on every project that sounds; 59 % of single_audio, 15 % of single_synth, about 8 % of Medusa frozen's mean, 2 % of song8. The rest of each row is noise (±2 %). A Benchmark DSP row's "host" share drops by the same.
- **Bits:** the full Release `ctest` passes unchanged (every shard serial and on three pool workers, `caw_parallel_identity`'s digest compare, the reference and golden renders, the rt no-allocation tests, the cost tests; no `--update-*`); the harness's output hash of Medusa frozen (the one project here that is deterministic run to run; the others build Kestrel's tables on a worker) is the same before and after, serial and on the pool (`f4f52e2d3958f64c` at 192 frames, 60 s); and `the_masters_loudness_meter_sleeps_until_read_and_measures_from_that_read` compares an unread engine's output with a measuring one's, sample for sample.

**The mix pool's Auto rule (by peaks too, [decisions](decisions.md)).** The VM's loads are about an eighth of the phone's live ones (the report's ×8), so the rule was run twice: as measured ("×1", a desktop), and with each callback's load reported ×8 ("×8", a phone at its live clocks); "pooled" is the share of timed callbacks that ran a mix level on the pool (before: the old rule; not counted then).

Auto, before → after, mean / p99 / worst µs (pooled after):

| Project | ×1, 192 frames | ×1, 256 frames | ×8, 192 frames | ×8, 256 frames |
|---|---|---|---|---|
| song8 | 542 / 617 / 683 → 419 / 602 / 648 (34 %) | 727 / 829 / 878 → 719 / 816 / 885 (0 %) | 291 / 563 / 638 → 282 / 526 / 621 (60 %) | 364 / 422 / 453 → 347 / 400 / 425 (97 %) |
| song16 | 975 / 1,120 / 1,234 → 843 / 1,101 / 1,222 (19 %) | 1,304 / 1,503 / 1,616 → 907 / 1,433 / 1,624 (40 %) | 416 / 910 / 1,110 → 410 / 932 / 1,127 (80 %) | 457 / 641 / 789 → 460 / 655 / 967 (55 %) |
| every_effect | 1,176 / 1,969 / 2,618 → 1,125 / 1,836 / 2,378 (80 %) | 1,664 / 2,810 / 3,408 → 1,541 / 2,467 / 3,073 (93 %) | 507 / 1,634 / 2,226 → 552 / 2,038 / 2,641 (0 %) | 659 / 2,389 / 2,934 → 777 / 2,704 / 3,194 (0 %) |
| single_synth | 74 / 92 / 102 → 64 / 81 / 91 (0 %) | 99 / 120 / 132 → 85 / 106 / 119 (0 %) | 75 / 91 / 100 → 64 / 82 / 94 (0 %) | 99 / 121 / 132 → 84 / 105 / 110 (0 %) |
| Medusa frozen | 63 / 186 / 246 → 58 / 186 / 249 (0 %) | 84 / 248 / 303 → 77 / 248 / 308 (0 %) | 63 / 185 / 248 → 45 / 134 / 254 (46 %) | 84 / 248 / 315 → 61 / 189 / 310 (30 %) |
| Medusa live | 350 / 608 / 668 → 340 / 607 / 681 (4 %) | 468 / 815 / 858 → 461 / 811 / 867 (0 %) | 205 / 339 / 442 → 178 / 438 / 564 (64 %) | 326 / 572 / 745 → 342 / 613 / 805 (74 %) |

- **What it shows:** light projects stay serial at both scales (single_synth, and Medusa at ×1: 0 % pooled), as asked. At ×8 Medusa frozen, a 1.6 % mean on the VM that the old rule never pooled, now runs its kick bursts on the pool: mean −28 %, p99 −27 % at 192 frames (−27 % and −24 % at 256), worst unchanged. Medusa live and the multi-track songs at ×8 move within the VM's noise (Medusa live's p99 +29 % at 192 frames and its mean −13 %); song8 and song16 were already pooled by the old rule at ×8 (their mean ×8 is over 0.4). every_effect at ×8 ran serial after the pool's own wait rule turned it off (0 % pooled).
- **Measured before the audio review's changes (2026-11-28):** peaks now also need 15 ms over the threshold, none count for 0.25 s after Play, and a peak-only pool holds off 1 s after it goes off; not re-measured.
- **At ×1 (a desktop)** a burst after Play or real peaks (every_effect's p99 is 64 % of the budget) turn the pool on; a pool that only the burst turned on goes off again after about 5–7 s (song8 34 %, song16 19–40 % of a 20 s run), as the follow-up fix intends.

- **Pool against serial (Always against Never, 192 frames, the same VM, an earlier quieter run):** song8 351 / 572 / 601 → 262 / 319 / 367, song16 557 / 1,047 / 1,099 → 373 / 615 / 840, every_effect 479 / 1,758 / 2,325 → 385 / 1,110 / 1,637; Medusa frozen 57 / 186 / 249 → 54 / 184 / 249, Medusa live 214 / 449 / 623 → 181 / 410 / 575. So the pool cuts multi-track songs' peaks by 40 % here, and does little for Medusa, whose one heavy track (Track 2: Kestrel, then trancegate, Shape, EQ, multiband) is the critical path.
- **Not measured:** the phone. Whether its workers land on big cores, and what `mix_pooled_pct` its Benchmark shows, is for the next Benchmark file; the VM's ±20–30 % noise between runs hides the rule's effect on the means.

**One heavy track on several threads (the owner's question about Medusa live, 2026-11-27; reported, not built).**
- **Its instrument against its inserts:** within a 64-frame chunk the inserts need the instrument's output, so they cannot run beside it. Across chunks they can: the instrument renders chunk k+1 on a worker while the inserts run chunk k (a pipeline, three chunks per 192-frame callback). The bits stay the same when nothing the instrument reads for chunk k+1 depends on chunk k's output elsewhere: notes, automation and LFOs do not, but an audio follower modulator (React to Loudness), a sidechain key or send into the track, and a feedback send do, and those tracks would stay serial. [Inference] With the instrument and the chain costing about the same, a 192-frame callback's critical path drops from 6 to about 4 chunk-stages (1.5×); at 64 frames (one chunk) it gains nothing. It is a change to the mix graph's chunk loop (`engine.cpp`), medium size.
- **Voices across workers:** bit-identical if each voice renders into its own buffer and the buffers are summed in the voice order the instrument sums them now (floating-point sums keep their order), and voices share no state within a chunk (Kestrel's voice-stealing and shared LFOs decided before the voices run). It needs a new hook between the host's pool and an instrument (a "render these voices" task), and Kestrel's voice loop split into per-voice tasks (its files, the Kestrel pass's); memory is a voice buffer per voice per chunk. [Inference] Up to the worker count on a many-voice patch (Medusa's Kestrel holds 8–20 voices with its 10 s release).
- **Play-ahead** (#191, the private plan): renders untouched tracks ahead in larger batches on the workers; the structural answer to the clock problem, and it needs no split of a track. The app runs it on by default; the Performance page's Play-ahead switch turns it off (2026-12-03, [app](app.md)).

**Idle sleep.** Bittern does sleep: after one short chord at its default registration and hall, its output is −116 dB at 4 s, −148 dB at 6 s, then exact zeros, and its slot stops running at about 6.2 s (scratch probe, 2026-11-27). The report's 4–5.5 s idle window caught a real tail; sleeping sooner would change the sound (class C), so nothing changed. Chorus variant 0 belongs to the effects pass.

**Utilization clamp (probe).** Built, Android only ([engine](engine.md); after the audio review of 2026-11-28 set by a worker, never on the callback, and reset on a thread that turns real-time): this VM's kernel has no uclamp (`sched_setattr` answers `EOPNOTSUPP`, reported `unsupported`), so its effect is unmeasured until the phone's Benchmark reports `audio_threads.util_clamp`.

## The owner's Benchmark on the S22+, 1.1.3-alpha.1 (2026-11-25)

Full plan, 166 s, Android 16 (SDK 36), 8 cores (4 fast), sustained performance not supported, thermal status 2 throughout. Tiers: normal comfortable, heavy tight, extreme over. Limits: 51 tracks, 64 voices (capped), 64 effects (capped).
- **Offline (256 frames, 5.33 ms):** Typical song 15.4 % mean / 18.7 % p99; with extras 21.6 / 29.4; Song 16 tracks 29.4 / 35.1; Kestrel 16 voices 18.6 / 20.1; Rook busy 7.0 / 9.4. Every instrument 25.9 / 64.9, worst 88.5 % (its first callback 6.4 ms, over the budget). **Every effect drops out** (7 of 750 callbacks, worst 168 %), as do Song 32 + heavy FX (22) and Worst case (16).
- **Live:** at 1024 frames, Typical song 42.7 % mean / 73.1 % p99 and Song 16 47.3 / 82.8, no xruns. At the device's low-latency 192 frames: Typical song p99 100.3 % (22 callbacks over budget, worst 243 %), Song 16 p99 135.5 % (66 over, worst 400 %, 22 xruns in warm-up); no xruns after warm-up.
- **Causes visible in the file:** the callback sometimes ran on a little core (Typical song at 192 frames: CPU 3, 1.57 GHz max 1.79) and big cores sat at low clocks (Song 16 ended at 634 MHz of 2.50 GHz, clock share 0.34); the performance hint is unsupported on this device (ADPF `is_feature_supported` 0). Song 8's cost: Kestrel 33.9 %, the engine itself 12.4 %, reverb 7.3 %, Rook 7.3 %, delay 6.4 %, EQ 6.3 %, Drive 5.7 %.
- **Benchmark bugs:** the live scenarios' parts are "unprofiled" (99 % "other"), and the sustained run did not run (0 s, clocks -1).
- **Open (proposals):** keep the callback on a big core where the OS allows it, find the cost spikes in Every effect and the extreme songs, fix the live parts profile and the sustained run, and give the low-latency path more headroom (Kestrel is the largest single cost).

## How it's measured

**Callback cost at large layer counts (#133, done 2026-11-13):** the per-chunk loops (planning, solo, previews, overload, routing) visit only the slots in use since 2026-11-11, and Play's and the stopped monitoring scan since 2026-11-13 (A4), so callback cost follows the layers in use, not the capacity; the scans still over the capacity run once per event (Stop's end, a tempo change, clearing overloads), not per callback. Numbers in [engine performance](engine-performance.md#a4-per-callback-loops-over-the-slots-in-use-133).

**Native component measurement still required:** add a `caw_bench` scenario that runs a trusted test component in `ProjectDoc.masterComponents`, then record mean/p99/max callback time, component-chain count scaling, project-state memory and retained memory after clearing/unloading the chain. The two preallocated stereo scratch stages live inside MasterChain and are included in the project-state estimate, so projects without native effects do not pay their baseline memory cost. ABI v1 does not report plugin-private heap/state size, so that portion is currently unknown rather than silently treated as zero.

- **`caw_bench`** (`engine/bench/caw_bench.cpp`, built with the engine tools) plays scenarios through `Engine::process` in 192-frame callbacks at 48 kHz, a common Android low-latency burst. The budget is 4,000 µs per callback. For each scenario it reports: Device costs against ceilings are its 300-series modes (Rook's drums: 323, the 1.1.2 Acoustic kit per quality, [engine](engine.md#performance)). Every mode number is one row of `engine/bench/bench_modes.h` (number, name, Release ctest, what it runs): `caw_bench.cpp` picks modes by name, the cost ctests and the spike check are made from the rows that name one, a number used twice fails the build (`static_assert`) and the docs guard (`scripts/number-lists.js`, which also fails a `caw_bench S N` in the notes, workflows or CMake naming no listed mode), and an unlisted number exits 2 with the list (it used to play scenario 5).
  - the mean, p99 and maximum time per callback, and the load (mean time ÷ budget)
  - the time `setProject` takes
  - the cost of a pattern edit every 0.25 s while 16 tracks play, the time to re-send an unchanged project, the speed of a loop export, and memory (RSS)
- **The CI suite** (`caw_bench SECONDS 500`, 256-frame callbacks, repeated runs, JSON and markdown output; `--threads N` runs the mix graph on N pool workers, `--play-ahead on` with play-ahead (its stats per scenario on stderr, with each track still live and why, `Engine::aheadReasons`; [engine](engine.md#play-ahead-api-49-50)), `--mode auto` on Auto as a device runs it, saying when the tail guard went serial; `--little F` takes the callback for one on a little core F times slower, so the little-core offload can engage, its `offload_pct` per scenario on stderr: [engine performance](engine-performance.md#a13-the-callback-on-a-little-core-2026-12-09)) and its per-target baseline are in [engine performance](engine-performance.md); the Bench workflow runs it with `--threads 0` and `3`.
- **Long runs and callback sizes** (`caw_bench SECONDS 600`, a scenario's minutes in device-like callbacks with or without the app's polls; `caw_bench SECONDS 601`, every track against 64-frame callbacks) are in [engine](engine.md) ("Long runs and callback sizes"); what applying a whole project costs, cold and per remote edit (`caw_bench SECONDS 603`), is in [engine performance](engine-performance.md#a12-applying-a-whole-project-live-collaborations-edits-2026-12-09); what 16 and 64 tracks cost playing nothing, and the engine's threads' wake-ups while idle (`caw_bench SECONDS 604`), in [A13](engine-performance.md#a13-idle-projects-silent-tracks-and-idle-threads-2026-12-09).
- **Instruction counts** are the reliable before/after numbers: `valgrind --tool=callgrind ./caw_bench 2 N` runs scenario N (1-5: one track, First loop, 16 and 64 tracks, First loop with a delay and a reverb on each track) for 2 s; `caw_bench S 100 K` plays only First loop's case K (0 is the whole song; the rest each track and each built-in alone). Timings on a shared cloud server vary by ±30% from run to run, and instruction counts don't vary at all.
- **Song scenarios** (`caw_bench SECONDS 400 K`, timed; `caw_bench SECONDS 401 K`, profiled): K 0 First loop with every track unmuted, 1 a typical 8-track song, 2 the song with per-note FX, an audio clip and a sampler, 3 the owner's three-track project ([below](#song-scenarios-2026-11-11)). The profile mode plays K in 256-frame callbacks after a second's warm-up and prints each component's time per callback, summed by component id (`CAW_BENCH_EACH=1`: each instance), its share, how often it ran, and the host's own share (everything `Engine::process` does outside components). It times through `ChainProfile` (`engine/src/component_chain.h`), a benchmark-only hook that costs one relaxed load per chain per block when off. `cg.sh`-style callgrind runs (`--toggle-collect='caw::Engine::process(float*, float*, int)'`, `caw_bench 1 400 K`) give the exact counts below.
- **Graph executor scenarios** (`caw_bench SECONDS -1`, also run at the end of a full run): 8-node chains through `GraphExecutor`, reported in nanoseconds: a stereo chain of legacy stereo-only processors through the stereo wrapper, and planar chains at 1, 2, 6 and 8 channels. On 2026-11-03 (F3, callgrind, 192-frame callbacks) the stereo-wrapper chain cost 4,640 instructions per callback on the old left/right executor (`9b2f059`) and 5,086 on the planar executor (+9.6%, about 56 per node, from the generic-to-stereo adapter). Since F4.3 the live mixer itself is a graph; the playback scenarios above measure it. Callgrind against the old mixer (192-frame callbacks): 1 layer 153,259 vs 152,343 instructions, 4 layers 590,041 vs 589,495, 16 layers 2,071,648 vs 2,072,626. The first F4.3 version ran all 65 slot nodes every chunk and cost +55,000 instructions per callback; leaving idle slots out of the routing order removed that. F4.4 (each track module its own node), 2026-11-04, before → after: 1 layer 152,390 → 132,831; 4 layers 589,489 → 577,970; 16 layers 2,072,610 → 2,070,932 (it no longer zeroes 65 slot buffers per chunk); 4 layers each with delay and reverb 974,775 → 999,238 (+2.5%: about 1,900 instructions per extra module node per 64-frame chunk, mostly float lane conversion). A playing track's loop restart or code-swap point also ends the chunk for every track, so each such point costs one extra pass over the routed nodes' fixed per-chunk work (bounded: about two per playing track per block). F5.1 (typed ports, per-port executor tables), before → after: 1 layer 132,861 → 132,983; 4 layers 577,972 → 578,344; 16 layers 2,070,985 → 2,072,078; `caw_bench SECONDS -1` graph scenarios +0.8%. F5.2 (event ports), before → after: 1 layer 132,966 → 132,990; 4 layers 578,287 → 578,302; 16 layers 2,071,925 → 2,071,941; graph scenarios +0.06% (nodes without event ports skip the event work). F6.1 (parameter resolver) added no audio-path work; F6.2 resolves parameters per node per block (one constant when nothing varies) and polls the parameter queue once per block; before → after: 1 layer 133,016 → 133,081; 4 layers 578,317 → 578,526; 16 layers 2,071,967 → 2,072,482; graph scenarios +0.5% (the per-node check, for nodes with no parameters). F6.3 (modulation links) is within noise: 1 layer 133,095 → 133,091, 16 layers 2,072,478 → 2,072,466, graph scenarios −0.05%. F6.4 (automation lanes) is within noise for graphs without lanes: 1 layer 133,094 → 133,104; 4 layers each with delay and reverb 1,000,087 → 1,000,078; graph scenarios +0.02%. F6.6 (the Engine's .caw params through the resolver), 1 layer 133,083 → 133,463 (+0.29%), 4 layers each with delay and reverb 1,000,169 → 1,002,141 (+0.20%), graph scenarios unchanged; a first version that resolved every param every chunk cost +0.64%, and the pass-through for params with no lane and an exact held value removed most of it. F6.5 (MIDI CC mappings) is within noise without mappings: 1 layer 133,115 → 133,152; 4 layers each with delay and reverb 1,000,094 → 1,000,074; graph scenarios +0.02%.
- **Scenarios:**
  1. 1 bytebeat layer
  2. the starter project (4 layers)
  3. 16 layers
  4. 64 layers
  5. two pattern layers (acid line and chords)
  6. the starter project with a delay and a reverb on every layer
  - Not numbered: stopped, a code edit every 0.25 s while 16 layers play, compiling, and a loop export.
- **Machine:** a 4-core Intel Xeon at 2.8 GHz in the cloud (2026-10-28), release build (`-O3`). A mid-range phone core is several times slower, so use these numbers to compare runs and to see each part's share. They are not phone timings.
- **Not measured, because no device is attached here:**
  - phone CPU, battery, heat and real audio dropouts
  - UI frame times on the device
  - startup time on the device
  - Check those on the S22+ with Android Studio's profiler or Perfetto from a release APK (see [Next steps](#remaining-bottlenecks-and-next-steps)).

## Engine without the language (2026-11-11, #160)

The .caw VM, whose costs the 2026-10-28 engine audit measured (integer conversion, dispatch, per-lane setup), is gone: a track is its instrument and inserts, run as one mix-graph node (two graph nodes per slot instead of 34).

- **[Fact, callgrind 3.22, x86-64 Release, 2026-11-11]** `caw_bench 1 100 K` (one second of playback, instructions inside `Engine::process`), before and after the collapse: First loop (K 0) 260.5 M → 257.8 M; Kick alone (1) 100.6 M → 100.0 M; an idle instrument track (7) 55.3 M → 54.7 M; a busy kick (8) 103.6 M → 103.1 M; a busy bass (12) 66.5 M → 65.9 M; Morph and chorus (18) 93.8 M → 93.3 M. The built-ins' own DSP is nearly all of it; the engine's share fell by about 0.6 M a second per track.
- **[Fact, 2026-11-11]** The mix graph holds two nodes per slot, so `maxLayers()` (the layers a memory budget allows) is now 1,038 at 128 MiB, 3,634 at 1 GiB and 7,716 at 4 GiB.

### Checked and fine

- **Stopped:** the callback just writes silence; costs about 0 µs.
- **Offline WAV exports:** run on their own `Engine` instance through the native bounded worker pool, so they never touch live playback state. They compete for CPU only.
- **Chain changes:** a new instrument or effect list is built and activated on the control thread; for 20 ms the audio thread runs the old and the new one to crossfade.
- **Memory:** component state is allocated when a chain is built, never in the callback; each instrument also holds a note list of about 370 KB. The app's RAM budget sets play-ahead's rings and the audio asset store's budget; nothing caps components' own memory ([app](app.md), RAM budget).

### Hardware limits used by the scheduler

- **[Fact]** The native profile is a startup snapshot, not a polling loop. It uses active/online logical CPUs, process affinity where exposed, and Linux/Android cgroup CPU quota where readable. The effective core count is the tightest available limit.
- **[Fact]** Windows budgets from available physical memory. Linux/Android take the tighter of system-available memory (`MemAvailable` in `/proc/meminfo`, not free pages: Android keeps those low, and First loop, which charges 16–32 MiB of project state, was refused on a phone, 2026-11-11) and a finite cgroup limit minus current usage; an exhausted finite cgroup limit produces the minimum 1 MiB budget instead of being mistaken for an unavailable signal. Positive measurements are quartered, capped at 8192 MiB, and no longer rounded up to a 16 MiB floor. macOS/iOS still use half of total physical memory as a fallback, not a live available-memory reading. A zero profile field means unknown; the policy uses a one-worker fallback.
- **[Fact]** The Android host reports thermal status (Android 10+) and battery-saver changes through event-driven platform channels. Foreground/background and audio-playing transitions also refresh the active worker budget. Unsupported platforms retain an explicit `Unknown` pressure state; background/offline work reserves one core where possible and GPU work is disabled.
- **[Assumption, F7.1, 2026-11-04]** With the app's lane, point and pattern caps gone, editing cost grows with content size; very large patterns or lanes are not yet measured on a phone. Since F7.2 the Arranger's ruler and grid paint only the visible span, so a long song costs no more per frame than a short one; callgrind playback was unchanged by F7.2 (1 layer +0.04%, effects and graph within noise).
- **Verification boundary:** policy unit tests cover unknown pressure, runtime foreground/audio changes, explicit CPU/memory caps and thermal/battery levels. CI verifies Android compilation and Dart mapping; actual thermal response, battery behavior and scheduling impact still require representative physical-device tests. The actual host probe remains platform-dependent and must be validated on representative Android and desktop devices.

## App audit (2026-10-28)

### Bottlenecks, ranked by evidence

1. **Every keystroke and slider step rebuilt the whole app.** Measured with Flutter's own rebuild hook (`debugOnRebuildDirtyWidget`) in `app/test/rebuild_test.dart`, which runs the real app shell with the starter project and a .caw kick track (the keystrokes and slider steps edit its code and knobs).
   - About **3,520 widgets** rebuilt per keystroke, per param step and per volume step.
   - Every change called `notifyListeners`, which rebuilt the shell. Its `IndexedStack` builds and lays out all three screens, the Arranger with every layer card included.
   - Slider drags send 60–120 events a second.
2. **The meter poll never stopped.** It ran on a Flutter `Ticker`, and a running `Ticker` asks for a frame on every screen refresh, 120 times a second on the S22+'s display.
   - So even when stopped with nothing moving, the UI thread woke up every frame. It read the meters over FFI 30 times a second and redrew every meter and scope.
   - This is from the code and Flutter's `Ticker` behaviour. Battery wasn't measured on a device here.
   - The screen's own rate is now the Frame rate setting's (2026-11-12; [app](app.md), Frame rate): Auto drops the display to its lowest rate after 1 s with no frame drawn, so a still screen also costs fewer refreshes where the system allows it. Saving settings (like any app file) goes through one queued write per path (`lib/model/atomic_file.dart`), off the UI's frame work.
3. **The audio device stayed open while stopped.** It ran a callback writing silence for as long as the app was in the foreground.
4. **Historical baseline (superseded 2026-10-31):** each project update started a worker isolate, about 1.8 ms in the test VM. Project updates and offline WAV renders now use the native bounded worker pool; this is no longer the current execution path. Release-device latency still needs measurement.

### Fixes

1. **Scoped updates:**
   - Typing updates the app only when a module first becomes "edited" (the text lives in the editor).
   - Param, global, volume and pan changes bump a small `values` notifier that only the controls showing those values listen to.
   - Mute, solo and other structural changes still update everything.
   - Measured after: **10 widgets per keystroke** (was ~3,520) and **169 per slider step** (was ~3,520). The test fails if these grow back past 50 and 300.
2. **`Poller`** (`app/lib/model/poller.dart`) replaces the `Ticker`:
   - about 30 reads a second only while playing, plus 1 s after stopping; the meters fall on their own clock after that
   - then no timers, no frames and no FFI calls
   - nothing at all while the app is in the background, except a 2-second device check while playing behind the app (`background_playback.dart`, 2026-11-12), and Android's foreground service keeps the process from being frozen then; a battery-restricted C.A.W may still be interrupted, so Settings › Audio device offers Android's battery page ([app](app.md))
   - Tests in `app/test/poller_test.dart` check the rate, the settle, the idle and the background.
3. **The audio device closes after 30 s stopped and idle.** Play (or resuming a pause) reopens it, as the app already did after returning from the background. **[Assumption]** Reopening takes well under a second on Android; check it on the phone.

### Native worker-pool lifecycle (2026-10-31)

- **[Fact]** The pool previously started every thread allowed by the hardware-derived capacity at construction, even when no jobs were queued. The app's initial preview policy only allowed two concurrent jobs, so the extra threads could never help that initial workload.
- **[Fact]** The pool now creates threads only as outstanding queued + running demand grows, bounded by the active execution plan and pool capacity. One job starts one worker; simultaneous jobs can grow the pool; existing workers are reused rather than creating a new thread per job.
- **[Fact]** Creating the pool and applying an execution plan no longer starts OS worker threads. With no submitted work, worker-thread count remains zero.
- **[Fact]** Created workers sleep on the pool condition variable when idle; they do not poll. After the configurable idle timeout (30 seconds by default), an idle worker exits and releases its thread resources. Its completed thread handle is joined and its slot reused before later growth; queued or active work prevents retirement.
- **[Fact]** Worker retirement is entirely outside the audio callback. The pool remains lazy at startup, grows only to outstanding demand and the active budget, and can return to zero native workers after sustained idleness.
- **Verification boundary:** scheduler tests assert zero threads before work, worker reuse, scale-up to two workers for simultaneous demand, idle retirement and restart after retirement. CI can verify lifecycle logic, but not actual phone RSS, battery or thermal behavior.

## UI update isolation
- Mixer master gain now uses a dedicated native command (`caw_engine_set_master`) with a 5 ms audio-thread ramp. Dragging the master slider no longer serializes and recompiles the entire project; the UI updates through the scoped `values` notifier. This removes project-compilation work from the master-gain gesture, but device-level latency and CPU savings have not yet been benchmarked.

- The Arranger's playhead uses a dedicated overlay painter, redrawn on every frame while playing from the reads' extrapolation (`PlayheadClock`, `PlayheadFrames`; [app](app.md), Frame rate). It does not rebuild the clip grid, headers or track layout for any playhead update.
- Engine Lab reads a fixed 512-sample window from the existing master scope only on meter ticks; its Hann window, FFT scratch buffers and 128-bin spectrum buffer are retained between ticks. A 512-point radix-2 FFT is performed at the existing 30 Hz meter cadence; the UI does not allocate new sample buffers each frame.
- Mixer meters and Builder controls listen to the existing state notifiers rather than introducing a second audio-state polling loop.
- Peak meters (`PeakMeter` in `app/lib/ui/widgets.dart`) read on a dB scale from -60 to 0 dBFS: they rise over 15 ms to each sample peak and fall on wall-clock time at the **Meter fall** setting, never below a line between the last two reads (so a steady tone holds still at any frame rate; [app](app.md), Meters between reads; the rise at once on each read made a 30 Hz sawtooth at 120 Hz, owner's bug of 2026-11-12) (Settings → Look: Slow 48, Medium 96, Fast 144 or Very fast 192 dB a second; Medium by default, `meter_fall`; owner, 2026-11-10: faster than the old 24, REAPER-like, and the earlier "Very fast" 96 is the right medium), with a peak line held 1.5 s and pink for 3 s at 0 dBFS or over. Given a right channel, a meter is stereo: two thin bars (side by side when upright); the master meters are stereo, a track's or folder's is one bar because the engine reports one peak per track (`caw_layer_meter`). Each meter runs its own ticker only while a bar or its peak line moves (a timer for a hold or clip light to end), built again only when it would move a 500th of its height, so it moves the same at any refresh rate or meter cadence, asks for no frames once settled, and doesn't freeze when the engine goes quiet. The engine's meters are sample peaks of what each track or folder sends on (after volume and pan, the louder channel) and of the master output. The hold and fall are presentation-only.
- A light/dark Mode switch (or the system's change under Follow system) swaps the palette with one remount of the screens (`Settings.lookRevision`, as a theme change does) and no Material theme remade beyond the one switch: each theme keeps one object per mode (`CawTheme.shown`), and `main.dart` remakes the `ThemeData` only when that object changes (`test/theme_modes_test.dart`).
- **An AI editing (2026-12-09, owner's report: the UI stutters while an AI edits).** Each AI edit had rebuilt the project's tree several times, notified the whole app (a whole-screen rebuild), re-sent the project to the engine and saved it. Now the burst reaches the screens, engine and save once per 100 ms ([AI connector](ai-connector.md)). **[Fact]** `perf_ai_session_bench_test` (Linux x64 container, debug JIT, 2026-12-09; before is the session branch's head): 30 `caw_set_track` edits one a frame under the 16-track arranger: the screens told 30× → 3×, 99,360 → 9,936 widget builds, UI isolate per frame (edit plus frame) median 141 → 15 ms, frames over 50 ms 30 → 5 of 60; the HTTP session (context, 30 edits, the big reads) blocked the UI isolate 1.9–2.3 s → 1.3–1.8 s in all, p90 block 55–85 → 35–42 ms. The bench asserts at most 5 notifications, 20,000 builds and 8 slow frames.
- These are architectural reductions in unnecessary rebuild/allocation work; no frame-time, CPU or battery benchmark has yet been captured on physical hardware.

## UI performance profiles (Task 1)

The Settings page now offers four explicit profiles:

| Profile | Presentation | Audio/UI behavior |
| --- | --- | --- |
| Full Experience | Full-strength theme glow and available visual feedback | Full voice budget; meter polling remains 30 Hz |
| Balanced | Decorative glow scaled down to 55% | Full voice budget; meter polling remains 30 Hz |
| Lightweight | Decorative glow, glass blur, the scopes' blurred glow and the soft scroll-edge fades (`lib/ui/edge_fade.dart`) disabled; the glass look stays, unblurred (`lib/ui/glass.dart`) | Existing reduced voice budget (4 per pattern layer); meter polling remains 30 Hz; frame rate capped at 60 Hz (owner, 2026-11-12), also when an overload turned it on, and the Frame rate row says so |
| Minimal | Decorative glow and glass disabled; scope panels hidden; motion off (`lib/ui/motion.dart`) | Reduced voice budget; meter polling remains 30 Hz; frame rate capped at 30 Hz (owner, 2026-11-12) |

The legacy `light_mode` setting is still read for migration: true maps to Lightweight and false maps to Balanced. New settings persist `performance_mode` by name and also write the legacy boolean for older builds. Editing settings (the roll's look and value grid, the arrangement's track gap, the music video's one-time Strobe warning, `strobe_warned`, and the AI public link's, `tunnel_warned`) are the same in every profile.

**Important correction:** performance profiles do not lower meter polling to 15 Hz. Meter cadence stays at 30 Hz in every profile; visual simplification is preferred over slower feedback. Balanced only scales decorative glow, while Lightweight/Minimal apply the existing smaller voice budget. Minimal hides the Engine Lab master scope, whose data is a mono sum; independent left/right peak meters remain visible.

No phone frame-time, battery or thermal measurements have been made for these profiles yet. Verify them on physical Android hardware before claiming a quantified performance improvement.

## Effects pass (2026-11-27)

The owner (2026-11-27): the DAW is too heavy (every_effect 327 % worst on the S22+; the 3-track Medusa project spiking on each kick when Rook and its drive, three EQs, compressor and limiter wake). Every built-in effect and Rook's effect path were to get faster **without changing what they sound like**: bit-identical first (class A), then inaudible vectorization (class B, below −120 dBFS against the old build), no algorithmic shortcuts (class C) without the owner ([decisions](decisions.md)). The hot spots came from a profiling report of the same day (perf and callgrind on song8, every_effect and Medusa; scratch, not kept).

**What changed** (all class A unless marked):

- **Multiband dynamics:** one dB conversion per band for both its detectors (`DbDetector::processDb`); the two channels' Linkwitz-Riley splits as one two-lane vector (`fxsimd::SvfLanes`, `engine/src/simd_fx.h`: each lane `lib::Svf::process`'s arithmetic); the low and mid bands' log (`fastLogNormalPair`, pinned) and exp (`fxsimd::dbToGainPair`, fastExp's steps lane by lane) as pairs; no redesign, time coefficients or gains worked out while the knobs hold still, also on a wake from sleep (`knobsUnchanged`; the ramps and the state flush still run every 16 frames).
- **Limiter:** both channels' 4× true-peak estimate in one pair (`fxsimd::TruePeakPair`, `lib::TruePeak`'s taps and sums in its order); the shown gain reduction's dB once a run instead of every sample (display only: gainToDb rises with its gain, so the run's smallest gain gives the same most-reduction).
- **Tremolo/Pan · Shape and the Ducker** (one class): the release and attack curves' denominators (a `detExp`) once per tension instead of every sample; the band split's four filters as pairs; `floor` without a library call where `floorSmall` is exact; the shown reduction once a run.
- **Phaser:** both channels as one pair, the stage count a template.
- **EQ (Bands), class B:** a stereo band's filter states settle to 0 below 1e-20 at each control point (every 16 frames, on the grid) instead of at every sample: a third fewer operations per stage. A first try that ran consecutive stereo bands sample by sample through all their stages was faster on this x86 VM's out-of-order core but executed more instructions, the wrong trade for the phone's in-order little cores, and was taken out.
- **Utility · Imager:** both channels' nine crossover filters as pairs.
- **Resonator:** the 24-mode bank (three `detPow` a mode) is not rebuilt while the knobs hold still and the pitch is where the bank was built.
- **Vocoder:** the unison ratios and each voice's pitch only when they change.
- **Trance gate:** the step's place in the pattern (two integer divisions) only when the step changes; its decay and release coefficients only when a time moves; `floor` as above.
- **Chorus/Flanger · Chorus:** not changed. A silent-input shortcut (moving only the sweep and write position) was dropped on 2026-11-28: under the fast-math flags clang-cl orders the sweep's additions differently in the shortcut and in `step()`, so the bits after a silence depended on the block size (Windows CI).
- **Drive · Distortion:** clip, fold and crush read their knobs once a block when none ramps (drive already did).
- **Oversampler (`lib::Oversampler2x`, Rook, Kestrel, the drives, filters, ring mod):** the per-sample path's stage count as a template (unrolled, the same arithmetic).
- **Rook:** the kit effects read the quality once a chunk instead of twice a frame.
- **Looked at and left as they were:** the compressor, delays, transient shaper, Utility, Tremolo and Pan (already paired or control-rate; nothing exact left), the reverbs' FDN (already two-wide; float lanes would null at about −110 to −120 dBFS, over the bar), the oversampler's per-stage flush (Rook shares it, so its bits would move) and the wake from sleep beyond the redesigns above (the suite's wake costs one control; Medusa's EQs, compressor and limiter already cache their designs).

**[Fact] Null depth** (scratch harness: every built-in effect's every variant at its defaults, a knob-moving run of each and every preset, 847 cases, 3 s of tones, noise bursts, loud and quiet passages and a 0.8 s silence each, 256-frame blocks, new build against `origin/Main` d7d3587, GCC 13.3 Release, the two builds rendered back to back: the same build rendered an hour apart differed in 383 of 847 cases, even pass-through meters, so the VM had moved to a host where libm chose another variant for the test signal; back to back, each build repeats itself bit for bit):

| Build | 44.1 kHz | 48 kHz | 96 kHz |
|---|---|---|---|
| x86-64 | 845 of 847 bit-identical, worst −394.8 dBFS (EQ preset "Guitar mud tamer") | 844 identical, worst −384.9 (EQ, knobs moving) | 842 identical, worst −379.7 (EQ, knobs moving) |
| Arm64 (aarch64-linux-gnu-g++ 13.3, static, qemu-aarch64 8.2) | 845 identical, worst −394.8 (the same EQ preset) | 843 identical, worst −186.6 (Phaser preset "Crow flyby") | 842 identical, worst −379.7 (EQ, knobs moving) |

Only the EQ's class-B change differs on x86-64. On Arm64 the scalar and pair forms of the phaser fuse a multiply-add differently in one preset at 48 kHz (−186.6 dBFS); everything else is the x86-64 result. The worst over every build and rate is −186.6 dBFS, far below the −120 dBFS bar, and the stable reference renders pass unchanged, so no reference set was re-recorded and none needs the Reference sets workflow. **Rook:** every preset and the default kit (118) through the engine at 44.1, 48 and 96 kHz hash the same on x86-64 and on Arm64, and `drums_presets_from_before_1_1_render_bit_identically` passes unchanged.

**[Fact] Cost per effect** (the report's harness: each effect on the Flagship chord track, 1 s warm-up, 1.5 s timed, 256 frames at 48 kHz, µs per block, the better of two interleaved runs of each build on a shared 4-vCPU VM loaded by other builds, so ±15 % noise):

| Effect · variant | Before | After |
|---|---:|---:|
| Multiband dynamics | 67.4 | 37.3 (−45 %) |
| Resonator | 51.5 | 14.3 (−72 %) |
| Phaser | 20.9 | 11.0 (−47 %) |
| Utility/Stereo · Imager | 22.6 | 12.3 (−46 %) |
| Limiter (true peak) | 14.5 | 8.3 (−43 %) |
| Tremolo/Pan · Shape | 22.9 | 13.1 (−43 %) |
| Filter · Ladder (2× oversampled) | 31.2 | 23.9 (−23 %) |
| Vocoder | 35.2 | 30.7 (−13 %) |
| Trance gate | 5.3 | 4.6 (−13 %) |
| Drive · Distortion / Amp | 4.4 / 18.1 | 4.0 / 16.5 |
| EQ · Bands (defaults: nothing to run) | 4.1 | 3.9 |
| Chorus/Flanger · Chorus, idle 4 s after one short note | 4.7 (the report); 33.1 (this run) | 1.8 |
| Every effect variant, summed (97 rows) | 1,718 | 1,596 (−7 %) |

`caw_bench 0.5 324` (ctest `caw_fx_pass_cost`, new) times the pass's effects against the reference workload and fails over a ceiling about 1.4 times this machine's figure (µs per second of audio): Multiband 6,200 (ceiling 8,700), its Multiband mode 6,000 (8,400), Limiter 2,150 (3,000), Shape 1,260 (1,800), Phaser 1,820 (2,550) and at 12 stages 2,650 (3,700), Imager 1,980 (2,800), EQ with 8 stereo bands 4,500 (6,300), Trance gate 510 (720), Chorus 730 (1,020), Drive's fold 1,200 (1,700). Shape's dynamics-split ceiling went from 8,000 to 3,000 (about 2,100 now). These are Linux x64's; Arm64's and Windows clang-cl's are provisional until CI measures them ([engine performance](engine-performance.md#a8-effects-pass-2026-11-27)).

**[Fact] Instructions inside `Engine::process`** (callgrind 3.22, x86-64, the harness, 256-frame callbacks; every suite effect's `EffectBase::process` inclusive in brackets):

| Render | Before | After |
|---|---:|---:|
| Medusa unfrozen, 4 s from 16 s | 1,653.7 M (effects 527.6 M) | 1,504.5 M (−9.0 %; effects 378.3 M, −28 %) |
| Medusa frozen, 4 s from 32 s | 944.8 M (437.4 M) | 868.6 M (−8.1 %; 371.8 M, −15 %) |
| every_effect, 1 s | 7,356.3 M (5,141.6 M) | 7,171.2 M (−2.5 %; 4,956.7 M, −3.6 %) |
| song8 and song8_extras, 1 s each | 2,002.3 M (905.0 M) | 1,949.5 M (−2.6 %; 852.0 M, −5.9 %) |

Within Medusa unfrozen: Multiband's run 266 M → 175 M and its control 15.4 M → 4.2 M, the Shape tremolos' run 103 M → 66 M, the EQs' run 80 M → 66 M; frozen: the limiter 46 M → 32 M. Kestrel (unchanged here) is most of what remains in the unfrozen render; Rook's own path costs what it did (its time is its voices).

**[Fact] Medusa per callback** (the harness's json mode, 256 frames, each callback's fastest of 3 runs; slot means in µs per callback, 2026-11-27): the effect slots' means summed, the callback's mean and p99 (worst callbacks are this VM's preemption and are not compared):

| Render | Effects (µs) | Mean | p99 |
|---|---:|---:|---:|
| Unfrozen (as the owner wants it), 32 s from 16 s, before | 173.1 | 447.9 | 728.5 |
| Unfrozen, after | 124.2 (−28 %) | 400.8 (−11 %) | 672.6 (−8 %) |
| Frozen, 32 s from 32 s, before | 109.9 | 173.5 | 289.4 |
| Frozen, after | 91.2 (−17 %) | 154.0 (−11 %) | 261.8 (−10 %) |

Unfrozen per slot, before → after: Track 2's multiband 63.7 → 34.4, its Shape tremolo 23.0 → 15.8, EQ 17.9 → 14.7, trance gate 8.5 → 7.8; Track 3's Shape 12.0 → 8.0, EQ 6.3 → 5.2; Layer 1's limiter 4.2 → 2.6 and EQs 11.3 → 9.1 together. **The kick's wake:** Layer 1's inserts (drive, three EQs, compressor, limiter), which wake on every kick, cost 34.9 → 26.7 µs per callback on the frozen render's mean (−24 %); Rook itself (25.4 → 25.9, noise) is its voices and keeps its bits.

**Still open:** every_effect's heaviest rows are devices this pass did not touch (Shimmer, the convolver, Preen, the reverse reverb, the doubler); Kestrel and the scheduling side (the mix pool's Auto rule, play-ahead) are other work. **[Assumption]** Arm64 gains about as x86-64 does in instructions (the same loops, NEON); the phone's Benchmark will show it.

## DSP pass for 1.0.8-alpha.2 (2026-11-19)

The owner's S22+ Benchmark (1.0.8-alpha.1, song8): Flagship 30.7 % of the devices' time (6 instances), host 12.7 %, EQ 9.4 % (8), Compressor 7.9 % (4). Goal: cheaper without changing the sound. Every change below renders **the same bits** as before: song8, song16, every_effect, every_instrument, flagship_heavy16, song8_extras, three_tracks and first_loop, 4 s each, compared sample for sample against the code before the pass, built with GCC 13 and with Clang 18 on x86-64 and with GCC 13 for aarch64 under qemu-user (1 s each there; Arm64 fuses multiply-adds) (a scratch harness that plays the Benchmark's scenarios in 256-frame callbacks and writes the output). Every reference render and golden hash passes unchanged.

- **EQ:** a control whose 49 knobs are what they were at the last one, with no band fading, returns at once (`EffectBase::knobsUnchanged`: a block of constant knobs is compared once, at its first control); the output gain at rest is a plain multiply. The control had cost about 1,500 instructions (eight bands' parameters, coefficient checks and clears of idle bands' state) every 16 frames.
- **Compressor:** each 16-frame period runs in passes: the rings and detector reads, each side's level, the static curve two samples at a time (`fastLogNormalPair`, `engine/src/stereo_pair.h`: `lib::fastLog`'s steps lane by lane, its series the same template as fastLog's, `fast_detail::fastLogSeries`, with every product and sum pinned by an empty asm so `-ffp-contract=fast` and `-fassociative-math` cannot build the two differently (1.0.9 review); `fast_log_pair_gives_fast_log_s_bits_lane_by_lane` checks them bit for bit and fastLog's bits against a strict build's hash on every CI target, Linux Arm64 included; checked 2026-11-19 with GCC 13 on x86-64 and aarch64 under qemu and Clang on x86-64 (also `-march=x86-64-v3`) and aarch64 assembly (no fused multiply-add left). Since then fastLog's engine bits on Arm64 are a strict build's, no longer fused (a 1-ulp-scale change; the references pass); a NaN or a level outside the normal range takes the scalar path), no log at all for a period below the knee, then the envelope and gains sample by sample.
- **Every suite effect (`EffectBase::process`):** the output peak and silence scan is written with masks, so it vectorizes (it had a carried select).
- **Flagship:** envelope 1 is filled for a period at once (`lib::Adsr::run`, the same steps as `next()`, a fill while it holds its sustain), so the level product vectorizes.
- **Host:** the latency-compensation delay swaps runs of frames with its ring instead of testing the wrap every frame.
- **Looked at and left:** Flagship's ladders, oscillator stacks and fold are already two-wide or vectorized and per-sample by nature; its per-voice filter coefficients follow a moving envelope every period. The compressor's exp and envelope are serial. Other effects' controls (delay, chorus, saturator) advance LFOs or ramps every period, so they can't be skipped. The loudness meter's true peak can't be skipped exactly (its bound exceeds the sample peak). Each further cut there would change bits.

**[Fact] Instructions** (callgrind 3.22, GCC 13 Release x86-64, inside `Engine::process`; `valgrind --tool=callgrind --toggle-collect='caw::Engine::process(float*, float*, int)'`), before → after:

| Scenario | Before | After | Change |
| --- | ---: | ---: | ---: |
| song8, `caw_bench 2 400 1` (2 s, 192-frame callbacks) | 2,078.8 M | 1,973.5 M | −5.1 % |
| song8, harness 1 s (256-frame callbacks) | 956.1 M | 913.7 M | −4.4 % |
| song16, harness 1 s | 1,703.0 M | 1,632.2 M | −4.2 % |
| every_effect, harness 1 s | 1,808.8 M | 1,791.4 M | −1.0 % |
| every_instrument, harness 1 s | 563.9 M | 562.3 M | −0.3 % |
| flagship_heavy16, harness 1 s | 1,359.0 M | 1,345.4 M | −1.0 % |

(the harness rows are from before the delay-line change, which took about another 15 M from song8's 2 s). Within song8 (`caw_bench 2 400 1`, inclusive): the EQ's run and control 153.6 M → about 83 M (−46 %), the compressor's run 64.4 M → 59.1 M (−8 %), every suite effect's `process` 985.8 M → 900.1 M (−8.7 %), Flagship's render 580.7 M → 576.7 M (−0.7 %).

**[Fact] Per device** (`caw_bench 1 300`, µs of CPU per second of audio, the better of two interleaved runs of each build, same VM): EQ default 552 → 166 (−70 %), EQ with 8 bands 4,952 → 4,641 (−6 %), Compressor default 2,088 → 1,173 (−44 %), Compressor RMS, unlinked, sidechain high-pass 3,639 → 2,216 (−39 %); the sum of all rows 73,639 → 67,880 (−7.8 %).

**Times** (`caw_bench 8 500 --only song8,song16,flagship_heavy16 --runs 3`, two interleaved rounds of each build): mean and p99 moved by ±10–20 % between identical rounds of either build on this shared VM, more than the 4–5 % the counts show, so they give no before/after; the counts and the per-device table are the numbers to go by. **[Assumption]** Arm64 gains about as x86-64 does (the same vectorized loops, NEON); the S22+ Benchmark will show it.

## Song scenarios (2026-11-11)

The owner's measure (2026-11-11): a project "without crazy effects" at 50–60 % CPU on the S22+, then a screenshot of one at 49 % with three tracks playing (90 BPM: Drums 4 bars, Bass 4 bars, "Track 3" 1 bar). The project itself isn't here, so `caw_bench` builds representative ones (`engine/bench/caw_bench.cpp`):

- **First loop**, every track unmuted.
- **Three tracks** (the screenshot, instruments assumed): org.caw.drums (the 808 kit, eight pads: kick, snare, clap, closed, pedal and open hats, tom, crash; 110 hits in 4 bars) with a compressor and an EQ; the Flagship bass preset (`org.caw.bass`) with a saturator; Flagship at its defaults (unison 7, ladder) with a delay and a reverb.
- **Typical song:** drums, Flagship bass, lead, pad, keys, pluck and stab (unison 3–7), percussion (a second kit), each with two or three of EQ, compressor, saturator, chorus, ensemble, filter, phaser, flanger, imager, transient, delay, reverb; a reverb bus and a delay bus fed by sends; the bass ducked by the drums (org.caw.ducker, keyed); a master EQ, compressor and limiter; two LFOs (one on the pad filter's cutoff, one on the bass's Flagship cutoff).
- **Typical song + extras:** the same, with per-note FX (a filter and a saturator, 8 slots) on the keys, an audio clip (a 100 BPM loop stretched to 124 BPM, WSOLA) and a sampler track (a looped zone, chords).

**Millions of instructions per second of audio** (callgrind, x86-64, GCC 13 `-O3`; before `46e6f46`, after branch `perf-pass`). "Steady" leaves out the master loudness meter, which now stops measuring 30 s after its last read (nothing in the app reads it):

| Scenario | Before | After | Change | After, steady | Change |
| --- | --- | --- | --- | --- | --- |
| Three tracks | 467.6 | 398.9 | −14.7 % | 371.3 | −20.6 % |
| First loop | 260.0 | 247.7 | −4.7 % | 220.4 | −15.2 % |
| Typical song | 1,247.2 | 1,069.5 | −14.2 % | 1,042.0 | −16.5 % |
| Typical song + extras | 1,613.6 | 1,394.7 | −13.6 % | 1,367.2 | −15.3 % |

**Per component** (the same runs, inclusive millions a second; the three tracks, then the typical song + extras):

| Component | Three tracks | Song + extras |
| --- | --- | --- |
| Drums (org.caw.drums) | 118.3 → 113.3 | 72.3 → 69.5 (two kits) |
| Flagship | 81.2 → 70.0 | 471.8 → 401.5 (six, with the keys' per-note FX) |
| Reverb (reverb.pro) | 73.4 → 47.4 | 128.2 → 82.6 (two) |
| Saturator | 52.4 → 42.4 | 197.6 → 153.0 (eleven, eight of them per note) |
| Master loudness meter | 36.6 → 27.6 (→ 0 steady) | 36.6 → 27.5 (→ 0 steady) |
| Delay (delay.pro) | 26.3 → 26.1 | 78.6 → 78.0 |
| Compressor | 14.1 → 13.3 | 52.9 → 50.4 |
| EQ | 14.3 → 12.3 | 144.5 → 126.4 (ten) |
| Effects' shared base (control grid, peaks, sleep) | 12.6 → 8.4 | 89.5 → 62.4 |
| Sends and routes | | 52.0 → 45.6 |
| Per-note FX host (its effects included) | | 195.2 → 162.3 |
| Filter, ensemble, imager, ducker, limiter, phaser, flanger, sampler, audio clip | | unchanged (70.9, 32.9, 21.1, 26.1, 23.4, 9.4, 5.9, 45.1, 43.4) |

- **Time** (`caw_bench 10 401 K`, after, one run on the shared server): three tracks 205 µs per 256-frame callback (3.8 % of one core; before, one noisy run, about 306 µs), First loop 126 µs, the song 708 µs (13 %), the song + extras 1,230 µs (23 %). Shares of the three tracks: Flagship ×2 27 %, drums 24 %, reverb 13 %, saturator 12 %, delay 9 %, host 9.5 %.
- **What changed** (every golden render, the block-size test and the rt allocation tests unchanged: the same bits throughout):
  - The Library reverb's block form keeps its state in locals and runs the eight lines and the two sides' all-passes as two-wide double vectors (GCC and Clang vector extensions, SSE2 or NEON; MSVC frame by frame); its Hadamard written out; the modulated read's cast through `int64_t`. reverb.pro uses it. A test against the frame-by-frame form gave identical output with GCC and Clang on x86-64 and aarch64 (under qemu).
  - The Library's 2x oversampler runs its two branches side by side (each lane an AllpassChain's arithmetic), and `MultiLadder::processPair` (Flagship's ladder pairs) as two-wide vectors; both checked bit for bit on the same four compilers and targets.
  - EQ: band by band over each 16-frame run instead of a switch per band per sample; its display analyser hears the audio only while a UI reads the display. Saturator: one loop per mode with the curve inlined, the curve's value at the bias worked out only when the bias moves. Compressor: a level more than 0.01 dB under the knee skips the log (the curve is exactly 0 dB there), and dB to gain is worked out only when the dB changes. EffectBase's peaks and silence count as integer maxima without a carried branch. Sends: a settled route's gain loop without the per-sample glide and tap checks. Project modulation of a held base value normalizes it once per block. The correlation meters work out their decay once per block size. The true-peak filter reads a doubled history without a modulo, its four phases side by side.
  - Memoryless effects (distortion, balance, width) say quiet, so the host skips them on silent input; drums capture a hit's display waveform only while a UI reads the display.
- **Silence, 2026-11-12 (speed phase 1):** the master meters, silent tracks, settled silent sends and settled buses skip their per-sample loops on silence with the same bits, and the master DC blocker settles at 0 below −240 dBFS so the master chain sleeps within a second of a tail ([engine performance](engine-performance.md#1-free-wins)).
- **Sleeping, checked:** every effect of the suite (EffectBase) clears its state and sleeps after its silent-input period, at a grid point (the same frame at any block size), and wakes on the first non-zero input sample; instruments sleep when nothing sounds (drums, Flagship, sampler). The legacy chorus and ping-pong delay have timed state (an LFO, a gliding time) and still always run.
- **Per-parameter work, checked:** org.caw.drums has 10,392 parameters (14,280 since 1.1.3), but the chain re-resolves nothing while no knob, lane or ramp moved, and a project update re-resolves only the components whose values it changed (2026-12-09, [engine performance](engine-performance.md#a12-applying-a-whole-project-live-collaborations-edits-2026-12-09)) (`resolveEntry` was 0.35 % of the three tracks) and the kit reads a pad's knobs only for pads that sound; no work grows with the parameter count per block.
- **What is left** (the three tracks, after): the drums' voices (bodies, the hats' and crash's six metal oscillators, the kick's 2x oversampled drive, a modal resonator), Flagship (the ladder, oscillators, per-voice control), the reverb's eight delay-line reads and writes, the saturator's 2x oversampling. All are per-voice or per-sample DSP; the exact rewrites above took the cheap part. Further cuts would change bits (a float reverb, a cheaper oversampler, ending drum voices earlier) and each needs the perceptual check (band levels within 0.01–0.3 dB) before it is taken.
- **Arm:** the same code, cross-built with GCC 13 for aarch64, ran `caw_tests` under qemu-user: every DSP and golden test passes with the same hashes (661 tests; only the native-component loading test fails there, as before, because it needs CTest's environment). qemu's wall times swung by ±20 % between identical runs, so they give no Arm before/after. **[Assumption]** Arm64 gains about as x86-64 does: the vector paths are NEON there (two doubles per vector, as SSE2).
- **The CPU meter** (`Engine::reportLoad`, `engine/platform/audio_miniaudio.cpp`): the wall time of the whole device callback (the engine's render in whole 64-frame blocks through the device FIFO, at most 512 frames at once, the interleave, the input bridge's reads, monitoring and the latency ping), divided by the length of the frames it rendered (through the FIFO a callback renders up to 63 frames more or fewer than it plays), smoothed (0.9 kept per 10.7 ms). Nothing in the callback waits or locks (with the mix pool on, the callback spins on a level's workers; Auto counts that wait separately), and the budget is the frames rendered, so it is not miscounted. It is the audio thread's real-time load on one core at whatever core and clock it ran, not the phone's CPU use. On the server the three tracks took about 5.7 % of a core before this pass (one noisy run; 3.8 % after); the owner saw 49 % on the S22+, about 8.5 times that. **[Assumption]** That ratio is more than the S22+'s big cores need (a Cortex-X2 near 3 GHz should be within about 1.5 times of this Xeon), so the audio thread most likely runs on a little core or at a low clock: Android's schedutil raises a core's clock only as its use grows, and a callback that idles between 1024-frame buffers keeps it low. So the meter reads high at light loads and rises less than linearly as work grows; it does not mean the phone is half busy. **Built (speed phase 5d, 2026-11-12; not yet run on a phone):** `caw_audio_threads` (API 24, in the library from 28) reports the callback's core, that core's kind (big, little) and its clock now and at most, so the S22+ can show which it is; on Android 13+ an ADPF `APerformanceHint` session covers the callback and the mix pool's workers with the callback period as its target, so the scheduler knows the deadline (the NDK reference and the facts are in [engine](engine.md), "Audio threads"). Since 5d the meter also leaves out nothing it used to count: the time the callback spins waiting for workers is inside it, and Auto reads that wait on its own (`wait_share`). **[Fact, the owner's S22+ Benchmark, 2026-11-19]** there is no hint on that phone (`hint_state` `unsupported`) and the callback runs on a big core at a low clock (634 MHz of 2.5 GHz), as assumed above; since then a load stabilizer keeps that core's clock up while playing ([below](#live-callback-clock-and-the-benchmark)).
- **The app's own share** is outside this meter: the meter polls at 30 Hz while playing, a peak meter's own ticker runs while it shows something (it falls per frame), the playhead's ticker runs only while it plays, and LiveIsland redraws on those (see [App audit](#app-audit-2026-10-28) and [app](app.md)). Not measured on the phone here.

## Native instruments: First loop (2026-11-10)

The owner's measure: the whole First loop (all six tracks, Acid and Pad unmuted) ran at 25–30% CPU on their Galaxy S22+, and the target is 15–20% (owner's words in [decisions](decisions.md)). `caw_bench SECONDS 100` plays it on the built-in instruments, each track alone, and each built-in under a busy pattern (`caw_bench S 100 K` plays case K only).

**Instructions for 4 s of playback** (callgrind, millions, the setup of a 0 s run subtracted; 192-frame callbacks at 48 kHz; GCC 13 `-O3`, x86-64):

| | Before (`dcb8a78`) | Instrument speed-ups (`f2a9856`) and review fixes | Plus the engine work below |
| --- | --- | --- | --- |
| First loop, all tracks | 1,624 | 818 | 757 |
| Kick | 196 | 123 | 115 |
| Hats | 152 | 127 | 119 |
| Bass | 156 | 113 | 104 |
| Lead (Morph ×3 + ping-pong) | 337 | 194 | 183 |
| Acid (+ distortion) | 322 | 175 | 160 |
| Pad (Morph ×7 + chorus) | 657 | 286 | 273 |

- **The engine work alone, on the old instruments** (the instrument code of `1fc4122` in both trees): the First loop 1,603 → 1,518 (−5.3%); Kick 193 → 183, Hats 150 → 140, Bass 154 → 142, Lead 334 → 313, Acid 318 → 304, Pad 655 → 632. On the new instruments: 818 → 757 (−7.5%).
- **Clang 18** (the Android NDK's compiler family; Clang already defaults to no trapping maths): the First loop 1,818 → 880 → 795 (the engine work −9.7%).
- **Time** (one 10 s run each on the shared server, noisy): the First loop's mean callback 167.6 µs (4.2% of the 4 ms budget) before, 85.6 µs after the instrument speed-ups, 71.9 µs (1.8%) now.
- **On the phone [Assumption: the phone's cost scales like these instruction counts; not measured on a device]:** 25–30% becomes about 12–14% with everything, which meets the target; the engine work alone on the old instruments gives about 24–28%, which does not. Most of the cost is inside the instruments and effects (about three quarters at the end); the host's own share fell from about 240 M to 178 M instructions per 4 s.
- **What the engine work did** (bit-identical: every golden render and the block-size test unchanged):
  - The track node has a fast path for the usual case (volume settled, no lanes), and skips the mono mix a stereo native instrument does not use.
  - The mixer's saturating route maths, the output sanitizer and the meters are written as selects and integer maxima, and the engine and SDK build with `-fno-trapping-math`, so GCC vectorizes them (it changes no result).
  - Components that have fallen silent sleep (`ModuleProcessor::quiet()`; [SDK](native-module-sdk.md); a declared tail alone no longer puts one to sleep, since that made the output depend on the buffer size, so effects keep running): the kick, hats, snare, kit and acid stop running between hits. In the First loop they are rarely silent long, so it gives about 6% on Kick and Hats alone; an idle track gains most.
  - A note list is 360 KB per instrument track (1,024 held notes, 4,096 events a block): 4,096 notes and 16,384 events took 1.5 MB, about 94 MB at 64 tracks (second audio review, 2026-11-10).
  - Note lists and voice pools walk only the notes and voices in use, so the larger capacities (1,024 notes, 128 voices) cost nothing per block.
- **Bigger ideas, not built** (each needs the owner or an `architect` review first):
  - Run independent tracks on the worker pool's cores (the S22+ has 8): the callback's load falls, the total CPU does not.
  - Per-component CPU in the meters, with the decided auto-bypass on overruns, so a user sees which plug-in is costly.
  - SDK helpers that make plug-ins cheap by default: block-wise vectorized Library kernels, a control-rate helper (the built-ins' 16-frame grid), and a cost-per-voice figure in `caw test-component`.
  - Tell a component how long it slept when it wakes (an extension), so timed state such as an LFO can catch up and more instruments can sleep without changing their sound.

## Flagship synth (2026-11-10)

The flagship (#171, [engine](engine.md)) is built for the phone budget: everything but audio runs every 16 frames (and only for what moved or what a mod slot listens to), knobs that hold still over a block are read once per block, only sounding voices, oscillators, filters and effects run, and it says it is quiet when nothing sounds. `caw_bench SECONDS 200` times it with 8 notes held (straight through the instrument, best of 3); `caw_bench S 100 K` with K 21..26 plays it under the busy pattern.

**Held notes** (10 s, x86-64 server, GCC 13 `-O3`, microseconds of CPU per second of audio; 10,000 = 1 % of a core; one run on a shared machine):

| Part | Cost |
| --- | --- |
| A voice (one copy, no filter: envelope, control work, amp) | 520 |
| Each further unison copy, per voice | 140–155 |
| Filter: a ladder (stereo pair) per voice | 950 |
| Filter: an SVF (stereo pair) per voice | 490 |
| A mod slot (an LFO on a knob), per voice | 85 |
| The reverb (one per instrument) | 4,800 |
| The default patch (seven copies, ladder, env 2 on the cutoff), per voice | 2,540 |

- So 8 voices of the default patch take about 2 % of one server core, a 16-copy voice about 0.3 %. The Morph synth's busy pattern (seven copies, a shared filter) costs 59 M instructions a second of audio, the flagship's default 158 M (callgrind, the instrument alone); a voice of seven copies without a filter about the same as Morph's.
- [Assumption] On the owner's Galaxy S22+ these scale like the instruction counts (not measured on the phone).
- The ladder is a long chain of dependent operations per sample; running a voice's two sides in one loop let the CPU overlap them (1.7× faster), and several voices' filters now run side by side the same way (speed A2, [engine performance](engine-performance.md#a2-flagship-voices-side-by-side)). The reverb (the Library's, unchanged) is why the flagship's starts off.

### Kestrel speed pass (2026-11-27)

The owner (2026-11-27): Kestrel is 34 % of a typical song on the S22+ and the Medusa project ran badly unfrozen. Bit-identical changes only (details, numbers and null depths in [engine performance](engine-performance.md#a8-kestrels-oscillator-reads-and-ramping-knobs-2026-11-27)):
- **The oscillators' table reads four at a time** (a small SSE2/NEON wrapper, `engine/src/simd4.h`), the warped stacks' phases vectorized, the decimators without register spills, and **a ramping knob reworking only its own voice section** (since 2026-12-01 every knob, by hand or automation: [engine performance](engine-performance.md#a11-live-play-only-what-a-moved-knob-reads-2026-12-01)).
- **[Fact, x86-64 VM, 2026-11-27]** Medusa unfrozen: Track 2's Kestrel 293.5 → 189.2 µs per 256-frame callback (−36 %), the project's mean 490.9 → 383.7 µs and p99 826 → 654 µs; `flagship_heavy` −10 % instructions; the default patch unchanged (its time is the ladder's). All 655 null renders are bit-identical on x86-64 GCC and Clang and on Arm64, so the pass changed no reference render. The audio review's fixes (pair loads through `memcpy`, Osc FM's ratio following a ramped or slotted modulator tuning, warped indices held to the table) keep 670 of 675 renders bit-identical to Main (the 5 are a slot case Main rendered with a stale ratio), and Kestrel's chorus now sweeps with its knobs still, an intended change ([engine performance](engine-performance.md#a8-kestrels-oscillator-reads-and-ramping-knobs-2026-11-27)).
- **Not kept:** the ladder in float lanes (worst null −113.4 dBFS, over the −120 dBFS rule). The class-C options (voice end at −96 dB, FM at 1x below a crossover, an inaudibility end) are measured there for the owner: −10 %, −30 % and −4 % of Medusa's Kestrel.

## Effects suite (2026-11-10)

`caw_bench SECONDS 300` times each built-in effect (#173, [engine](engine.md)) alone on a busy stereo signal that never falls silent (so nothing sleeps), in the engine's 64-frame chain blocks, timed against a reference workload since 2026-11-19 ([cost ceilings](#cost-ceilings-against-a-reference-2026-11-19); the table's numbers were best of 3 runs of wall time). Microseconds of CPU per second of stereo audio (10,000 = 1 % of one core); 3 s runs on a shared x86-64 server (Intel Xeon 2.3 GHz, GCC 13 `-O3`), so ±30 % noise between runs (the existing chorus read 489 and 735 in two runs). Four rows compare the merged Pitch/Shift device's two variants with the old effect ids (FX consolidation): within noise of each other ([engine](engine.md)). After the suite it times 1.1.0's new modes, each against a ceiling (its plan budget over 3, for a phone **[assumed]** 2–3× slower): one over fails the run with exit 1 ([engine, new modes](engine.md#new-modes-110)).
After them it times 1.1.0's tools (`bench/tools_cost.cpp`, alone as `caw_bench SECONDS 301`): each MIDI effect on a busy part and each tool on the busy signal (Meters with a page reading it), in µs per second of audio and bytes per instance, against a ceiling of 2000 µs/s (light) or 8000 (medium); one over its ceiling makes the run exit 1. Numbers in [engine](engine.md#tools-meters-lo-fi-phase-align-110).

| Effect | Cost |
| --- | --- |
| EQ, default (bands at 0 dB are skipped) | 166–167 (2026-11-19, [DSP pass](#dsp-pass-for-108-alpha2-2026-11-19); 552–556 before it) |
| EQ, 8 bands with gain, two 48 dB cuts | 4,641 (2026-11-19; 4,952–4,973 before) |
| Compressor, default (peak, linked) | 1,173–1,180 (2026-11-19; 2,088–2,101 before) |
| Compressor, RMS, unlinked, sidechain high-pass | 2,216–2,217 (2026-11-19; 3,639–3,670 before) |
| Limiter, true peak / sample peak | 2,800–3,000 / 1,600–2,300 |
| Reverb, default (modulated) / no modulation | 6,700–8,300 / 5,450–5,600 |
| Delay, default / ping-pong with ducking | 3,700–4,500 / 4,900–6,300 |
| Saturator, default (tape, 2×) / no oversampling | 6,100–8,600 / 2,200–3,700 |
| Gate | 1,800 |
| Transient shaper | 2,200–2,400 |
| Filter, 24 dB SVF / ladder with LFO and envelope | 1,200–2,300 / 1,900–3,100 |
| Phaser, 6 / 12 stages | 2,100–2,700 / 3,300–4,400 |
| Flanger | 1,400–2,100 |
| Utility (bass mono, DC block, width) | 870–1,400 |
| For scale: the chorus, the ping-pong delay | 490–735, 1,270–1,490 |

- So a full mastering chain (EQ, compressor, saturator, limiter) costs about 2 % of one server core; [Assumption] the phone scales like these numbers (not measured on a device).
- The EQ's display spectrum (one 2048-point FFT per publish, about 60 a second) runs only while a UI reads (`DisplayBuffer::watched`), so it costs nothing in an export or with the editor closed.
- Found while timing: the gate cost 18,000 because its dB envelope settled on a steady target through subnormal numbers; the followers now land on a steady target (1,800).

## Cost ceilings against a reference (2026-11-19)

The per-device ceilings (`caw_bench SECONDS 300`, alone as `301` tools, `302` dynamics split, `303` voice devices, `310` Preen and Hush; the last four are the Release ctests `caw_*_cost`) measured wall time, best of 3 runs, so on a busy machine they read high: unchanged cases read about 2,250 against a 2,000 ceiling, and CI could fail at random. Since 2026-11-19 every case is timed **against a reference workload in the same run** (`engine/bench/reference_cost.h`):

- **The reference:** 64-frame stereo blocks of noise through a biquad low-pass, a `tanh` and a 16,384-frame delay line (128 KB), not inlined, its state static (so the tools bench's byte counts never see it).
- **Interleaved:** in each run, every 32 device blocks (about 43 ms of audio) the reference plays as many blocks, timed apart, so both share the same moments of load. Times are the thread's CPU time (POSIX `CLOCK_THREAD_CPUTIME_ID`; the steady clock where there is none), so time given to other processes is not counted.
- **Timber's Simulated piano** (2026-11-20, `caw_bench SECONDS 321`): Normal 16 voices against 24,000 (Classic's design-point ceiling), with the pedal down too; Eco 16 voices 18,000; High 32 voices with the pedal down 64,000 (an export case).
- **Best of 9 runs:** each run's ratio is the device's total time over the reference's; the lowest is kept.
- **Units:** the ratio times 1,800, the reference's interleaved µs/s on this x86 box idle (a long run alone reads about 1,640: its chunks start with colder caches). So a ceiling now means "cost relative to the reference", in that box's µs per second of audio, and every ceiling keeps its number: idle readings after the change are within the runs' noise of the earlier ones (Glint Exciter 4,079 against 4,178, Denoise 9,467 against 9,400, Duck 1,767 against 1,753). The bench prints the reference's long-run µs/s first, so a reader can see how loaded the machine was.
- **Checked** (this box, 4 vCPUs, 2026-11-19): with two busy loops (the load of `stress --cpu 2`; `stress` is not installed) the four cost ctests passed 8 runs of 8 at `-j2` (the old wall-time timing read Mimic 2.6× and Duck's Carve 2.25× over their idle numbers under a parallel build, and failed); with a `-j2` build, 8 of 8; with a `-j4` build and the two loops together (about 10 runnable threads on 4 cores) 9 of 10, the miss Duck's 1.0.8 class (idle 88 % of its 2,000) at 2,460; the full `ctest -j4` passed 3 of 3. **[Assumption]** CI's runners load the machine less than that last case.
- **The 1.1.3 instruments (2026-11-24/25, `caw_bench SECONDS 321`, µs a second, local x86 against the ceiling, which sits about 1.4x over it since CI's runners read 10-20 % slower and vary):** Starling's piano 16 voices about 29,800 against 39,000 (pedal down 31,800 against 42,000), Eco 24,900 against 33,000 (2026-11-25: up from 24,100, 25,200 and 19,100 with the crossfade's per-key tone EQ, three peaking filters a voice; Arm64 CI read 37,100 and 28,600, over the old ceilings; [Proposal] run the EQ only while it differs from flat, or fold it into the model's partials); Nightingale 8 voices 8,400-8,700 against 12,500, the bass at High 10,500 against 15,000; Curlew 8 voices 5,500-7,600 against 12,500, the trombone 9,200 against 13,000; Bittern 10 keys 19,400 (principal chorus) and 32,900 (full organ) against 27,000 and 46,000 (the Tabernacle organ, 2026-11-25; Arm64 CI 19,400 and 41,600); Starling's guitar and harp 16 voices about 11,800-13,100 against 17,500-18,300; Woodpecker 16 voices: marimba about 9,400 against 13,500, vibraphone with motor and pedal 8,700 against 13,000, tubular bells at High 7,400-8,400 against 11,000, timpani 7,300 against 10,500 ([engine](engine.md)).
- **Timber 1.1.2 and the Rook kits (2026-11-24):** Timber's Simulated cases (`caw_bench SECONDS 321`) no longer need their own ceiling: with voices run four at a time their latency-bound chains overlap, and they read 6,000-8,300 against 9,600 ([engine](engine.md#timber-removed-in-113)). The Rook kits' ceilings (`323`) are about 1.2 times the highest of three runs at CI's length (2026-11-26: Eco's typical groove 1.4 times, 10,400: it read 6,500-7,500 here and 7,661 on CI's x64 runner against the old 7,500). Readings on this box still move 10-20 % between runs of the same build (best of 9 inside each), more for the drums' short CI runs, so a change is judged on several interleaved runs, and on callgrind's instruction counts where the time is too noisy.
- **Per CPU model on CI (2026-12-09, #362):** **[Fact]** the ratio to the reference differs between cores. GitHub's Linux Arm64 runner (Neoverse-V3, 4 CPUs) read its reference at 1,285 µs/s, and over four runs of PR #361 the same 16 rows read 2-24 % over the shared ceilings, each within 2 % run to run (the largest: Woodpecker's tubular bells 13,732 against 11,000, Duck's Carve 9,816 against 8,000), with no code change behind them. `engine.yml` exports lscpu's model name as `CAW_RUNNER_CPU`, and `bench/reference_cost.h`'s `kRunnerCeilings` gives that model its own ceiling for each row near or over the shared one: about 1.15 times the most it read, never below the shared ceiling. A local run, or a runner of another model, keeps the shared ceilings, so a model that reads within them passes as before and prints its tables. Neoverse-V3's readings, µs/s against its ceiling: Duck's Carve 9,816 (11,300); Mimic's saw drone and sidechain carrier 8,600 (9,900); the Sampler stretched to the tempo 90,979 (104,700), with Signalsmith 87,534 (100,700); Starling's piano Normal 41,738 (48,000), pedal down 44,352 (51,100), Eco 34,465 (39,700); Starling's guitar Normal 17,507 (20,200), High 19,134 (22,100); the harp Normal 17,662 (20,400), Eco 18,084 (20,800); Woodpecker's marimba 14,555 (16,800), vibraphone 14,328 (16,500), tubular bells 13,732 (15,800), timpani 11,960 (13,800); Flock +24 st 8,504 (9,800), at its grain cap 39,294 (45,200); the acoustic kit's groove 12,618 (14,600), ringing Normal 29,554 (34,000), Eco 18,150 (20,900), High 45,656 (52,600); Duck's and Talon's class rows 1,992 (2,300). **[Open]** whether other Arm64 runner models appear: a passing run before 2026-12-09 printed no tables or CPU, so the passing runs' model is unknown.

## One synth (2026-11-10)

The owner's measure after the evening round (#174): the basic project at 35–40 % CPU on the S22+. The bass, acid, morph and basic synths became Flagship presets ([engine](engine.md)); then two passes to make Flagship and the host cheaper, the second with the target of every preset at or below the synth it replaced and the whole First loop below the retired synths' 173 M, without an audible change. `caw_bench 1 100 K` under callgrind (`--toggle-collect='caw::Engine::process(float*, float*, int)'`: the audio path only, setup excluded), **millions of instructions per second of audio**, GCC 13 `-O3`, x86-64; columns: before the change (`a6e5374`, the retired synths), the presets before the passes, after the first pass (`426a0e5`) and after the second (`8c12953`, branch `flagship-perf`):

| | Retired synths | Presets, before | First pass | Second pass | Eco quality |
| --- | --- | --- | --- | --- | --- |
| First loop (6 tracks, all unmuted) | 173.0 | 381.7 | 276.4 | 172.3 | 164.4 |
| Kick | 27.9 | 28.1 | 27.6 | 27.6 | |
| Hats | 28.9 | 28.9 | 28.5 | 28.5 | |
| Bass (Mono bass) | 25.2 | 65.0 | 42.5 | 26.6 | |
| Lead (Morph pad ×3 + ping-pong) | 42.1 | 92.2 | 65.7 | 42.2 | 42.2 |
| Acid (Acid 303 + distortion) | 38.8 | 79.7 | 57.8 | 34.6 | |
| Pad (Morph pad ×7 + chorus) | 55.6 | 133.4 | 99.7 | 58.2 | 50.3 |
| An idle instrument track | 14.2 | 14.2 | 13.7 | 13.7 | |
| Busy Flagship default (×7, ladder, reverb) | 189.3 | 191.7 | 149.9 | 114.6 | |
| Busy Flagship ×1, no filter, no effects | 83.6 | 85.9 | 52.1 | 44.3 | |
| Busy Flagship ×16, no filter, no effects | 222.4 | 224.7 | 173.4 | 104.0 | |
| Busy Flagship 3 oscillators ×16, 2 filters, all effects | 771.3 | 774.5 | 648.9 | 374.5 | |

The instrument alone (callgrind's inclusive count of `processPorts`, so without the track, the mixer and the effects after it), retired synth → before the second pass → after: Bass 10.2 → 26.3 → 12.3, Lead 16.2 → 39.1 → 19.8, Acid 13.1 → 31.2 → 16.9, Pad 32.2 → 75.5 → 36.5. So the presets still cost 13–27 % more than the synths they replaced (Flagship's mod matrix, three oscillators and two filters, and a wavetable read where the Morph synth worked out its shapes in vectorized float); the tracks come out at or near the old ones because the second pass also made the distortion, chorus and ping-pong effects cheaper, which the retired synths' tracks would have gained too. Clang 18 (the Android NDK's compiler), the same counts on x86-64, retired → after the second pass: First loop 180.6 → 181.3, Bass 24.9 → 25.1, Lead 43.7 → 44.5, Acid 40.8 → 33.2, Pad 56.8 → 65.3 (Clang makes slower code of the oscillator than GCC; the table-read pass is written per compiler for this). `-O3` against `-O2`: Clang `-O2` costs about 3 % more, GCC `-O2` 36 % more; LTO gained nothing (the hot loops sit inside one file). [Assumption] the Android build's optimisation level is the NDK toolchain's default for the build type the Android Gradle plugin picks; not checked here.

**Flagship, 8 held notes** (`caw_bench 3 200`, µs of CPU per second of audio, shared server, noisy), before the passes → first → second: a voice 519 → 292 → 234; a unison copy 141 → 66 → 37; an SVF pair 523 → 197 → 46 (the held notes now share one filter); a ladder pair 951 → 909 → 879; a slot per voice 127 → 156 → 61; the default patch per voice 2,522 → 1,786 → 1,535. The effects (`caw_bench 3 300`) were not changed and measure as before.

- **What the one synth costs:** see the instrument-alone figures above. **[Assumption: the phone scales like these counts; not measured on a device]** on the owner's numbers the engine's audio work is a few % of the device's CPU: the callback's measured load is about 1.6 % of one server core for the whole First loop (`caw_bench 3 100 0`), so the 35–40 % the owner sees is mostly not the audio engine (the app's UI, meters and redraws are the next thing to measure on the phone).
- **The first pass** (all bit-identical but the oscillator phase): a component chain keeps last block's parameter values while nothing changed (First loop −18 %); the unwarped oscillator reads its table with a 32-bit fixed-point phase; a control works out again only the voice sections a knob or a slot moved; an SVF pair shares one tan; a centred voice (every copy in the middle) filters one side for both; the dry output in one vectorizable loop.
- **The second pass** (each measured alone and kept only if it won; bit-identical unless marked):
  - Off costs nothing: a Play no longer clears the 4 s delay line and the reverb (1.5 MB) of an instrument that never used them, nor rewrites all 64 voices (8 KB each; `VoicePool::clear` clears only the voices started since the last clear).
  - An unchanged block's knobs are not read again (a memcmp against the last block's), and the mod matrix, the free LFOs' rates and the effects' settings are worked out only when a knob, the tempo or the quality moved.
  - A voice section is worked out again only when a value a slot moves actually changed (a timbre slot at rest no longer re-runs the filter); a filter follows the pitch only through its key tracking; a frame sweep only re-points the frames; a glide only retunes the copies. A voice advances only the LFOs that are its own.
  - The unwarped copy in three passes: indices and fractions (vectorized), the table reads as 8-byte pairs (a gather: scalar), the interpolation, morph and mix (vectorized; NEON `ld2` on Arm64): 36 → 21 instructions per copy and sample.
  - An SVF pair as one two-wide double vector (GCC and Clang vector extensions, SSE2 or NEON; MSVC scalar), and the drive saturator two samples at a time the same way (`Saturator::process2`, used by Flagship's distortion and the distortion effect). A side identical to the other (a centred instrument) is driven once; silence passes the distortion without a tanh; the distortion alone runs in place before the vectorized dry loops; the output peak is an integer max of the bits (a float max does not vectorize without fast-math).
  - **Changed bits, perceptually the same:** poly voices whose filter 1 is set alike (a linear SVF without drive, no slot moving it for that voice, no key tracking, filter 2 off) share one filter with their level before it, as the Morph synth did; a voice whose filter is moved apart keeps its own to the note's end, which by linearity sums to the same signal (a test checks it doesn't click). The oscillator phases move on in 32-bit fixed point (the step rounded to 2^-32 of a cycle: under 0.001 cent). Measured on the perceptual references: levels within 0.001 dB, every band within 0.01 dB, bands 60 dB down within 0.3 dB; goldens re-recorded for flagship, bass, acid, morph and the Basic preset; `the_presets_sound_like_the_synths_they_replace` passes unchanged.
  - The chorus and ping-pong effects read their knobs once per block while none ramps; the distortion effect's Drive too.
  - Tried and dropped (no gain or a loss): an envelope filled per block while held at sustain, a fully unrolled 16-frame oscillator (GCC unrolls it before vectorizing), the gather unrolled by two, `-O2`, LTO.
- **SIMD:** the per-sample loops are written for the compiler to vectorize (fixed or small trip counts, no calls, selects): the oscillator's index and interpolation passes, the dry output, the voice sums, the mixer and meters; explicit two-wide double vectors for the SVF pair and the saturator. Checked for Arm64 with Clang 18 (`--target=aarch64`, `-Rpass=loop-vectorize`: the oscillator's first and third passes vectorize four wide) and by building the engine with GCC 13 for aarch64 and running `caw_tests` under qemu-user: every DSP and golden test passes there with the same hashes (the native-component loading test needs CTest's environment and was not run). The table reads stay scalar (NEON has no gather). No SIMD library was added.
- **Multi-core: not built.** The First loop's audio work is about 280 M instructions a second, about 375,000 per 64-frame chunk (the engine's step), split over six tracks of 30,000–130,000. Handing tracks to worker threads needs a wake-up and a barrier per chunk, 750 a second per worker; on Android a futex wake and the barrier's return take [Assumption, typical figures, not measured here] 5–20 µs, about what a whole track's chunk costs, and spinning instead keeps big cores awake, which costs battery. It would cut the callback's time on heavy projects (16+ busy tracks), not the CPU used; so it waits for a phone measurement showing the callback near its budget, and would be gated on the chunk's measured cost (more than about 200 µs) and on there being at least four heavy tracks.
- **The phone's hardware:** the device is opened with miniaudio's low-latency profile, which asks AAudio for its low-latency (MMAP) path ([engine](engine.md), the device buffer); the new buffer setting's Auto mode opens a 1024-frame buffer while not recording (about 47 callbacks a second instead of 250–500), and Battery also leaves the fast path. Flush-to-zero is on for every `Engine::process` call since speed phase 2 (2026-11-12, [engine](engine.md), "Determinism"); the kernels keep their own denormal guards.
- **Quality:** Eco caps unison at 4 copies, turns the saturator's oversampling off and thins the reverbs: the Pad −14 %, the First loop −5 % (the Lead has 3 copies, below the cap).

## Startup screen (2026-11-18, #241)

The startup screen ([App](app.md), "Startup screen") adds no wait, and launch keeps the UI isolate free for the reveal's frames. What's new adds none either: launch only compares the settings' `last_seen_version` string, and the bundled changelog (about 4 KB) is read and parsed only when its sheet or page opens.

- **What blocked the reveal (code reading and `flutter test`, 2026-11-18):** the whole shell was built under the screen from its first frame and rebuilt on every launch notification, its glass and backdrop composited under the screen each frame; `Engine.create` (loading the library and `caw_engine_create`) and `startAudio` (opening the device) ran on the UI isolate; the frame rate was asked for after the first frame; the painter built a new outline path from path metrics each frame, with new paints and gradients.
- **[Fact]** `perf_startup_bench_test` (Linux x64 container, JIT, warmed, 2026-11-18): making the engine stalls the UI isolate 15.4–23.7 ms on it and 1.5–2.0 ms off it; opening the device off it 1.3–4.5 ms; `openStorage` with 12 saved projects of about 0.3 MB stalls it at most 3.3–4.7 ms in one chunk (the bench keeps the quietest of three warmed rounds, as one round on a loaded CI runner reached 21 ms while a step done in one go stalls every round), and with the engine opening a 0.3 MB project at most 6.0 ms. `startup_reveal_test`: a reveal frame records in about 30 µs (longest about 130 µs) and makes no path.
- **[Assumption]** Rasterising (the raster thread) and the phone's own launch time are not measured here; check on the S22+ in the APK. The largest remaining chunk is one JSON encode of the opening project (history, save, the engine's copy), so a very large project can still take a frame on a phone.

## App performance pass (2026-11-10)

The owner's evening round (#174): "optimize everything". Each hot path has a benchmark test that counts work (`app/test/perf_*_test.dart`, run with `flutter test`; the live-drag one needs `CAW_LIB`); they print `BENCH` lines, and the device editors' frame counts are asserted so they can't grow back. The project is the First loop grown to 16 tracks with 8 clips each, 64-note patterns, an effect and a volume lane per track (`test/perf_fixture.dart`). Numbers are from the Flutter test VM (JIT, debug asserts) on the cloud server, so compare before and after; [Assumption] release AOT on the S22+ is faster in absolute terms and keeps the ratios. Frame and meter work is in [app](app.md) (Frame performance, `test/frame_bench_test.dart`).

| Hot path | Before | After |
| --- | --- | --- |
| Piano-roll drag heard live, UI isolate per 30 Hz step (`perf_model_bench_test`) | 458 µs (the whole project JSON rebuilt) | 12–17 µs (spliced into a cached JSON) |
| The same step's round trip through the engine (`perf_live_bench_test`) | 3.0 ms | 1.8–2.2 ms |
| Project encodes per burst of edits (autosave + undo snapshot) | 825 µs indented + 564 µs compact | 564 µs, once |
| Device editor open, stopped, with full motion (ping-pong delay, frames asked for in one second at 120 Hz, `perf_device_bench_test`) | 119 | 30 |
| The same, playing (display data at 30 Hz) | 120 | 60 |
| Arranger sideways scroll, render objects painted in 30 frames (`perf_arrange_bench_test`) | 5,280 | 750 |
| Arranger vertical scroll, the same | 48,240 | 0 (the layers move) |
| Arranger pinch zoom, widgets rebuilt in 30 frames | 126,690 | 76,620 (the headers kept) |
| Startup project list, 20 saved projects of about 0.4 MB (`perf_startup_bench_test`) | 110 ms, UI isolate blocked 73.5 ms, longest stall 10.6 ms | 77 ms, blocked 11.6 ms, longest 4.4 ms |
| C++ completion per keystroke, 5,000-line file (`perf_cpp_bench_test`) | 5.5 ms | 2.2 ms |

- **What changed:**
  - `AppState.liveEngineJson` builds the engine JSON once around a marker and splices each step's text in; any save, sync, settings change or value tick (a knob moved live) drops the cache, and a test checks it against a full build after live knob and volume moves.
  - Autosave writes compact JSON and the undo step settled 100 ms later reuses that text; opening a project, a restore point and the project list decode in `Isolate.run` (the decoded map comes back without a copy).
  - `MotionClock` (device motion) asked for one frame per 33 ms step (superseded 2026-11-12: it runs on every frame while shown, in a layer of its own, [below](#frames-at-240-hz-2026-11-12)); it stops in the background and in sleeping sections (`TickerMode`). Device display polls skip their FFI read in the background.
  - Repaint boundaries in the arranger (tracks, timeline viewport, lanes, grid, ruler); a zoom rebuilds the lanes and keeps the headers (`_headersRev`).
  - `FileWords` (C++ completion) counts the file's words once and re-reads only an edit's span, widened to whole words; a randomized test checks it against a full scan. List ties sort by name.
  - Memory: undo history holds at most 48 M characters of snapshots (a project with large component states held up to a hundred copies of them).
- **Measured and left as they are:**
  - A knob step, the pinch zoom and device motion were taken on in [Frames at 240 Hz](#frames-at-240-hz-2026-11-12).
  - Each native job's wait spawns an `Isolate.run` (about 0.3 ms in the test VM); a project sync or live step pays it once.

### Release build

- **[Fact]** R8 is on for release: Flutter's Gradle plugin sets `isMinifyEnabled` and `isShrinkResources` on the release build type with its ProGuard rules (FlutterPlugin.kt in the Flutter SDK's Gradle plugin, Flutter 3.47.7, checked 2026-11-10); the APK's `classes.dex` is 0.59 MB.
- **[Fact]** Impeller is the Android renderer: "available and enabled by default on Android API 29+", with a fallback to OpenGL on older or non-Vulkan devices (docs.flutter.dev/perf/impeller, read 2026-11-10); the engine at Flutter 3.47.7 defaults `enable_impeller = true` on Android (common/settings.h in the Flutter SDK's engine sources), and the manifest has no `EnableImpeller` opt-out. **[Assumption]** The S22+ (Android 12 or later, a Vulkan GPU) runs Impeller on Vulkan.
- **`--split-debug-info`** (CI's `flutter build apk`): `libapp.so` for arm64, AOT-compiled from this branch with Flutter 3.47.7's `gen_snapshot` and stripped as AGP strips it: 10.22 MB → 8.85 MB (gzip 4.17 → 3.44 MB, so the APK is about 0.73 MB smaller: the last CI APK was 55.5 MB, of which `libapp.so` 3.97 MB compressed). It is safe with FFI (native symbols are looked up by name strings; only Dart stack-trace tables move out). Release stack traces become addresses: CI keeps `caw-android-symbols`, and the problem log keeps the trace's header that `flutter symbolize` needs.
- **No `--obfuscate`:** 0.13 MB more, and type names in the app's own error texts (shown to the user and in problem reports) would be garbled.
- Signing is unchanged. The APK's size after these changes is measured when CI builds this branch.

## Frames at 240 Hz (2026-11-12)

Beta readiness plan B3–B5 (owner, 2026-11-12, [beta readiness plan](beta-readiness-plan.md)): everything that moves at the screen's rate, up to 240 Hz, where a frame is 4.2 ms. The benches (`app/test/perf_arrange_bench_test.dart`, `perf_device_bench_test.dart`, helpers in `perf_util.dart`) count frames, widgets rebuilt and render objects painted, and time each pumped frame's build, layout, paint and compositing (the UI thread's share) and the screen's raster from its layer tree (`OffsetLayer.toImage`, from scratch with no raster cache, the test's software renderer: the GPU thread's share at most). Each asserts ceilings about 10 % over the numbers below, so they can't grow back; the counts are exact in the test VM, the times are noisy on the shared cloud server (runs varied 2× with other jobs) and get wide ceilings. The arranger project is the 16-track one plus an audio track of four 16 s clips; one second at 120 Hz while playing, 30 frames of each gesture. Before is `e5bb3aa`, after is branch `ui-frames`; the before rows ran the same benches on the old code.

| Bench (count over the run; ms is the mean UI-thread time a frame) | Before | After |
| --- | --- | --- |
| Arranger playing, 120 frames | 117 frames, 236 builds, 642 painted; raster 4.0–4.6 ms | the same (the playhead's live island); raster 4.5 ms |
| Arranger sideways scroll, 30 frames | 840 painted | 390 painted (waveforms in their own layers) |
| Arranger pinch zoom, 30 frames | 87,390 builds, 90,150 painted, 125–298 ms a frame | 5,856 builds, 7,259 painted (two rebases), 35–52 ms a frame; the release lays out once: 2,914 builds |
| Ping-pong delay editor stopped, one second | 30 frames, 990 painted (33 a motion frame) | 0 frames once idle (the battery rule); with a finger held on it 119 frames, 238 painted (2 a frame: motion on every frame in its own layer) |
| Phaser editor stopped | 30 frames, 990 painted | 0 frames once idle; a finger held: 119 frames, 238 painted |
| Flagship editor stopped | 30 frames, 8,040 painted (268 a frame: a modulated knob's ring laid out its whole card) | 0 frames once idle; a finger held: 119 frames, 238 painted |
| Ping-pong / phaser / Flagship editor playing | 30 frames | 120 / 120 / 119 frames, 1,410 / 1,380 / 238 painted |
| EQ / compressor editor stopped | 0 frames | 0 frames, a finger held too (no motion) |
| EQ / compressor editor playing | 30 frames, 750 / 450 painted | the same |
| Flagship, 20 steps of its first parameter | 30,028 builds, 16,509 painted | 14,627 builds, 11,694 painted (its cards rebuild on their own values) |
| EQ, 20 steps of its first parameter (`b1_on`: the page shows it) | 10,490 builds | 11,290 builds |
| Ping-pong `sync`, phaser `stages`, compressor `threshold`, 20 steps (first parameter) | 6,560; 8,460; 7,140 builds | 7,208 (the page picks its knobs by it); 1,860; 1,080 builds |
| First knob, 20 steps: EQ `b1_freq`, compressor `threshold`, ping-pong `feedback`, phaser `rate`, Flagship `osc1_frame` | 10,260; 7,140; 6,560; 8,460; 30,020 builds | 3,400; 1,080; 1,560; 1,100; 1,120 builds (the knob and the hero; at `bde0faa`, with only the controls watched: 10,420; 7,400; 6,720; 8,760; 31,180) |
| A knob step, every built-in (`perf_knobs_bench_test.dart`: widgets rebuilt per live step of each of its first six knobs, motion off, the most of any knob) | at `bde0faa`: 211–654 for effects (median 364 a step over all), drums 1,147, Flagship 1,570, racks 577–981 | 45–74 for most, bitcrush 100, ducker 114 (its curve's handles), EQ 173 (the curve, band strip, readout and band controls; Linear 144), Bitwise 217 (its 16 bit lanes redraw with the bits and masks; 2026-11-19), drums 68, Flagship 56 (median 52); racks 603–1,013 (a rack's parameters choose its children, so its page rebuilds) |
| Device editors' raster, playing | 9.4–15 ms | 10–13 ms (the same picture) |

- **What changed** (details in [app](app.md), Frame rate):
  - The device shell (2026-11-18) adds its header and footer to every editor: a Mix or Output step now also rebuilds the footer's knob of the same value (knob-step ceiling 90, was 80), a step that rebuilds the page (EQ `b1_on`, ping-pong `mode`) rebuilds the header and footer too (about 140 widgets more a step; EQ 15,290 and ping-pong 11,208 builds for 20), and the racks' page rebuilds take about 100 more. The preset bar's arrows and star rebuild only when a preset loads, not on a knob step. Each family's page dropping its own Mix (a later round) takes the doubled knob away.
  - Device motion is a Ticker (`MotionClock`) inside its own repaint boundary and build scope (`DevicePhase`, the knob's face as a `LiveIsland`): a motion frame repaints 2 render objects instead of the card or page around it. It asks for frames (at most 60 a second since 1.1.1, `MotionClock.maxHz`, [below](#playback-spikes-and-ui-load-111-2026-11-20); every frame the screen drew before, 120 at 120 Hz) only while something moves: the engine sounds (`AppState.sounding`) or a finger is down on the editor (`MotionTouch`); stopped, silent and untouched the engine runs no modulator (`Engine::process`), so the clock holds its time and asks for none, and Auto's idle drop comes (the battery rule, 2026-11-12). Reduced or no motion, Minimal, the background and covered routes stop it.
  - Device display reads ride the shared meter tick instead of their own 33 ms timers, so they stop when the poller does.
  - Waveforms: cached 512 px tiles of one `drawRawPoints` batch each per clip, zoom and size (was a `drawLine` per pixel across the whole clip on every repaint), repainted only for their own file's peaks; track cards' playhead is a live island over its own layer.
  - `AppState._syncNow` notifies only on a real change; scopes read and redraw only on a new tick, as live islands; automation curves are cached in their own layer under a small live painter.
  - Device painters compare their inputs; controls, the preset chip, Flagship's cards and every editor's hero rebuild on their own values (`ParamWatch`): `HeroCanvas` watches its visual and its readout, a watch also counts what its subtree reads in layout and paint (a `LayoutBuilder`, a painter) and what a widget rebuilt on its own reads (found by its `DeviceScope` lookup), and editors read the values their hero draws inside it, not in the page. A knob step rebuilds the knob and the hero.
  - The meter poll reads all tracks in one C API call (API 25) into a kept native buffer.
  - The pinch lays the lanes out at its zoom on every move (2026-11-18, replacing a sideways transform laid out again at the pinch's end or past 0.6×/1.6×, which stretched text and then jumped): the step width is a listenable that only the zoom's parts listen to, clips keep their widgets and lay out at the new width, and note previews are cached per zoom level. On the bench's 30 pinch frames: 8,220 builds (274 a frame; a plain layout per move built 33,630, 1,121 a frame), 31,560 painted (each clip repaints at its new width, which the transform skipped), 39–61 ms a frame in the debug test VM, by machine load (a layout per move: 72 ms; the transform: 12 ms between its jumps), the release 0 builds. The bench's zoom ceilings moved to match (`perf_arrange_bench_test.dart`); release-build frame times on the S22+ are still to be measured.
- **Not measured here:** frame times on the S22+ and Windows in a release build (the plan's B5 asks the owner to check them and record them here).

## Frames at 120 Hz while playing and editing (2026-11-18, #235)

The owner's telemetry (S22+, 1.0.4-alpha.1, [#235](https://github.com/Kmandevr/C.A.W/issues/235)) counted 42–60% of frames at 120 Hz as slow, most of them in Arrange while playing. Profiled in the widget tests (debug VM, the test's software rasterizer; counts are exact, times only compare): the shell with Arrange in front and the demo project playing at a 120 Hz pump (`frame_bench_test.dart`, with `CAW_LIB`), Arrange on the 16-track bench project (`perf_arrange_bench_test.dart`, `arrange_scroll_test.dart`), and the piano roll's curve drag (`roll_curve_bench_test.dart`).

| Measured | Before | After |
| --- | --- | --- |
| Shell playing, 120 frames (phone) | 279 builds, 582 painted, 2.0 ms p50 a frame; 0 backdrop blurs, 61 opacity layers all at full opacity (no offscreen layer) | unchanged: playing was already cheap on the UI thread |
| Shell, 20 track selections (`selectLayer`), phone / landscape | 31,740 / 31,700 builds, 21,084 / 21,040 painted | 18,453 / 18,413 builds, 12,255 / 12,211 painted |
| Arrange (16 tracks), one clip selection | 3,759 builds, 363–388 ms; every track header (about 125 widgets each) and every clip built again | 1,619 builds, about 208 ms; two headers and two clips (`arrange_scroll_test.dart` pins it) |
| Arrange pinch zoom, 30 frames | 33,630 builds for a layout per move (the transform before: 2,389 between jumps) | 8,220 builds ([smooth zoom](#frames-at-240-hz-2026-11-12)) |
| Piano roll curve drag, 60 events | 3 editor builds, 1,298 element rebuilds, 3 roll paints, 60 live paints | unchanged |

- **What changed:** a track header builds again only when what it shows can have changed: the project (`AppState.docGen`, bumped by every edit, value move and engine sync), the settings, its selection or focus, its place and size, or a recording starting or stopping (a `Selected` per header in `_timeline`). A lane keeps each clip's widget while the project, settings, its selection, colour, height and pattern source stay the same, and its slot while its place does too; before, any rebuild of the arranger (every app-state change) built every header and clip anew.
- **[Finding, open question for the owner]** Telemetry's "slow" compares `FrameTiming.totalSpan` (from vsync to the end of raster, `app/lib/model/telemetry/app_telemetry.dart`) with the frame budget. With the UI and raster threads pipelined, a frame can span more than one 8.3 ms period without a dropped frame, so this measure likely counts frames as slow that weren't; build and raster time each against the budget (Flutter's own jank rule in DevTools) would tell them apart. The definition is part of the telemetry contract (C.A.W-Telemetry's PLAN.md), so it is not changed here.
- **Not measured here:** raster time on the GPU (the test rasterizer is software) and release-build frame times on the S22+; the default theme draws no backdrop blur in Arrange.

## Music video render (2026-11-12)

The owner (2026-11-12): "really slow to build the video". Profiled first: every render now keeps a profile (`VideoRenderProfile` in `video_render.dart`: the audio render, the meters, and per frame the picture's recording, the raster thread's `toImage`, the read-back `toByteData` and the encoder's `addFrame`), shown when it ends and logged. `app/test/music_video_profile_test.dart` (opt-in: `CAW_VIDEO_PROFILE=1`, with `CAW_LIB` for the engine's real audio) renders two bars (4 s, 120 frames) of the test song at 1080 × 1920 and 30 fps, edited with three shots, a split layout and a beat glow, twice: **before** draws, rasterises and sends each frame one at a time with the StandardMessageCodec copy the method channel made (as the render did until now), **after** is this branch (three frames rasterising ahead, frames sent as raw bytes). Three runs on the 4-core Linux x86-64 cloud container, `flutter_tester` (Skia on the CPU, so rasterising is far slower than a phone's GPU); medians, other jobs share the machine:

| | Before | After |
| --- | --- | --- |
| **Seconds per second of video** | **2.84** (2.54–2.86) | **1.86** (1.50–2.13), −35 % |
| Wall time for 4 s | 11.3 s | 7.4 s |
| Audio render (engine worker pool) + meters | 0.2–0.5 s + 0.06 s | the same |
| A frame: recording (UI isolate) | 4.1 ms | 1.8 ms (laid-out text kept) |
| A frame: rasterising / reading back | 51 ms / 12 ms | overlapped (each stage's time includes waiting its turn: 51 / 125 ms) |
| A frame: the codec's copy of 8.3 MB | 10–20 ms | none (a binary message) |

- **What the profile shows:** rasterising on the single raster thread is the biggest share here; recording the picture is small; the method channel's codec copy was 10–20 ms a frame on the Dart side alone. The audio render is a fraction of a second for 4 s.
- **Android's encoder (not measured on a device; Kotlin isn't built here):** reading `VideoEncoder.kt`, every frame (1) arrived as a new 8.3 MB `ByteArray` from the codec, (2) was converted to YUV on the CPU a pixel at a time with an indexed `ByteBuffer.put` for every byte, and (3) waited up to 10 ms in `dequeueOutputBuffer` mid-stream (the H.264 output usually lags a frame or two, so it waited most frames: about 0.3 s of every second of 30 fps video). The same conversion loops on the JVM (HotSpot, this container; ART will differ) take 25 ms a frame with packed chroma and 32 ms with interleaved chroma, plus 4–23 ms for the new array; the row-at-a-time fallback 23–26 ms, so the fallback alone gains little. **Fixed:** frames go through the codec's input Surface (the GPU converts RGBA to YUV: one texture upload and draw through EGL, each frame stamped at its exact time with `eglPresentationTimeANDROID`; the first version drew a Bitmap on the hardware canvas, whose frame times came from when frames were posted), arrive on the `caw/video_frame` binary channel into two reused buffers (no codec copy, no 8.3 MB allocation a frame), and the encoder no longer waits mid-stream. [Assumption] On the S22+ this removes roughly 35–65 ms of CPU a frame at 1080p; the seconds per second there are for the owner's first render to record here.
- **Also done:** a draft (360 on the short side, 15 fps: about a fifteenth of the pixels of a 1080p 30 fps render) and the render in the background while the user works.
- **Not done:** more than one raster thread (Flutter rasterises on one, so rendering frames in parallel is bounded by it; the pipeline keeps it busy instead) and caching each shot's still layers as pictures (the views move every frame; recording is 2 ms of a frame).
- **To record on the phone:** the done notice and the log line (`Music video render: … s per second of video …`) give the device's own numbers; a 1080p 30 fps render of the starter song before and after this branch.

## Live callback clock and the Benchmark

The owner's S22+ (SM-S906U, Snapdragon 8 Gen 1) Benchmarks of 2026-11-17 and 2026-11-19, read side by side:

- **[Fact]** The timed (DSP) rows hold once the clock is allowed for: the cores ran at 2.28 GHz on the 19th against up to 3.0 GHz on the 17th, and song8 read 16.1 % against 13.5 %, song16 29.6 % against 27.1 %. The heaviest rows ran last and hottest (worst_all at 1.65 GHz).
- **[Fact]** Live is where it fails: the callback's big core at 633.6 MHz of 2,496 MHz (`clock_khz`), `hint_state` `unsupported`, `callback_policy` 0 and nice −16 (a time-sharing thread, not AAudio's real-time one); song8 live p99 79–125 %, worst 123–232 %, 61 callbacks over their length at Low latency; song16 at Low latency 57 over and an xrun. A live song8 callback averaged 6.3 ms of 1024 frames where the same song costs 0.86 ms per 256 frames at 2.28 GHz in DSP: about 3.4 ms at that clock, 12 ms at 634 MHz, so the clock alone explains it. The first callback after Play costs about 13 ms live and nothing extra in DSP (645 µs, under the mean), so it is the same low clock, not cold code (below).

### The load stabilizer

- **Why the clock stays low** **[Inference from docs.kernel.org/scheduler/schedutil.html, read 2026-11-19]**: schedutil asks for `f = 1.25 u f_max`, with `u` frequency-invariant ("consuming the CPU for 50% at 1GHz is not the same as consuming the CPU for 50% at 2GHz"), so a core busy a share `b` of the time at clock `f` is asked for `1.25 b f`: below 80 % busy the clock falls, at 80 % it holds. A callback that does 30 % of its period's work and then waits is asked down to the floor and stays there; bursts of real work then overrun. **[Assumption]** the S22+'s vendor governor (Qualcomm's WALT on its kernel) behaves alike; its numbers are what the phone showed.
- **Established techniques, checked:** **[Fact, google/oboe main `src/common/StabilizedCallback.cpp`, Apache-2.0, read 2026-11-19]** Oboe's `StabilizedCallback` runs the app's callback, then spins (a `yield`/`pause` loop) until 0.8 of the callback period from the ideal start (`kPercentageOfCallbackToUse = 0.8`), less however late the callback started, an early callback starting a new epoch; JUCE offers it behind an off-by-default flag (`JUCE_USE_ANDROID_OBOE_STABILIZED_CALLBACK`), and forum reports on it are mixed (it helped, sporadic drops remained). **AAudio's low-latency mode and exclusive sharing** are asked for already (`cfg.performanceProfile`, `shareMode` from the Exclusive setting; [engine](engine.md)); the phone's callback policy 0 shows the stream did not get the real-time fast path. **Pinning:** the workers are kept to the big cores; the callback already ran on big cores 4–7 in every live row, so pinning it would not raise its clock. **Workers spin** 50 µs after a callback (`MixPool::kGraceMicros`) and through its levels.
- **Retired in 1.1.2** (`engine/src/load_stabilizer.h`, `stabilize` in `engine/platform/audio_miniaudio.cpp`; [decisions](decisions.md)): off unless `CAW_LOAD_STABILIZER=1` is in the environment when the device opens, a hidden switch for comparison runs. When on, it works as built in 1.0.9: the device callback, after its work and its timing (the CPU meter, the Benchmark and a hint see only real work), spins until 0.8 of its period from its ideal start, Oboe's arithmetic reimplemented (late callbacks spin less, one already past its share not at all; an epoch restarts on an early callback, one more than a period late, or after 8 in a row that spun nothing, and follows the earliest callback of each 64 for drift); it spins only while the callback's own work, smoothed over 0.5 s, is over 0.16 of the period (off below 0.04, each turn-on held 2 s), on Android with the low-latency profile, no hint session, something sounding and the app in front. `caw_audio_threads` reports `stabilizer` (`off`, `idle`, `on`), `stabilizer_share` and `stabilizer_work`. Unit tests: `load_stabilizer_*`.
- **Cost:** **[Assumption]** while playing, one big core up to 80 % busy at whatever clock the music needed, instead of mostly idle at the floor: more battery and heat during playback, none while stopped or behind the app. Why 0.8 at most: by the formula above a lower share lets the clock fall, which is what 1.1.1 uses on purpose.
- **The full share whatever the heat, then retired (1.1.2):** 1.1.1 spun proportionally less while the recent peak work was under a target of the period (0.5; 0.6 warm, 0.7 hot; none at critical), so the clock settled where the slowest callbacks took that target and a burst over its headroom dropped out. The governor model in `load_stabilizer_test.cpp` (schedutil's rule, the S22+'s 634 MHz-2.5 GHz range, a song8-like load starting at the floor clock: 0.30 of the period there) measured, for a minute with a 3.5x burst every 8 s: 1.1.1 7 dropouts at any heat, the full share 1; with the burst every second, warm: 1.1.1 20, the full share 1, no stabilizer 59 (the clock never leaves the floor). **[Fact, the owner's S22+ Benchmark, 2026-11-24]** with the 1.1.1 stabilizer on, the live callback's core ran at 0.5-0.6 of its top clock (`clock_share`; song8 live mean 23-27 %, p99 60-68 %, the same work 14 % at the top clock): the phone's governor does not follow the model, the spin did not hold the clock, and Google advises against it, so it is off ([below](#playback-on-the-phone-112-2026-11-24)).

### The cold first callback and the one-off spikes

- **Checked on the server (Linux x64 Release, 2026-11-19), every Benchmark scenario but the Extreme ones:** from the first stopped callback through the first second after Play, no allocation and no lazy initialisation on the audio thread (`first_callbacks_after_play_allocate_nothing_and_initialise_nothing_lazily` in caw_rt_tests: the test binary counts the C++ runtime's `__cxa_guard_acquire`, the first run of a function-local static's initialiser, on Linux, and its own test proves the counter sees one); no page faults in those callbacks (`getrusage` minor and major faults per callback, a probe not kept: 2 in the very first callback of the process, none after); denormals are already flushed on the callback and every worker (`ScopedFlushDenormals`), and each worker touches its stack at start (`touchStack`). The first callback after Play cost 0.9–1.6 times the median in the songs and heavy scenarios (voices starting; up to 4 times in the lightest ones, under 75 µs), no cold-start multiple. So the live first callback's 13 ms is the clock.
- **The spikes** (single_sampler worst 9.2 % against p99 1.4 %, metering_heavy 26.8 against 6.0): on the server the callbacks over twice the p99 fell at different callbacks in each of three runs of the same scenario, with no faults, allocation or lazy initialisation: **[Assumption]** preemption or interrupts (a DSP row runs on an ordinary worker thread), not work in the code. They are now counted rather than hidden in the worst: `spikes` (callbacks over twice the p99) in each row.

### A fairer, more readable Benchmark

- **Order** (`stressPlan`, `app/lib/model/stress_runner.dart`): the warm-up, then the light, idle and heavy scenarios, then the live checks, then the Extreme scenarios and the ramps, then the profiles and the heat test. The live rows, the numbers the app plays with, run before the hottest steps. **Real-world numbers (owner, 2026-11-20):** no pauses to cool (1.1.0 paused 3 s after each Extreme step and ramp); heat that builds shows in the rows after it, as in a session.
- **Per row** (local JSON only; H2 unchanged): `thermal_start` and `thermal_end` (`PowerManager` thermal status, Android 10+, and headroom, Android 11+, read around every step, as the heat test did), `started_at_s` (from the run's start), `spikes`, and where the core's clock was read `clock_share` (the mean of the start and end clocks over that core's top) with `mean_pct_at_top_clock` and `p99_pct_at_top_clock` beside the raw `mean_pct` and `p99_pct`. **[Assumption]** time scales with the clock (memory stalls don't), so the scaled numbers are a lower bound, for comparing runs at different clocks, and they stay in the JSON only (owner, 2026-11-20: the measured numbers are the headline everywhere); a row's expanded numbers give the core's clock and the thermal status as context ("Measured as the device ran: …") and the spikes in words, and the shared text says the thermal status the run saw. The JSON stays `format` 1: fields were only added.
- **Warm-up:** unchanged (an untimed second of song8 first, and each run's untimed warm-up after Play).

## Playback on the phone (1.1.2, 2026-11-24)

The owner's report on 1.1.1 (S22+): dropouts at a 20-30 % meter, playback that stops or stalls once the phone warms or takes load, and large spikes; one track swinging between 9 and 35 %. What changed and why is in [decisions](decisions.md); the mechanisms, as built:

- **The clock is the platform's.** No busy-spin by default ([above](#the-load-stabilizer)), no heat action (`caw_audio_set_thermal` acts on nothing; the offline worker plan no longer shrinks when warm), workers not pinned to cores on Android, Sustained Performance Mode asked for while playing where the phone has it. **[Inference]** the meter's 9-35 % swing on the owner's track was the core's clock moving (the same work at 0.25-1 times the clock), which 1.1.1's proportional spin fed.
- **The buffer is the headroom:** the buffer tuner (`engine/src/buffer_tuner.h`, `caw_audio_tune_buffer`) is on by default, once a second while playing: an output with no size of its own from two bursts, a fixed size (Auto's 1024 frames) growing a burst at each AAudio underrun (`AAudioStream_getXRunCount`), never below what it opened with. **[Fact, the owner's idle S22+ status, 2026-11-24]** 45 s of 256-frame callbacks, 0 late, 1 underrun: an underrun with no late callback of ours is the buffer, which only the tuner can answer.
- **The path the stream got:** `caw_audio_status` shows `path` (`mmap`, `fast`: AudioFlinger's fast mixer, `normal`: its normal mixer, no real-time callback), `mmap`, `buffer_frames`, `burst_frames`, `capacity_frames` and `fast_path_retry`; the Benchmark's live rows carry them with the granted rate and modes (`stream`), and `audio_threads.hint_diag` the API level and the hint's raw answers. A Low-latency open on the normal mixer is opened once more. **[Fact, the owner's Benchmark, 2026-11-24]** Auto's 1024 frames ran at SCHED_FIFO (`callback_policy` 1); Low latency (no size) came up at 960-frame bursts and policy 0, so Auto keeps its size. The callback's scheduling is read again every 256 callbacks (`mix_pool_reads_the_callbacks_scheduling_again_when_it_changes`).
- **What stopped playback, and what does now:** nothing in the app stopped the transport for load or heat (checked: Lightweight on overload, removed 2026-12-01, the freeze hint, the heat warning, `caw_audio_set_background`, the buffer tuner). Two things sounded like a stop (the app no longer sheds since 2026-12-01, C API 51): overload shedding could mute every layer (a song "shed to silence" came back only on trial), and a device miniaudio stopped after a failed reroute was reopened only every 3 s, and never when the app had marked it closed. **[Fact, AOSP `AudioStreamInternalPlay.cpp`, read 2026-11-24]** on AAudio's MMAP path a callback write that times out ends the callback loop with an error callback, which miniaudio answers with a reroute (`ma_job_process__device__aaudio_reroute`) and, if that fails, a device stop. Now the last layer still sounding is never shed, a layer goes only while the meter itself is over 0.75, and a stopped device under the playing transport opens again within a second (`load_never_stops_playback`). A shed slot is silent and its instrument stops where it is; the state it comes back with depends on where in its pattern that is (`a_layer_shed_under_load_comes_back_on_its_beats` ends its overload at 14.5 s, where the drums' exact match holds; at 12 s it is a few millionths off).
- **The smart-freeze hint** waits for 3 dropouts (the platform's underruns, read once a second, `DropoutWatch`) within 10 s at two moments or more, or a track shed for 4 s, never the CPU figure. **[Inference]** on 1.1.1 it came at about 40 % because a shed counted at once, and a shed needs only 0.3 s of callbacks over 85 % (each callback's own load, not the smoothed meter).
- **Spikes, engine side** (`caw_bench 3 602 --runs 3 --cost`, Linux x64 Release, 2026-11-24, before the changes; each callback's fastest of three runs against the median): no scenario over 1.89 times (sample_stream 1.89, every_instrument 1.83, every_effect 1.77, song32_heavy 1.55, song8_extras 1.50, three_tracks 1.46), so the phone's DSP-row spikes (song32_heavy 132 % against a 33 % mean, worst_all 150 % against 36 %) are **[Inference]** not work in the code: each moved between runs here. song32_heavy's slowest callbacks fell near callback 550 in two of three runs (1.55 times at its fastest): the bar where all 32 tracks start notes together. New: `devices_112`, a song on Rook's Acoustic kit, Timber's Simulated piano and cello (through Chirp), Flock, Talon's Bus and Up and Plume's Linear EQ, at most 1.27-1.33 times; the generated every_instrument 1.44 and every_effect 1.28 (`--runs 3 --check 3`, 2026-11-24). caw_spike_check covers them. Sample buffers are touched when they load (decoded into, then read for their overview), off the audio thread; `mlock` is out (the app's limit is 64 KB).
- **To check on the phone:** a Full Benchmark: the live rows' `stream.path` and `callback_policy`, their xruns and `buffer_frames` (the tuner growing), `device.performance` (whether the phone offers Sustained Performance Mode; C.A.W does not ask for it), and playback after the phone warms.

## Playback spikes and UI load (1.1.1, 2026-11-20)

The owner's report on 1.1.0-alpha.1 (S22+): large spikes while just playing, when opening menus and with a device page open; device visuals slow the app. The owner's Benchmark: live 0 xruns with the stabilizer on, thermal status 2 throughout, the DSP rows' cores at 1.84 of 3.0 GHz, and rare single spikes (first_loop worst 23 % against p99 6 %, three_tracks 49 against 9, flagship_heavy16 77 against 25, single_drums 24 against 5, song8_extras 55 against 32).

**The engine: no rare costly block.** `caw_bench SECONDS 602` (new) plays each Benchmark scenario as its DSP row does (0.25 s stopped, Play, 1.7 s untimed) several times from a fresh engine and prints each run's slowest callbacks by index, then each callback's *fastest* run: a preemption lands on a different callback each run and drops out, work in the code is there every time. **[Fact, Linux x64 Release, 2026-11-20]** by that measure no scenario's slowest callback is over 1.85 times its median (every_effect, at callback 66; the songs 1.13–1.41, flagship_heavy16 1.16, single_drums 1.56), and under callgrind (`--dump-after` on `Engine::process`, one count per callback, serial) the instruction counts' slowest over median were flagship_heavy16 1.00, metering_heavy 1.01, song16 1.14, song8_extras 1.15, first_loop 1.25, single_sampler 1.31, single_drums 1.67, every_effect 2.03 (p99 1.62). The phone's 3–4 times are therefore not work in the code: **[Inference]** the DSP threads were preempted, by the app's own UI among others (below). `caw_spike_check` (ctest, Release, run alone) fails when any scenario's slowest callback's work is over 3 times its median's (and over it by 100 µs). Suspects measured and not real: the per-slot cost timing (`--cost`, every slot's cost read four times a second, so the audio thread times every slot throughout: song8's median callback 624.9 against 624.7 µs, song16 1,106.6 against 1,096.7, every_effect 1,049.3 against 1,058.0, within noise), control-step recomputes, lazy builds, Rook's groove, Flock's mips, Timber's note design and the armed-version switching (none showed as a repeatable slow callback in any scenario that plays them; the 1.0.9 checks for allocation, lazy statics and page faults on the audio thread still hold).

**The UI: what kept the screen drawing.** Measured in the test VM at a simulated 120 Hz screen (`app/test/perf_playing_bench_test.dart`, `perf_device_bench_test.dart`; frames asked for, widgets rebuilt and render objects repainted in one second), before → after:
- **The slot meter (device footer)** ran a ticker on every frame and read the engine at 30 Hz, so any open device page asked for **119 frames a second even stopped and silent**, and Auto's idle drop never came: now a `CappedTicker` at 30 reads a second that stops while the engine is silent (`AppState.sounding`) and its bar has fallen, in a layer of its own: **0 frames stopped** on Flock, Rook, Chirp, the Limiter and Raven. The auto gain ear's 4 reads a second no longer ask for every frame either.
- **Device motion** (`MotionClock`, every `DevicePhase` visual: Flock's birds, Timber's strings, the delays and modulation effects) drew on every frame the screen ran: now at most 60 a second (**[Assumption]** the eye barely tells 60 from 120 in these pictures; the playhead, scrolling and drags still run at the screen's rate). Playing: Flock 120 → 60 frames, the ping-pong delay and phaser 120 → 60, touched 119 → 59.
- **Flock's and Timber's pictures relaid out their page on every motion frame:** each sat loosely in a Stack (an AnimatedSwitcher for Timber), so the motion's LayoutBuilder marking its layout climbed to the page's relayout boundary, and the layout pass repainted the page: Flock playing **14,940 → 5,940** render objects a second (a motion frame alone: 148 → 2). Each now fills its picture with tight constraints (`Positioned.fill`, a `SizedBox` of the picture's size). What is left is display frames changing text readouts (30 a second).
- **The ⋯ menu over a playing page** (half a second): the tapped button's ink ripple animated on the page's Material and repainted the whole page on each of its frames: now the device header has its own Material and layer, 17,700–24,700 → 14,700–17,600 render objects; the menu's own transitions keep their child in a layer (`EditMotion.transition`).
- **Display data** (`DeviceDisplay`, about 30 frames a second while playing) is in a layer of its own, so a frame that changes only paint stays inside it.
- **The crow loader** (any loading state) drew on every frame without a layer: 30 a second in its own layer, none with Motion Off. **Parrot** (the joke theme, a full-screen wash) drew on every frame: 20 a second, and turning it on or off no longer rebuilds the app under it from scratch.
- **The Benchmark screen** rebuilt itself, its growing results list included, ten times a second and animated its progress bar on every frame between, on the cores the timed scenarios share: now the poll rebuilds the running card alone and the bar steps with it.
- Not real: the smart-freeze and heat polling (`FreezeHint.poll` reads nothing from the engine until there is trouble; the thermal state is an event stream, not polled).
- Found on the way: Chirp's "Edit pitch… (put an audio clip on this track)" pill overflowed a 390 dp screen by 132 px; `LitPill` now ellipsizes its label.

**To check on the phone:** a Full Benchmark on 1.1.1: the DSP rows' `spikes` and worst against the rows above (the screen no longer draws at 120 Hz during it), and playback with a device page open and a menu opened (Android's GPU profile bars, or the frame-rate controller's idle drop on a stopped page).

## Audio threads per platform (speed phase 5d, 2026-11-12)

What C.A.W asks of each platform for the audio callback and the mix pool's workers, what was measured and what is assumed (code: `engine/src/thread_tuning.h`, `engine/platform/thread_tuning_*.cpp`; facts and sources: [engine](engine.md), "Audio threads"; numbers: [engine performance](engine-performance.md#5-parallel-mixer)).

| Platform | Done | Measured | Assumed or open |
| --- | --- | --- | --- |
| Android (the APK) | Workers at nice −19 below AAudio's callback, placed by the scheduler (no affinity since 1.1.2); an ADPF hint session (Android 13+) for the callback and workers, target the callback period, reported from its own thread; the load stabilizer only behind `CAW_LOAD_STABILIZER=1` since 1.1.2 ([below](#live-callback-clock-and-the-benchmark)); the callback's core, kind, clock and (re-read every 256 callbacks) scheduling in `caw_audio_threads` | The static bionic `caw_bench` on the Neoverse-N2 runner (no AAudio, no ADPF there: the tuning is the live pool's, the bench's pool is offline); the pool's size rule and core classification by unit test (`mix_pool_sizes_from_core_kinds`) | **[Fact, developer.android.com `android.os.Process`, read 2026-11-12]** `THREAD_PRIORITY_URGENT_AUDIO` is −19 and `THREAD_PRIORITY_AUDIO` −16, and "Applications should not normally change to this priority"; `setThreadPriority` throws `SecurityException` without permission for a priority. **[Assumption]** the kernel lets the app's own threads go to −19 on the S22+ (the call falls back to −16, −10, −8, −4, −2, and `worker_tuning` shows whether a step took); that the S22+'s `cpu_capacity` splits its A510s from its A710s and X2 (then 3 workers); that the hint raises the callback's clock. The owner checks `caw_audio_threads` on the S22+. |
| Windows | The WASAPI thread and the workers in MMCSS "Pro Audio" (workers only when the callback is; else `THREAD_PRIORITY_HIGHEST`, miniaudio's own); power throttling off for both; workers on the highest `EfficiencyClass` on a hybrid CPU | CI's Windows x64 build and tests (MSVC) pass; the code does not run there with a device | Not run with a device yet; whether "Pro Audio" changes dropouts on the owner's PC |
| Linux | `SCHED_FIFO` workers one step below a real-time callback, else no better than the callback's nice; fast-core affinity on a hybrid CPU | The Bench on the 4-vCPU runners (x64, arm64): the pool's size rule (2 workers) and the 5c review's fixes; no real-time priority there (unprivileged) | **[Proposal]** rtkit over D-Bus (needs libdbus); miniaudio's Linux thread is not real-time, so the workers stay time-sharing |
| macOS, iOS | Nothing (`thread_tuning_none.cpp`: every core one kind) | Not built in CI | Future work |

The MIDI senders' threads (API 48, 2026-11-27; [engine](engine.md#midi-senders-api-48)) are not the audio thread and are not in this table: Windows' runs at `THREAD_PRIORITY_TIME_CRITICAL`, wakes every 1 ms on a high-resolution timer and yields on the counter for the last 300 µs before each message; Android's (`MidiOutput.kt`) at `THREAD_PRIORITY_URGENT_AUDIO` sleeps in the poll to the next message less 1 ms, or 1 ms. Their CPU cost is **[Assumption]** small (a 1 kHz wake-up, and up to 300 µs of yielding per message time on Windows), not yet measured on a device. The settings saved by `settings.dart` (rechecked for this note, 2026-11-27) gain the MIDI-out device map and clock follow, written only when set.

What remains to measure and change is kept privately.

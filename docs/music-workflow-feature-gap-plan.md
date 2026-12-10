---
title: Music workflow implementation gaps
summary: Factual snapshot of the implemented music-workflow capabilities by area, and the constraints new work keeps; open gaps are tracked privately.
covers: [app/lib/model/app_state.dart, app/lib/model/app_state/, app/lib/model/lane_curve.dart, app/lib/model/pattern_doc.dart, app/lib/model/poller.dart, app/lib/model/project.dart, app/lib/model/storage.dart]
updated: 2026-12-10
---

# Music workflow implementation gaps

This note records what C.A.W.'s music-production workflows can do today, area by area; the open gaps and their order are tracked privately. The app and engine references remain authoritative for implementation details.

## Existing foundations

### Pattern editor and piano roll

- **[Implemented]** Pattern files, piano-roll editor, draw/select/erase tools, adaptive grid, snapping/free timing (with a second-finger bypass), note stretching from either end (per-note expression points keep their grid positions), triplets, keyboard navigation, note preview, velocity lane, and per-note velocity, chance, ratchet and slide editing.
- **[Implemented]** Patterns hold any number of notes and curve points in the app as in the engine (F7.1, 2026-11-04).
- **[Implemented]** Opening straight into the last project; New project… (Blank or a template) and All projects… are in the project menu.
- **[Implemented]** Pause (Space) freezes the engine and resumes the same sample; Stop (Shift+Space) stops at once where it is, tails ringing, and the next play starts there; ⏮ goes back to the start (owner, 2026-12-04, C API 55).
- **[Implemented]** Project-wide undo and redo in the transport (one step per burst of edits, 100 steps: the inverse ops of a burst made only of ops, else a whole-project snapshot; each carries the devices' stable ids, so a device's own undo history follows it through reorders). Saves write the project through a temporary file, one write at a time, so a burst of saves always leaves the newest whole project on disk. Files › Projects lists projects with their metadata (created, last edited, saved-with version, tracks, length, tempo) in folders, with select mode and an undoable mass delete. The piano roll, library and automation keep their own histories too (automation's keeps its lane ops' inverses). Mix, parameter, clip, automation, routing, rename, device and track edits are ops with inverses (`ProjectOps.apply`, [app](app.md)), which undo applies; with another author's ops between, undo skips what they changed.
- **[Implemented]** Clips stored as MIDI in the project (format v5, #216; pattern text is their editing view; a project using v6's mixer routing fields is written as v6, one holding a merged effect device, a `variant` or a rack as v7 (1.0.8), else still v5; an old project's retired effect ids open as merged devices, [app](app.md)). MIDI pattern import/export (.mid, .midi2) through the pattern editor. A file imported as clips while no track has a clip brings its tempo map and time signatures (#207); otherwise its tempo is left out. 1.1.0's dynamics split converts a 1.0.8 or 1.0.9 Compressor's Gate, Shape and Duck variants to the Gate, Tremolo and Ducker devices on load (`talon_layout`), with the same sound.
- **[Implemented]** Curve tool for velocity and chance lane curves; per-note expression editors support pitch bend, pressure/volume, timbre and vibrato, including editable points and segment bends.
- **[Implemented]** Pattern actions include Euclidean, random-in-key, arpeggiate, humanize, chord stamp, legato, reverse and pitch inversion.

### Arrangement

- **[Implemented]** Songs of any length the 32-bit step count holds, with no 64-bar limit (F7.2, 2026-11-04).
- **[Implemented in the engine]** More than 64 layers, bounded by the memory budget (F7.3), with their export buffers held to a project-wide share (#133); the app's add buttons still stop at 64 until F7.3 part C.
- **[Implemented]** Arrangement-first horizontal timeline, track lanes, reusable MIDI clip sources, linked and independent duplicates, move/resize/split, source-offset shift, time selection, multi-selection/reference notes, nested folders and optional stereo folder buses. An adjustable gap between tracks and app-only spacer rows separate tracks on screen; each track has its own row height and a normal, compact or thin collapse state (app-only, saved; [app](app.md), Arranger).
- **[Implemented]** Track and folder-bus volume/pan automation is serialized and played by the native engine.
- **[Implemented]** Project/timeline automation lanes target module parameters by module ID or named project globals; the app edits song-time points with curved segments (#230) and the native VM evaluates them per sample. Track volume/pan lanes remain separate.
- **[Implemented]** Audio import and clips with non-destructive editing, the sample editor, the stretch notch, Follows tempo and Slice to MIDI (batch 1.0.4, #208); a tempo map (stepped and ramped changes, a tempo lane), time signatures, sections and markers (batch 1.0.3, #207, C API 31): the engine plays every position on the map, sections move, copy and delete with their contents, and the recording count-in counts bars ([app](app.md), Arranger).
- **[Implemented]** The Performance page holds the settings changed while a project runs, Play-ahead's on/off switch among them (2026-12-03, [app](app.md)); its choices are the kit's choice fields since 2026-12-10, and App settings has them under Performance and Audio device.
- **[Implemented]** Choosing the real audio output and input device on Android (#242, `AppState._configureDevice`); latency compensation per device keeps a measured or typed total ([app](app.md), Latency).

### Mixer and signal flow

- **[Implemented]** Track volume/pan/mute/solo, generator/effect chains, nested folder buses, folder routing and group volume/pan, master output level, and peak meters for the master (stereo), each track and each folder, on a dB scale; volume faders in dB on a REAPER-like taper up to +12 dB (track and master gain up to +12 dB since 2026-11-10), stereo meters on stereo tracks; every track's meter read in one engine call per 30 Hz poll (API 25, 2026-11-12), which also tells device motion whether the engine sounds (`AppState.sounding`); the poll runs only while something moves, and Android's thermal headroom read (every 10 s) only while the app is in front (2026-12-09). Routing between tracks, buses and master carries 32-bit float since 2026-11-03 (Foundation F4.2).
- **[Partial]** VCA groups (owner, 2026-11-27, REAPER-style): the engine scales members' levels and applies the group's mute and solo without summing audio (API 47), and the project model saves and edits them undoably ([app](app.md)); no screen yet (the owner decides the look, Hub #35).
- **[Partial]** General mixer routing (owner, 2026-11-18): the app's project model holds output overrides (to a bus or `@master`), sends into buses or tracks, feedback sends with a limiter and sidechain keys from any playing layer, loop-checked by `RoutingPlan` ([app](app.md)); no screen offers the new routes yet, and module-level signal and modulation connections are not integrated as a general mixer workflow.

### Export and file workflow

- **[Implemented]** Native offline WAV rendering, loop/free-length/one-shot/wavetable export, MIDI pattern export, named export profiles, export history and a sequential in-memory queue (up to 50 jobs).
- **[Implemented]** The arrangement music video: an offline MP4 render, cut by an auto director or edited as shots on a lane (layouts, looks, effects, transitions, camera moves, text overlays, images, auto-cut), with drafts and a background render, saved with the project ([app](app.md)); the platform encoders are not yet run on a device.
- **[Partial]** Queue state is not persisted across restarts; batch/stem rendering and multi-destination automation are incomplete.

### Modules and plugins

- **[Implemented]** C++ components (effects and instruments) written in Build, with a plug-in page per component that builds, tests (the test suite's thresholds) and exports them as a CLAP or VST3 plug-in project or, for an instrument, a sample pack ([app](app.md), Build). The .caw module language and its Plugin Builder are gone (#160).
- **[Partial]** The public C++ SDK exposes the `ModuleProcessor` contract through `engine/include/caw/module.hpp` and is an installable `CAW::SDK` CMake package. The app persists project-owned source/dependency pins and builds locally; `ModuleRegistry` loads only after explicit trust, and native stereo effects with parameters, bypass, state and automation run on tracks (`LayerDoc.components`) and the master (`ProjectDoc.masterComponents`, before the safety limiter); native instruments play a track's notes in place of a .caw generator (`LayerDoc.instrument`, #156). The trust store exists (`NativeTrustStore`); no screen asks for trust yet. Graph-processing foundations exist (planar N-channel executor with fan-in since Foundation F3/F4.1). Since F4.3/F4.4 the mixer itself runs as one graph: each module of a track is a node, then the track, folder buses and master. Since F5.1/F5.2 graph nodes can take sidechain audio, modulation, control and event (note/MIDI) inputs, and F6.1–F6.6 add the shared parameter resolver, with resolved values (with modulation links between nodes, automation lanes and MIDI CC mappings) passed to every node, and the Engine's .caw params on it; the app does not yet use modulation links or CC mappings.
- **[Partial]** Native code loads Trusted (in process) or Isolated (a separate process: stereo effects only), and installed CLAP and VST3 plug-ins are listed in the effect browser, load when picked and play in exports ([app](app.md)); AU hosting, a plug-in's own window and unloading from the app are not built.

### Audio assets and sampling

- The current engine can generate audio and process it through module/effect chains; that does not constitute an audio-file editing or sampling workflow.

### MIDI hardware and recording

- **[Implemented foundation]** MIDI 2.0 UMP decoding and bounded input-queue primitives, plus MIDI pattern file import/export.
- **[Implemented, engine and model only]** MIDI out (a track's notes, bend, pressure, CCs and program to external MIDI, latency-compensated) and the MIDI clock (24 ppqn out with Start, Continue, Stop and Song Position; following an incoming clock), engine API 47 (2026-11-27; [engine](engine.md#midi-out-and-clock-api-47)). The platform senders are built (API 48; compile-checked, untested on real devices); not built: any screen (the look is the owner's).
- **[Implemented, Android and Windows]** MIDI devices: USB, Bluetooth (scanned and connected in the app) and UMP devices on Android, WinMM ports on Windows ([app](app.md)); every Channel Voice message plays the armed or selected track at the frame it was played through the engine's device input (`app/lib/model/live_midi.dart`). Record captures a take while playing and writes it at Stop as a new pattern clip from the bar where recording began. Controller learn maps CCs to knobs.
- **[Implemented, not yet run on a device]** Overload recovery (2026-11-12): layers the engine shed come back on their own once the load is low, and going to or from the background unmutes them ([engine](engine.md), "Overload, and coming back"). Since 2026-12-01 the app turns shedding off (C API 51) and Lightweight on overload is off by default (owner: nothing changes on its own for load; [decisions](decisions.md)).
- **[Implemented, not yet run on a device]** Output and input latency compensation (Bluetooth, USB, HDMI): MIDI takes at the step that was heard when the note was played, audio takes by output + input latency, the playhead and meters at the heard time, the playhead drawn between reads from the compensated read ([app](app.md)).
- **[Built 1.0.5, #209]** Take lanes and comping: a swipe across a take picks that part, crossfaded joins, Flatten ([app](app.md)).
- **[Implemented, not yet run on a device]** Playing and recording behind other apps on Android (a `mediaPlayback` foreground service with a Play/Pause and Stop notification), and a microphone that opens only while a track is armed or monitors, a recording runs or the ping plays ([app](app.md)).

## Implementation constraints

- Extend the shared project, pattern, clip, asset, module and engine models; avoid parallel incompatible editors or duplicate state.
- Keep arrangement-first composition; the retired session/clip-launcher grid is not an alternate view.
- Maintain phone and desktop parity, touch targets, keyboard/action access and accessible editing gestures.
- Preserve local/offline operation and low CPU/RAM overhead on weak devices.
- Keep edits cheap to show: a project change that bypasses `AppState`'s edit paths (`_save`, `_sync`, the value ticks) leaves `AppState.docGen` as it was, and Arrange's kept track headers and clips (#235) would not show it; route it through them.
- Keep play together's gate: a new way to play, stop or move the playhead goes through `AppState.togglePlay`, `stopPlayback` or `seekTo` (or `scheduledStart`), so a follower's transport stays the leader's (`AppState.transportLead`; [app](app.md), "Play together").
- Keep the copy rule: a new way to write, duplicate or send out the open project asks `AppState.mayKeepProject` (and the UI `refuseSessionCopy`), so a live session's song stays session-only on a member the host gave no copy ([app](app.md), "The live session UI").
- Keep a live session's song whole: on the host, nothing may swap the open project for another state wholesale (opening a branch is refused, `AppState.hostingLiveSong`; another project open during the session is the host's own and branches as usual); a whole-project change of the song (a merge, a restore, an undo) goes through `AppState`'s edit paths, so the song bridge sends it as ordinary edits ([app](app.md), "Local branches").
- Keep launch quick: work added to `AppState.init` or `openStorage` reports a step on `AppState.startup` (`app/lib/model/startup_progress.dart`), so the startup screen shows it instead of a silent wait.
- Keep audio callback work bounded, allocation-free, lock-free and free of I/O, logging, UI calls and unbounded loops.
- Perform file access, waveform generation, analysis, stretching and export off the audio callback using bounded background work.
- Verify current code and tests before opening implementation work. A listed gap is not permission to invent a parallel architecture; follow the private plan.

Re-checked 2026-11-25 against `project.dart` and `app_state.dart` after 1.1.3's Timber removal (Timber a retired instrument converted on open, with a one-time note; Rook's kit builders before it): nothing in this plan changes. Re-checked 2026-12-03 against `storage.dart` after the view sidecar (a person's view fields now save in `projects/<id>.view.json` beside the project; see [app](app.md)): nothing in this plan changes. Re-checked 2026-12-04 against `storage.dart`, `app_state.dart` and `app_state/projects.dart` after the revision log (edits, undos and restores logged in `projects/<id>.log`, automatic checkpoints, a restore as a new change; see [app](app.md)): nothing in this plan changes.

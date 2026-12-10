// C API of the C.A.W engine, the only way the app (via dart:ffi) and other hosts talk to it. Version 1.
#ifndef CAW_H
#define CAW_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define CAW_API __declspec(dllexport)
#else
#define CAW_API __attribute__((visibility("default")))
#endif

/* 2 (2026-11-09): scope() indexes 0..n-1 are project layers at any capacity; the master and the
   audition are CAW_SCOPE_MASTER and CAW_SCOPE_AUDITION, not fixed slot numbers (F7.3).
   3 (2026-11-09): native components on tracks ("components" per layer) and parameter values in
   both chains ({"id","params","bypass","state","state_version"} entries), component automation
   lanes ("target_type":"component"); caw_engine_set_component_param, _bypass and _states.
   4 (2026-11-10): native instruments: a layer's "instrument" entry (same shape as a component entry)
   plays its notes instead of a .caw generator; component index CAW_INSTRUMENT_INDEX addresses it in
   _set_component_param, _bypass and _states; automation lanes "target_type":"instrument". Older
   fields work as before.
   5 (2026-11-10): caw_engine_layer_meter_stereo (each side's peak per track); track and master volume up to
   +12 dB. CawLayerMeter is unchanged.
   6 (2026-11-10): caw_engine_component_display (live display data a component publishes for its UI: spectra,
   gain reduction, levels; #173). Nothing else changes.
   7 (2026-11-10): caw_engine_play_count_in, caw_engine_set_metronome (a built-in click) and
   caw_engine_release_touches; track volume lanes up to +12 dB, as the faders.
   8 (2026-11-10): built-in presets ("presets" in caw_engine_components, "preset" in a component entry),
   caw_migrate_instrument (the retired synths as Flagship presets), caw_engine_set_quality and
   caw_audio_set_buffer_mode.
   9 (2026-11-10, #175): routing. A layer's "sends" ([{"to": bus folder id, "level", "pre", "mute"}], at most 8),
   caw_engine_set_send; bus folders run their "components"; a component entry's "key" ({"layer", "tap": "pre" |
   "post", "level"}) feeds a component's sidechain input (org.caw.ducker, the compressor, the gate); routing
   loops are refused; latency compensation covers buses and sends.
   10 (2026-11-11): the audio device's choice and state (caw_audio_devices, caw_audio_configure,
   caw_audio_status), the metronome's sound and volume (caw_engine_set_metronome_sound) and a test tone
   (caw_engine_test_tone). Nothing else changes.
   11 (2026-11-11): org.caw.drums (64 pads; the old org.caw.drum.* migrate to it through caw_migrate_instrument):
   caw_drums_info, caw_drums_randomize, caw_drums_explode; a component entry's "samples" ([{"slot", "path"} or
   {"slot", "builtin"}]) fills its sample slots; a parameter in caw_engine_components may carry "group".
   12 (2026-11-11, roadmap 2.6): live loudness and correlation meters (caw_engine_loudness,
   caw_engine_loudness_reset, caw_engine_layer_correlation). Nothing else changes.
   13 (2026-11-11): 11 and 12 together (the drums branch and the meters branch merged).
   14 (2026-11-11): caw_engine_set_component_state (a playing component's new saved state: the convolver's WAV
   impulse). Nothing else changes.
   15 (2026-11-11): MIDI device input, frame-accurate: caw_midi_clock_ns, caw_engine_midi_ump, caw_engine_midi_bytes,
   caw_engine_midi_release, caw_engine_set_midi_options, caw_engine_midi_dropped and caw_engine_position_at.
   Nothing else changes.
   16 (2026-11-11): song renders and stems: caw_render_song and caw_worker_pool_submit_song (aligned mix, track,
   bus and region renders; bounds, tail, normalise, 16-bit dither). Nothing else changes.
   17 (2026-11-11): C++ in place of .caw (#160 prep), no new functions: the project JSON's "audition" takes a C++
   "instrument" and native "components" as a track does (the preview needs no .caw chain); caw_render's wavetable
   target may be a layer with a C++ instrument or a built-in instrument's id (its parameter swept), and a one-shot of
   a C++ instrument layer with no notes plays one C4 for 0.5 s to its tail.
   18 (2026-11-11, WP-J): audio assets (caw_asset_*), audio clips on tracks (a layer's "audio_clips" and the
   project's "assets"), the sampler org.caw.sampler with SFZ import and export (caw_sfz_*), audio input
   (caw_audio_input_devices, caw_audio_configure_input, a layer's "input", caw_engine_input_peaks), recording
   (caw_record_*), input latency (caw_engine_set_input_latency, caw_engine_input_latency, caw_latency_ping_*).
   Nothing else changes.
   19 (2026-11-11, #161): project modulation. The project JSON's "modulators" (components with modulation outputs:
   org.caw.mod.lfo, .envelope, .follower, .steps, .random, .macros, .midi, or a user's C++ modulator) and
   "modulation" links (any modulator output to any parameter of a layer's or the master's component or instrument,
   another modulator's parameter, or a layer's volume, pan or send level; docs/engine.md, "Modulation");
   caw_engine_set_modulator_param, caw_engine_set_modulator_bypass, caw_engine_set_modulation_amount,
   caw_engine_modulator_outputs and caw_engine_modulation_offset. Nothing else changes.
   20: not used (the .caw removal took 21 and the per-note FX host 22 while they were built in parallel).
   21 (2026-11-11, #160): the .caw language is gone. Removed: caw_check, caw_library, caw_template_count,
   caw_template_file, caw_template_source, caw_engine_set_param, caw_engine_set_global and
   caw_worker_pool_submit_check. A project's "modules" are patterns (note clips) only: any other module reports
   an error in its result entry; layers' "chain" and the project's "globals" are not read.
   22 (2026-11-11, #127): per-note FX. A layer's "noteComponents" (effects run once per note, between its
   instrument's voices and its shared stage) and "noteVoices" (1..16, default 8); component indices with CAW_NOTE_COMPONENT address them (knobs and bypass fan
   out to every slot, the display reads the newest note's slot); automation lanes and modulation links of kind
   "noteComponent"; the link sources "note.pitch", "note.velocity", "note.pressure", "note.timbre", "note.gate" and
   "note.age"; caw_engine_note_fx_stats. The voice bus (caw_component.h) gains CAW_LANE_REST. Nothing else changes.
   23 (2026-11-11): caw_audio_latency, the running device's output and input latency (AAudio's timestamps where it
   has them, else the queued buffers), the routed device's id and, on WASAPI, its kind. Nothing else changes.
   24 (2026-11-12, speed phase 5d, branch speed-parallel): caw_audio_threads, the audio callback's core, its clock
   and kind, the scheduling the platform gave the callback and the mix pool's workers, and the pool's size. Built
   beside 25 to 27 and merged after them, so a library has it from 28.
   25 (2026-11-12, beta plan B4.8): caw_engine_layer_meters reads every project layer's stereo meter in one call
   into a caller's array of CawLayerMeterStereo (the app's meter poll made one call per track). Nothing else
   changes.
   26 (2026-11-12, audio-resilience): caw_audio_set_background (a larger AAudio output buffer behind the app, without
   reopening); the input is a capture device of its own (caw_audio_configure_input no longer reopens the output),
   and caw_audio_status's "input" gains "state", "underruns", "dropped_frames", "missing_frames" and "drift_ppm"
   and the top level "stopped_by_system". Nothing else changes.
   27 (2026-11-13, branch bt-clicks, 26 on its branch): caw_engine_shedding_stats, how many layers the engine shed
   because the device ran out of time and how many came back on their own. Shed layers now come back by themselves
   once the load has stayed low (CawMeters.overloaded falls again), and caw_engine_clear_overload also forgets the
   load history. Nothing else changes.
   28 (2026-11-13): branch speed-parallel merged: caw_audio_threads (24 above) is in the library beside 25 to 27.
   Nothing else changes.
   29 (2026-11-13, beta plan C; 27 on branch benchmark): the Benchmark (stress test). caw_stress_scenarios lists its
   scenarios; caw_worker_pool_submit_stress runs a CawStressRequest (a scenario timed, a ramp, a sustained or a
   profiled run, on a worker or through the device with the output muted) as a CawJob (status, cancel, wait, result
   and release as for every job); caw_stress_progress, caw_stress_history, caw_stress_result and caw_stress_costs
   read it. Nothing else changes.
   30 (2026-11-13, batch 1.0.2, #197): the Benchmark covers every feature and splits the time by engine part.
   caw_stress_scenarios lists 20 more scenarios (the ten above keep their ids and projects) and gives each a
   "feature"; a stress job's JSON gains "feature" and, for a profile (and a live run's device I/O), "parts".
   caw_worker_pool_submit_component_bench runs the plug-in benchmark (a CawComponentBenchRequest) as a CawJob whose
   result is its JSON; components time named sections with CAW_PROFILE_SCOPE (caw/profile.hpp, the host extension
   CAW_HOST_EXTENSION_PROFILE in caw_component.h). Nothing else changes.
   31 (2026-11-13, batch 1.0.3, #207): the tempo map and time signatures. The project JSON's "tempo_map" ([{"beat",
   "bpm" 1..999, "ramp"}], at most 4096, the first at beat 0) and "time_signatures" ([{"bar", "beat", "num" 1..32,
   "den" 1|2|4|8|16|32}], at most 1024, the first at bar 0); caw_engine_set_tempo_map, caw_engine_set_time_signatures,
   caw_engine_set_bpm, caw_engine_position (beats, seconds, tempo, bar, on the map the audio thread plays) and
   caw_engine_play_count_in_bars (the count-in in bars of the signature's ticks). Every beat-to-sample position (notes,
   clips, automation, loops, the metronome and count-in, synced effects and modulators, renders) follows the map;
   a project with one tempo plays to the same sample as before. caw_pattern_from_midi's JSON gains "tempo_map" and
   "time_signatures"; caw_pattern_export_song writes them as tempo and meter events. A recording request may carry a
   "tempo_map" (start_steps and punch steps follow it).
   32 (2026-11-14, batch 1.0.4, #208): audio stretching and editing. An audio clip's "stretch" may be "signalsmith"
   (Signalsmith Stretch: time and pitch at high quality); new clip fields "follows_tempo" (as "mode": "musical"; such
   a clip now follows a tempo map of more than one tempo, its rate worked out per chunk), "stretch_ratio" 0.25..4,
   "pitch_cents" -2400..2400, "gain_db" -96..36, "loop_start_frames" and "loop_end_frames" (the file's own frames).
   A clip at ratio 1 with no pitch plays as before, to the bit. caw_asset_tempo (onset-based tempo detection) and
   caw_asset_slices (transients for Slice to MIDI). Nothing else changes.
   33 (2026-11-17, batch 1.0.5, #229): the sample browser. caw_asset_key (the key estimate from a chromagram and
   key profiles) and the preview voice: caw_engine_preview_sample (a file auditioned beside the song, optionally
   stretched to a tempo, started on the song's next beat or bar, optionally through a track's effects),
   caw_engine_preview_sample_stop, _seek, _volume and _state. Nothing else changes.
   34 (2026-11-17, batch 1.0.5, #234, #236): caw_audio_tune_buffer (the AAudio output's buffer sized automatically,
   off unless the app calls it); AAudio outputs open with usage AAUDIO_USAGE_GAME; caw_audio_threads gains
   "hint_state", "callback_policy" and "callback_nice"; a Benchmark job's JSON gains "capped_by" (and a ramp's
   "stop_reason" "capped"), "parts_basis" and, live, "audio_threads". #237 (also 34, branch platform-audio):
   caw_audio_status gains "smallest_period" (the period Low latency asked on WASAPI and the endpoint's periods), and
   Low latency on WASAPI asks the endpoint's smallest legal period of at least 128 frames instead of 10 ms. Nothing
   else changes.
   35 (2026-11-18, 1.0.6, #244): caw_engine_set_output_safety and caw_engine_output_safety: the live output's
   mono check (CAW_OUTPUT_MONO) and safety limiter (CAW_OUTPUT_LIMITER, on by default), applied in the device
   callback after the mix and never in a render or export; a live Benchmark run's "parts" put that stage's time
   in "master". Nothing else changes.
   36 (2026-11-18): general mixer routing, all in the project JSON (docs/engine.md, project format): a layer's
   "output" (an enabled bus folder, "@master", or "" for its folder's bus), sends "to" a track as well as a bus
   (summed after its instrument, before its inserts), and "feedback" sends (one 64-frame chunk late, the only route
   that may close a loop, with a "limiter" on the return unless false). caw_engine_set_send also moves sends into
   tracks and feedback sends. No new function; an older project plays as before.
   37 (2026-11-18, 1.0.7): the pre-load scan. Every native component file is scanned before it is opened
   (imports, system calls, writable code, packers, strings, its embedded capability declarations), its verdict
   cached by SHA-256; a blocked verdict refuses the load with errorCode 11 and a message naming the capability.
   The file is held open from the scan to the load. A component may need only system libraries.
   caw_engine_load_component_ex (flags: CAW_LOAD_LEGACY_GRACE with the trusted file's SHA-256) and
   caw_engine_scan_component (the scan as JSON for the trust sheet). The load and reload JSON gain "sha256",
   "scan_verdict" and "grace_applied".
   38 (2026-11-18, 1.0.8): merged effect devices (FX consolidation). One id per family whose reserved parameter
   "variant" (a choice, set by hand: not automatable, modulatable or MIDI-mappable) picks the class that runs, each
   variant with its own parameters, latency and tail; a changed "variant" rebuilds the chain, crossfaded, and
   caw_engine_set_component_param refuses one (send it in the project). caw_engine_components lists a merged
   device with its first variant's descriptor plus "variants" (every variant's descriptor, in order) and its old
   effects' presets, migrated (under their old names). Pitch/Shift (org.caw.shift: "Pitch" was
   org.caw.pitchshift, "Frequency" org.caw.freqshift) and the other families (docs/engine.md, "Merged devices").
   The old ids are retired: no longer listed, and not made as a device of their own; a project, preset, rack or
   call naming one (the component testing suite, the plug-in benchmark, the sample-pack maker) plays the merged
   device's variant (its lanes and links follow), and caw_migrate_component turns an entry into its merged form
   for the app's document.
   39 (2026-11-18, 1.0.8): per-slot auto gain and output meters. A component entry's optional "auto_gain": true (absent:
   off, so older projects play and read as before) puts a loudness-matching trim after that effect (K-weighted
   energies of its input and output over a 3 s equivalent window, the trim clamped to +-24 dB, held below -70 LUFS,
   from 0 dB at each Play); caw_engine_set_component_auto_gain turns it on or off while playing and
   caw_engine_component_auto_gain reads the trim. caw_engine_component_meter reads and resets an effect's output
   peaks and its clip flag (CawSlotMeter). The Compressor (org.caw.compressor) gains a fifth variant, "Duck" (4).
   Nothing else changes.
   40 (2026-11-19, 1.0.9): Play and Stop report their status. caw_engine_play, caw_engine_play_at,
   caw_engine_play_count_in, caw_engine_play_count_in_bars and caw_engine_stop return int32_t: 1 when the command
   reached the audio thread, 0 when its queue stayed full (it was dropped; nothing changed). Callers may ignore it.
   So do the other live controls that queue a command: caw_engine_set_master, caw_engine_set_metronome,
   caw_engine_release_touches and caw_engine_clear_overload (1 or 0), and the previews caw_engine_note_on,
   _note_pitch, _note_off and _notes_off (1, 0, or -1 when there was nothing to send: no such layer or held note; a
   note off refused keeps the note, so a later one still ends it). A project update names a refused command in its
   warnings, as before; a send level it could not queue now too. Routes per track and modulation are sized from the
   project, with a CPU warning past the old budgets and a 4,096 safety bound (no API change).
   Device MIDI keeps its last queue slots for note offs and merges controller moves under pressure (no API change).
   Nothing else changes.
   41 (2026-11-19, 1.1.0): MIDI effects. A layer's optional "midiComponents" (absent: none, so older projects play as
   before): at most 16 event processors (one event input, one event output: org.caw.midi.arp, .chords, .scale, .echo,
   .humanize, or a loaded one) run in order on the layer's notes before its instrument hears them. Component index
   CAW_MIDI_COMPONENT | k addresses MIDI effect k in caw_engine_set_component_param, _bypass, _display, _states and
   _set_component_state; automation lanes "target_type":"midiComponent" with "component" k. New devices
   org.caw.meters, org.caw.lofi and org.caw.phasealign (docs/engine.md).
   42 (2026-11-19, 1.1.0): the clip pitch editor's engine (Chirp, one voice): caw_pitch_clip_analyse,
   caw_pitch_clip_curve, caw_pitch_clip_render and caw_pitch_clip_free (below). New device org.caw.pitchfix (live
   pitch correction). Nothing else changes.
   43 (2026-11-19, 1.1.0): the sampler's tools (docs/engine.md "Sampler tools"): caw_sampler_map (drop and play:
   roots detected, zones over the whole keyboard), caw_sampler_slice (a loop sliced to keys) and caw_sampler_take
   (a recorded take cut into zones); sampler zones gain "stretch" and "stretch_bpm". Nothing else changes.
   44 (2026-11-19, 1.1.0): around the effects. caw_engine_component_cost (CawSlotCost) gives a slot's measured CPU
   share, its latency now and whether it plays its armed version: an audio track whose "input" is armed with
   monitoring on or auto runs its effects' near-zero-delay versions (Linear EQ minimum phase, Preen's and Pitch fix's
   monitoring windows, look-aheads off...), the full ones in playback of other tracks and in every export, and the
   latency compensation follows. Every keyed effect takes sc_hpf, sc_lpf and sc_listen (appended; off by default);
   the Limiter appends target_on and target (a loudness target it reports against; docs/engine.md).
   45 (2026-11-20, 1.1.1): caw_audio_set_thermal tells the device callback's load stabilizer the platform's thermal
   state; the stabilizer spins only as far as the clock needs (its recent peak work against a target that rises
   with the heat) and not at all at CAW_PRESSURE_THERMAL_CRITICAL. Nothing else changes.
   46 (2026-11-20, 1.1.2): Rook's kits of three kinds. org.caw.drums appends engine, acou_piece, acou_artic and
   acou_layer to every pad and, after the pads, the Acoustic kit (kit_kind, acou_*, and 16 pieces pc1_* .. pc16_*);
   caw_drums_kit_build and caw_drums_kit_tool build and finish kits; caw_drums_info gains "builders". Old kits render
   the same bits. Playback (1.1.2, same functions): caw_audio_tune_buffer grows a fixed size on underruns; caw_audio_set_thermal acts on nothing; the
   load stabilizer is off unless CAW_LOAD_STABILIZER=1; overload shedding never sheds the last layer still
   sounding.
   47 (2026-11-27, 1.1.4): VCA groups and MIDI out with the MIDI clock. VCA groups (docs/engine.md "VCA groups"): a
   project's optional "vca_groups" (absent: none, so older projects play the same bits): at most 32 groups {"id","name",
   "volume","mute","solo","members":[layer ids, at most 256],"automation":[a volume lane]}, each a fader that scales its
   members' levels (after their own fader and volume lane) and a mute and solo that act on them beside their own,
   without summing their audio; caw_engine_set_vca moves a group live. MIDI out and clock (docs/engine.md "MIDI out and
   clock (API 47)"): a layer's "midiOut" {"port", "channel", "program", "bend_range"} sends its notes to external MIDI
   instead of an instrument; caw_engine_set_midi_out_active attaches a sender, caw_engine_midi_out_drain hands it the
   timed messages (CawMidiOutEvent), caw_engine_set_midi_out_port sets a port's offset; caw_engine_set_midi_clock_out
   sends 24 ppqn clock with Start/Continue/Stop/Song Position; caw_engine_midi_clock_in and
   caw_engine_set_midi_clock_follow follow an incoming clock. Projects without "midiOut" play the same bits.
   48 (2026-11-27): the platform MIDI-out senders (docs/engine.md "MIDI senders (API 48)"): caw_midi_out_start and
   caw_midi_out_stop attach the process's one sender to an engine and detach it (CC 123 on every channel each port
   used); caw_midi_out_devices lists, caw_midi_out_open and caw_midi_out_close open and close, the devices a port sends
   to (Windows: WinMM's output ports, sent from a native thread at each message's time; Android: the app's Kotlin
   thread opens the devices and takes the due messages through JNI; elsewhere no sender). Nothing else changes.
   49 (2026-11-28): play-ahead (docs/engine.md "Play-ahead"): caw_engine_set_play_ahead turns it on or off (off on a
   new engine), caw_engine_play_ahead reads it, caw_engine_play_ahead_stats fills a CawAheadStats, CawStressRequest gains
   play_ahead and the stress result ahead_tracks, ahead_underruns and ahead_load. Off, nothing changes; on, an untouched track renders up to a second ahead on its own thread with the same bits.
   50 (2026-11-28): play-ahead intent (docs/engine.md "Play-ahead"): caw_engine_play_ahead_intent tells the engine a
   layer is about to change (CAW_AHEAD_HOLD while a finger is down on one of its controls or its page is open,
   CAW_AHEAD_RELEASE to end that hold, CAW_AHEAD_EDIT before a one-off edit), so it comes back live before the value
   does. Nothing else changes; the app turns play-ahead on.
   51 (2026-12-01): caw_engine_set_shedding turns overload shedding on or off (on on a new engine, as before). The app
   turns it off (owner, 2026-12-01: nothing is muted on its own for load). Nothing else changes.
   52 (2026-12-02): play-ahead's per-device stages (docs/engine.md "Per-device stages"): caw_engine_play_ahead_device_intent
   is caw_engine_play_ahead_intent for one device of a layer; a layer playing ahead alone stays ahead while a device is
   held or edited. Nothing else changes.
   53 (2026-12-02): CawStressRequest gains ahead_script: a PLAIN run with play_ahead also restarts (Stop, Play), edits
   (an effect's value, a mute toggle) and seeks in its timed span, and its result gains "ahead_events" (each event's
   re-rendered tracks, restart leads, hand-backs, underruns and worst callback). Nothing else changes.
   54 (2026-12-03): play-ahead's memory budget (docs/engine.md "Memory budget"): caw_engine_set_play_ahead_memory sets
   it in MiB on a running engine (256 by default, as before), each ring taking its new size while no track plays from
   it; caw_engine_play_ahead_memory fills a CawAheadMemory (the budget, each ring's history, the rings' arrays and the
   pages written in them). Nothing else changes.
   55 (2026-12-04): Stop and Pause (owner, 2026-12-04; docs/engine.md "Stop and Pause"). caw_engine_stop stops the
   transport at the next callback's first sample and leaves the position there (no 10 ms fade that plays the song on);
   the notes are released and instruments and effects ring out at full level (with tracks playing ahead, a 3 ms fade
   first). New: caw_engine_pause (a 2 ms fade out, then the engine freezes: silence, every state held),
   caw_engine_resume (on from the frozen sample after a 2 ms fade in, the same bits once it has passed; with nothing
   paused, it plays from its step) and caw_engine_paused. Renders and exports are unchanged.
   56 (2026-12-09): a scheduled play start (docs/engine.md "Scheduled start"): caw_engine_play_at_time plays from a
   step at the first sample whose time on the MIDI clock (the one caw_engine_position_at reads) reaches a given time,
   silent before it in that callback; caw_engine_play_at_time_late reads how late the last one arrived. Nothing else
   changes.
   57 (2026-12-09): third-party plug-ins, Trusted (docs/engine.md "CLAP, VST3 and LV2 plug-in hosting"):
   caw_engine_scan_plugin (the static scan, never opens), caw_engine_load_plugin (a .clap file or .vst3 bundle under
   the user's trust: scanned, opened and every plug-in in it registered), caw_engine_unload_plugin and
   caw_engine_plugin_idle (the plug-in thread's control-thread pump). In an engine built without plug-in hosting
   they answer CAW_PLUGIN_ERROR_UNAVAILABLE. Nothing else changes.
   58 (2026-12-09): the export gap (docs/engine.md "Exports and the live engine's components"). An offline render's
   engine is made from the project JSON alone, so a native component loaded into the live engine was missing and the
   export failed ("not loaded"). New: caw_worker_pool_submit_render_with_engine and
   caw_worker_pool_submit_song_with_engine, as the calls without "_with_engine" plus the live engine and an allow-list
   of component ids: the render borrows those of the engine's loaded components (Trusted and Isolated, under the trust
   the user chose; never reopened; hosted plug-ins left out) that the list and the project name; and
   caw_engine_withhold_component, which stops the engine lending a component the user withdrew. Nothing else
   changes.
   59 (2026-12-10): caw_engine_load_plugin_expect, caw_engine_load_plugin with the SHA-256 the user's choice was
   made for: a plug-in file replaced between its scan and its load is refused before it runs. Nothing else
   changes.
   60 (2026-12-10): exports play hosted plug-ins (docs/engine.md "Exports and the live engine's components"). No
   signature changes; what the API 58 calls lend now includes plug-ins loaded with caw_engine_load_plugin, Trusted
   (the render's instances run in this process, on the loader's plug-in thread for their main-thread calls; the file
   stays open until the render ends, and caw_engine_unload_plugin of it is refused meanwhile) and Isolated (each render
   instance in a host of its own, under the exports' cap). caw_engine_withhold_component also takes a plug-in's id:
   the host must call it when the user Blocks a plug-in file (or changes or forgets its trust), and the allow-list
   names a plug-in's ids only while its file is trusted. A render playing a component or plug-in withheld meanwhile
   fails "not loaded" at its next 512-frame chunk. Nothing else changes.
   61 (2026-12-10): LV2 plug-ins (docs/engine.md "CLAP, VST3 and LV2 plug-in hosting"). New flag CAW_SCAN_LV2 for
   caw_engine_scan_plugin, caw_engine_scan_component, caw_engine_load_plugin and caw_engine_load_plugin_expect:
   the path is the plug-in's .lv2 bundle folder, its id "lv2." and the plug-in's URI. A plug-in's "sha256" (scan,
   load, the expected SHA-256 of caw_engine_load_plugin_expect, unload by SHA-256), every format, is now its
   identity (version 2): SHA-256 over the binary's, every library scanned with it and, for LV2, every Turtle file's
   SHA-256 (docs/engine.md), so a changed library or .ttl file asks again; a choice recorded for an API 57-60
   "sha256" (the binary's alone) no longer matches and is asked once more. The load JSON's plug-ins gain "vendor"
   (every format; "" when the plug-in names none). An engine built without LV2 answers CAW_PLUGIN_ERROR_UNAVAILABLE.
   Nothing else changes. */
#define CAW_API_VERSION 61
/* The component index that names a layer's native instrument rather than one of its "components". */
#define CAW_INSTRUMENT_INDEX 0xFFFFFFFFu
/* A component index with this bit (API version 22) names component (index & ~CAW_NOTE_COMPONENT) of the layer's
   "noteComponents" (per-note FX, #127). */
#define CAW_NOTE_COMPONENT 0x40000000u
/* A component index with this bit (API version 41) names MIDI effect (index & ~CAW_MIDI_COMPONENT) of the layer's
   "midiComponents". */
#define CAW_MIDI_COMPONENT 0x20000000u

typedef struct CawEngine CawEngine;

typedef struct CawMeters {
    float cpu;        /* smoothed share of the audio callback's time budget, 0..1+ */
    float peak_l;     /* peak since the last call */
    float peak_r;
    int32_t playing;
    int32_t overloaded; /* layers the engine muted because the device ran out of time */
    int64_t position;   /* samples into the project loop */
    int64_t loop_length;
} CawMeters;

typedef struct CawLayerMeter {
    float peak;      /* since the last call */
    float progress;  /* 0..1 through this layer's own loop */
    int32_t active;
    int32_t overloaded;
} CawLayerMeter;

/* One layer's meter with each side's peak (caw_engine_layer_meters, API version 25). */
typedef struct CawLayerMeterStereo {
    float peak;      /* the louder side's, since the last read */
    float peak_l;
    float peak_r;
    float progress;  /* 0..1 through this layer's own loop */
    int32_t active;
    int32_t overloaded;
} CawLayerMeterStereo;

enum { CAW_EXPORT_LOOP = 0, CAW_EXPORT_FREE = 1, CAW_EXPORT_ONESHOT = 2, CAW_EXPORT_WAVETABLE = 3 };

typedef struct CawRenderOptions {
    int32_t kind;         /* CAW_EXPORT_* */
    int32_t sample_rate;  /* 44100 or 48000 */
    int32_t float32;      /* 1 = 32-bit float, 0 = 24-bit PCM (wavetables are always float) */
    int32_t frames;       /* wavetable frames, 1..256 */
    double seconds;       /* free-length duration */
    const char* target;   /* one-shot: layer id; wavetable: a layer with a C++ instrument, or a built-in
                             instrument's id */
    const char* param;    /* wavetable: the parameter to sweep, or NULL */
} CawRenderOptions;

/* Workload identifiers shared by the app, project tools and native add-ons. */
enum {
    CAW_WORK_INTERACTIVE_AUDITION = 0,
    CAW_WORK_INTERACTIVE_PREVIEW = 1,
    CAW_WORK_BACKGROUND_GENERATION = 2,
    CAW_WORK_OFFLINE_RENDER = 3,
    CAW_WORK_IDLE = 4
};
enum {
    CAW_PRESSURE_NORMAL = 0,
    CAW_PRESSURE_BATTERY_SAVER = 1,
    CAW_PRESSURE_THERMAL_WARM = 2,
    CAW_PRESSURE_THERMAL_HOT = 3,
    CAW_PRESSURE_THERMAL_CRITICAL = 4,
    CAW_PRESSURE_UNKNOWN = 5
};

typedef struct CawHardwareProfile {
    uint16_t logical_cores;
    uint32_t memory_budget_mib;
    int32_t supports_simd;
    int32_t supports_gpu_compute;
} CawHardwareProfile;

typedef struct CawExecutionRequest {
    int32_t workload;
    int32_t pressure;
    int32_t foreground_busy;
    int32_t allow_gpu;
} CawExecutionRequest;

typedef struct CawExecutionPlan {
    uint16_t worker_threads;
    uint16_t max_concurrent_jobs;
    uint32_t preferred_batch_frames;
    int32_t latency_sensitive;
    int32_t use_simd;
    int32_t allow_gpu;
    int32_t yield_to_foreground;
} CawExecutionPlan;

CAW_API int32_t caw_api_version(void);

/* Strings returned by the engine are allocated; release them with caw_free. */
CAW_API void caw_free(char* s);

/* Engine for live playback. */
CAW_API CawEngine* caw_engine_create(int32_t sample_rate);
CAW_API void caw_engine_destroy(CawEngine* e);
/* Replaces the whole project (JSON, see docs/architecture.md). Unchanged layers keep playing; a changed instrument
   or chain crossfades in; a pattern that fails to parse keeps its last good version. Returns result JSON with one
   entry per pattern module ({"ok", "kind":"pattern", "error", "line", "col", "notes", ...; docs/engine.md}). */
CAW_API char* caw_engine_set_project(CawEngine* e, const char* project_json);
/* Native component loading is never implied by a successful build. The caller must pass an explicit
   per-component trust level (and per-file for plug-ins, caw_engine_load_plugin). Isolated runs it in the separate
   caw_plugin_host process beside the engine (a crash boundary, not a sandbox); it is refused with a message naming
   why where that host cannot run. */
enum { CAW_NATIVE_TRUST_BLOCKED = 0, CAW_NATIVE_TRUST_ISOLATED = 1, CAW_NATIVE_TRUST_TRUSTED = 2 };
CAW_API char* caw_engine_load_component(CawEngine* e, const char* library_path,
                                        const char* expected_component_id, int32_t trust_level);
/* The pre-load scan (API 37, docs/engine.md "Pre-load scan"). caw_engine_load_component scans the file before it
   opens it; a component that uses a capability it does not declare (its caw-component.json "capabilities", built
   into the binary) is refused with errorCode 11 (CAW_LOAD_ERROR_SCAN_BLOCKED) and a message naming it.
   CAW_LOAD_LEGACY_GRACE: the user trusted this exact file before 1.0.7 and it carries no declarations (a build
   from before them), so its undeclared capabilities load as warnings; it never excuses a malformed file, a
   dependency that is not a system library, invalid or tampered declarations, or a file that carries
   declarations. With the flag, legacy_sha256 must be the SHA-256 (64 hex digits) the app recorded for the file
   when the user trusted it: errorCode 3 without it, and errorCode 11 when the file's own hash differs (a rebuild
   or another file gets no grace). Without the flag legacy_sha256 is ignored (may be NULL). */
enum { CAW_LOAD_LEGACY_GRACE = 1u };
enum { CAW_LOAD_ERROR_SCAN_BLOCKED = 11 };
CAW_API char* caw_engine_load_component_ex(CawEngine* e, const char* library_path,
                                           const char* expected_component_id, int32_t trust_level, uint32_t flags,
                                           const char* legacy_sha256);
/* Scans a file without opening it, as the loader would (e may be NULL). expected_component_id (may be NULL)
   checks a caw-component.json beside the file against the declarations built in. flags: CAW_LOAD_LEGACY_GRACE
   (a preview: the grace as if the hash matched; compare "sha256" with the recorded one); or, for a third-party
   plug-in, CAW_SCAN_CLAP (library_path is its .clap file), CAW_SCAN_VST3 (its .vst3 bundle folder, or the
   legacy single .vst3 file on Windows) or CAW_SCAN_LV2 (its .lv2 bundle folder: the Turtle files are read with
   limits and the binary its manifest names is the one scanned), with no component id and no grace: the binary the bundle holds for
   this platform is found (Contents/<arch>/, never through a symbolic link), scanned with the bundle's other
   libraries there and weighed by the third-party profile, where only a malformed file, another format or
   platform, invalid declarations, writable and executable code, an executable stack or a library loaded from
   the plug-in's own folder that was not scanned block, and every other finding warns at most. A plug-in's "sha256"
   is its identity (API 61): SHA-256 over the binary's, every library scanned with it and every LV2 Turtle file's
   SHA-256 (docs/engine.md), what the user's choice is recorded for; "files" gives each file's own.
   CAW_SCAN_PLUGIN is CAW_SCAN_CLAP's old name. Returns JSON (free with caw_free; always valid UTF-8):
   {"ok","sha256","size","format" ("elf64","pe32+","unknown"),"arch","host" ("component","plugin"),
   "kind" ("component","clap","vst3","lv2"),"binary" (plug-ins only: the file scanned),"files" (plug-ins only: every
   file scanned, [{"file","ok","sha256","size","format","arch"}]),"verdict" ("clean","notice","warning",
   "blocked"),"reason","grace_applied","cached","manifest_checked","declarations" ("absent","valid","invalid"),
   "declared":[{"id","title","reason","sites"}],"blocked_by":[ids],"summary":{"imports","constructors",
   "tls_callbacks","component_entry"},"findings":[{"id" (a plain finding id: "internet","raw_syscall",
   "writable_code","wrong_platform",...),"file" (plug-ins only),"capability","title","kind","evidence",
   "strength" ("hint","certain"),"severity" ("notice","warning"),"declared","blocks"}]},
   or {"ok":false,"error"} (a plug-in path that names no single binary for this platform says why).
   Reads every file it scans in full: call it off the audio thread. */
enum { CAW_SCAN_CLAP = 2u, CAW_SCAN_PLUGIN = CAW_SCAN_CLAP, CAW_SCAN_VST3 = 4u, CAW_SCAN_LV2 = 8u };
CAW_API char* caw_engine_scan_component(CawEngine* e, const char* library_path, const char* expected_component_id,
                                        uint32_t flags);
CAW_API int32_t caw_engine_unload_component(CawEngine* e, const char* component_id);
/* Third-party CLAP, VST3 and LV2 plug-ins (API 57, LV2 61; docs/engine.md "CLAP, VST3 and LV2 plug-in hosting").
   flags name the format: CAW_SCAN_CLAP (path is the .clap file), CAW_SCAN_VST3 (the .vst3 bundle folder) or
   CAW_SCAN_LV2 (the .lv2 bundle folder), exactly one.
   caw_engine_scan_plugin is caw_engine_scan_component for a plug-in: the static scan only, nothing is opened; its
   JSON is that function's ("kind" is the plug-in format, "format" the binary's, "sha256", "verdict", "findings",
   ...). e may be NULL. */
CAW_API char* caw_engine_scan_plugin(CawEngine* e, const char* path, uint32_t flags);
/* Loads a plug-in file under the trust the user gave it (CAW_NATIVE_TRUST_*; there is no default): Blocked reads
   nothing; Isolated runs every plug-in of the file in caw_plugin_host (CAW_PLUGIN_ERROR_ISOLATION_UNAVAILABLE,
   with the reason, where that host cannot run); Trusted
   reads every file the plug-in loads through a handle kept open, scans those bytes with the third-party profile
   and refuses a blocking verdict before anything of the file runs, then opens it from the same handle and registers
   every plug-in in it under that trust, all or none. Ids: a CLAP plug-in's own id (refused in the org.caw.
   namespace or when already registered), a VST3 class's "vst3." and its class id in 32 hex digits, an LV2 plug-in's "lv2." and its URI (refused over 256
   bytes in all, or with a byte outside printable ASCII, a space, a quote, a backslash, '<' or '>'). A project names
   a plug-in by id like any component; its state is the component's "state"/"stateVersion". Returns JSON (free
   with caw_free): {"ok","error","errorCode" (CAW_PLUGIN_ERROR_*),"sha256","scan_verdict" ("clean","notice",
   "warning","blocked"),"plugins":[{"id","name","vendor" (API 61; may be ""),"role" ("instrument","effect","analyzer",
   "utility"),"format" ("clap","vst3","lv2"),"latency" (frames, once activated at the engine's rate)}],"skipped":[reasons]}. Off the audio
   thread: it reads the files in full. */
enum {
    CAW_PLUGIN_ERROR_NONE = 0,
    CAW_PLUGIN_ERROR_BLOCKED = 1,
    CAW_PLUGIN_ERROR_ISOLATION_UNAVAILABLE = 2,
    CAW_PLUGIN_ERROR_INVALID_ARGUMENT = 3,
    CAW_PLUGIN_ERROR_LOAD_FAILED = 4,
    CAW_PLUGIN_ERROR_DUPLICATE_ID = 10,
    CAW_PLUGIN_ERROR_SCAN_BLOCKED = 11,
    CAW_PLUGIN_ERROR_UNAVAILABLE = 12,  /* built without plug-in hosting (or VST3 or LV2 without its half) */
    CAW_PLUGIN_ERROR_RESERVED_ID = 13,
    CAW_PLUGIN_ERROR_IN_USE = 14,
    CAW_PLUGIN_ERROR_NOT_LOADED = 15,
    CAW_PLUGIN_ERROR_ALREADY_LOADED = 16,
    CAW_PLUGIN_ERROR_UNSAFE_DEPENDENCY = 17  /* a needed library is neither a system library nor one scanned in the bundle */
};
CAW_API char* caw_engine_load_plugin(CawEngine* e, const char* path, int32_t trust_level, uint32_t flags);
/* caw_engine_load_plugin for the file the user's choice was made for (API 59): `expected_sha256` (hex, any case;
   NULL or "" checks nothing) is the "sha256" (the identity, API 61) of the caw_engine_scan_plugin the choice was
   made on. A plug-in whose binary, libraries or Turtle now hash otherwise (replaced since that scan) is refused, Trusted or Isolated, before anything of it
   runs (CAW_PLUGIN_ERROR_LOAD_FAILED, "scan it again"). An app asking the user should use this one. */
CAW_API char* caw_engine_load_plugin_expect(CawEngine* e, const char* path, int32_t trust_level, uint32_t flags,
                                            const char* expected_sha256);
/* Removes every plug-in of a loaded file (by the path load was given, or its "sha256"), all or none:
   refused (CAW_PLUGIN_ERROR_IN_USE) while a project still plays one of them. JSON {"ok","error","errorCode",
   "removed":[ids]}; free with caw_free. caw_engine_unload_component never removes a plug-in. */
CAW_API char* caw_engine_unload_plugin(CawEngine* e, const char* path_or_sha256);
/* The plug-in thread's pump: call it on the control thread every 50-100 ms while plug-ins are loaded. It runs each
   live plug-in's idle work and, when one reported a new latency, works out the delay compensation again. Returns
   how many plug-ins' latency changed, or -1 without plug-in hosting. */
CAW_API int32_t caw_engine_plugin_idle(CawEngine* e);
/* A rebuild of a loaded component, from a new file (the same path would return the old library).
   It replaces the old build, and every chain using it switches to it, crossfaded, keeping each
   instance's values, bypass and (if the new build accepts it) state. JSON as for load. */
CAW_API char* caw_engine_reload_component(CawEngine* e, const char* library_path, const char* expected_component_id,
                                          int32_t trust_level);
/* The loaded native components' descriptors as JSON (free with caw_free):
   {"ok":true,"components":[{"id","name","version","role","latency_frames","tail_frames" (null =
   infinite),"max_state_bytes","custom_ui_id","domains" (["whole","per_channel","per_voice","per_note"], the ones
   declared),"capabilities" (["notes_in","midi_in","events_out","sample_assets","needs_transport","export_clap"]),
   "cpu_class" ("unspecified","light","medium","heavy"),"ports":[{"id","type","input","layout","channels",
   "summing"}],"parameters":[{"id","name","unit","default","min","max","step","curve",
   "smoothing_frames","automatable","modulatable","midi_mappable","choices":[...]}],
   "ui_controls":[{"id","label","parameter_id","kind","min","max"}]}]} */
CAW_API char* caw_engine_components(CawEngine* e);
/* A playing native component's parameter: component `index` (0-based) of a layer's "components"
   chain, or of "master_components" when layer_id is NULL or empty; CAW_INSTRUMENT_INDEX: the layer's
   "instrument". It ramps over the parameter's
   smoothing. 1 on success, 0 if there is no such component or parameter, or value is not finite. */
CAW_API int32_t caw_engine_set_component_param(CawEngine* e, const char* layer_id, uint32_t index,
                                               const char* param_id, double value);
/* Bypasses (bypass != 0) or brings back component `index` of the chain, crossfaded over 5 ms; a
   bypassed component is not run. 1 on success, 0 if there is no such component. */
CAW_API int32_t caw_engine_set_component_bypass(CawEngine* e, const char* layer_id, uint32_t index, int32_t bypass);
/* Live display data (API version 6, #173): copies the latest block of floats component `index` published for
   its UI (addressed as in caw_engine_set_component_param: NULL or empty layer_id is the master chain,
   CAW_INSTRUMENT_INDEX the layer's instrument) into out, at most max floats. Returns the count copied; 0 when
   the component publishes nothing (yet) or the engine is busy with a project update (call again next frame);
   -1 when there is no such component. Never blocks and never allocates; call it from the UI thread as often as
   the screen refreshes (components publish about 60 times a second). Each component's float layout is in
   docs/engine.md ("Display data"). */
CAW_API int32_t caw_engine_component_display(CawEngine* e, const char* layer_id, uint32_t index, float* out,
                                             int32_t max);
/* Per-slot auto gain (API version 39): on != 0 puts a trim after effect `index` (addressed as in
   caw_engine_set_component_param; not the instrument or per-note FX) that matches its output's short-term loudness
   to its input's, so it can be compared with its bypass by ear: K-weighted, a 3 s equivalent window, the trim moving
   slowly, clamped to +-24 dB and held while either side is below -70 LUFS; it starts from 0 dB at each Play, so a
   render repeats, and a render plays it exactly when the project's entry says "auto_gain": true. A bypassed effect
   plays its input untrimmed. A later project update sets it again from the entry. 1 on success, 0 if there is no
   such effect. */
CAW_API int32_t caw_engine_set_component_auto_gain(CawEngine* e, const char* layer_id, uint32_t index, int32_t on);
/* The trim auto gain applies after effect `index` now, in dB (0 while off), into *trim_db (may be NULL). Returns 1,
   0 when the engine is busy with a project update (call again; never blocks) or -1 when there is no such effect. */
CAW_API int32_t caw_engine_component_auto_gain(CawEngine* e, const char* layer_id, uint32_t index, float* trim_db);
/* An effect slot's output meter (API version 39), for a device's footer. */
typedef struct CawSlotMeter {
    float peak_l;     /* each side's peak (linear) of what the slot passes on since the last read */
    float peak_r;
    int32_t clipped;  /* 1: a sample went over full scale (|x| > 1) since the last read */
} CawSlotMeter;
/* Reads and resets slot `index`'s meter (addressed as in caw_engine_set_component_param; CAW_INSTRUMENT_INDEX the
   instrument; not per-note FX): what it passes on, after its auto gain and bypass. Lock-free on the audio side; 1,
   0 when the engine is busy with a project update (out is zeroed; call again) or -1 when there is no such slot. */
CAW_API int32_t caw_engine_component_meter(CawEngine* e, const char* layer_id, uint32_t index, CawSlotMeter* out);
/* An effect slot's cost (API version 44), for a device's header. Versioned: the caller sets struct_size to
   sizeof(CawSlotCost) (or an older size); the engine writes only the fields that size covers, and fields are only
   ever appended. */
typedef struct CawSlotCost {
    uint32_t struct_size;
    float cpu_share;          /* the slot's smoothed share of real time (0.01 = 1 % of one core); -1 until measured */
    uint32_t latency_frames;  /* the latency it reports now (0 while bypassed), which the chain compensates */
    float latency_ms;         /* the same in milliseconds at the engine's rate */
    int32_t armed;            /* 1: it plays its armed (near-zero-delay) version now: the header's badge */
} CawSlotCost;
/* Reads slot `index`'s cost (addressed as in caw_engine_set_component_param; CAW_INSTRUMENT_INDEX the instrument;
   not per-note FX). The first read starts the measuring: the audio thread then times each slot of the chain (a clock
   pair per slot in one block of four, no allocation) until 2 s pass with no read, so cpu_share is -1 on the first read; poll it
   a few times a second while the header shows. 1, 0 when the engine is busy with a project update (call again;
   never blocks) or -1 when there is no such slot. */
CAW_API int32_t caw_engine_component_cost(CawEngine* e, const char* layer_id, uint32_t index, CawSlotCost* out);
/* Each component's state as it saves it now, as JSON (free with caw_free):
   {"ok":true,"components":[{"index","ok","version","state" (base64)}]} (the layer's instrument has
   index CAW_INSTRUMENT_INDEX). Store "state" and
   "version" (as "state_version") in the project's entry so a reload or an export starts from it. */
CAW_API char* caw_engine_component_states(CawEngine* e, const char* layer_id);
/* A new saved state for a playing component (API version 14), addressed as in caw_engine_set_component_param:
   [size] bytes at [data] (0: an empty state) as save_state would write them, at state [version]. The convolver
   (org.caw.convolver) also takes a WAV file's bytes as its state: its impulse response (checked as untrusted, at
   most 10 s). The flagship (org.caw.synth.flagship) takes its User wavetable: an import ("CWTI", a frame split,
   a WAV's bytes) or its saved form ("CWT1"), laid out in docs/engine.md; no new function, the same version. The component's chain is rebuilt off the audio thread with every component's current values and
   states, this one's replaced, and crossfaded in. Returns 1, or 0 (nothing changes) when there is no such component
   or it refuses the state. It can take a while (a WAV decoded, a chain prepared): call it off the UI thread. Store
   the state in the project's entry as well ("state", base64, and "state_version") so a reload starts from it. */
CAW_API int32_t caw_engine_set_component_state(CawEngine* e, const char* layer_id, uint32_t index, const uint8_t* data,
                                               int32_t size, uint32_t version);
/* A send while it plays (API version 9; API 36: into a track or a feedback send as well): send `index` (0-based)
   of the layer's project "sends" gets `level`
   (linear gain 0..3.981, +12 dB), pre-fader (pre != 0: after the layer's effects, before its volume and pan) or
   post-fader, and mute; the level glides over 5 ms. 1 on success, 0 if the layer has no such send. A later
   project update sets the values it names again, so write the new values into the project too. */
CAW_API int32_t caw_engine_set_send(CawEngine* e, const char* layer_id, uint32_t index, double level, int32_t pre,
                                    int32_t mute);
/* Project modulation (API version 19, #161). A knob of a running modulator (its project "id"), ramped like a
   component's; bypass (its outputs hold 0); a link's amount (-1..1 of its target's travel) while it plays, as during
   a ring drag. 1 on success, 0 for an unknown modulator, parameter or link. A later project update sets the values
   it names again, so write the new values into the project too. */
CAW_API int32_t caw_engine_set_modulator_param(CawEngine* e, const char* modulator_id, const char* param, double value);
CAW_API int32_t caw_engine_set_modulator_bypass(CawEngine* e, const char* modulator_id, int32_t bypass);
CAW_API int32_t caw_engine_set_modulation_amount(CawEngine* e, uint32_t link_id, double amount);
/* A modulator's outputs (0..1 each) at the last audio chunk, at most `max` into out: the count, 0 while the
   engine is busy with a project update (never waits; a UI polls it every frame), -1 for an unknown modulator. */
CAW_API int32_t caw_engine_modulator_outputs(CawEngine* e, const char* modulator_id, float* out, int32_t max);
/* Link `link_id`'s target's summed offset (normalized travel, every link into that target together) at the last
   chunk, into *out: 1, or 0 for an unknown link or while busy. */
CAW_API int32_t caw_engine_modulation_offset(CawEngine* e, uint32_t link_id, float* out);
/* Per-note FX (API version 22, #127): what a layer's per-note slots are doing. Set struct_size to
   sizeof(CawNoteFxStats) first; fields past a smaller struct_size are not written. 1 on success, 0 when the layer
   has no per-note FX or the engine is busy with a project update (it never waits; a UI polls it). */
typedef struct CawNoteFxStats {
    uint32_t struct_size;
    uint32_t voices;       /* the layer's "noteVoices" */
    uint32_t budget;       /* slots notes may hold now: Eco min(voices, 4), Normal voices, High min(voices, 16) */
    uint32_t active;       /* slots holding a note (held, released or ringing out) */
    uint32_t active_mask;  /* bit k: slot k holds a note */
    uint32_t overflowing;  /* 1 while the overflow chain runs (notes past the budget, sharing one chain) */
    uint32_t overflowed;   /* notes that went to the overflow chain since the per-note FX started */
    uint32_t stolen;       /* released or ringing slots handed to a new note */
} CawNoteFxStats;
CAW_API int32_t caw_engine_note_fx_stats(CawEngine* e, const char* layer_id, CawNoteFxStats* out);
/* Track and master volume: linear gain 0..3.981 (+12 dB; more is held there). Pan -1..1. */
CAW_API void caw_engine_set_layer_mix(CawEngine* e, const char* layer_id, double volume, double pan, int32_t mute,
                                      int32_t solo);
CAW_API int32_t caw_engine_set_master(CawEngine* e, double volume);
/* A VCA group's fader (linear gain 0..3.981, +12 dB; more is held there), mute and solo while it plays (API version
   47): 1 when set (the audio thread reads it from its next callback), 0 when the project has no group `group_id`. A
   later project update sets the values it names again. */
CAW_API int32_t caw_engine_set_vca(CawEngine* e, const char* group_id, double volume, int32_t mute, int32_t solo);
/* Note previews: a held note on a layer's instrument, heard through the layer's effects and mix (mute and solo
   apply), while playing or stopped; stopped, the transport stays where it is. `id` is the caller's handle: a second
   note on with the same id ends the first. Pitch is a MIDI note number (fractions allowed), velocity 0..1. Only a
   layer that plays a pattern, or has a native instrument, can preview; a native instrument gets them as note
   events with their own note ids (a MIDI keyboard plays through these too). note_pitch glides a held preview to a new pitch without a new attack. */
CAW_API int32_t caw_engine_note_on(CawEngine* e, const char* layer_id, int32_t id, double pitch, double velocity);
CAW_API int32_t caw_engine_note_pitch(CawEngine* e, int32_t id, double pitch);
CAW_API int32_t caw_engine_note_off(CawEngine* e, int32_t id);
CAW_API int32_t caw_engine_notes_off(CawEngine* e);
/* API 40: caw_engine_play, _play_at, _play_count_in, _play_count_in_bars and caw_engine_stop (and the other live
   controls that queue a command: the version history) return 1 when the command reached the audio thread's queue, 0
   when it stayed full (audio stalled; nothing changed) or for a null engine. */
CAW_API int32_t caw_engine_play(CawEngine* e);
/* Plays from `step` sixteenth steps into the project loop (fractions allowed), so a pause resumes where it stopped,
   on the same beat even if the tempo changed meanwhile; outside the loop (or not finite) it starts at 0. It fades in
   over 10 ms. Notes that began before it are not heard, and a module's trig fires at its next pass, not here. */
CAW_API int32_t caw_engine_play_at(CawEngine* e, double step);
/* Clicks `beats` (0..64) beats at the tempo, accented on each bar, then plays from `step` as caw_engine_play_at does
   (API 31: its beats are the ticks, 1/den notes, of the time signature and tempo where `step` is),
   on the sample after the last beat; previews play during it. While playing, or with 0 beats, it is play_at. A stop
   during the count-in cancels it. */
CAW_API int32_t caw_engine_play_count_in(CawEngine* e, double step, int32_t beats);
/* API 31: the count-in in bars (0..16): `bars` whole bars of the signature where `step` is, each its `num` ticks (1/den
   notes) at the tempo there, so it starts on an accent (a 6/8 bar is six eighth-note clicks); then as play_at. */
CAW_API int32_t caw_engine_play_count_in_bars(CawEngine* e, double step, int32_t bars);
/* API 35 (#244). The live output's last stage, in the device callback after the mix (renders, exports, freezes and
   stems never run it): CAW_OUTPUT_MONO plays both sides as their mean (a listening check), CAW_OUTPUT_LIMITER a
   gentle zero-latency peak limiter (no effect below -4 dBFS, the output kept under -1 dBFS; non-finite samples
   silenced). The flags OR together; 0 turns both off. An engine starts with CAW_OUTPUT_LIMITER. Any thread. */
#define CAW_OUTPUT_LIMITER 1
#define CAW_OUTPUT_MONO 2
CAW_API void caw_engine_set_output_safety(CawEngine* e, int32_t flags);
/* The flags caw_engine_set_output_safety last set (CAW_OUTPUT_LIMITER on a new engine; 0 for a null engine). */
CAW_API int32_t caw_engine_output_safety(CawEngine* e);
/* The metronome (on != 0): a short click on every beat (API 31: each tick of the time signatures, a 1/den note, on the
   tempo map) while playing, accented on the bar, mixed before the safety
   limiter. Off by default; offline renders never click. */
CAW_API int32_t caw_engine_set_metronome(CawEngine* e, int32_t on);
/* Ends every knob touch (a parameter set while playing overrides its lane until the next play), so the lanes rule
   again at once: the host's automation Touch mode calls it when a written control is let go. */
CAW_API int32_t caw_engine_release_touches(CawEngine* e);
/* API 56, a scheduled start (docs/engine.md "Scheduled start"): plays from `step` (as caw_engine_play_at: sixteenth
   steps into the project loop, a step past 0 fading in over 10 ms) at the first sample whose time on the MIDI clock
   (caw_midi_clock_ns: each callback's start, smoothed over the callbacks; without the output latency) is at or after
   `time_ns`, the frames left worked out again at each callback so drift and skipped callbacks move the frame, not the
   time. Silent until then (previews and ringing tails still sound, as in a count-in). On a steady clock and a time on
   a whole sample, caw_engine_position_at(e, time_ns) then reads the step's frame. A time already reached when the
   audio thread takes it starts at once (caw_engine_play_at_time_late says how late). While playing, the transport
   first stops there as caw_engine_stop does, then waits; while paused, the pause ends silently first; behind a jump
   still fading, the jump never lands. A caw_engine_stop, _pause, _play, _play_at, count-in or another scheduled start
   before the time cancels it. An engine updated offline takes it as a Play at once. 1 when queued, 0 when the queue
   stayed full or for a null engine. */
CAW_API int32_t caw_engine_play_at_time(CawEngine* e, double step, int64_t time_ns);
/* API 56: how late, in ns, the last caw_engine_play_at_time sent was when the audio thread took it, or when a stall
   made it late (0: on time); -1 before the audio thread has taken that one (or when its queue was full), or for a null
   engine. */
CAW_API int64_t caw_engine_play_at_time_late(CawEngine* e);
/* API 55: the transport stops at the next callback's first sample and its position stays there (the next
   caw_engine_play_at from that step goes on from it); notes are released and instruments and effects ring out at full
   level. While tracks play ahead (caw_engine_set_play_ahead) the song fades out over 3 ms first, and the position
   goes back to where the Stop came. A Stop while paused ends the pause silently: nothing frozen sounds again. */
CAW_API int32_t caw_engine_stop(CawEngine* e);
/* API 55, Pause: at the next callback the output fades out over 2 ms and the engine freezes there: nothing in the
   song runs (instruments, effects, modulators, play-ahead's rings and the position hold), the output is silence (the
   test tone and the sample preview still sound) and the meters fall to zero; CawMeters.playing reads 0 and
   caw_engine_paused 1. Commands still apply (an edit is heard from the resume); a preview's note on is dropped
   while frozen, and so are a MIDI device's notes on. MIDI out's notes end and its clock stops (Continue at the
   resume). A pause during a count-in cancels it; while not playing it does nothing. 1 when queued, 0 when the queue
   stayed full. */
CAW_API int32_t caw_engine_pause(CawEngine* e);
/* API 55: resumes a pause from its frozen sample with a 2 ms fade in, after which the output has the same bits as
   if never paused. With nothing paused (a pause the engine did not take, or one a Stop ended), it plays from `step`
   as caw_engine_play_at; while playing, nothing. 1 when queued, 0 when the queue stayed full. */
CAW_API int32_t caw_engine_resume(CawEngine* e, double step);
/* API 55: 1 while the engine is frozen by a pause (as of its last callback), else 0. */
CAW_API int32_t caw_engine_paused(CawEngine* e);
/* The tempo map and time signatures (API version 31). Positions are in beats (quarter notes) from the song start;
   tempo is BPM in quarter notes per minute. A point with ramp != 0 makes the tempo go linearly in BPM over beats from
   the previous point to it; otherwise the tempo steps there. A signature from `beat` (on a bar line of the one before
   it; the first at beat 0) has num (1..32) beats of 1/den notes (den 1, 2, 4, 8, 16 or 32) a bar. Each call checks
   its list (sorted here; 1..4096 points, BPM 1..999, the first at beat 0; 1..1024 signatures) and returns 0, or 1 with
   nothing changed; the engine builds the map off the audio thread and swaps it in through its command queue. They
   replace the project's until the next project update, which sets "tempo_map" and "time_signatures" again.
   caw_engine_set_bpm replaces the tempo map with one point. */
typedef struct CawTempoPoint {
    double beat;
    double bpm;
    int32_t ramp;
} CawTempoPoint;
typedef struct CawTimeSig {
    double beat;
    int32_t num;
    int32_t den;
} CawTimeSig;
CAW_API int32_t caw_engine_set_tempo_map(CawEngine* e, const CawTempoPoint* points, int32_t count);
CAW_API int32_t caw_engine_set_time_signatures(CawEngine* e, const CawTimeSig* sigs, int32_t count);
CAW_API int32_t caw_engine_set_bpm(CawEngine* e, double bpm);
/* Where the transport is: its sample into the song, and that as beats, seconds, the tempo there, and the 0-based
   bar, the beat within it (quarter notes) and the signature from the time signatures. Set struct_size to
   sizeof(CawPosition) first. 0 on success, 1 no engine, 2 struct_size too small. Any thread but the audio thread. */
typedef struct CawPosition {
    uint32_t struct_size;
    int32_t playing;
    int64_t frame;
    double beat;
    double seconds;
    double bpm;
    int64_t bar;
    double beat_in_bar;
    int32_t num;
    int32_t den;
} CawPosition;
CAW_API int32_t caw_engine_position(CawEngine* e, CawPosition* out);
CAW_API int32_t caw_engine_clear_overload(CawEngine* e);
/* API 51: overload shedding on (1, a new engine's default) or off (0). Off, no layer is muted for load, and turning
   it off brings every shed layer back (a shedding reset). Any thread; never blocks. */
CAW_API void caw_engine_set_shedding(CawEngine* e, int32_t on);
/* Layers shed since the engine was made (the telemetry's dropouts), how many came back on their own, and how many
   are shed now (as CawMeters.overloaded). Any thread; never blocks. API version 26. */
typedef struct CawSheddingStats {
    int64_t shed;
    int64_t restored;
    int32_t muted_now;
} CawSheddingStats;
CAW_API void caw_engine_shedding_stats(CawEngine* e, CawSheddingStats* out);
CAW_API void caw_engine_meters(CawEngine* e, CawMeters* out);
CAW_API int32_t caw_engine_layer_meter(CawEngine* e, int32_t layer_index, CawLayerMeter* out);
/* The same, with each side's sample peak since the last read in *peak_l and *peak_r (either may be NULL); the
   meter's peak is the louder of the two. Either call resets both sides. API version 5. */
CAW_API int32_t caw_engine_layer_meter_stereo(CawEngine* e, int32_t layer_index, CawLayerMeter* out, float* peak_l,
                                              float* peak_r);
/* Every project layer's meter at once, as caw_engine_layer_meter_stereo reads one (and resets it): the first
   min(count, capacity) layers go into out[0..]. Returns the project's layer count (0 for a NULL engine), so a
   caller with too small an array can grow it; out may be NULL with capacity 0. API version 25. */
CAW_API int32_t caw_engine_layer_meters(CawEngine* e, CawLayerMeterStereo* out, int32_t capacity);
/* Latest n (<= 1024) output samples of a layer (by project index), the audition (CAW_SCOPE_AUDITION) or the
   master (CAW_SCOPE_MASTER). */
#define CAW_SCOPE_MASTER (-1)
#define CAW_SCOPE_AUDITION (-2)
CAW_API int32_t caw_engine_scope(CawEngine* e, int32_t layer_index, float* out, int32_t n);
/* For hosts that drive the audio themselves (plugin, tests). Real-time safe. */
CAW_API void caw_engine_process(CawEngine* e, float* left, float* right, int32_t frames);

/* Audio output through the platform's device. Returns 0 on success. */
CAW_API int32_t caw_audio_start(CawEngine* e, char* error, int32_t error_len);
CAW_API void caw_audio_stop(CawEngine* e);

/* Offline export to a WAV file. progress gets 0..1000; set *cancel non-zero to stop. Returns 0 on success. */
CAW_API int32_t caw_render(const char* project_json, const CawRenderOptions* options, const char* out_path,
                           int32_t* progress, int32_t* cancel, char* error, int32_t error_len);

/* MIDI files for note patterns. caw_pattern_from_midi reads a Standard MIDI File (format 0 or 1) or a MIDI 2.0 Clip
   File and returns JSON {"ok":..., "error":..., "pattern":"<pattern module text>"}; free it with caw_free.
   caw_pattern_export writes a pattern module (its source text) to out_path: format 0 = Standard MIDI File (.mid),
   1 = MIDI 2.0 Clip File (.midi2). bpm 20..400, beats_per_bar 1..16. Returns 0 on success. */
enum { CAW_MIDI_SMF = 0, CAW_MIDI_CLIP = 1 };
CAW_API char* caw_pattern_from_midi(const uint8_t* data, int32_t size);
CAW_API int32_t caw_pattern_export(const char* pattern_source, double bpm, int32_t beats_per_bar, int32_t format,
                                   const char* out_path, char* error, int32_t error_len);
/* API version 31: caw_pattern_from_midi's JSON also has "tempo_map" ([{"beat", "bpm", "ramp": false}], from the
   file's tempo events; 120 BPM until the first) and "time_signatures" ([{"bar", "beat", "num", "den"}]; 4/4 until the
   first; changes off a bar line left out). caw_pattern_export_song writes a pattern with a tempo map and signatures
   (as caw_engine_set_tempo_map and caw_engine_set_time_signatures take them; NULL and 0 for 120 BPM or 4/4): a tempo
   and a meter event at each change; a ramp becomes a tempo event every 1/16 note, each keeping that stretch's
   length (MIDI files have no ramps). The pattern's bars are counted at the first signature. Returns 0 on success. */
CAW_API int32_t caw_pattern_export_song(const char* pattern_source, const CawTempoPoint* points, int32_t point_count,
                                        const CawTimeSig* sigs, int32_t sig_count, int32_t format,
                                        const char* out_path, char* error, int32_t error_len);


/* Pure workload policy shared by the app and add-ons. Hosts supply observed capabilities;
   this does not query OS APIs, start workers, or alter the real-time audio callback. */
CAW_API int32_t caw_execution_plan(const CawHardwareProfile* hardware, const CawExecutionRequest* request,
                                   CawExecutionPlan* out);
CAW_API int32_t caw_hardware_profile_detect(CawHardwareProfile* out);

/* Native non-real-time job execution. Job handles own their results until caw_job_release. */
typedef struct CawWorkerPool CawWorkerPool;
typedef struct CawJob CawJob;
enum { CAW_JOB_BACKGROUND = 0, CAW_JOB_OFFLINE = 1, CAW_JOB_FOREGROUND = 2 };
enum { CAW_JOB_QUEUED = 0, CAW_JOB_RUNNING = 1, CAW_JOB_SUCCEEDED = 2, CAW_JOB_FAILED = 3, CAW_JOB_CANCELLED = 4 };
typedef struct CawJobStatus { uint32_t struct_size; int32_t state; int32_t progress; int32_t result_code; } CawJobStatus;
CAW_API CawWorkerPool* caw_worker_pool_create(uint32_t max_workers);
CAW_API void caw_worker_pool_destroy(CawWorkerPool* pool);
CAW_API int32_t caw_worker_pool_apply(CawWorkerPool* pool, const CawExecutionRequest* request, CawExecutionPlan* out);
CAW_API CawJob* caw_worker_pool_submit_project(CawWorkerPool* pool, CawEngine* engine, const char* project_json,
                                                int32_t priority);
CAW_API CawJob* caw_worker_pool_submit_render(CawWorkerPool* pool, const char* project_json,
                                               const CawRenderOptions* options, const char* out_path,
                                               int32_t priority);
/* Set status->struct_size to sizeof(CawJobStatus) before calling. */
/* Blocks the calling thread until terminal; never call on the audio callback or UI thread.
   timeout_ms == UINT32_MAX waits indefinitely; returns 0 complete, 2 timeout, 1 invalid handle, 3 wait error. */
CAW_API int32_t caw_job_wait(CawJob* job, uint32_t timeout_ms);
CAW_API int32_t caw_job_get_status(CawJob* job, CawJobStatus* out);
CAW_API char* caw_job_result(CawJob* job);
CAW_API char* caw_job_error(CawJob* job);
/* Cancels queued jobs; a running render is interruptible, a running project update finishes. */
CAW_API void caw_job_cancel(CawJob* job);
CAW_API void caw_job_release(CawJob* job);
CAW_API void caw_worker_pool_wait_idle(CawWorkerPool* pool);

/* Component testing suite (#163): renders one C++ effect offline (never on the audio thread, no
   device) with a test signal and returns its measurements as JSON. The request is JSON, e.g.
   {"component":{"id":"org.caw.drive","params":{"drive":8}},"signal":{"type":"sine","frequency":1000}};
   a built library needs "library"; its trust is [trust_level] (CAW_NATIVE_TRUST_*: the user's own choice for that
   library), and a request naming a "trust" is refused. "write_wav"/"write_input_wav" are plain file names written
   inside [output_dir] (NULL: no files) and a WAV test signal's "path" a plain name inside [input_dir] (NULL: none).
   Keys of the request and the result: docs/engine.md, "Component testing". The result always has
   "ok" and "error". Blocks the caller for the render; call it from a worker, never the UI or audio
   thread. Free the result with caw_free. */
CAW_API char* caw_component_test(const char* request_json, int32_t trust_level, const char* output_dir,
                                 const char* input_dir);

/* Sample-pack maker (#164): renders an instrument (and an optional effect chain) offline over a grid of
   notes x velocities x parameter steps, each a note held then released until its tail is quiet, and writes
   named WAV files (16/24-bit PCM or 32-bit float, smpl chunk with root note and optional loop), a manifest
   JSON and optionally SFZ files, all directly inside the request's "output_dir". Request and result keys:
   docs/engine.md, "Sample packs". trust_level (CAW_NATIVE_TRUST_*) applies to every library the request
   names; only TRUSTED loads one, and a "trust" key in the request is refused. progress gets 0..1000 and a
   non-zero *cancel stops it (either may be NULL). Blocks the caller for the whole render: call it from a
   worker, never the UI or audio thread. The result always has "ok" and "error"; free it with caw_free. */
CAW_API char* caw_sample_pack_render(const char* request_json, int32_t trust_level, int32_t* progress,
                                     int32_t* cancel);

/* The retired synths (org.caw.synth.morph, org.caw.bass, org.caw.synth.acid, org.caw.synth.basic) are Flagship
   presets. For an instrument entry {"id": ..., "params": {...}} returns {"ok": true, "migrated": bool, "id": ...,
   "params": {...}} and, when migrated, "preset" (its name) and "lanes" ({old knob: Flagship knob} for automation
   lanes; a knob not listed has no Flagship knob in its units). Another entry comes back with "migrated": false,
   and, when it names a "preset", that preset's values under its own params (an unknown preset: "ok": false).
   Needs no engine; free with caw_free. The engine migrates a project it is given too. */
CAW_API char* caw_migrate_instrument(const char* entry_json);

/* Merged effect devices (API version 38): for an effect entry {"id": ..., "params": {...}, "preset": ...} returns
   {"ok": true, "migrated": bool, "id", "params": {...}, "renamed": {old: new}, "dropped": [old...],
   "keeps_state": bool}. An old id becomes its merged device (its "variant" set, parameters moved); an FX rack's or
   multiband rack's children that are old ids become theirs ("<slot>_fx", "<slot>.variant", "<slot>.<param>" and
   the routes' destinations). Move an automation lane or modulation link on a "renamed" parameter to its new name
   and drop one on a "dropped" parameter; any other keeps its target. "keeps_state" false: drop the entry's saved
   state. A "preset" (the entry's own id's) is applied first, the entry's own params winning. Another entry comes
   back with "migrated": false. Needs no engine; free with caw_free. The engine migrates a project it is given too. */
CAW_API char* caw_migrate_component(const char* entry_json);

/* Drums (API version 11; docs/engine.md "Drums"). Pure functions: no engine needed; free each result with caw_free.
   caw_drums_info: the instrument's layout as JSON: {"ok", "banks", "pads_per_bank", "pads", "parameters", "globals",
   "layers": [{"id", "name", "params": [suffix]}], "types": [name], "sounds": [{"name", "type", "description",
   "params": {suffix: value}}], "kits": [{"name", "preset", "description", "pads": {pad: sound}}], "samples": [built-in
   sample names], "gm": [{"note", "name", "pad"}], "display": {offsets}}. A sound's params are a pad's values
   ("body_freq"); prefix them with the pad ("a1_") to set them.
   caw_drums_randomize: a random (current_json NULL or with no "params") or mutated sound of drum `type` (an index of
   "types"; -1 keeps the current sound's type) for pad `pad` (0 = A1 .. 63 = D16): the same type, seed, amount and
   current values always give the same result. amount 0..1 is how far each knob moves toward its random target
   (a fresh sound uses 1 when amount is 0); every drawn knob stays inside the type's range (a random kick is still a
   kick). current_json: {"params": {id: value}} with ids prefixed for that pad or bare suffixes. Returns {"ok",
   "type", "pad", "params": {"a1_...": value}} with every one of the pad's parameters.
   caw_drums_explode: for a Drums instrument entry ({"id", "params", "samples"}), one track per used pad:
   {"ok", "tracks": [{"pad", "name", "notes": [key] | "other" | "all" | {"channel": n}, "choke", "instrument":
   {"id", "params", "samples"}}], "kit": {the kit effects' values}}: each track's instrument plays that pad's sound
   alone (Single mode, pad A1); the caller moves the pad's notes to it. */
CAW_API char* caw_drums_info(void);
CAW_API char* caw_drums_randomize(int32_t type, uint32_t seed, double amount, int32_t pad, const char* current_json);
CAW_API char* caw_drums_explode(const char* entry_json);

/* Rook's kit builders (API version 46; docs/engine.md "Drums", Kits). Pure functions: no engine needed (render_pad
   writes the file it is given); free each result with caw_free.
   caw_drums_kit_build: a whole kit of `kind` (0 Synth, 1 Produced, 2 Acoustic) in `style` (an index of caw_drums_info's
   "builders" list for the kind), from `seed`, tuned to `key` (0 = C .. 11 = B, natural minor; -1 leaves it), an
   Acoustic kit's pads laid out for e-drum `map` (0 General MIDI, 1 Roland V-Drums, 2 Alesis). Returns {"ok", "name",
   "description", "params": {id: value}}: every value the kit moves from the defaults (an entry's whole "params").
   The same arguments always give the same kit.
   caw_drums_kit_tool: request {"tool", "entry": {"params"}, ...} -> {"ok", "params"} (the entry's new "params"):
   "mutate" (amount, seed: every Layers pad a little), "tune_to_key" (key), "match_loudness", "layer" (pad, sound:
   a library sound's layers the pad lacks join it), "finish" (chain, pad; pad -1: the kit's bus), "map" (map: an
   Acoustic kit's pads again), "render_pad" (pad, path: the pad rendered to a mono WAV at path, its layers off and its
   sample on; adds "path", "frames" and "sample": {"slot", "path"} for the entry's samples). */
CAW_API char* caw_drums_kit_build(int32_t kind, int32_t style, uint32_t seed, int32_t key, int32_t map);
CAW_API char* caw_drums_kit_tool(const char* request_json);

/* Sound quality, for the device's budget: Eco lowers oversampling, caps unison copies at 4, halves display
   updates and thins the built-in reverbs; High raises oversampling where a built-in has it. Takes effect at
   the next block (settings that size memory, such as oversampling, at the next project update). */
#define CAW_QUALITY_ECO 0
#define CAW_QUALITY_NORMAL 1
#define CAW_QUALITY_HIGH 2
CAW_API void caw_engine_set_quality(CawEngine* e, int32_t quality);
CAW_API int32_t caw_engine_quality(CawEngine* e);

/* Play-ahead (API 49, docs/engine.md "Play-ahead"): a track nobody touches (no sends or keys into it, no keys out of
   it, built-in components only, no MIDI out, per-note FX or modulation of its components, not previewed, armed or
   muted) is rendered up to 300 ms ahead on a dedicated thread, and the callback mixes it from a ring with the
   same bits. An edit or a note aimed at it, a mute or solo, sends it back live once the ring has played out (the
   edit then lands); Play, Stop, a seek, a tempo or loop change drop every ring at once. An underrun (the thread fell
   behind) fades the track out over 5 ms and back in live, and it stays live. Off on a new engine; any thread. */
typedef struct CawAheadStats {
    int32_t tracks;        /* tracks ahead now */
    uint64_t underruns;    /* since the engine was made */
    uint64_t drops;        /* rings dropped by Play, Stop, a seek, a tempo or loop change */
    uint64_t work_ns;      /* the ahead thread's render time ... */
    uint64_t work_frames;  /* ... for this many frames, summed over the tracks */
} CawAheadStats;
CAW_API void caw_engine_set_play_ahead(CawEngine* e, int32_t on);
CAW_API int32_t caw_engine_play_ahead(CawEngine* e);
CAW_API int32_t caw_engine_play_ahead_stats(CawEngine* e, CawAheadStats* out);  /* 0 for a null engine or out */
/* API 50: the app's intent on a layer. HOLD brings it back live (its ring plays out, then it is live with the same
   bits) and keeps it live while held; holds are counted, and each RELEASE ends one (the 3 s before it may go ahead
   again count from the last release). EDIT is a one-shot touch, for an edit about to be sent. Holds are kept by layer
   id: one for a layer not in the project yet, or with no slot yet, applies when it gets one. 1 for any layer id, 0
   for a null engine or id or an unknown intent. Any thread, never waiting for a project update; recorded with
   play-ahead off too. */
#define CAW_AHEAD_RELEASE 0
#define CAW_AHEAD_HOLD 1
#define CAW_AHEAD_EDIT 2
CAW_API int32_t caw_engine_play_ahead_intent(CawEngine* e, const char* layer_id, int32_t intent);
/* API 52: the same for one device of the layer (`component` as caw_engine_set_component_param takes it). A layer playing
   ahead alone stays ahead: HOLD keeps that device's stage and those after it near the playhead (its edits land within
   a few tens of ms; the instrument and the devices before it keep the ring's depth), EDIT does so for 3 s. On a layer
   that plays ahead only with others (a group), and for a per-note component, it is the layer's intent. Returns as
   caw_engine_play_ahead_intent. */
CAW_API int32_t caw_engine_play_ahead_device_intent(CawEngine* e, const char* layer_id, uint32_t component, int32_t intent);
/* API 54: play-ahead's memory budget, in MiB (256 on a new engine): its 32 rings' 300 ms depth (kept whatever the
   budget: about 3.7 MB at 48 kHz) and, with what is left, each ring's history behind the playhead (at most 20 s; a
   jump back inside it plays on with nothing rendered again). Any thread but the audio callback, playing or not: the
   new arrays are made on the calling thread, each ring takes its own in at a callback while no track plays from it
   (the next callback for a ring not in use; when its track goes back live otherwise), and the arrays replaced are
   freed off the audio thread (by this call, a meter read or a project update). Pages are written only as tracks play
   ahead. caw_engine_play_ahead_memory fills `out` (0 for a null engine or out). */
typedef struct CawAheadMemory {
    uint64_t budget_bytes;    /* the budget in force */
    uint64_t history_frames;  /* each ring's history under it (0 before play-ahead is first on) */
    uint64_t ring_bytes;      /* every ring's arrays now, allocated */
    uint64_t used_bytes;      /* ... of which written: what play-ahead holds in memory now */
} CawAheadMemory;
CAW_API void caw_engine_set_play_ahead_memory(CawEngine* e, uint32_t mib);
CAW_API int32_t caw_engine_play_ahead_memory(CawEngine* e, CawAheadMemory* out);

/* The device buffer: Auto uses a larger one (about 21 ms) while not recording and the smallest the device
   gives while recording; Low latency always the smallest; Battery
   always the larger, on the power-saving path. A running device reopens when the size changes (a short gap). */
#define CAW_BUFFER_AUTO 0
#define CAW_BUFFER_LOW_LATENCY 1
#define CAW_BUFFER_BATTERY 2
CAW_API void caw_audio_set_buffer_mode(CawEngine* e, int32_t mode, int32_t recording);
/* The device's callback size in frames while it runs (0 when stopped or unknown). */
CAW_API int32_t caw_audio_buffer_frames(CawEngine* e);
/* API version 26. Behind the app ([background] != 0) the AAudio output's buffer size is raised to the stream's
   capacity (more latency, fewer dropouts while Android schedules a background app less), and 0 restores the size
   it had; no reopen. Call it only while nothing monitors the input. Returns the buffer size now in frames (0 where
   the backend has no such size, or nothing runs); caw_audio_latency reports the new latency. */
CAW_API int32_t caw_audio_set_background(CawEngine* e, int32_t background);
/* API version 45. The platform's thermal state (CAW_PRESSURE_*). Since 1.1.2 nothing acts on it: the platform
   throttles, and the load stabilizer that followed it is retired (off unless the environment has
   CAW_LOAD_STABILIZER=1 when the device opens, a hidden switch for comparison). Kept across reopens; any thread. */
CAW_API void caw_audio_set_thermal(CawEngine* e, int32_t pressure);
/* API version 34 (#236). The AAudio output's buffer sized automatically, as Oboe's LatencyTuner does: call it from
   the control side about once a second while the device runs. A new stream (an open, a reroute) starts at
   [start_frames] (the size remembered for this kind of output; 0: two bursts), rounded to whole bursts between two
   bursts and the stream's capacity; each rise of the stream's underrun count adds a burst; 60 s without one takes a
   burst off, never back to a size that underran on this stream. Behind the app (caw_audio_set_background) it waits.
   That full tuning only where the output opened without a size (Low latency, Auto while recording); a fixed size
   (Auto's and Battery's 1024 frames, a chosen size) only grows since 1.1.2: from the size its stream opened with, a burst at each
   underrun, never below it, and the call returns 0 (no size to keep for the output). Otherwise it returns the
   buffer size now in frames (0 where the backend has no such size, or nothing runs). Never calls into the audio
   thread; AAudioStream_setBufferSizeInFrames needs no reopen. */
CAW_API int32_t caw_audio_tune_buffer(CawEngine* e, int32_t start_frames);

/* API version 10. The playback devices the platform's audio backend lists, as JSON: {"backend": name,
   "exclusive": whether this backend takes an exclusive-mode request (WASAPI, AAudio), "devices": [{"name",
   "id": the backend's id as text ("" where it has none worth keeping; WASAPI's endpoint id tells two identical
   interfaces apart), "default": bool, "rates": [native sample rates; 0 means any], "exclusive_rates": [rates
   offered in exclusive mode]}]}. AAudio lists only the system default (Android routes it). Opens and closes the backend, so it can take
   tens of milliseconds: call it off the UI thread, never from the audio thread. Free with caw_free. */
CAW_API char* caw_audio_devices(void);
/* How the device opens: on the playback device whose "id" (caw_audio_devices) is [device_id], else the one named
   [device_name] (both NULL or empty: the system default; one not found also opens the default; AAudio always
   opens the default, which Android routes), with a callback of [period_frames] frames (16..8192; 0: as the buffer
   mode chooses; AAudio on Android 11 and older ignores it), and [flags]. CAW_AUDIO_EXCLUSIVE asks for exclusive
   mode (AAudio's exclusive sharing, its MMAP path where the phone has one; WASAPI exclusive), falling back to
   shared when the device refuses. A running device reopens with the new choice (a short gap, under a lock: call it
   off the UI thread). When the choice does not open, the system default opens shared at its own size instead.
   Returns 0 (running as chosen, or not running), 2 (running on the default instead: caw_audio_status has
   "fallback" and why) or 1 (the device was running and nothing reopened: it is closed). The same choice again
   returns 0 or 2 as it runs. caw_audio_start falls back the same way and returns 0. */
#define CAW_AUDIO_EXCLUSIVE 1
CAW_API int32_t caw_audio_configure(CawEngine* e, const char* device_id, const char* device_name,
                                    int32_t period_frames, int32_t flags);
/* The device as it runs, as JSON: {"running", "backend", "device", "device_id", "sample_rate", "period_frames"
   (the callback size the device gave), "periods", "exclusive", "low_latency", "modes_read_back", "fallback",
   "fallback_reason"} and the request ("requested_device", "requested_device_id", "requested_frames",
   "exclusive_requested"); with no device running, {"running": false} and the request. On AAudio "exclusive" and
   "low_latency" (the fast path) are read from the stream at open ("modes_read_back": true; a later reroute may
   change them); on WASAPI "exclusive" is what opened (it refuses rather than share); elsewhere they are what was
   asked. Since 1.1.2 also (0 off AAudio) "buffer_frames", "burst_frames" and "capacity_frames" (the stream's queue,
   burst and capacity), "mmap" (AAudioStream_isMMapUsed: 1, 0, -1 unknown), "path" ("mmap", "fast": AudioFlinger's
   fast mixer, "normal": its normal mixer, no real-time callback; "" off AAudio) and "fast_path_retry" ("" none,
   "granted" or "refused": a low-latency open on the normal mixer is opened once more). Free with caw_free. */
CAW_API char* caw_audio_status(CawEngine* e);
/* API version 23. How late the running device is, as JSON: {"running", "sample_rate" (the engine's), "output":
   {"running", "frames" (engine frames from a sample leaving the engine to the speaker), "ms", "source", "device_id"},
   "input": the same for the microphone (to the engine reading it; miniaudio's duplex ring buffer included), running
   only while input is open}. "source": "timestamp" (AAudio: AAudioStream_getTimestamp's presentation or capture
   time against the frames written or read, read now), "buffers" (every queued period: WASAPI, ALSA, PulseAudio,
   or AAudio before its first timestamp) or "none". "device_id": AAudio's routed device (AudioDeviceInfo.getId()
   on Android), 0 elsewhere. "kind": the endpoint's link where the backend says ("bluetooth", "bluetoothLe", "usb",
   "hdmi", "wired", "builtIn", "remote"; WASAPI's bus and form factor), else "unknown". A Bluetooth or other link may add delay no backend reports: the app keeps a
   per-device offset on top. Takes the device lock: call it off the audio thread. Free with caw_free. */
CAW_API char* caw_audio_latency(CawEngine* e);
/* The audio thread and the mix pool (API 24; free with caw_free), JSON: "callback_cpu" (the core the callback ran on,
   sampled every 8 callbacks since 2026-12-09, every 32 before; -1 unknown or no device), "core_kind" ("big", "little", "other" when every core is one
   kind, "unknown"), "clock_khz" and "max_khz" (that core's clock now and its top, -1 where unreadable),
   "hint" (an Android performance hint session covers the callback and the workers), "mmcss" (the callback is in
   MMCSS "Pro Audio", Windows), "callback_tuning" and "worker_tuning" (what the platform granted: "priority",
   "realtime", "fast_cores", "mmcss", "no_power_throttling"), "workers", "active_workers" (those Auto lets take
   work), "wait_share" (the callback's averaged wait for workers, as a share of its budget), "offload" (2026-12-09,
   additive: the little-core offload, docs/engine.md "Audio threads": "state" "off", "trial", "on" or "wait",
   "callbacks", "trials", "kept", "stops", "steals", "late", "gain", "little_share", "worker_fast_share", "serial_load"),
   "cores", "fast_cores",
   "hybrid" and "core_source" ("cpu_capacity", "cpuinfo_max_freq", "EfficiencyClass", "none"), and "ahead" (play-ahead's
   thread: "mode" "throughput", "callback" or "fast", "running", then "policy", "priority", "nice", "tuning", "cpu",
   "core_kind", "clock_khz", "max_khz", "batches", "fast_share"). Reads the clock from
   the system: call it every second or so, not per frame. */
CAW_API char* caw_audio_threads(CawEngine* e);
/* The metronome's (and count-in's) click: [volume] 0..1 (1 the default) and its CAW_CLICK_* sound. */
#define CAW_CLICK_CLASSIC 0
#define CAW_CLICK_WOOD 1
#define CAW_CLICK_TICK 2
CAW_API void caw_engine_set_metronome_sound(CawEngine* e, double volume, int32_t sound);
/* A test tone: [seconds] (up to 10) of a 440 Hz sine at -12 dBFS, mixed after the master volume and the transport's
   fades and before the safety limiter, whether or not the song plays, with 10 ms fades; 0 ends one early.
   caw_engine_test_tone_sounding says whether one is asked for or still sounds (as the audio thread last saw it);
   opening or closing the device drops it. */
CAW_API void caw_engine_test_tone(CawEngine* e, double seconds);
CAW_API int32_t caw_engine_test_tone_sounding(CawEngine* e);

/* Live loudness and correlation meters (API version 12, roadmap 2.6), read from the UI at 10 Hz or more. The
   master's loudness is measured on what the device plays (after the master chain and the safety limiter, the test
   tone included) per ITU-R BS.1770-5 (11/2023) and EBU Tech 3341 V4 (11/2023): K-weighted,
   left and right weighted 1. Momentary is the last 400 ms, short-term the last 3 s (both ungated), integrated the
   gated loudness (400 ms blocks every 100 ms, the -70 LUFS absolute gate and the relative gate 10 LU below) since
   the last Play or caw_engine_loudness_reset. True peak is 4x oversampled with BS.1770-5 Annex 2's interpolating
   filter (2x at 96 kHz, none from 192 kHz). A value with no reading yet, or of silence, is CAW_METER_NONE. */
#define CAW_METER_NONE (-200.0f)
typedef struct CawLoudness {
    float momentary_lufs;
    float short_term_lufs;
    float integrated_lufs;
    float momentary_max_lufs;   /* the loudest since the last reset (EBU Mode's maxima) */
    float short_term_max_lufs;
    float true_peak_l_dbtp;     /* each side's true peak since the last read */
    float true_peak_r_dbtp;
    float true_peak_max_dbtp;   /* the louder side's, since the last reset */
    float correlation;          /* the master's stereo correlation: 1 mono, 0 unrelated or silent, -1 opposite */
    float integrated_seconds;   /* audio the integrated loudness has measured */
} CawLoudness;
CAW_API void caw_engine_loudness(CawEngine* e, CawLoudness* out);
/* Starts the integrated loudness, the maxima and the true-peak maximum again (Play does this too). */
CAW_API void caw_engine_loudness_reset(CawEngine* e);
/* A project layer's stereo correlation (a track or a folder bus, of what it sends on after volume and pan),
   over about 300 ms: 1 identical sides, 0 unrelated or silent, -1 opposite. 1 on success, 0 if layer_index is not a
   project layer. */
CAW_API int32_t caw_engine_layer_correlation(CawEngine* e, int32_t layer_index, float* out);
/* API version 15. MIDI from devices (USB, Bluetooth, Windows ports), into a track's instrument at the frame it was
   played. Messages are queued (1,024 at most between two audio callbacks; more are dropped and counted) and the
   audio thread plays each one a callback (plus the options' delay) after its time, so the spacing between messages
   is kept as played; one that comes later than that plays at the start of the next callback.
   The clock: monotonic nanoseconds (steady_clock: CLOCK_MONOTONIC on Android and Linux, the same clock as Android's
   System.nanoTime and so MidiReceiver timestamps; QueryPerformanceCounter on Windows). */
CAW_API int64_t caw_midi_clock_ns(void);
/* [count] UMP words for [layer_id]'s instrument, all at [time_ns] on that clock (0 or less: now). MIDI 2.0 Channel
   Voice messages (type 4) and MIDI 1.0 Channel Voice ones (type 2, upscaled to MIDI 2.0 as the UMP specification's
   translation does) play; utility (JR timestamps), system, SysEx and data messages are skipped by their length.
   Returns the messages queued. Any thread but the audio callback's. */
CAW_API int32_t caw_engine_midi_ump(CawEngine* e, const char* layer_id, const uint32_t* words, int32_t count,
                                    int64_t time_ns);
/* The same for a MIDI 1.0 byte stream (running status within the call; real-time bytes, system messages and SysEx
   skipped), converted to MIDI 2.0 at the edge, in group 0. */
CAW_API int32_t caw_engine_midi_bytes(CawEngine* e, const char* layer_id, const uint8_t* bytes, int32_t count,
                                      int64_t time_ns);
/* What the instrument hears: a Note On holds a note (a preview, with the device's key and channel, so Stop's fade
   and mute end it too, but not caw_engine_notes_off, which ends the app's own previews); its Note Off ends it, or
   the sustain pedal (CC 64) holds it until the pedal is up;
   Poly Pressure and MIDI 2.0 per-note pitch reach that note; Pitch Bend becomes the pitch of the channel's notes
   (bend_range semitones); Channel Pressure the pressure of the channel's notes; CC 120 and 123 end the channel's
   notes. Every Control Change, Program Change and Channel Pressure also reaches the instrument as itself (a MIDI
   event, MIDI 2.0 words, note id 0). With CAW_MIDI_MPE, channel 1 is the master (its bend and pressure apply to
   every note, its bend over bend_range) and channels 2..16 each carry one note (their bend over note_bend_range,
   their CC 74 the note's timbre). note_bend_range is also a MIDI 2.0 per-note pitch bend's range. */
#define CAW_MIDI_MPE 1
CAW_API void caw_engine_set_midi_options(CawEngine* e, int32_t flags, double bend_range, double note_bend_range,
                                         double delay_ms);
/* Ends every device note on [layer_id] (NULL or empty: on every track) and forgets their channels' bend and pedal,
   at the next callback: a device was unplugged with keys down. */
CAW_API void caw_engine_midi_release(CawEngine* e, const char* layer_id);
/* Device messages dropped since the engine was made (a full queue). */
CAW_API int64_t caw_engine_midi_dropped(CawEngine* e);
/* The transport position (samples into the project loop, not wrapped at its end) the audio thread renders at
   [time_ns] on the MIDI clock, worked out from the last callback's start; -1 while stopped. Recording places a
   played note with it. */
CAW_API int64_t caw_engine_position_at(CawEngine* e, int64_t time_ns);

/* ---- API version 47: MIDI out and the MIDI clock (docs/engine.md "MIDI out and clock"). ----
   A MIDI-out layer ("midiOut" in the project JSON: "port" 0..15, "channel" 1..16, optional "program" 0..127 sent at
   each Play and when it changes, optional "bend_range" 1..48 semitones, default 2; no instrument, components,
   noteComponents, midiComponents or sends with it) plays its pattern notes, clips, previews and device MIDI as MIDI
   1.0: note on/off (velocity's top 7 bits), a note's own pitch as the channel's pitch bend over bend_range (the last
   note's wins), poly pressure, timbre as CC 74, and device CCs, program changes (with bank select), channel pressure
   and pitch bend on its channel. Every sounding key gets its note-off on Stop, Play (a locate), a loop restart of the
   pattern, mute, removal and a port or channel change. Offline renders send nothing.
   The audio thread queues each message with the time it should reach its port, on caw_midi_clock_ns's clock:
   the callback's start, smoothed over the callbacks by a delay-locked loop on the frames played (so a wake-up's
   jitter stays out) + its frame / sample rate + the output latency (the platform stores it at every device open
   and reopen, status poll and caw_audio_latency read) + the mix's latency compensation and master chain delay + the
   port's offset. Nothing is queued until a sender attaches (caw_engine_set_midi_out_active); a platform sender (one
   thread at a time; never the audio thread) drains them and sends each at its time: Android's MidiReceiver.send(msg,
   offset, count, timestamp) takes the time as is; a sender without timestamps waits for it. The queue holds 8,192
   messages. A message that starts something (note-on, controller, program, tick, Start, Continue, Song Position)
   takes at most 1,024 places a callback, never the last 2,048, and is left out of a drain once more than 250 ms
   late; one that ends something (note-off, the bend back to the centre, Stop) may use the reserve and is always
   handed out. A layer's chunk keeps room for every sounding key's off the same way. Dropped ones are counted. */
typedef struct CawMidiOutEvent {
    int64_t time_ns;      /* when it should reach the port, on caw_midi_clock_ns's clock */
    uint8_t port;         /* 0..15 */
    uint8_t size;         /* 1..3 bytes in data */
    uint8_t data[3];      /* a MIDI 1.0 channel or system message (never SysEx) */
    uint8_t reserved[3];
} CawMidiOutEvent;
/* A sender attaches (on != 0: from now on messages are queued, starting from an empty queue) or goes (0: nothing is
   queued; ending a port's notes on detach is the sender's). Off on a new engine. */
CAW_API void caw_engine_set_midi_out_active(CawEngine* e, int32_t on);
/* Up to [capacity] queued messages, oldest first, into [out]; returns the count (0: none, or bad arguments). */
CAW_API int32_t caw_engine_midi_out_drain(CawEngine* e, CawMidiOutEvent* out, int32_t capacity);
/* Messages dropped since the engine was made (a full queue, or more than a callback's share). */
CAW_API int64_t caw_engine_midi_out_dropped(CawEngine* e);
/* A port's own offset in nanoseconds (-1 s..+1 s; a cable, a synth's or a wireless link's delay), added to every
   message for it, clock included. 0 by default. */
CAW_API void caw_engine_set_midi_out_port(CawEngine* e, int32_t port, int64_t offset_ns);
/* MIDI clock out on the ports whose bits are set in [port_mask] (bit k: port k; 0: off): while playing, 24 ticks a
   quarter note at their exact times on the tempo map (tempo changes and ramps followed); Play from the song start
   sends Start; Play from elsewhere sends Song Position Pointer (the next whole sixteenth, at most 16,383) and
   Continue, then no tick until that sixteenth (per MIDI 1.0 the first tick after them is that position); a Play
   while running (a locate) sends Stop first; Stop sends Stop; the song or loop range wrapping sends Stop and Start
   (or the loop start's position and Continue). A port added while playing starts at the next Play. */
CAW_API void caw_engine_set_midi_clock_out(CawEngine* e, int32_t port_mask);
/* Following an incoming MIDI clock (on != 0). While on, caw_engine_midi_clock_in's Start plays from the start,
   Continue from the last Song Position Pointer, Stop stops, a Song Position Pointer while running plays from there,
   and the ticks' tempo becomes the live tempo: a constant tempo, set every sixteenth while it moves by more than
   0.01 BPM, keeping the beat and the held notes. The project's tempo map is not changed: project updates and
   caw_engine_set_tempo_map keep it for when following stops, which puts it back. The engine has no play-at-a-time:
   a Start begins at the next audio callback, up to one callback (plus the output latency) after the byte came. */
CAW_API void caw_engine_set_midi_clock_follow(CawEngine* e, int32_t on);
/* [count] incoming bytes, all at [time_ns] on caw_midi_clock_ns's clock (0 or less: now): 0xF8 tick, 0xFA, 0xFB, 0xFC
   and 0xF2 with its two data bytes (real-time bytes may come between them); everything else is skipped. Separate from
   caw_engine_midi_bytes (which skips real-time bytes). Returns the messages recognised. Any thread but the audio
   callback's. */
CAW_API int32_t caw_engine_midi_clock_in(CawEngine* e, const uint8_t* bytes, int32_t count, int64_t time_ns);
/* The incoming clock's tempo (a least-squares fit over its last 48 ticks, robust to jitter), 0 until 12 ticks have
   come, after a gap of a second, or while following is off. */
CAW_API double caw_engine_midi_clock_in_bpm(CawEngine* e);
/* ---- end of API version 47's MIDI out and clock ---- */

/* ---- API version 48: the platform MIDI-out sender (docs/engine.md "MIDI senders (API 48)"). ----
   One sender per process drains one engine's MIDI-out queue (caw_engine_midi_out_drain is then the sender's: don't
   drain it elsewhere), holds each message until its time and sends it to the device its port is open on; a message
   for a port with no device is dropped. Windows: a native thread waits for each time on QueryPerformanceCounter
   (caw_midi_clock_ns is steady_clock, which reads it) and sends through WinMM's midiOutShortMsg. Android: the app's
   Kotlin thread opens the devices (MidiInputPort) and takes the due messages through JNI (com.kmandevr.caw.
   MidiOutNative), sending each with MidiInputPort.send and its time as the timestamp (the same clock as
   System.nanoTime). Elsewhere there is no sender: caw_midi_out_start returns 0 and caw_midi_out_devices "[]".
   Any thread but the audio callback's. */
/* Attaches the sender to [e] (caw_engine_set_midi_out_active(e, 1): its queue starts empty). 1 on success or when
   already attached to [e]; 0 with no engine or no sender on this platform. Another engine attached is detached first,
   as caw_midi_out_stop does (its owner may be gone). */
CAW_API int32_t caw_midi_out_start(CawEngine* e);
/* Detaches it: the engine queues nothing more, messages not yet sent are dropped, and CC 123 (All Notes Off) goes on every
   channel each port carried, timed just after the last message handed out for that port (so a receiver that holds
   messages until their timestamps plays it after them). Windows waits for its thread to send them. caw_engine_destroy does this
   for its own engine. */
CAW_API void caw_midi_out_stop(void);
/* The devices a port can send to, as JSON (caw_free): Windows, WinMM's output ports in its order, ["name", ...] (a
   repeated name gets " 2", " 3"); "[]" elsewhere (Android lists its devices in the app). */
CAW_API char* caw_midi_out_devices(void);
/* Opens device [device_index] (caw_midi_out_devices' order) for [port] (0..15), closing what the port had (with
   CC 123 on the channels it used). 1 on success, 0 on failure or where the platform opens devices itself. */
CAW_API int32_t caw_midi_out_open(int32_t port, int32_t device_index);
/* Closes [port]'s device, after CC 123 on each channel the port used. */
CAW_API void caw_midi_out_close(int32_t port);
/* Messages the sender dropped: no room to hold them (the engine's own drops are caw_engine_midi_out_dropped). */
CAW_API int64_t caw_midi_out_dropped(void);
/* ---- end of API version 48's MIDI senders ---- */

/* Song renders for the Export sheet (API version 15, roadmap 0.3, 6.4, 6.5): the mix and aligned stems (a file per
   track and per folder bus: what it sends to its parent or the master, after its effects, volume and pan) over the
   song, the loop range, a time selection or each region, with a tail (none, seconds, or until silent), peak or
   loudness (BS.1770-5) normalisation, 16/24-bit PCM (TPDF dither at 16) or 32-bit float, and names from a pattern.
   One engine pass per range renders every file of it, so they start on the same frame and have the same length.
   request_json is described in docs/engine.md ("Song renders"); every file goes into its existing "out_dir". The
   result is JSON {"ok", "error", "files":[{"path", "name", "kind", "layer", "region", "frames", "gain_db",
   "peak_db", "lufs"}]}; free it with caw_free. progress gets 0..1000 and a non-zero *cancel stops it (either may be
   NULL); on failure or cancel no file of the request is left. Blocks the caller for the whole render: call it from
   a worker, never the UI or audio thread. caw_worker_pool_submit_song runs it as a cancellable job whose
   caw_job_result is that JSON (caw_job_error the message when it fails). */
CAW_API char* caw_render_song(const char* project_json, const char* request_json, int32_t* progress, int32_t* cancel);
CAW_API CawJob* caw_worker_pool_submit_song(CawWorkerPool* pool, const char* project_json, const char* request_json,
                                            int32_t priority);
/* API 58: caw_worker_pool_submit_render and caw_worker_pool_submit_song with the live engine (NULL: the plain calls)
   and an allow-list: component_ids, component_count (0..1024 ids, each 1..256 bytes; NULL with 0; otherwise the call
   returns NULL) names the components the host counts as loaded and trusted for this project (C.A.W: those its trust
   store allows for their current sources; never a Blocked one). When the job starts it takes, of the engine's loaded
   native components, those the list names and the project uses, as they are then (Trusted ones in this process,
   Isolated ones each instance in its own host, as in playback, counted against an export cap of their own; nothing is
   opened again and no trust changes); any other component fails the render with "not loaded". The job never keeps
   the engine: caw_engine_destroy does not wait for it, and a job that starts after the engine's destruction began
   renders with built-ins only. Trusted libraries stay loaded until the render ends; meanwhile
   caw_engine_unload_component of one of them returns 0, as while a project uses it. Since API 60 hosted plug-ins
   (caw_engine_load_plugin) are lent the same way: a Trusted plug-in's file stays open until the render ends
   (caw_engine_unload_plugin of it is refused meanwhile, CAW_PLUGIN_ERROR_IN_USE), an Isolated one runs each render
   instance in a host of its own. */
CAW_API CawJob* caw_worker_pool_submit_render_with_engine(CawWorkerPool* pool, CawEngine* engine,
                                                          const char* const* component_ids, int32_t component_count,
                                                          const char* project_json, const CawRenderOptions* options,
                                                          const char* out_path, int32_t priority);
CAW_API CawJob* caw_worker_pool_submit_song_with_engine(CawWorkerPool* pool, CawEngine* engine,
                                                        const char* const* component_ids, int32_t component_count,
                                                        const char* project_json, const char* request_json,
                                                        int32_t priority);
/* API 58: the user withdrew loaded component component_id (Blocked it, or changed or forgot its trust; since API 60
   also a hosted plug-in's id, for each plug-in of a file the user Blocked). It is never
   lent again (a job that starts later fails "not loaded" even if its allow-list names it), and a render that borrowed
   it before makes no new instance of it (its next build fails "not loaded"); since API 60 a render already playing it
   stops at its next 512-frame chunk and fails "not loaded" too. The live engine keeps it loaded for
   the instances its project plays; a load of it again (replace) makes it lendable. Unloading a component withdraws
   it the same way (and so does caw_engine_unload_plugin). Returns 1 when a loaded component or plug-in has that id,
   else 0. */
CAW_API int32_t caw_engine_withhold_component(CawEngine* e, const char* component_id);

/* ---- API version 18 (WP-J; docs/engine.md "Audio assets", "Audio clips", "Sampler", "Audio input and recording").
   Audio assets: files decoded (WAV, FLAC, MP3: miniaudio's dr_wav, dr_flac, dr_mp3) and resampled to the engine's
   rate once, shared by every clip and sampler zone that names the same path, within a memory budget (1 GiB by
   default; the least recently used asset nothing plays is dropped first). Decoding a long file takes a while: call
   these from a worker isolate, never the UI or audio thread.
   caw_asset_load: {"ok", "error", "path", "frames", "channels" (1 or 2), "sample_rate" (the engine's), "source_rate",
   "source_channels", "source_frames", "seconds", "bytes"}. Free with caw_free. */
CAW_API char* caw_asset_load(CawEngine* e, const char* path);
/* Waveform overview: [buckets] (1..65536) equal parts of [start_seconds, end_seconds) of the asset's channel
   (0 or 1; 1 on a mono file reads 0), each a (min, max) pair into out_min_max (2 * buckets floats). Loads the file if
   it isn't loaded. Returns the buckets written, or -1 when the file can't be loaded. */
CAW_API int32_t caw_asset_peaks(CawEngine* e, const char* path, double start_seconds, double end_seconds,
                                int32_t buckets, int32_t channel, float* out_min_max);
/* API 32 (docs/engine.md "Tempo detection and slices"). Both load the file as caw_asset_load does (a worker
   isolate) and take an options JSON (NULL for the defaults; at most 4096 bytes; a value out of range fails with an
   error naming it). Free the result with caw_free.
   caw_asset_tempo: options {"min_bpm" 30..300 (70), "max_bpm" (180; above min_bpm, at most 4 times it),
   "start_seconds", "end_seconds" (0: the file's end; at most 600 s are read)}. Result {"ok", "error", "bpm" (null
   when unsure: ask the user), "confidence" 0..1, "onsets", "candidates": [{"bpm", "score"}] (best first)}. */
CAW_API char* caw_asset_tempo(CawEngine* e, const char* path, const char* options_json);
/* caw_asset_slices: options {"sensitivity" 0..1 (0.5; higher finds more), "start_seconds", "end_seconds" (0: the
   file's end; the range at most 600 s), "min_gap_seconds" 0.005..2 (0.05), "max_slices" 1..256 (64)}. Result {"ok",
   "error", "seconds" (the range's length), "slices": [{"seconds" (from the file's start), "frame" (at the file's own
   rate), "strength" 0..1}]}: transient starts in time order, the strongest max_slices kept; none within 5 ms of the range's start. */
CAW_API char* caw_asset_slices(CawEngine* e, const char* path, const char* options_json);
/* API 33 (docs/engine.md "The sample preview and key estimate"). caw_asset_key loads the file as caw_asset_load does
   (a worker isolate) and takes options {"start_seconds", "end_seconds"} (NULL for the whole file; at most 600 s are
   read). Result {"ok", "error", "sure" (false: no clear key; show none), "tonic" 0..11 (0 = C), "mode" ("major" or
   "minor"), "name" ("A minor"), "confidence" 0..1, "chroma": [12 values, the largest 1], "candidates": [{"tonic",
   "mode", "score"}] (the best five)}: an estimate, never metadata. Free with caw_free. */
CAW_API char* caw_asset_key(CawEngine* e, const char* path, const char* options_json);
/* The preview voice: one file at a time, mixed after the master's volume and the transport's fades and before the
   safety limiter, playing or stopped (as the test tone). caw_engine_preview_sample loads the file and, for a
   "stretch_ratio" other than 1 (0.25..4: output length over the file's; a file over 60 s plays at its own speed),
   renders it stretched with the clips' Signalsmith path on the calling thread (a worker isolate), then starts it:
   options {"start_seconds" (in the file), "stretch_ratio", "sync" ("now", "beat" or "bar": while the song plays it
   starts on the next beat or bar; stopped, at once), "loop" (bool), "volume" 0..1, "layer" (a track's id: the preview
   joins that track after its instrument, so its inserts, volume and pan shape it; stopped, the track is woken as a
   monitoring one; while the track is muted or soloed out, or for an unknown id, it goes to the master as without)};
   a start, stop or seek crossfades over 256 samples. Result {"ok", "error", "seconds" (the file's), "stretch_ratio"
   (what plays), "channels", "layer" (true: the id named a track), "seq" (this start's number, as _state's seq reads
   once it plays)}; free with caw_free. _stop fades it out; _seek moves it to [seconds] of the file (a scrub); _volume 0..1 (0.8 at first)
   is read by the audio thread. _state fills a CawSamplePreviewState as of the last callback (0; -1 for NULL). Any
   thread but the audio thread; never blocks on it. */
typedef struct CawSamplePreviewState {
    int32_t playing;  /* a preview sounds or waits for its beat */
    int32_t waiting;  /* waits for the song's next beat or bar */
    int32_t through;  /* it went through a track's effects in the last callback */
    double seconds;   /* where it plays, in seconds of the file */
    double length;    /* the file's length in seconds */
    int64_t seq;      /* which start plays: each caw_engine_preview_sample counts one up */
} CawSamplePreviewState;
CAW_API char* caw_engine_preview_sample(CawEngine* e, const char* path, const char* options_json);
CAW_API void caw_engine_preview_sample_stop(CawEngine* e);
CAW_API void caw_engine_preview_sample_seek(CawEngine* e, double seconds);
CAW_API void caw_engine_preview_sample_volume(CawEngine* e, double volume);
CAW_API int32_t caw_engine_preview_sample_state(CawEngine* e, CawSamplePreviewState* out);
/* The store: {"bytes", "budget", "count", "assets": [{"path", "rate", "bytes", "in_use"}]}. Free with caw_free. */
CAW_API char* caw_asset_store_status(void);
CAW_API void caw_asset_store_set_budget(int64_t bytes);
/* Drops every asset nothing plays (a project closed). */
CAW_API void caw_asset_store_purge(void);
/* SFZ for org.caw.sampler (docs/engine.md "SFZ support"). Import: {"ok", "error", "zones" (count), "warnings":
   [text], "state": the sampler's state JSON ({"zones": [...]}, sample paths made absolute)}; put the state in the
   instrument entry's "state" (base64) or give it to caw_engine_set_component_state. Export: writes [sfz_path]
   from a state JSON, sample paths relative to its folder where they are inside it; copy_samples copies every
   sample into a "samples" folder beside it first. {"ok", "error", "files": [paths]}. Free with caw_free. */
CAW_API char* caw_sfz_import(const char* sfz_path);
CAW_API char* caw_sfz_export(const char* state_json, const char* sfz_path, int32_t copy_samples);
/* API 43, the sampler's tools (docs/engine.md "Sampler tools"). Each loads files as caw_asset_load does (a worker
   isolate), takes a JSON request of at most 64 KiB (a value out of range fails with an error naming it) and answers
   {"ok", "error", ..., "state": the sampler's state JSON ({"zones": [...]})}. Free with caw_free.
   caw_sampler_map: {"samples": [{"path", "root" (0..127; absent: detected)}] (1..128), "mode": "auto" (default:
   one sample over the whole keyboard; several by root when every root is known, else spread), "root", "spread"
   (equal ranges over the keyboard) or "keys" (one key each from "start_key", 36), "detect" (true)}. Answers "mode"
   (the one used) and "samples": [{"path", "sure", "root", "midi", "cents"}] (root and midi null when unsure).
   caw_sampler_slice: options {"by": "transients" (default) or "grid", "divisions" 1..128 (16, grid), "sensitivity"
   0..1 (0.5), "min_gap_seconds" 0.005..2 (0.05), "max_slices" 1..128 (64), "start_key" (36)}. Answers "frames"
   (the file's own), "seconds" and "slices": [{"start", "end" (file frames, [start, end)), "key"}]; the zones play
   each slice one shot on its key.
   caw_sampler_take: {"path" (the take), "notes": [{"key", "start_seconds", "end_seconds" (where it was asked for in
   the take), "lovel", "hivel"}] (1..128)}. Answers "notes": [{"key", "found", "midi" (the pitch heard, null when
   unsure), "in_tune" (within half a semitone of key), "start", "end"}]; the zones span the keys by root. */
CAW_API char* caw_sampler_map(CawEngine* e, const char* request_json);
CAW_API char* caw_sampler_slice(CawEngine* e, const char* path, const char* options_json);
CAW_API char* caw_sampler_take(CawEngine* e, const char* request_json);
/* Audio input. The capture devices, as caw_audio_devices lists playback ones, plus "channels" (the most the
   device offers; 0 unknown). On Android the app needs the RECORD_AUDIO permission before input opens. */
CAW_API char* caw_audio_input_devices(void);
/* Opens (enabled != 0) or closes the input: a capture device of its own beside the output (API 26; never duplex),
   whose frames reach the output callback through a lock-free bridge that follows the two clocks' drift; a missing
   input is silence and the output never waits for it. [device_id]/[device_name] as caw_audio_configure (both
   empty: the default input), [channels] 1..32 (0: 2). Only the input opens or closes (the output plays on), and
   the device opens outside the lock caw_audio_status takes. Returns as caw_audio_configure. caw_audio_status gains
   "input": {"enabled", "running", "state" ("off", "open", "stalled", "stopped", "failed"), "device", "device_id",
   "channels", "sample_rate", "period_frames", "duplex_buffer_frames" (the bridge's fill), "latency_frames" (the
   device's own estimate, input plus output buffers plus that fill), "underruns", "dropped_frames",
   "missing_frames" (output frames the input was missing since it first delivered), "drift_ppm", "error"}. */
CAW_API int32_t caw_audio_configure_input(CawEngine* e, int32_t enabled, const char* device_id,
                                          const char* device_name, int32_t channels);
/* Each input channel's peak (0..1+) since the last call; returns the channels written (at most max). */
CAW_API int32_t caw_engine_input_peaks(CawEngine* e, float* out, int32_t max);
/* Recording armed tracks (request JSON: {"dir": an existing folder, "bpm": the tempo (start_steps), "tracks":
   [{"layer", "channel": first input channel from 0, "channels": 1 or 2}], "bits": 32 (float, default) or 24,
   optional "punch_in_steps", "punch_out_steps"}). From the next played chunk, each track's input goes through a
   lock-free ring to a writer thread that writes "<layer>-take<n>.wav" (".wav.part" until the take ends, the header
   counted about every second) and a "<file>.json" sidecar. A take starts where recording (or the punch range)
   begins and ends at a jump: a loop wrap starts the next take, so loop recording gives one take per pass. Takes
   land latency-compensated: frame 0 of a take is the song frame that was heard when it was played
   ("start_frame", "start_steps"; it can be before 0, so trim that much off the clip's offset). Stopping waits for
   the writer to finish. Results: {"ok", "error", "recording", "dropped_frames", "latency": {...}, "takes":
   [{"layer", "path", "take", "start_frame", "start_steps", "frames", "seconds", "channels", "sample_rate", "bpm",
   "complete", "error"}]}. Free each with caw_free. */
CAW_API char* caw_record_start(CawEngine* e, const char* request_json);
CAW_API char* caw_record_stop(CawEngine* e);
CAW_API char* caw_record_status(CawEngine* e);
/* At start-up: finalises takes a crash left in [dir] (".wav.part": the header is fixed to the frames written, the
   file renamed) and lists them as above with "recovered": true. Free with caw_free. */
CAW_API char* caw_record_recover(const char* dir);
/* Recording latency compensation in frames: [frames] >= 0 overrides; -1 uses the last good ping, else the
   device's estimate. caw_engine_input_latency: {"frames", "ms", "source": "override"|"measured"|"device",
   "override", "measured", "device"}. Free with caw_free. */
CAW_API void caw_engine_set_input_latency(CawEngine* e, int64_t frames);
CAW_API char* caw_engine_input_latency(CawEngine* e);
/* A loopback ping: a short noise burst (-12 dBFS) is played and found again in the input (a loopback cable, or
   the speaker into the mic in a quiet room), giving the round trip. Start it (0 if one runs or no engine), then
   poll the result after about a second: {"state": "running"|"idle"} or {"state": "done", "ok", "frames", "ms",
   "confidence"}; an "ok" result becomes the measured latency. Free with caw_free. */
CAW_API int32_t caw_latency_ping_start(CawEngine* e);
CAW_API char* caw_latency_ping_result(CawEngine* e);

/* ---- API version 29 (beta plan C; docs/engine.md "The Benchmark"): the Benchmark (the app's stress test).
   Every run has its own engine and project (the caller's engine is never touched), sheds no layer, and times
   callbacks as caw_bench's suite does. caw_stress_scenarios: {"version": 1, "scenarios": [{"id", "name", "tier":
   "normal"|"heavy"|"extreme"|"idle", "memory_mib"}], "ramps": [{"kind": "tracks"|"voices"|"effects", "counts":
   [...]}], "hold_p99": 1.0}; free it with caw_free. */
CAW_API char* caw_stress_scenarios(void);

enum {
    CAW_STRESS_PLAIN = 0,         /* the scenario for `seconds` */
    CAW_STRESS_RAMP_TRACKS = 1,   /* more tracks (the typical song's, repeated) until a step's p99 callback is over
                                     budget; the last count that held is the limit. `scenario` is ignored */
    CAW_STRESS_RAMP_VOICES = 2,   /* more held Flagship voices (its default patch), up to 64 */
    CAW_STRESS_RAMP_EFFECTS = 3,  /* more effects on one Flagship track, up to 64 */
    CAW_STRESS_SUSTAINED = 4,     /* the scenario for a long `seconds` (the load over time; a rise shows heat) */
    CAW_STRESS_PROFILE = 5        /* the scenario with each component's time (caw_stress_costs) */
};
enum { CAW_STRESS_DSP = 0, CAW_STRESS_LIVE = 1 };

typedef struct CawStressRequest {
    uint32_t struct_size;  /* sizeof(CawStressRequest) */
    const char* scenario;  /* a caw_stress_scenarios id (PLAIN, SUSTAINED, PROFILE) */
    int32_t kind;          /* CAW_STRESS_PLAIN ... */
    int32_t mode;          /* CAW_STRESS_DSP: timed on the worker, repeatable. CAW_STRESS_LIVE (PLAIN and SUSTAINED
                              only): through the default output device, muted, its real callbacks timed; the
                              caller stops its own engine's audio first, since starting this device closes any
                              other engine's (one output per process); while it runs, caw_audio_start on another
                              engine is refused, and a run whose device stops calling back for a second fails */
    double seconds;        /* audio per run, a ramp's per step: 0.05..600 */
    int32_t frames;        /* DSP: the callback size timed, 16..8192 (0: 256). LIVE: the size asked of the device
                              with the low-latency profile (1024: as Auto while not recording; 0: Low latency, the
                              device's own callback sizes) */
    int32_t threads;       /* 0, the only value accepted: PLAIN, SUSTAINED and the ramps run the mix pool on Auto as
                              a live device does (MixPool::defaultWorkers()); PROFILE runs on one thread */
    int32_t quality;       /* the engine's quality (CAW quality 0 Eco, 1 Normal, 2 High) */
    const char* work_dir;  /* an existing folder the run may write two small WAVs into (song8_extras), or NULL */
    int32_t play_ahead;    /* API 49: non-zero turns play-ahead on for the run (read only when struct_size covers it) */
    int32_t ahead_script;  /* API 53: non-zero (PLAIN with play_ahead only) scripts the Play-ahead check: at a third of
                              the timed span Stop, then Play from the start 0.25 s later; at half an effect's value
                              moved on a track ahead (a device edit, as the app sends) and another track muted, unmuted 0.5 s
                              later; at two thirds a jump to the loop's middle (read only when struct_size covers
                              `reserved` too: it sits where API 49-52's struct had padding) */
    int32_t reserved;      /* API 53: 0; makes the struct larger than API 49-52's, so their struct_size never covers
                              ahead_script */
} CawStressRequest;
/* NULL if the request is refused (struct_size, kind, mode, seconds, frames, threads, quality) or the pool closes.
   caw_job_result is the run's JSON when it succeeds: {"ok", "mode": "dsp"|"live", "kind", "scenario", "frames",
   "sample_rate", "budget_us", "mean_us", "p99_us", "worst_us", "worst_at_s", "mean_first_us", "mean_last_us",
   "mean_pct", "p99_pct", "worst_pct", "callbacks", "over_budget", "dropouts", "xruns", "limit", "first_failed",
   "steps", "seconds", "stop_reason": "done"|"over_budget"|"cancelled"|"error", "error", "callback_core",
   "requested_frames", "warmup_s", "first_callback_us", "slope_pct_per_min", "core_start", "core_end",
   "core_khz_start", "core_khz_end", "core_max_khz", "mix_workers", "mix_active_workers", "ahead_tracks", "ahead_underruns", "ahead_load" (play-ahead, API 49: tracks
   ahead at the end, underruns while timed, the ahead thread's microseconds per second of audio played),
   "ahead_causes" {"seek", "loop", "tempo", "project", "stop", "mute", "underrun", "inbox_full", "hold", "edit",
   "preview", "touches", "other", "regroup" (since 2026-12-02: a track coming back to join a larger group; additive)}, "ahead_leads", "ahead_discarded_frames", "ahead_hand_backs" (while timed: why
   tracks went back live, leads started on the callback, frames rendered ahead and never heard, tracks back live),
   "ahead_live" {layer id: why it is not ahead at the end: "held", "live_dependency", "modulated", "keys_out", "starting", ...},
   "ahead_events" (API 53, ahead_script only): [{"event": "restart"|"edit"|"seek", "at_s" (into the timed span),
   "track", "muted" (edit: the layer edited, the layer muted), "track_ahead" (edit: the layer was ahead), "re_rendered"
   (tracks taken off their rings until the next event), "staged" (edits a track ahead with stages took at the device), "causes" {only those seen}, "leads", "hand_backs", "underruns", "discarded_frames", "tracks_before",
   "tracks_after", "worst_us", "worst_pct", "worst_after_ms" (the worst callback in the second after it), "live_after" {why: tracks}
   (additive, 2026-12-02: the tracks live at the window's end by their aheadReasons word)}],
   "mix_pooled_pct" (the timed engine
   callbacks that ran a mix level on the pool, %; live, since 2026-12-09 per engine process() call, as a device
   callback over 512 frames makes several: before, per device callback, it read up to 200 %), "offload_pct"
   (2026-12-09, additive: of the same, those whose levels the little-core offload handed to the workers, %),
   "warmup_xruns",
   "device_sizes", "budget_basis", "costs": [{"id", "ns", "pct", "ran_pct", "instances", "modulator"}]}. After Play an untimed
   warm-up (0.5 s; 1.7 s with the mix pool, Auto's decision and settle) comes before the timed span; "worst_at_s"
   counts from Play. A cancelled job's error is "cancelled".
   "dropouts": live, the platform's underrun count where it has one (AAudio), else callbacks over budget; DSP,
   callbacks over budget (what would have been dropouts). */
CAW_API CawJob* caw_worker_pool_submit_stress(CawWorkerPool* pool, const CawStressRequest* request, int32_t priority);

typedef struct CawStressProgress {
    uint32_t struct_size;  /* sizeof(CawStressProgress) */
    int32_t permille;      /* 0..1000 of the whole run */
    int32_t step;          /* ramps: steps run */
    int32_t count;         /* ramps: the count the current step plays */
    int32_t held;          /* ramps: the largest count that held so far */
    float load;            /* the last 100 ms's load, a share of the budget (1 = all of it) */
    int64_t callbacks;     /* timed so far */
    int64_t over_budget;   /* of them, over budget */
} CawStressProgress;
/* Any thread, while the job runs or after: 0 on success, 1 not a stress job, 2 struct_size too small. */
CAW_API int32_t caw_stress_progress(CawJob* job, CawStressProgress* out);
/* The load every 100 ms of audio (a share of the budget), from point `from` on: copies at most `max` into out
   (the oldest still kept first; 8192 are kept) and sets *next to the point after the last copied. Returns the
   count, or -1 if not a stress job. Poll it with the last *next. */
CAW_API int32_t caw_stress_history(CawJob* job, uint32_t from, float* out, int32_t max, uint32_t* next);

typedef struct CawStressResult {
    uint32_t struct_size;  /* sizeof(CawStressResult) */
    int32_t ok;
    int32_t mode;          /* CAW_STRESS_DSP or CAW_STRESS_LIVE */
    int32_t frames;        /* the callback size timed (live: the device's) */
    int32_t sample_rate;
    int32_t limit;         /* ramps: the last count that held (0 none; -1 not a ramp) */
    int32_t first_failed;  /* ramps: the smallest count over budget (-1 none) */
    int32_t steps;
    int32_t xruns;         /* live: the platform's underruns during the run (-1 unknown) */
    int32_t callback_core; /* live: the core the last callback ran on (-1 unknown) */
    double budget_us, mean_us, p99_us, worst_us, worst_at_s, mean_first_us, mean_last_us;
    double seconds;        /* audio timed */
    int64_t callbacks;
    int64_t over_budget;
    int64_t dropouts;      /* as the result JSON's "dropouts" */
    char stop_reason[16];  /* "done", "over_budget", "cancelled", "error" */
    char error[256];
} CawStressResult;
/* Once the job has finished (any state): 0 and the result; 1 not a stress job; 2 struct_size too small; 3 not
   finished yet. */
CAW_API int32_t caw_stress_result(CawJob* job, CawStressResult* out);

typedef struct CawStressCost {
    char id[64];           /* a component id, or "host" (everything Engine::process does outside components) */
    uint64_t ns;           /* per callback */
    float pct;             /* of the whole callback */
    float ran_pct;         /* of the blocks it was in, the share it processed (the rest it slept) */
    int32_t instances;
    int32_t modulator;     /* 1: a project modulator */
} CawStressCost;
/* A finished PROFILE job's costs, largest first: writes at most `max` and returns how many there are (so a call
   with max 0 sizes the array); -1 if not a stress job or not finished. */
CAW_API int32_t caw_stress_costs(CawJob* job, CawStressCost* out, int32_t max);

/* The plug-in benchmark (API 30, #197): one component timed offline on a worker at 48 kHz in 64-frame blocks, with
   automatic checks. It runs a built-in by id (library NULL), or a built library's component only when trust_level is
   CAW_NATIVE_TRUST_TRUSTED (the user's own build, or one the user chose to trust): any other value is refused before
   the library is opened. */
typedef struct CawComponentBenchRequest {
    uint32_t struct_size;       /* sizeof(CawComponentBenchRequest) */
    const char* component_id;   /* the component's id (in the library, or a built-in's) */
    const char* library;        /* the built library's path, or NULL for a built-in */
    int32_t trust_level;        /* CAW_NATIVE_TRUST_*: the user's own choice for that library (TRUSTED only) */
    double seconds;             /* audio per measurement, 0.1..10 (0: 1); a whole bench plays about 12 times this */
} CawComponentBenchRequest;
/* NULL if the request is refused (struct_size, no id, seconds, a library not TRUSTED) or the pool closes. Runs at
   foreground priority; one bench at a time (another waits). caw_job_result is the JSON:
   {"ok", "error", "tool": "caw_component_bench", "format": 1, "component": {"id", "name", "kind": "effect"|
   "instrument"}, "sample_rate", "block_frames", "seconds", "cost_pct", "mean_us", "p99_us", "budget_us",
   "checks": [{"id", "status": "pass"|"warn"|"fail", "value", "detail", "measured"}] (allocations, denormals,
   cost_per_voice (instruments), block_size_scaling, sample_rate_scaling, param_change_cost, silence_cost),
   "sections": [{"name", "pct", "mean_ns", "calls"}] (CAW_PROFILE_SCOPE), "curves": {"voices", "block_frames",
   "sample_rate"} ([x, % of a block] pairs), "thresholds"}. Keys, measurements and thresholds: docs/engine.md, "The
   plug-in benchmark". A failed job's caw_job_error says why ("cancelled" when cancelled); its progress is 0..1000. */
CAW_API CawJob* caw_worker_pool_submit_component_bench(CawWorkerPool* pool, const CawComponentBenchRequest* request);

/* API 42: the clip pitch editor's engine (Chirp; docs/engine.md "Chirp"). Monophonic. Call these off the audio thread
   (a worker isolate); they allocate, take no lock the audio thread holds, and are deterministic: the same audio,
   options and edits give the same notes and the same samples on every run.
   caw_pitch_clip_analyse: `frames` (1..30 minutes) of `left` and `right` (NULL: mono) at `sample_rate`
   (8000..192000), options {"low_hz" 50..400 (60), "high_hz" 200..2000 (1000; above 1.5 x low_hz)} (NULL for the
   defaults; at most 4096 bytes; an unknown key or a value out of range fails with an error naming it). On success
   *out is the clip (free it with caw_pitch_clip_free) and the result is {"ok":true, "error", "sample_rate",
   "frames", "hop_frames" (hop k is centred on frame k x hop_frames), "hops", "notes": [{"start", "end" (frames,
   [start, end)), "pitch" (the centre, a MIDI note, fractional), "drift_cents" (the slow wander's rms),
   "vibrato_rate" (Hz; 0 when none), "vibrato_cents" (depth), "transition_in_ms", "transition_out_ms", "gain_db"}]};
   on failure *out is NULL and {"ok":false, "error"}. Free the result with caw_free. */
typedef struct CawPitchClip CawPitchClip;
CAW_API char* caw_pitch_clip_analyse(const float* left, const float* right, int64_t frames, int32_t sample_rate,
                                     const char* options_json, CawPitchClip** out);
/* The pitch curve, one value a hop: midi (0 when unvoiced), voicing (0..1) and rms_db, each written for
   min(max, hops) hops when not NULL. Returns the hops (-1: no clip). */
CAW_API int64_t caw_pitch_clip_curve(const CawPitchClip* clip, float* midi, float* voicing, float* rms_db, int64_t max);
/* Renders `clip`'s audio (the same `left`, `right` and `frames` it analysed: another is refused) with the edits
   {"edits": [{"note" (its index), "pitch" -24..24 semitones (0), "drift" 0..1 (1 keeps the drift, 0 flattens it),
   "vibrato" 0..2 (the depth scale, 1), "formant" -12..12 semitones (0), "formant_keep" (true; false: the formant
   follows the pitch), "time_frames" (the move, at most 10 s either way, 0), "stretch" 0.25..4 (1), "gain_db"
   -60..24 (0), "transition_ms" 0..500 (30: the ramps at the note's changes)}]} (NULL: none; at most 8 MiB; a note
   edited twice, an unknown key or a value out of range fails naming it) into out_left (and out_right when right is
   given), each `frames` long. The source is never changed; where no edit reaches, the output is the input exactly.
   Result {"ok", "error", "notes_edited"}; free with caw_free. */
CAW_API char* caw_pitch_clip_render(const CawPitchClip* clip, const float* left, const float* right, int64_t frames,
                                    const char* edits_json, float* out_left, float* out_right);
CAW_API void caw_pitch_clip_free(CawPitchClip* clip);

#ifdef __cplusplus
}
#endif
#endif /* CAW_H */

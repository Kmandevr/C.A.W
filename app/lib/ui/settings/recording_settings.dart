// Settings › Recording (#244; its own section 2026-12-10): Metronome and count-in (when, count-in, sound, volume), Takes (record mode, punch, pre-roll, format), Audio input (on, device, channels, a new track's monitoring) and Timing and offsets (the measured round trip, the take and MIDI note offsets).
import 'package:flutter/material.dart';

import '../../model/audio_record.dart';
import '../../model/settings.dart';
import 'audio_input_settings.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';

/// The MIDI note offset (Settings.recordOffsetMs), in Timing and offsets beside the audio take offset: the one place
/// for recording offsets (#244).
Widget midiNoteOffset(Settings s) => settingSlider('recording.offset', s,
    value: s.recordOffsetMs, min: 0, max: Settings.maxRecordOffsetMs, divisions: 50, icon: Icons.av_timer,
    show: (v) => '${v.round()} ms', set: (x, v) => x.recordOffsetMs = v.roundToDouble(), reset: 0,
    subtitle: 'MIDI notes are written this much earlier than played, for the output\'s delay (Audio device › '
        'Device now shows the buffer\'s); 0 writes them as heard');

class RecordingSettings extends StatelessWidget {
  const RecordingSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) {
    final s = deps.settings;
    final rec = AudioRecorder.current;
    // The audio input's rows by id (audio_input_settings.dart), each where its group shows it.
    Widget input(Set<String> ids) => rec == null ? AudioInputSettingsOff(only: ids) : AudioInputSettings(recorder: rec, only: ids);
    String bars(int n) => n == 0 ? 'None' : n == 1 ? '1 bar' : '$n bars';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SettingsCardView(card: SettingsCard.metronome, rows: [
        settingChoice<Metronome>(
          'recording.metronome',
          s.metronome,
          const [(Metronome.off, 'Off'), (Metronome.recording, 'Recording'), (Metronome.always, 'Always')],
          (v) => s.update((x) => x.metronome = v),
          icon: Icons.timer_outlined,
          subtitle: switch (s.metronome) {
            Metronome.off => 'No click (the count-in still clicks)',
            Metronome.recording => 'Clicks while recording and its count-in',
            Metronome.always => 'Clicks whenever the song plays',
          },
        ),
        SettingPair(
          left: settingDropdown<int>('recording.countIn', s.countInBars, [for (var n = 0; n <= 4; n++) (n, bars(n))],
              (v) => s.update((x) => x.countInBars = v),
              icon: Icons.looks_4_outlined),
          right: settingChoice<ClickSound>('recording.clickSound', s.clickSound,
              [for (final c in ClickSound.values) (c, c.label)], (v) => s.update((x) => x.clickSound = v),
              icon: Icons.music_note_outlined),
        ),
        // A felt amount: a slider.
        settingAmount('recording.clickVolume', s,
            value: s.clickVolume, divisions: 20, icon: Icons.volume_up_outlined,
            show: (v) => v == 0 ? 'Silent' : '${(v * 100).round()}%', set: (x, v) => x.clickVolume = v, reset: 1),
      ]),
      SettingsCardView(card: SettingsCard.takes, rows: [
        settingChoice<MidiRecordMode>('recording.mode', s.midiRecordMode,
            const [(MidiRecordMode.takes, 'Takes'), (MidiRecordMode.overdub, 'Overdub'), (MidiRecordMode.replace, 'Replace')],
            (v) => s.update((x) => x.midiRecordMode = v),
            icon: Icons.layers_outlined,
            subtitle: switch (s.midiRecordMode) {
              MidiRecordMode.takes => 'A new clip, each loop pass a take; Record\'s long-press changes it too',
              MidiRecordMode.overdub => 'Notes are added into the clips already there',
              MidiRecordMode.replace => 'The notes there are replaced over the time recorded',
            }),
        input(const {'audio.punch'}),
        settingDropdown<int>('recording.preRoll', s.preRollBars, [for (var n = 0; n <= 4; n++) (n, bars(n))],
            (v) => s.update((x) => x.preRollBars = v),
            icon: Icons.fast_rewind_outlined),
        input(const {'audio.recordFormat'}),
      ]),
      SettingsCardView(card: SettingsCard.input, rows: [
        input(const {'audio.input', 'audio.inputDevice', 'audio.inputChannels'}),
        settingChoice<String>('recording.monitor', s.newTrackMonitor, const [('off', 'Off'), ('auto', 'Auto'), ('on', 'On')],
            (v) => s.update((x) => x.newTrackMonitor = v),
            icon: Icons.headphones_outlined,
            subtitle: switch (s.newTrackMonitor) {
              'off' => 'A new audio track doesn\'t play its input; each track\'s own button still can',
              'on' => 'A new audio track always plays its input',
              _ => 'A new audio track plays its input while armed (Auto)',
            }),
      ]),
      SettingsCardView(card: SettingsCard.timing, rows: [
        input(const {'audio.latency', 'audio.latencyOffset'}),
        midiNoteOffset(s),
      ]),
    ]);
  }
}

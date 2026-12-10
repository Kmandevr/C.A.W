// Settings › Sound › MIDI and controllers (#244): the devices (midi_devices_settings.dart; their switches choose which play), the channel
// read, the velocity curve, MIDI thru, MPE and the bend range, controller mappings and the on-screen keys, in one card.
import 'package:flutter/material.dart';

import '../../model/live_midi.dart';
import '../../model/settings.dart';
import '../frame/live_keys.dart' show noteName;
import 'midi_devices_settings.dart';
import '../kit/controls.dart';
import '../tokens.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';

class MidiCard extends StatelessWidget {
  const MidiCard({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) {
    final s = deps.settings;
    final midi = LiveMidi.current;
    final connected = midi?.devices ?? const <String>[];
    return SettingsCardView(card: SettingsCard.midi, rows: [
      MidiDevicesSettings(deps: deps, only: const {'midi.devices'}),
      // Which keyboard plays was its own drop-down beside the devices' switches, which already choose it (#244 kit
      // rework, 2026-12-10): a choice saved before still shows here, with the way back to every keyboard.
      if (s.midiDevice.isNotEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.s),
          child: KitRow(
            key: const ValueKey('midi-only-device'),
            icon: Icons.usb,
            title: 'Only ${s.midiDevice} plays',
            subtitle: connected.contains(s.midiDevice) ? 'The other keyboards are read but not played' : 'Not connected',
            trailing: KitButton(
                label: 'Every keyboard', onPressed: () => s.update((x) => x.midiDevice = '')),
          ),
        ),
      settingDropdown<int>(
        'midi.channel',
        s.midiChannel,
        [(0, 'All'), for (var c = 1; c <= 16; c++) (c, '$c')],
        (v) => s.update((x) => x.midiChannel = v),
        icon: Icons.alt_route,
      ),
      settingChoice<VelocityCurve>(
        'midi.velocity',
        s.velocityCurve,
        [for (final c in VelocityCurve.values) (c, c.label)],
        (v) => s.update((x) => x.velocityCurve = v),
        icon: Icons.show_chart,
        subtitle: switch (s.velocityCurve) {
          VelocityCurve.linear => 'As played',
          VelocityCurve.soft => 'Light playing comes out louder',
          VelocityCurve.hard => 'It takes a harder touch to get loud',
          VelocityCurve.fixed => 'Every note at the velocity below',
        },
        // The Fixed curve's one velocity, shown with it (it was a row of its own under More).
        below: SettingReveal(
          shown: s.velocityCurve == VelocityCurve.fixed,
          child: settingValueField('midi.fixedVelocity', 'Fixed velocity', s,
              value: s.midiFixedVelocity, min: 0.05, max: 1, divisions: 19,
              show: (v) => '${(v * 100).round()}%', set: (x, v) => x.midiFixedVelocity = v, reset: 0.8),
        ),
      ),
      settingSwitch('midi.thru', s.midiThru, (v) => s.update((x) => x.midiThru = v),
          icon: Icons.call_split,
          subtitle: s.midiThru
              ? 'A keyboard plays the armed track, else the selected one'
              : 'A keyboard sounds only on a track being recorded'),
    ], more: [
      MidiDevicesSettings(deps: deps, only: const {'midi.bluetooth'}),
      MidiDevicesSettings(deps: deps, only: const {'midi.mpe', 'midi.bendRange', 'midi.mappings'}),
      settingSwitch('midi.keysVelocity', s.keysVelocity == 0, (v) => s.update((x) => x.keysVelocity = v ? 0 : 0.8),
          icon: Icons.touch_app_outlined,
          subtitle: s.keysVelocity == 0
              ? 'By touch: softer near the top of a key, louder at the bottom'
              : 'Off: every key and pad at the velocity below',
          // The one velocity when it is not by touch, shown with it (it was a row of its own).
          below: SettingReveal(
            shown: s.keysVelocity > 0,
            child: settingValueField('midi.keysFixedVelocity', 'Keys velocity', s,
                value: s.keysVelocity == 0 ? 0.8 : s.keysVelocity, min: 0.05, max: 1, divisions: 19,
                show: (v) => '${(v * 100).round()}%', set: (x, v) => x.keysVelocity = v, reset: 0.8),
          )),
      settingDropdown<int>(
        'midi.keysOctave',
        s.keysOctave,
        [for (var o = 1; o <= 6; o++) (o, noteName(12 * (o + 1)))],
        (v) => s.update((x) => x.keysOctave = v),
        icon: Icons.piano,
      ),
    ]);
  }
}

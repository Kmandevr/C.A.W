// Settings › Piano roll and Settings › Arrange (#244; two sections since 2026-12-10). Piano roll: Drawing notes (tool,
// the grid beside snapping, note length, value grid, hearing notes), Touch and Sizes and labels. Arrange: Following the
// playhead, New tracks (instrument, colours, names, auto gain on new devices), Editing and automation, and Zoom and
// track sizes.
import 'package:flutter/material.dart';

import '../../model/cpp_reference.dart' show cppBuiltins;
import '../../model/settings.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';

class PianoRollSettings extends StatelessWidget {
  const PianoRollSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) {
    final s = deps.settings;
    final r = s.roll;
    const d = RollLook();
    String px(double v) => '${v.round()} px';
    String length(double steps) => switch (steps) {
      0 => 'The grid',
      1 => '1/16',
      2 => '1/8',
      4 => '1/4',
      8 => '1/2',
      _ => '1 bar',
    };
    Widget roll(
      String id,
      double value,
      double min,
      double max,
      String Function(double) show,
      RollLook Function(RollLook, double) set,
      double reset,
      IconData icon,
    ) => settingSlider(
      id,
      s,
      value: value,
      min: min,
      max: max,
      show: show,
      icon: icon,
      set: (x, v) => x.roll = set(x.roll, v),
      reset: reset,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsCardView(
          card: SettingsCard.drawing,
          rows: [
            settingChoice<StartTool>(
              'editing.tool',
              s.rollTool,
              [for (final t in StartTool.values) (t, t.label)],
              (v) => s.update((x) => x.rollTool = v),
              icon: Icons.draw_outlined,
              subtitle: s.rollTool == StartTool.draw
                  ? 'A tap on empty grid draws a note'
                  : 'A tap selects; a drag draws a box',
            ),
            // A pair (owner, 2026-12-10): the grid beside snapping.
            SettingPair(
              left: settingDropdown<int>(
                'editing.grid',
                s.rollGrid,
                [for (final g in Settings.rollGrids) (g, '1/$g')],
                (v) => s.update((x) => x.rollGrid = v),
                icon: Icons.grid_on,
              ),
              right: settingSwitch(
                'editing.snap',
                s.rollSnap,
                (v) => s.update((x) => x.rollSnap = v),
                icon: Icons.straighten,
              ),
            ),
            settingDropdown<double>(
              'editing.noteLength',
              s.rollNoteSteps,
              [for (final l in Settings.rollNoteLengths) (l, length(l))],
              (v) => s.update((x) => x.rollNoteSteps = v),
              icon: Icons.straighten_outlined,
              subtitle: 'A new note\'s length until you change one (the last length then carries on)',
            ),
            settingChoice<ValueGrid>(
              'editing.valueGrid',
              r.valueGrid,
              [for (final g in ValueGrid.values) (g, g.label)],
              (v) => s.update((x) => x.roll = x.roll.copyWith(valueGrid: v)),
              icon: Icons.linear_scale,
            ),
            settingSwitch(
              'editing.hearNotes',
              r.hearNotes,
              (v) => s.update((x) => x.roll = x.roll.copyWith(hearNotes: v)),
              icon: Icons.hearing,
            ),
          ],
        ),
        SettingsCardView(
          card: SettingsCard.rollTouch,
          rows: [
            settingChoice<EmptyDrag>(
              'editing.emptyDrag',
              r.emptyDrag,
              const [(EmptyDrag.scroll, 'Scroll'), (EmptyDrag.select, 'Select'), (EmptyDrag.draw, 'Draw')],
              (v) => s.update((x) => x.roll = x.roll.copyWith(emptyDrag: v)),
              icon: Icons.swipe,
              subtitle: 'With the Draw tool (a tap still draws)',
            ),
            roll(
              'editing.grab',
              r.grab,
              6,
              40,
              px,
              (r, v) => r.copyWith(grab: v.roundToDouble()),
              d.grab,
              Icons.pan_tool_alt_outlined,
            ),
            roll(
              'editing.hold',
              r.holdMs.toDouble(),
              250,
              1500,
              (v) => '${v.round()} ms',
              (r, v) => r.copyWith(holdMs: (v / 50).round() * 50),
              d.holdMs.toDouble(),
              Icons.touch_app_outlined,
            ),
          ],
        ),
        SettingsCardView(
          card: SettingsCard.rollView,
          rows: [
            settingChoice<KeyLabels>(
              'editing.keyNames',
              r.keyLabels,
              const [(KeyLabels.none, 'None'), (KeyLabels.octaves, 'C'), (KeyLabels.all, 'All')],
              (v) => s.update((x) => x.roll = x.roll.copyWith(keyLabels: v)),
              icon: Icons.piano,
            ),
            roll(
              'editing.rowHeight',
              r.rowHeight,
              10,
              40,
              px,
              (r, v) => r.copyWith(rowHeight: v.roundToDouble()),
              d.rowHeight,
              Icons.height,
            ),
            roll(
              'editing.velocityLane',
              r.velocityLane,
              32,
              160,
              px,
              (r, v) => r.copyWith(velocityLane: v.roundToDouble()),
              d.velocityLane,
              Icons.equalizer,
            ),
            roll(
              'editing.chanceLane',
              r.chanceLane,
              24,
              120,
              px,
              (r, v) => r.copyWith(chanceLane: v.roundToDouble()),
              d.chanceLane,
              Icons.casino_outlined,
            ),
            // How strong the grid lines are is felt, not counted: a slider.
            settingAmount(
              'editing.gridLines',
              s,
              value: r.gridStrength,
              min: 0.2,
              max: 2,
              divisions: 18,
              show: (v) => '${(v * 100).round()}%',
              set: (x, v) => x.roll = x.roll.copyWith(gridStrength: (v * 10).round() / 10),
              reset: d.gridStrength,
              icon: Icons.grid_4x4,
            ),
          ],
        ),
      ],
    );
  }
}

class ArrangeSettings extends StatelessWidget {
  const ArrangeSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) {
    final s = deps.settings;
    String px(double v) => v == 0 ? 'Default' : '${v.round()} px';
    final instruments = [
      for (final b in cppBuiltins)
        if (b.instrument) (b.id, b.name),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsCardView(
          card: SettingsCard.playhead,
          rows: [
            settingSwitch(
              'editing.follow',
              s.followPlayhead,
              (v) => s.update((x) => x.followPlayhead = v),
              icon: Icons.keyboard_double_arrow_right,
            ),
            settingChoice<bool>(
              'editing.followStyle',
              s.followSmooth,
              const [(false, 'Page'), (true, 'Smooth')],
              (v) => s.update((x) => x.followSmooth = v),
              icon: Icons.swipe_right_alt,
              subtitle: s.followSmooth
                  ? 'The playhead stays a third in; the tracks glide under it'
                  : 'The view pages on when the playhead nears its edge',
            ),
            // The slider's last stop, past 10 s, is Never (0 in the settings): following waits for the next Play.
            settingSlider(
              'editing.followResume',
              s,
              value: s.followResume <= 0 ? Settings.maxFollowResume + 0.5 : s.followResume,
              min: Settings.minFollowResume,
              max: Settings.maxFollowResume + 0.5,
              divisions: 20,
              show: (v) => v > Settings.maxFollowResume ? 'Never' : '${v.toStringAsFixed(1)} s',
              set: (x, v) => x.followResume = v > Settings.maxFollowResume ? 0 : v,
              reset: 2.5,
              enabled: s.followPlayhead,
              icon: Icons.timer_outlined,
            ),
          ],
        ),
        SettingsCardView(
          card: SettingsCard.newTracks,
          rows: [
            settingDropdown<String>(
              'tracks.instrument',
              s.newTrackInstrument,
              [('', 'None'), ...instruments],
              (v) => s.update((x) => x.newTrackInstrument = v),
              icon: Icons.piano_outlined,
              subtitle: s.newTrackInstrument.isEmpty
                  ? 'A MIDI track Record makes stays empty until you pick its instrument'
                  : 'What a MIDI track Record makes plays (an empty track from + stays empty)',
            ),
            settingChoice<TrackColorScheme>(
              'tracks.colors',
              s.trackColors,
              [for (final c in TrackColorScheme.values) (c, c.label)],
              (v) => s.update((x) => x.trackColors = v),
              icon: Icons.color_lens_outlined,
              subtitle: s.trackColors == TrackColorScheme.cycle
                  ? 'Each new track takes the next of the theme\'s track colours'
                  : 'MIDI, audio, sampler and folder tracks each have their own colour',
            ),
            settingChoice<TrackNaming>(
              'tracks.naming',
              s.trackNaming,
              [for (final n in TrackNaming.values) (n, n.label)],
              (v) => s.update((x) => x.trackNaming = v),
              icon: Icons.label_outline,
              subtitle: s.trackNaming == TrackNaming.numbered
                  ? 'e.g. MIDI 3, Audio 4'
                  : 'e.g. Flagship 2 (a track without an instrument keeps its kind and number)',
            ),
            settingSwitch(
              'audio.autoGain',
              s.autoGainNewDevices,
              (v) => s.update((x) => x.autoGainNewDevices = v),
              icon: Icons.hearing,
              subtitle: s.autoGainNewDevices
                  ? 'On: a device you add keeps its output as loud as its input; switch it per device with the ear'
                  : 'Off: devices start without auto gain; switch it per device with the ear in its header',
            ),
          ],
        ),
        SettingsCardView(
          card: SettingsCard.arrangeEditing,
          rows: [
            settingSwitch(
              'editing.confirmDelete',
              s.confirmDelete,
              (v) => s.update((x) => x.confirmDelete = v),
              icon: Icons.delete_outline,
              subtitle: s.confirmDelete
                  ? 'Asks first; undo still takes a delete back'
                  : 'Deletes at once; undo takes it back',
            ),
            settingChoice<String>(
              'recording.automation',
              s.automationMode,
              const [('touch', 'Touch'), ('latch', 'Latch'), ('write', 'Write'), ('read', 'Read')],
              (v) => s.update((x) => x.automationMode = v),
              icon: Icons.timeline,
              subtitle: switch (s.automationMode) {
                'latch' => 'Latch: writes from the first touch until stop',
                'write' => 'Write: overwrites every lane while playing, then falls back to Read',
                'read' => 'Read: only plays the lanes',
                _ => 'Touch: writes while a control is held, then goes back to the lane',
              },
            ),
          ],
        ),
        SettingsCardView(
          card: SettingsCard.arrangeView,
          rows: [
            settingSwitch(
              'editing.rememberZoom',
              s.rememberZoom,
              (v) => s.update((x) => x.rememberZoom = v),
              icon: Icons.zoom_in_map,
              subtitle: s.rememberZoom
                  ? 'Each project reopens at its arrangement\'s zoom and scroll position'
                  : 'Off: every project opens at the default zoom, at the start',
            ),
            settingSwitch(
              'editing.wheel',
              s.wheelZooms,
              (v) => s.update((x) => x.wheelZooms = v),
              icon: Icons.mouse_outlined,
              subtitle: s.wheelZooms
                  ? 'The wheel zooms the arrangement; Ctrl + wheel scrolls'
                  : 'Ctrl + wheel zooms the arrangement',
            ),
            settingSlider(
              'look.trackHeight',
              s,
              value: s.trackHeight == 0 ? Settings.minTrackHeight - 4 : s.trackHeight,
              min: Settings.minTrackHeight - 4,
              max: Settings.maxTrackHeight,
              icon: Icons.height,
              show: (v) => px(v < Settings.minTrackHeight ? 0 : v),
              set: (x, v) => x.trackHeight = v < Settings.minTrackHeight ? 0 : v.roundToDouble(),
              reset: 0,
              subtitle: 'Also dragged from a row\'s bottom edge; all the way left is the screen\'s default',
            ),
            settingSlider(
              'look.headerWidth',
              s,
              value: s.headerWidth == 0 ? Settings.minHeaderWidth - 8 : s.headerWidth,
              min: Settings.minHeaderWidth - 8,
              max: Settings.maxHeaderWidth,
              icon: Icons.view_sidebar_outlined,
              show: (v) => px(v < Settings.minHeaderWidth ? 0 : v),
              set: (x, v) => x.headerWidth = v < Settings.minHeaderWidth ? 0 : v.roundToDouble(),
              reset: 0,
              subtitle: 'Also dragged from the headers\' right edge; all the way left is the screen\'s default',
            ),
            settingSlider(
              'look.trackGap',
              s,
              value: s.trackGap,
              min: 0,
              max: Settings.maxTrackGap,
              divisions: 24,
              icon: Icons.format_line_spacing,
              show: (v) => '${v.round()} px',
              set: (x, v) => x.trackGap = v.roundToDouble(),
              reset: 6,
            ),
          ],
        ),
      ],
    );
  }
}

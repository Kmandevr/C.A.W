// Settings › MIDI and controllers (#244; its own section 2026-12-10): Devices (midi_devices_settings.dart: the devices,
// Bluetooth, controller mappings), Playing (the velocity curve drawn and draggable, the channel beside the bend range,
// thru, MPE) and On-screen keys.
import 'package:flutter/material.dart';

import '../../model/live_midi.dart';
import '../../model/settings.dart';
import '../frame/live_keys.dart' show noteName;
import 'midi_devices_settings.dart';
import '../haptics.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';

class MidiSettings extends StatelessWidget {
  const MidiSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) {
    final s = deps.settings;
    final midi = LiveMidi.current;
    final connected = midi?.devices ?? const <String>[];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SettingsCardView(card: SettingsCard.midiDevices, rows: [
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
        MidiDevicesSettings(deps: deps, only: const {'midi.bluetooth', 'midi.mappings'}),
      ]),
      SettingsCardView(card: SettingsCard.playing, rows: [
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
          // The curve drawn (owner, 2026-12-10: "live pictures"): drag it up for softer, down for harder; with Fixed,
          // drag the line to the velocity. The Fixed curve's one velocity is a slider under it (a felt amount).
          below: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            VelocityCurvePicture(settings: s),
            SettingReveal(
              shown: s.velocityCurve == VelocityCurve.fixed,
              child: settingAmountField('midi.fixedVelocity', 'Fixed velocity', s,
                  value: s.midiFixedVelocity, min: 0.05, max: 1, divisions: 19,
                  show: (v) => '${(v * 100).round()}%', set: (x, v) => x.midiFixedVelocity = v, reset: 0.8),
            ),
          ]),
        ),
        SettingPair(
          left: settingDropdown<int>(
            'midi.channel',
            s.midiChannel,
            [(0, 'All'), for (var c = 1; c <= 16; c++) (c, '$c')],
            (v) => s.update((x) => x.midiChannel = v),
            icon: Icons.alt_route,
          ),
          right: MidiDevicesSettings(deps: deps, only: const {'midi.bendRange'}),
        ),
        settingSwitch('midi.thru', s.midiThru, (v) => s.update((x) => x.midiThru = v),
            icon: Icons.call_split,
            subtitle: s.midiThru
                ? 'A keyboard plays the armed track, else the selected one'
                : 'A keyboard sounds only on a track being recorded'),
        MidiDevicesSettings(deps: deps, only: const {'midi.mpe'}),
      ]),
      SettingsCardView(card: SettingsCard.screenKeys, rows: [
        settingSwitch('midi.keysVelocity', s.keysVelocity == 0, (v) => s.update((x) => x.keysVelocity = v ? 0 : 0.8),
            icon: Icons.touch_app_outlined,
            subtitle: s.keysVelocity == 0
                ? 'By touch: softer near the top of a key, louder at the bottom'
                : 'Off: every key and pad at the velocity below',
            // The one velocity when it is not by touch, shown with it (it was a row of its own).
            below: SettingReveal(
              shown: s.keysVelocity > 0,
              child: settingAmountField('midi.keysFixedVelocity', 'Keys velocity', s,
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
      ]),
    ]);
  }
}

/// The velocity curve drawn: how hard you play (across) to how loud it sounds (up), through
/// [VelocityCurve.apply]. A drag up or down steps Hard, Linear, Soft (up is softer, louder for a light touch), one
/// step per [stepPixels]; with Fixed, the drag moves the one velocity, shown as it moves and saved when it ends.
class VelocityCurvePicture extends StatefulWidget {
  const VelocityCurvePicture({super.key, required this.settings});
  final Settings settings;

  static const double stepPixels = 28;
  static const _order = [VelocityCurve.hard, VelocityCurve.linear, VelocityCurve.soft];

  @override
  State<VelocityCurvePicture> createState() => _VelocityCurvePictureState();
}

class _VelocityCurvePictureState extends State<VelocityCurvePicture> {
  double _dy = 0;

  Settings get s => widget.settings;

  void _drag(DragUpdateDetails d, double height) {
    if (s.velocityCurve == VelocityCurve.fixed) {
      s.adjust((x) => x.midiFixedVelocity = (x.midiFixedVelocity - d.delta.dy / height).clamp(0.05, 1.0));
      return;
    }
    _dy += d.delta.dy;
    final at = VelocityCurvePicture._order.indexOf(s.velocityCurve);
    final steps = (-_dy / VelocityCurvePicture.stepPixels).truncate();
    if (steps == 0) return;
    final next = (at + steps).clamp(0, VelocityCurvePicture._order.length - 1);
    _dy += steps * VelocityCurvePicture.stepPixels;
    if (next != at) {
      Haptics.tap();
      s.update((x) => x.velocityCurve = VelocityCurvePicture._order[next]);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = SettingsSection.midi.color;
    const height = 88.0;
    return Semantics(
      label: 'Velocity curve: ${s.velocityCurve.label}',
      hint: 'Drag up for softer, down for harder',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.s + 20 + Space.m, 0, Space.s, Space.s),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: settingFieldMaxWidth),
            child: GestureDetector(
              key: const ValueKey('velocity-curve-picture'),
              behavior: HitTestBehavior.opaque,
              onVerticalDragStart: (_) => _dy = 0,
              onVerticalDragUpdate: (d) => _drag(d, height),
              onVerticalDragEnd: (_) {
                if (s.velocityCurve == VelocityCurve.fixed) s.save();
              },
              child: SizedBox(
                height: height,
                width: double.infinity,
                child: TweenAnimationBuilder<double>(
                  // The curve morphs between shapes through the motion tokens.
                  tween: Tween(end: VelocityCurvePicture._order.indexOf(s.velocityCurve).toDouble()),
                  duration: Motion.move(Motion.standard, Motion.of(context)),
                  builder: (context, t, _) => CustomPaint(
                    painter: _CurvePainter(
                      curve: s.velocityCurve,
                      shape: t,
                      fixed: s.midiFixedVelocity,
                      color: c,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CurvePainter extends CustomPainter {
  _CurvePainter({required this.curve, required this.shape, required this.fixed, required this.color});
  final VelocityCurve curve;

  /// Hard 0, Linear 1, Soft 2, in between while it morphs (-1 for Fixed).
  final double shape;
  final double fixed;
  final Color color;

  double _y(double v) {
    if (curve == VelocityCurve.fixed) return fixed;
    final s = shape.clamp(0.0, 2.0);
    final a = s <= 1 ? VelocityCurve.hard.apply(v, 0) : VelocityCurve.linear.apply(v, 0);
    final b = s <= 1 ? VelocityCurve.linear.apply(v, 0) : VelocityCurve.soft.apply(v, 0);
    final t = s <= 1 ? s : s - 1;
    return a + (b - a) * t;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final box = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.drawRRect(RRect.fromRectAndRadius(box, const Radius.circular(8)),
        Paint()..color = Neon.line.withValues(alpha: 0.12));
    final grid = Paint()
      ..color = Neon.line.withValues(alpha: 0.25)
      ..strokeWidth = 1;
    for (var i = 1; i < 4; i++) {
      canvas.drawLine(Offset(size.width * i / 4, 0), Offset(size.width * i / 4, size.height), grid);
      canvas.drawLine(Offset(0, size.height * i / 4), Offset(size.width, size.height * i / 4), grid);
    }
    final path = Path();
    for (var i = 0; i <= 48; i++) {
      final v = i / 48;
      final p = Offset(v * size.width, size.height * (1 - _y(v)));
      i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
    }
    canvas.drawPath(
        path,
        Paint()
          ..color = color.withValues(alpha: 0.3)
          ..strokeWidth = 6
          ..style = PaintingStyle.stroke
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
    canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..strokeWidth = 2
          ..style = PaintingStyle.stroke);
  }

  @override
  bool shouldRepaint(_CurvePainter old) =>
      old.curve != curve || old.shape != shape || old.fixed != fixed || old.color != color;
}

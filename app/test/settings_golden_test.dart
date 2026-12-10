// Golden tests of App settings (#244; regrouped 2026-12-10): the phone's landing (search first, then the twelve
// sections), a phone section with a folded group (Piano roll), the drawn velocity curve (MIDI), the desktop's two
// panes (Audio device with its delay gauge; Look and feel with its theme pictures), and the kit's slider, choice field
// and a pair.
import 'package:caw/model/settings.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw/ui/settings/settings_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

Future<void> _section(WidgetTester tester, SettingsSection section) async {
  final tile = find.byKey(ValueKey('section-${section.name}'));
  await tester.scrollUntilVisible(tile, 100, scrollable: find.byType(Scrollable).first);
  await tester.tap(tile);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('settings landing, phone: search first', (tester) async {
    await pumpGolden(tester, SettingsPage(settings: Settings()), goldenSizes['phone']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_phone.png'));
  });

  testWidgets('settings Piano roll page with folded groups, phone', (tester) async {
    await pumpGolden(tester, SettingsPage(settings: Settings()..settingsFolds['rollTouch'] = false), goldenSizes['phone']!);
    await _section(tester, SettingsSection.roll);
    // Touch opened, Sizes and labels left folded; scrolled to show both.
    await tester.ensureVisible(find.byKey(const ValueKey('group-rollView')));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_roll_phone.png'));
  });

  testWidgets('settings MIDI page with the drawn velocity curve, phone', (tester) async {
    await pumpGolden(tester, SettingsPage(settings: Settings()..velocityCurve = VelocityCurve.soft), goldenSizes['phone']!);
    await _section(tester, SettingsSection.midi);
    await tester.ensureVisible(find.byKey(const ValueKey('velocity-curve-picture')));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_midi_phone.png'));
  });

  testWidgets('settings list and Audio device page, desktop', (tester) async {
    await pumpGolden(tester, SettingsPage(settings: Settings()), goldenSizes['desktop']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_desktop.png'));
  });

  testWidgets('settings list and Look and feel page, desktop', (tester) async {
    await pumpGolden(
        tester, SettingsPage(settings: Settings(), initial: SettingsSection.look), goldenSizes['desktop']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_look_desktop.png'));
  });

  testWidgets('the kit slider, choice field and a pair, phone and wide', (tester) async {
    final s = Settings()..clickVolume = 0.6;
    Widget rows() => ListenableBuilder(
          listenable: s,
          builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            settingAmount('recording.clickVolume', s,
                value: s.clickVolume, divisions: 20, icon: Icons.volume_up_outlined,
                show: (v) => '${(v * 100).round()}%', set: (x, v) => x.clickVolume = v, reset: 1),
            settingChoice<Metronome>('recording.metronome', s.metronome,
                const [(Metronome.off, 'Off'), (Metronome.recording, 'Recording'), (Metronome.always, 'Always')],
                (v) {}, icon: Icons.timer_outlined),
            SettingPair(
              left: settingDropdown<int>('editing.grid', 16, const [(8, '1/8'), (16, '1/16')], (v) {}, icon: Icons.grid_on),
              right: settingSwitch('editing.snap', true, (v) {}, icon: Icons.straighten),
            ),
          ]),
        );
    for (final (name, width) in [('phone', 360.0), ('wide', 720.0)]) {
      await pumpGolden(tester, Scaffold(body: SingleChildScrollView(child: rows())), Size(width, 420));
      await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_controls_$name.png'));
    }
  });
}

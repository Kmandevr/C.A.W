// Golden tests of App settings on the control kit (#244; 2026-12-10): the section list, and two representative
// sections (Sound, its devices' More fold open; Editing) at phone size and in the desktop's two panes.
import 'package:caw/model/settings.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

void main() {
  testWidgets('settings list, phone', (tester) async {
    await pumpGolden(tester, SettingsPage(settings: Settings()), goldenSizes['phone']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_phone.png'));
  });

  testWidgets('settings Sound page, phone', (tester) async {
    await pumpGolden(tester, SettingsPage(settings: Settings()), goldenSizes['phone']!);
    await tester.tap(find.text('Sound'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('more-devices')));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_sound_phone.png'));
  });

  testWidgets('settings list and Editing page, desktop', (tester) async {
    await pumpGolden(
        tester, SettingsPage(settings: Settings(), initial: SettingsSection.editing), goldenSizes['desktop']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_desktop.png'));
  });

  testWidgets('settings Editing page, phone', (tester) async {
    await pumpGolden(tester, SettingsPage(settings: Settings()), goldenSizes['phone']!);
    await tester.tap(find.text('Editing'));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_editing_phone.png'));
  });

  testWidgets('settings list and Sound page, desktop', (tester) async {
    await pumpGolden(
        tester, SettingsPage(settings: Settings(), initial: SettingsSection.sound), goldenSizes['desktop']!);
    await tester.tap(find.byKey(const ValueKey('more-devices')));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/settings_sound_desktop.png'));
  });
}

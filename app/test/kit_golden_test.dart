// The control kit's pieces (lib/ui/kit/): a golden of each in its states at phone size, and their behaviour: 48 dp
// targets, the switch and segments changing, disabled controls doing nothing, the secret field hidden until shown
// and copied whole.
import 'package:caw/ui/kit/controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

Widget _sheet({bool on = true, String choice = 'Reads'}) => Scaffold(
      backgroundColor: Colors.transparent,
      body: ListView(padding: const EdgeInsets.all(16), children: [
        KitCard(heading: 'Buttons', children: [
          Wrap(spacing: 8, runSpacing: 8, children: [
            KitButton(label: 'Plain', onPressed: () {}),
            KitButton(label: 'Primary', tone: KitTone.primary, icon: Icons.check, onPressed: () {}),
            KitButton(label: 'Danger', tone: KitTone.danger, onPressed: () {}),
            const KitButton(label: 'Disabled'),
          ]),
          const SizedBox(height: 8),
          KitButton(label: 'Always allow Claude to run or change code on this device', tone: KitTone.primary, onPressed: () {}),
          Row(children: [
            KitIconButton(icon: Icons.copy, tooltip: 'Copy', onPressed: () {}),
            const KitIconButton(icon: Icons.refresh, tooltip: 'Disabled'),
          ]),
        ]),
        KitCard(heading: 'Rows, switches and choices', children: [
          KitRow(title: 'On', subtitle: 'A switch that is on', trailing: KitSwitch(value: on, label: 'On', onChanged: (_) {})),
          KitRow(title: 'Off', icon: Icons.power_settings_new, trailing: KitSwitch(value: !on, label: 'Off', onChanged: (_) {})),
          const KitRow(title: 'Disabled', trailing: KitSwitch(value: true, label: 'Disabled', onChanged: null)),
          KitSegmented<String>(
              value: choice, choices: const [('Nothing', 'Nothing'), ('Reads', 'Reads'), ('Edits', 'Edits')], onChanged: (_) {}),
        ]),
        const KitCard(heading: 'Notes and values', children: [
          KitNote('A note with a warning edge: what this option means before you turn it on.'),
          KitCopyField(label: 'Address', value: 'http://127.0.0.1:47615/mcp'),
          KitCopyField(label: 'Token', value: 'caw_mcp_secret', secret: true),
        ]),
      ]),
    );

void main() {
  testWidgets('kit pieces, phone', (tester) async {
    await pumpGolden(tester, _sheet(), goldenSizes['phone']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_pieces_phone.png'));
  });

  testWidgets('every kit control is at least 48 dp tall and wide', (tester) async {
    await pumpGolden(tester, _sheet(), goldenSizes['phone']!);
    for (final f in [find.byType(KitButton), find.byType(KitIconButton), find.byType(KitSwitch)]) {
      for (final e in f.evaluate()) {
        final size = tester.getSize(find.byWidget(e.widget));
        expect(size.height, greaterThanOrEqualTo(kitTarget), reason: '${e.widget}');
        expect(size.width, greaterThanOrEqualTo(kitTarget), reason: '${e.widget}');
      }
    }
    for (final seg in ['Nothing', 'Reads', 'Edits']) {
      expect(tester.getSize(find.byKey(ValueKey('kit-seg-$seg'))).height, greaterThanOrEqualTo(kitTarget));
    }
  });

  testWidgets('switches, segments and buttons call back; disabled ones do not', (tester) async {
    var on = false;
    String? picked;
    var pressed = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, set) => Column(children: [
            KitSwitch(key: const ValueKey('s'), value: on, label: 'S', onChanged: (v) => set(() => on = v)),
            const KitSwitch(key: ValueKey('d'), value: false, label: 'D', onChanged: null),
            KitSegmented<String>(value: 'a', choices: const [('a', 'A'), ('b', 'B')], onChanged: (v) => picked = v),
            KitButton(label: 'Go', onPressed: () => pressed++),
            const KitButton(label: 'No'),
          ]),
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('s')));
    await tester.pumpAndSettle();
    expect(on, true);
    await tester.tap(find.byKey(const ValueKey('d')));
    await tester.tap(find.text('B'));
    expect(picked, 'b');
    await tester.tap(find.text('Go'));
    await tester.tap(find.text('No'));
    expect(pressed, 1);
  });

  testWidgets('a secret copy field is hidden until shown, and copies the whole value', (tester) async {
    String? clip;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clip = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: KitCopyField(label: 'Token', value: 'caw_mcp_secret', secret: true))));
    expect(find.text('caw_mcp_secret'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('kit-copy-Token')));
    await tester.pump();
    expect(clip, 'caw_mcp_secret');
    expect(find.text('caw_mcp_secret'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('kit-show-Token')));
    await tester.pumpAndSettle();
    expect(find.text('caw_mcp_secret'), findsOneWidget);
  });
}

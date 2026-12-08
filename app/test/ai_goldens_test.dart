// Goldens of the AI connector's screens at phone size: Settings › AI with a rule, the AI helper sheet while on (an
// edit to undo, one waiting, a client connected), and the permission prompt for an edit and for native code.
import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/ai/ai_helper_sheet.dart';
import 'package:caw/ui/ai/ai_prompt_host.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_screens_fixture.dart';
import 'golden_util.dart';
import 'mcp_fake_workspace.dart';

/// The port the helper sheet's golden listens on, so its address is the same every run.
const _goldenPort = 47681;

/// Opens the AI helper sheet over an empty screen once shown.
class _OpenHelper extends StatefulWidget {
  const _OpenHelper(this.c);
  final AiConnector c;

  @override
  State<_OpenHelper> createState() => _OpenHelperState();
}

class _OpenHelperState extends State<_OpenHelper> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => showAiHelperSheet(context, widget.c));
  }

  @override
  Widget build(BuildContext context) => const Scaffold(backgroundColor: Colors.transparent, body: SizedBox.expand());
}

void main() {
  testWidgets('Settings › AI, phone', (tester) async {
    final c = await openTestConnector(tester, FakeWorkspace());
    final id = await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
    await tester.runAsync(() => c.allowAlways(id, wholeCategory: true));
    await pumpGolden(tester, SettingsPage(settings: Settings(), initial: SettingsSection.ai, ai: c), goldenSizes['phone']!);
    await tester.tap(find.text('AI'));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/ai_settings_phone.png'));
  });

  testWidgets('the AI helper sheet, phone', (tester) async {
    final c = await openTestConnector(tester, FakeWorkspace());
    c.log.add(ActivityEntry(at: aiTestNow, client: 'Claude', method: 'tools/call', tool: 'caw_list_tracks', outcome: 'ok'));
    await tester.runAsync(() => c.update((s) => s
      ..autoAllow = AutoAllow.edits
      ..port = _goldenPort
      ..enabled = true));
    expect(c.running, true, reason: c.problem);
    await aiCall(tester, c, 'caw_set_track', {'track': 'tbass0001', 'name': 'Sub'});
    await pumpGolden(tester, _OpenHelper(c), goldenSizes['phone']!);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/ai_helper_phone.png'));
    await tester.runAsync(() => c.update((s) => s.enabled = false));
  });

  testWidgets('the AI helper sheet with the public link ready, phone', (tester) async {
    final made = <FakeTunnelProcess>[];
    final c = await openTestConnector(tester, FakeWorkspace(), tunnel: fakeTunnel(made));
    await tester.runAsync(() => c.update((s) => s
      ..port = _goldenPort
      ..enabled = true
      ..publicTunnel = true));
    expect(c.running, true, reason: c.problem);
    made.single.ready();
    // A fixed secret, so the shown link is the same every run (each tunnel start makes a random one).
    await tester.runAsync(() => c.update((s) => s.linkSecret = 'caw_link_GoldenGoldenGoldenGoldenGoldenGoldenGo'));
    await pumpGolden(tester, _OpenHelper(c), goldenSizes['phone']!);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    await expectLater(goldenScreen, matchesGoldenFile('goldens/ai_helper_tunnel_phone.png'));
    await tester.runAsync(() => c.update((s) => s.enabled = false));
  });

  testWidgets('the permission prompt for an edit, phone', (tester) async {
    final c = await openTestConnector(tester, FakeWorkspace());
    await aiCall(tester, c, 'caw_apply_edit', {'ops': deleteOps, 'label': 'Drop the first drum clip'});
    await aiCall(tester, c, 'caw_apply_edit', {'ops': volumeOps, 'label': 'Quieter drums'});
    await pumpGolden(tester,
        AiPromptHost(connector: ValueNotifier<AiConnector?>(c), child: const Scaffold(backgroundColor: Colors.transparent)),
        goldenSizes['phone']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/ai_permission_phone.png'));
  });

  testWidgets('the permission prompt for native code, phone', (tester) async {
    final c = await openTestConnector(tester, FakeWorkspace());
    await aiCall(tester, c, 'caw_apply_edit', {'ops': nativeOps, 'label': 'Halve the gain'});
    await pumpGolden(tester,
        AiPromptHost(connector: ValueNotifier<AiConnector?>(c), child: const Scaffold(backgroundColor: Colors.transparent)),
        goldenSizes['phone']!);
    await expectLater(goldenScreen, matchesGoldenFile('goldens/ai_permission_native_phone.png'));
  });
}

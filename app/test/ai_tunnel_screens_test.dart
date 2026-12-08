// The public link on the AI connector's screens, with a fake cloudflared (test/ai_screens_fixture.dart): Settings › AI
// shows the tunnel warning the first time the switch goes on and only on confirm turns it on, and keeps it off on the
// local network; the AI helper sheet puts the link first, with a spinner while it starts, the URL, a copy button, the
// header hidden until shown and the claude.ai steps once ready, and the reason with Retry (a new cloudflared) if it
// fails.
import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_tunnel.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/ai/ai_helper_sheet.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_screens_fixture.dart';
import 'mcp_fake_workspace.dart';

const _steps =
    'On claude.ai: Settings → Connectors → Add custom connector → paste the URL, then add the header. '
    'The link changes each time, so re-add it after restarting.';

Future<void> _phone(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// Lets the connector's real awaits (the fake binary and spawn) run, then draws a frame or two (the spinner never
/// settles, so no pumpAndSettle while it shows).
Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// A connector, on and listening on this device, with the public link turned on and its first cloudflared spawned.
Future<AiConnector> _onWithTunnel(WidgetTester tester, List<FakeTunnelProcess> made) async {
  final c = await openTestConnector(tester, FakeWorkspace(), tunnel: fakeTunnel(made));
  await tester.runAsync(
    () => c.update(
      (s) => s
        ..port = 0
        ..enabled = true
        ..publicTunnel = true,
    ),
  );
  expect(c.running, true, reason: c.problem);
  expect(made, hasLength(1));
  return c;
}

Future<void> _off(WidgetTester tester, AiConnector c) async {
  await tester.runAsync(() => c.update((s) => s.enabled = false));
}

void main() {
  group('Settings › AI public link', () {
    Future<(AiConnector, Settings)> pump(WidgetTester tester) async {
      await _phone(tester);
      final c = await openTestConnector(tester, FakeWorkspace(), tunnel: fakeTunnel([]));
      final settings = Settings();
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsPage(settings: settings, initial: SettingsSection.ai, ai: c),
        ),
      );
      await tester.tap(find.text('AI'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('ai-tunnel')));
      await tester.pumpAndSettle();
      return (c, settings);
    }

    testWidgets('the first time it goes on the warning shows; Cancel leaves it off, Turn on turns it on', (
      tester,
    ) async {
      final (c, settings) = await pump(tester);
      expect(find.text('Public link for cloud AIs (Cloudflare)'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-tunnel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-tunnel-warning')), findsOneWidget);
      expect(find.text(tunnelWarning), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(c.settings.publicTunnel, false);
      expect(settings.tunnelWarned, false);

      await tester.tap(find.byKey(const ValueKey('ai-tunnel')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-tunnel-confirm')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(c.settings.publicTunnel, true);
      expect(settings.tunnelWarned, true);

      // Off and on again: the warning was seen, so it does not show again.
      await tester.tap(find.byKey(const ValueKey('ai-tunnel')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(c.settings.publicTunnel, false);
      await tester.tap(find.byKey(const ValueKey('ai-tunnel')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-tunnel-warning')), findsNothing);
      expect(c.settings.publicTunnel, true);
    });

    testWidgets('on the local network the switch cannot be turned on', (tester) async {
      final (c, _) = await pump(tester);
      await tester.ensureVisible(find.text('Local network'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Local network'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(c.settings.bind, ConnectorBind.lan);
      expect(tester.widget<KitSwitch>(find.byKey(const ValueKey('ai-tunnel'))).onChanged, isNull);
      await tester.ensureVisible(find.byKey(const ValueKey('ai-tunnel')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-tunnel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-tunnel-warning')), findsNothing);
      expect(c.settings.publicTunnel, false);
      expect(find.textContaining('Needs "This device only"'), findsWidgets);
    });
  });

  group('the AI helper sheet\'s public link', () {
    testWidgets('comes first: a spinner while it starts, then the URL, the header hidden and the steps', (
      tester,
    ) async {
      await _phone(tester);
      final made = <FakeTunnelProcess>[];
      final c = await _onWithTunnel(tester, made);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AiHelperSheet(connector: c)),
        ),
      );
      await _settle(tester);
      expect(find.byKey(const ValueKey('ai-tunnel-starting')), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final tunnelTop = tester.getTopLeft(find.byKey(const ValueKey('ai-helper-tunnel'))).dy;
      expect(tunnelTop, lessThan(tester.getTopLeft(find.byKey(const ValueKey('ai-helper-enabled'))).dy));

      made.single.ready();
      await _settle(tester);
      await tester.pumpAndSettle();
      expect(c.tunnel.status.value.phase, TunnelPhase.ready);
      expect(find.byKey(const ValueKey('ai-tunnel-ready')), findsOneWidget);
      expect(find.text('$fakeTunnelUrl/mcp'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-tunnel-copy-url')), findsOneWidget);
      expect(find.text(_steps), findsOneWidget);
      final header = 'Authorization: Bearer ${c.settings.token}';
      expect(find.text(header), findsNothing);
      await tester.tap(find.byKey(const ValueKey('kit-show-Header')));
      await tester.pumpAndSettle();
      expect(find.text(header), findsOneWidget);
      await _off(tester, c);
    });

    testWidgets('a failed link gives the reason, and Retry starts a new one with a new token', (tester) async {
      await _phone(tester);
      final made = <FakeTunnelProcess>[];
      final c = await _onWithTunnel(tester, made);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AiHelperSheet(connector: c)),
        ),
      );
      made.single.fail();
      await _settle(tester);
      await tester.pumpAndSettle();
      expect(c.tunnel.status.value.phase, TunnelPhase.failed);
      expect(find.byKey(const ValueKey('ai-tunnel-failed')), findsOneWidget);
      expect(find.textContaining('no network'), findsOneWidget);
      final token = c.settings.token;
      await tester.tap(find.byKey(const ValueKey('ai-tunnel-retry')));
      await _settle(tester);
      expect(made, hasLength(2));
      expect(c.settings.token, isNot(token));
      expect(find.byKey(const ValueKey('ai-tunnel-starting')), findsOneWidget);
      made.last.ready();
      await _settle(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-tunnel-ready')), findsOneWidget);
      await _off(tester, c);
    });

    testWidgets('with the public link off there is no link card', (tester) async {
      await _phone(tester);
      final c = await openTestConnector(tester, FakeWorkspace(), tunnel: fakeTunnel([]));
      await tester.runAsync(
        () => c.update(
          (s) => s
            ..port = 0
            ..enabled = true,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AiHelperSheet(connector: c)),
        ),
      );
      await _settle(tester);
      expect(find.byKey(const ValueKey('ai-helper-tunnel')), findsNothing);
      await _off(tester, c);
    });
  });
}

// The update's progress card and the top bar's chip (owner, 2026-12-08): each state at 360x800 with its buttons,
// the chip hidden while idle and opening the card, the prompt showing progress with Update refused elsewhere, and a
// golden of the card's states.
import 'dart:async';
import 'dart:io';

import 'package:caw/ui/kit/controls.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/updates/update_service.dart';
import 'package:caw/platform/update_installer.dart';
import 'package:caw/ui/settings/update_settings.dart';
import 'package:caw/ui/theme.dart';
import 'package:caw/ui/updates/update_progress.dart';
import 'package:caw/ui/updates/update_prompt.dart';
import 'package:caw_services/updates/releases.dart';
import 'package:caw_services/updates/update_fetch.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

final _release = parseGitHubReleases([
  {
    'tag_name': 'v1.0.0-alpha.2',
    'prerelease': true,
    'assets': [
      {
        'name': 'caw-1.0.0-alpha.2-android.apk',
        'size': 52428800,
        'browser_download_url':
            'https://github.com/Kmandevr/C.A.W/releases/download/v1.0.0-alpha.2/caw-1.0.0-alpha.2-android.apk',
      },
    ],
  },
]).single;

class _Installer extends UpdateInstaller {
  int permissionOpened = 0;
  @override
  UpdatePlatform get platform => UpdatePlatform.android;
  @override
  Future<Directory> downloadDir() async => Directory.systemTemp;
  @override
  Future<void> openInstallPermission() async => permissionOpened++;
  @override
  Future<UpdateOutcome> install(File file, AssetKind kind, {bool silent = false}) async =>
      const UpdateOutcome('installing', started: true);
}

class _Source implements UpdateSource {
  @override
  String get name => 'test';
  @override
  Future<List<ReleaseInfo>> releases() async => [_release];
}

class _NoTransport implements UpdateTransport {
  @override
  Future<UpdateResponse> get(Uri url, {required Map<String, String> headers, required Duration timeout}) async =>
      UpdateResponse(status: 404, body: const Stream.empty());
}

UpdateService _service() => UpdateService(
    source: _Source(),
    fetcher: UpdateFetcher(transport: _NoTransport()),
    installer: _Installer(),
    version: '1.0.0-alpha.1');

const _downloading = UpdateTask(UpdatePhase.downloading, got: 12943360, total: 52428800);
const _verifying = UpdateTask(UpdatePhase.verifying);
const _installing = UpdateTask(UpdatePhase.installing, message: 'Confirm the update in Android\'s installer.');
const _restart = UpdateTask(UpdatePhase.ready,
    message: 'v1.0.0-alpha.2 is ready. Restart to finish: close C.A.W and open it again.');
const _failed = UpdateTask(UpdatePhase.failed, message: 'The download answered 500');

UpdateTask _with(UpdateTask t, {bool canInstall = false, bool needsPermission = false}) => UpdateTask(t.phase,
    release: _release,
    got: t.got,
    total: t.total,
    message: t.message,
    canInstall: canInstall,
    needsPermission: needsPermission);

Future<void> _pump(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: Neon.theme(), home: Scaffold(body: child)));
}

void main() {
  group('the card at 360x800', () {
    testWidgets('idle and checking show nothing', (tester) async {
      final s = _service();
      await _pump(tester, UpdateProgressCard(service: s));
      expect(find.byKey(const ValueKey('update-card-title')), findsNothing);
      s.debugTask = const UpdateTask(UpdatePhase.checking);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('update-card-title')), findsNothing);
    });

    testWidgets('downloading: the version, the bar, MB and percent, and Cancel', (tester) async {
      final s = _service();
      await _pump(tester, UpdateProgressCard(service: s));
      s.debugTask = _with(_downloading);
      await tester.pumpAndSettle();
      expect(find.text('UPDATE V1.0.0-ALPHA.2'), findsOneWidget);
      expect(find.text('Downloading'), findsOneWidget);
      expect(find.text('12.3 of 50.0 MB'), findsOneWidget);
      expect(find.text('24%'), findsOneWidget);
      final bar = tester.widget<LinearProgressIndicator>(find.byKey(const ValueKey('update-card-bar')));
      expect(bar.value, closeTo(0.247, 0.001));
      expect(find.byKey(const ValueKey('update-cancel')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('verifying and installing', (tester) async {
      final s = _service();
      await _pump(tester, UpdateProgressCard(service: s));
      s.debugTask = _with(_verifying);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Checking the download'), findsOneWidget);
      s.debugTask = _with(_installing);
      await tester.pumpAndSettle();
      expect(find.text('Installing…'), findsOneWidget);
      expect(find.textContaining('Android\'s installer'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('update-hide')));
      await tester.pumpAndSettle();
      expect(s.task.phase, UpdatePhase.idle, reason: 'an install Android never answered can be put away');
      expect(tester.takeException(), isNull);
    });

    testWidgets('ready: Restart to finish, or Install now for a waiting download', (tester) async {
      final s = _service();
      await _pump(tester, UpdateProgressCard(service: s));
      s.debugTask = _with(_restart);
      await tester.pumpAndSettle();
      expect(find.text('Restart to finish'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-install-now')), findsNothing);
      s.debugTask = _with(const UpdateTask(UpdatePhase.ready, message: 'Downloaded: press Install now.'), canInstall: true);
      await tester.pumpAndSettle();
      expect(find.text('Ready to install'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-install-now')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('update-done')));
      await tester.pumpAndSettle();
      expect(s.task.phase, UpdatePhase.idle);
      expect(find.byKey(const ValueKey('update-card-title')), findsNothing);
    });

    testWidgets('failed: the reason, Retry, and Open settings when installing is not allowed', (tester) async {
      final s = _service();
      await _pump(tester, UpdateProgressCard(service: s));
      s.debugTask = _with(_failed);
      await tester.pumpAndSettle();
      expect(find.text('Update failed'), findsOneWidget);
      expect(find.text('The download answered 500'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-retry')), findsOneWidget);
      expect(find.byKey(const ValueKey('update-open-settings')), findsNothing);
      s.debugTask = _with(const UpdateTask(UpdatePhase.failed, message: 'Allow C.A.W to install apps.'),
          needsPermission: true);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('update-open-settings')));
      expect((s.installer as _Installer).permissionOpened, 1);
      await tester.tap(find.byKey(const ValueKey('update-close')));
      await tester.pumpAndSettle();
      expect(s.task.phase, UpdatePhase.idle);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('the chip: nothing while idle, the percent while downloading, a tap opens the card', (tester) async {
    final s = _service();
    await _pump(tester, Align(alignment: Alignment.topRight, child: UpdateChip(service: s)));
    expect(find.byKey(const ValueKey('update-chip')), findsNothing);
    s.debugTask = _with(_downloading);
    await tester.pumpAndSettle();
    expect(find.text('24%'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('update-chip')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-sheet')), findsOneWidget);
    expect(find.text('12.3 of 50.0 MB'), findsOneWidget);
    s.debugTask = _with(_failed);
    await tester.pumpAndSettle();
    expect(find.text('Failed'), findsOneWidget);
    s.dismiss();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-sheet')), findsNothing, reason: 'the sheet closes with the task');
    expect(find.byKey(const ValueKey('update-chip')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings: Update now is disabled and says what runs while an update is busy', (tester) async {
    final s = _service();
    await tester.runAsync(s.check);
    await _pump(tester, SingleChildScrollView(child: UpdateSettings(service: s)));
    await tester.pumpAndSettle();
    expect(tester.widget<KitButton>(find.byKey(const ValueKey('update-now-settings'))).onPressed, isNotNull);
    s.debugTask = _with(_downloading);
    await tester.pumpAndSettle();
    final button = tester.widget<KitButton>(find.byKey(const ValueKey('update-now-settings')));
    expect(button.onPressed, isNull);
    expect(find.descendant(of: find.byKey(const ValueKey('update-now-settings')), matching: find.text('Downloading 24%')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('update-cancel')), findsOneWidget, reason: 'the card in Settings');
    expect(tester.widget<KitButton>(find.byKey(const ValueKey('update-check-now'))).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the prompt: Update refused while another update runs; this offer\'s update shows its card and Hide',
      (tester) async {
    final s = _service();
    await tester.runAsync(s.check);
    final state = AppState(settings: Settings());
    addTearDown(state.dispose);
    s.debugTask = _with(_downloading);
    await _pump(tester,
        UpdatePromptHost(state: state, service: s, busy: () => false, settle: const Duration(milliseconds: 10), child: const SizedBox()));
    state.ready = true;
    state.clipSelectionChanged();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('update-prompt')), findsOneWidget);
    // The download running is this offer's: progress in place, and Hide.
    expect(find.text('12.3 of 50.0 MB'), findsOneWidget);
    expect(find.byKey(const ValueKey('update-prompt-hide')), findsOneWidget);
    expect(tester.takeException(), isNull, reason: 'the prompt with its card fits');
    expect(find.byKey(const ValueKey('update-now')), findsNothing);
    // Another release's update running (from Install another version): Update disabled, saying so.
    s.debugTask = const UpdateTask(UpdatePhase.verifying);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull, reason: 'no overflow while the card changes');
    final update = tester.widget<FilledButton>(find.byKey(const ValueKey('update-now')));
    expect(update.onPressed, isNull);
    expect(find.text('Checking download…'), findsOneWidget);
    s.debugTask = UpdateTask.idle;
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('update-now'))).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('golden: the card while downloading, installing, ready and failed, phone', (tester) async {
    final services = [for (var i = 0; i < 4; i++) _service()];
    services[0].debugTask = _with(_downloading);
    services[1].debugTask = _with(_installing);
    services[2].debugTask = _with(_restart);
    services[3].debugTask = _with(_failed);
    await pumpGolden(
        tester,
        Scaffold(
          backgroundColor: Colors.transparent,
          body: SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: Column(children: [for (final s in services) UpdateProgressCard(service: s)]),
            ),
          ),
        ),
        const Size(360, 800));
    await expectLater(goldenScreen, matchesGoldenFile('goldens/update_card_phone.png'));
  });
}

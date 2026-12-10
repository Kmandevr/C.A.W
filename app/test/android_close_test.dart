// Closing C.A.W from Android's Recents and silencing notification sounds while it is open (owner, 2026-12-04): the
// silencer follows the setting, the foreground and the transport; the close stops playback, saves and gives the
// user's Do Not Disturb back; the settings row and the platform channels carry it (the transport cases need CAW_LIB).
import 'dart:async';
import 'dart:io';

import 'package:caw/ui/kit/controls.dart';
import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_close.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/notification_silencer.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/platform/app_close.dart';
import 'package:caw/platform/notification_silence.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw/ui/silence_notifications_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeSilence implements NotificationSilence {
  bool access = true, canSilence = true;
  @override
  Future<bool> supported() async => canSilence;
  final calls = <String>[];
  int opened = 0;
  @override
  Future<bool?> granted() async => access;
  @override
  Future<bool> openAccessSettings() async {
    opened++;
    return true;
  }

  @override
  Future<bool> set(bool on) async {
    calls.add(on ? 'on' : 'off');
    return on && access;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final lib = Platform.environment['CAW_LIB'];
  final noEngine = lib == null || lib.isEmpty;

  AppState bare({bool silence = true}) {
    final s = AppState(settings: Settings()..silenceNotifications = silence);
    addTearDown(s.dispose);
    return s;
  }

  ({NotificationSilencer n, FakeSilence p}) silencer(AppState s) {
    final p = FakeSilence();
    final n = NotificationSilencer(s, p, recorder: () => null);
    addTearDown(n.dispose);
    return (n: n, p: p);
  }

  Future<void> settle(NotificationSilencer n) async {
    await Future<void>.delayed(Duration.zero);
    await n.settled();
  }

  test('the setting is off by default and saved', () {
    expect(Settings().silenceNotifications, isFalse);
    final s = Settings()..silenceNotifications = true;
    final back = Settings()..fromJson(s.toJson());
    expect(back.silenceNotifications, isTrue);
  });

  test('off, nothing is ever asked; on, sounds are silenced in front and given back behind', () async {
    final s = bare(silence: false);
    final t = silencer(s);
    await settle(t.n);
    s.foreground.value = false;
    s.foreground.value = true;
    await settle(t.n);
    expect(t.p.calls, isEmpty, reason: 'the setting is off');
    await s.settings.update((x) => x.silenceNotifications = true);
    await settle(t.n);
    expect(t.p.calls, ['on']);
    expect(t.n.silenced, isTrue);
    s.foreground.value = false;
    await settle(t.n);
    expect(t.p.calls, ['on', 'off'], reason: 'behind and stopped: the user\'s own setting comes back');
    expect(t.n.silenced, isFalse);
    s.foreground.value = true;
    await settle(t.n);
    expect(t.p.calls, ['on', 'off', 'on']);
    await s.settings.update((x) => x.silenceNotifications = false);
    await settle(t.n);
    expect(t.p.calls, ['on', 'off', 'on', 'off'], reason: 'turned off: given back at once');
  });

  test('without the access it is asked again on return to the app, not on every change', () async {
    final s = bare();
    final p = FakeSilence()..access = false;
    final n = NotificationSilencer(s, p, recorder: () => null);
    addTearDown(n.dispose);
    await settle(n);
    expect(p.calls, ['on']);
    expect(n.silenced, isFalse);
    s.stopPlayback();  // an ordinary change (it notifies)
    await settle(n);
    expect(p.calls, ['on'], reason: 'an ordinary change does not ask again');
    p.access = true;  // granted on the system page
    s.foreground.value = false;
    await settle(n);
    s.foreground.value = true;
    await settle(n);
    expect(p.calls.last, 'on');
    expect(n.silenced, isTrue);
  });

  test('below Android 10 nothing is ever asked, whatever the setting', () async {
    final s = bare();
    final p = FakeSilence()..canSilence = false;
    final n = NotificationSilencer(s, p, recorder: () => null);
    addTearDown(n.dispose);
    await settle(n);
    s.foreground.value = false;
    s.foreground.value = true;
    await settle(n);
    await n.release();
    expect(p.calls, isEmpty);
  });

  test('the close gives the user\'s setting back and closes nothing more without an engine', () async {
    final s = bare();
    final t = silencer(s);
    await settle(t.n);
    var saved = 0;
    Future<void> saver() async => saved++;
    AppClose.savers.add(saver);
    addTearDown(() => AppClose.savers.remove(saver));
    await AppClose.run(s, silencer: t.n);
    expect(saved, 1);
    expect(t.p.calls, ['on', 'off']);
    expect(t.n.silenced, isFalse);
  });

  testWidgets('one deadline covers the whole close: a take that will not stop and a save that hangs end within it',
      (tester) async {
    final s = bare();
    final p = FakeSilence();
    final n = NotificationSilencer(s, p, recorder: () => null);
    addTearDown(n.dispose);
    Future<void> hangs() => Completer<void>().future;
    AppClose.savers.add(hangs);
    addTearDown(() => AppClose.savers.remove(hangs));
    var done = false;
    unawaited(AppClose.run(s,
            silencer: n,
            limit: const Duration(milliseconds: 200),
            stopTake: () => Completer<void>().future,
            flush: () => Completer<void>().future)
        .then((_) => done = true));
    await tester.pump(const Duration(milliseconds: 199));
    expect(done, isFalse);
    await tester.pump(const Duration(milliseconds: 2));
    expect(done, isTrue, reason: 'the stop, the saves and the rest share one budget, not one each');
    expect(AppClose.limit + const Duration(milliseconds: 500), lessThanOrEqualTo(AppClose.nativeLimit),
        reason: 'the native side ends the process only after the whole Dart budget, with a margin');
  });

  test('the save starts only after the take has stopped and been placed; savers before the project', () async {
    final s = bare(silence: false);
    final t = silencer(s);
    final order = <String>[];
    Future<void> saver() async => order.add('saver');
    AppClose.savers.add(saver);
    addTearDown(() => AppClose.savers.remove(saver));
    await AppClose.run(s, silencer: t.n, stopTake: () async {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      order.add('take placed');
    }, flush: () async => order.add('project'));
    expect(order, ['take placed', 'saver', 'project']);
  });

  test('a take that cannot stop in time is given up, and the saves still run in what is left', () async {
    final s = bare(silence: false);
    final t = silencer(s);
    final order = <String>[];
    await AppClose.run(s,
        silencer: t.n,
        limit: const Duration(milliseconds: 300),
        stopTake: () => Completer<void>().future,
        flush: () async => order.add('project'));
    expect(order, ['project']);
  });

  group('with the engine', () {
    AppState app() {
      final s = AppState(settings: Settings()..silenceNotifications = true);
      s.engine = Engine.create();
      s.project = s.demoProject();
      s.ready = true;
      s.starting = false;
      s.useAudioDevice = false;
      addTearDown(s.dispose);
      return s;
    }

    test('playing behind keeps the sounds silenced; stopping behind gives them back', () async {
      final s = app();
      final t = silencer(s);
      await settle(t.n);
      s.togglePlay();
      s.foreground.value = false;
      await settle(t.n);
      expect(t.p.calls, ['on'], reason: 'still playing behind the app');
      s.stopPlayback();
      await settle(t.n);
      expect(t.p.calls, ['on', 'off']);
    }, skip: noEngine);

    test('the close stops the transport, saves and gives Do Not Disturb back', () async {
      final s = app();
      final t = silencer(s);
      await settle(t.n);
      s.togglePlay();
      expect(s.transportOn, isTrue);
      await AppClose.run(s, silencer: t.n);
      expect(s.transportOn, isFalse);
      expect(s.paused, isFalse, reason: 'a stop, not a pause');
      expect(t.p.calls.last, 'off');
    }, skip: noEngine);
  });

  test('the Android channels: close is answered once the close has run; silence calls carry their arguments',
      () async {
    const close = MethodChannel('caw/app_close');
    var ran = 0;
    listenForAppClose(() async => ran++, channel: close);
    final reply = await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
        'caw/app_close', const StandardMethodCodec().encodeMethodCall(const MethodCall('close')), (_) {});
    expect(ran, 1);
    expect(const StandardMethodCodec().decodeEnvelope(reply!), isTrue);

    const channel = MethodChannel('caw/notification_silence');
    final seen = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
      seen.add(c);
      return switch (c.method) { 'granted' => false, 'set' => true, 'supported' => true, _ => true };
    });
    addTearDown(() =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    const a = AndroidNotificationSilence();
    expect(await a.supported(), isTrue);
    expect(await a.granted(), isFalse);
    expect(await a.set(true), isTrue);
    expect(await a.openAccessSettings(), isTrue);
    expect([for (final c in seen) c.method], ['supported', 'granted', 'set', 'openAccessSettings']);
    expect(seen[2].arguments, {'on': true});
    expect(await const NoNotificationSilence().granted(), isNull);
    expect(await const NoNotificationSilence().supported(), isFalse);
  });

  test('the setting is an Android-only row under Audio device › Unplugging and interruptions, found by its words', () {
    final e = settingEntry('audio.silenceNotifications')!;
    expect(e.card, SettingsCard.interruptions);
    expect(androidOnlySettings, contains('audio.silenceNotifications'));
    expect(e.matches('do not disturb'), isTrue);
    expect(e.matches('notification sounds'), isTrue);
  });

  testWidgets('the row: turning it on without the access opens the access page and says so', (tester) async {
    final settings = Settings();
    final p = FakeSilence()..access = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: settings,
          builder: (_, _) => SilenceNotificationsRow(settings: settings, state: null, platform: p),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Silence notification sounds while C.A.W is open'), findsOneWidget);
    expect(find.textContaining('Notifications still show but make no sound'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('switch-audio.silenceNotifications')));
    await tester.pumpAndSettle();
    expect(settings.silenceNotifications, isTrue);
    expect(p.opened, 1);
    expect(find.textContaining('Needs Do Not Disturb access'), findsOneWidget);
  });

  testWidgets('the row: with the access, on says what it does and opens nothing', (tester) async {
    final settings = Settings();
    final p = FakeSilence();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: settings,
          builder: (_, _) => SilenceNotificationsRow(settings: settings, state: null, platform: p),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('switch-audio.silenceNotifications')));
    await tester.pumpAndSettle();
    expect(p.opened, 0);
    expect(find.textContaining('calls and alarms still ring'), findsOneWidget);
  });

  testWidgets('the row: below Android 10 it is shown greyed out, saying why', (tester) async {
    final settings = Settings();
    final p = FakeSilence()..canSilence = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: settings,
          builder: (_, _) => SilenceNotificationsRow(settings: settings, state: null, platform: p),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final tile = tester.widget<KitSwitch>(find.byKey(const ValueKey('switch-audio.silenceNotifications')));
    expect(tile.onChanged, isNull, reason: 'greyed out, not hidden');
    expect(find.textContaining('Needs Android 10 or newer'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('switch-audio.silenceNotifications')), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(settings.silenceNotifications, isFalse);
    expect(p.opened, 0);
  });
}

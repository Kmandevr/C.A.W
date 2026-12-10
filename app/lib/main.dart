// Entry point: loads the settings, starts the app state (engine, audio, startup choice) and shows the shell.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'engine/component_bench.dart';
import 'model/ai/ai_app.dart';
import 'model/app_state.dart';
import 'model/audio_record.dart';
import 'model/busy_work.dart';
import 'model/companion/companion_updates.dart';
import 'model/automation_writer.dart';
import 'model/av_sync.dart';
import 'model/app_close.dart';
import 'model/background_playback.dart';
import 'model/media_transport.dart';
import 'model/notification_silencer.dart';
import 'model/component_bench.dart';
import 'model/live_midi.dart';
import 'model/midi_out_routing.dart';
import 'model/problem_log.dart';
import 'model/settings.dart';
import 'model/telemetry/app_telemetry.dart';
import 'package:caw_services/updates/update_fetch.dart';
import 'model/updates/update_service.dart';
import 'platform/companion_link.dart';
import 'platform/desktop_window.dart';
import 'platform/distribution.dart';
import 'platform/display_rate.dart';
import 'platform/haptics_device.dart';
import 'platform/mic_permission.dart';
import 'platform/update_installer.dart';
import 'platform/update_notification.dart';
import 'platform/app_close.dart';
import 'platform/media_controls.dart';
import 'platform/notification_silence.dart';
import 'platform/playback_service.dart';
import 'platform/midi_input.dart';
import 'platform/midi_output.dart';
import 'ui/frame_rate.dart';
import 'ui/glass.dart';
import 'ui/haptics.dart';
import 'ui/keyboard/keyboard_layer.dart';
import 'ui/ai/ai_prompt_host.dart';
import 'ui/back_dispatcher.dart';
import 'ui/page_closer.dart';
import 'ui/shell.dart';
import 'ui/startup_screen.dart';
import 'ui/theme.dart';
import 'ui/updates/update_prompt.dart';
import 'version.dart';
import 'ui/egg_layer.dart';

Future<void> main(List<String> args) async {
  final startup = Stopwatch()..start(); // the telemetry report's startup time (to the first project open)
  WidgetsFlutterBinding.ensureInitialized();
  // A small Windows update staged by the last run is swapped in first, before the window shows; the new build then
  // starts in a fresh process, with this run's arguments, and this one ends.
  // The companion app's link (docs/companion-protocol.md), chosen once: Android's service, or none. Without a
  // companion installed, updates, telemetry and feedback take today's in-app path.
  final companion = platformCompanionLink();
  CompanionLink.current = companion;
  final updateInstaller = CompanionUpdateInstaller(companion, platformUpdateInstaller());
  final staged = await updateInstaller.finishStaged(args);
  if (staged.relaunch) exit(0);
  // Open alpha: errors are kept (on the device only) for "Report a problem", then handled as before.
  final flutterError = FlutterError.onError;
  FlutterError.onError = (details) {
    ProblemLog.add(details.exception, details.stack);
    flutterError?.call(details);
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    ProblemLog.add(error, stack);
    return false;
  };
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['JetBrains Mono'], await rootBundle.loadString('assets/fonts/OFL.txt'));
    // Recorded sounds built into the engine (1.1.3): CC-BY needs the credit, the licence and what was changed.
    yield LicenseEntryWithLineBreaks(['Salamander Grand Piano (Starling)', 'Karoryfer drums (Rook)'], await rootBundle.loadString('assets/legal/SOUNDS.txt'));
    // cloudflared, bundled for the AI connector's public tunnel (lib/model/ai/ai_tunnel.dart).
    yield LicenseEntryWithLineBreaks(['cloudflared'], await rootBundle.loadString('assets/legal/CLOUDFLARED.txt'));
    yield LicenseEntryWithLineBreaks(['cloudflared (Go modules)'], await rootBundle.loadString('assets/legal/CLOUDFLARED-THIRD-PARTY.txt'));
  });
  Haptics.device = platformHapticsDevice(); // the vibrator's fine primitives on Android
  ComponentBenchBackend.current = const EngineComponentBench(); // the plug-in benchmark (engine API 30)
  DesktopWindow.current = platformDesktopWindow(); // the window's title and files opened with or dropped on it
  final settings = await Settings.open();
  // The frame-rate setting: the screen's rates, then Auto's idle drop or the cap (Settings keeps its cap up to date).
  final frameRate = FrameRateController(device: platformDisplayRate())
    ..setCap(settings.frameRate)
    ..setProfileCap(settings.profileFrameCap);
  FrameRateController.current = frameRate;
  // Asked for before the first frame (behind the native splash), so the startup reveal doesn't change rate partway;
  // a slow answer doesn't hold the launch up.
  await frameRate.start().timeout(const Duration(milliseconds: 300), onTimeout: () {});
  final state = AppState(settings: settings);
  // The UI at 60 Hz while a song plays, always (owner, 2026-11-24).
  state.addListener(() => frameRate.setPlaying(state.transportOn));
  // What follows the audio is drawn for when its frame lights up, at the rate the app draws at while things move.
  state.avSync.refreshHz = () => frameRate.movingRate > 0 ? frameRate.movingRate : AvSync.screenHz();
  // One MIDI listener for the app's life, above the shell (which a theme change rebuilds).
  LiveMidi.current = LiveMidi(state, platformMidiInput(clock: () => state.engine?.midiClockNs ?? 0));
  AutomationWriter.current = AutomationWriter(state); // the transport's Automate button
  // MIDI out (engine API 48): the ports' devices from the settings, and the sender attached while one is open.
  MidiOutRouting.current = MidiOutRouting.forApp(state, platformMidiOutput());
  // Audio recording follows the transport's Record (armed audio tracks); the input choice is app-wide.
  final midi = LiveMidi.current!;
  AudioRecorder.current = AudioRecorder(state, permission: platformMicPermission())
    ..follow(midi, () => midi.recording)
    ..load();

  // The update check (Settings › Privacy and updates › Updates): its choices load before the first frame, so the startup screen
  // can say "Update available"; the check itself runs after the app is shown (UpdatePromptHost).
  // The Play build has no updater of its own: Google Play updates it (platform/distribution.dart).
  if (selfUpdates) {
    final fetcher = UpdateFetcher();
    final updates = UpdateService(
      source: CompanionUpdateSource(companion, GitHubReleasesSource(fetcher)),
      fetcher: fetcher,
      installer: updateInstaller,
      notifier: platformUpdateNotifier(),
      store: settings.dir == null ? null : File('${settings.dir!.path}${Platform.pathSeparator}updates.json'),
    );
    await updates.load();
    if (staged.note != null) updates.downloadedNote = staged.note; // "Updated to …", said once after the start
    UpdateService.running = updates;
  }

  // Anonymous telemetry and feedback (docs/app.md "Privacy, telemetry and feedback"); its first-run page shows over
  // the shell once it has loaded and the startup screen has gone, before any update prompt (ui/app_prompts.dart).
  unawaited(startAppTelemetry(state, startup: startup, companion: companion));
  // Background playback: Android's foreground service while playing or recording, its notification driving the
  // transport (background_playback.dart).
  final background = BackgroundPlayback(state, platformPlaybackService());
  BackgroundPlayback.current = background;
  // Other apps' audio and the media buttons: the audio focus while playing, and the media session's buttons drive the
  // transport through the same handling as the notification's (media_transport.dart).
  MediaTransport.current = MediaTransport(state, platformMediaControls(), act: background.act);
  // Settings › Audio device › Unplugging and interruptions › Silence notification sounds while C.A.W is open (notification_silencer.dart).
  NotificationSilencer.current = NotificationSilencer(state, platformNotificationSilence());
  // Swiping C.A.W away from Recents (Android) closes it after a last save (app_close.dart).
  listenForAppClose(() => AppClose.run(state));
  // The AI connector (docs/ai-connector.md): made once, listening only while the user has it on; closing the app
  // stops it and writes its history.
  unawaited(AiApp.start(state, appVersion: appVersionAndCommit));
  AppClose.savers.add(AiApp.close);

  runApp(CawApp(state: state));
  state.init();
}

class CawApp extends StatefulWidget {
  const CawApp({super.key, required this.state});
  final AppState state;

  @override
  State<CawApp> createState() => _CawAppState();
}

class _CawAppState extends State<CawApp> with WidgetsBindingObserver {
  AppState get state => widget.state;

  // Which route is in front (Esc closes closable pages) and the one Back handler (back_dispatcher.dart).
  final BackDispatcher _closer = BackDispatcher();

  // The theme with what it was made from: a change that leaves the look alone keeps the same theme, so nothing that
  // reads the theme rebuilds for it.
  ThemeData? _theme;
  Object? _themeFrom;

  ThemeData _themeFor(Settings s) {
    final from = (s.activeTheme, s.compact, Glass.active, s.uiFont, s.roundness, s.corners);
    if (_theme == null || from != _themeFrom) {
      _theme = Neon.theme(look: s.activeTheme, compact: s.compact, fontFamily: s.uiFont.family, roundness: s.roundness);
      _themeFrom = from;
    }
    return _theme!;
  }

  @override
  void initState() {
    super.initState();
    // The system's light or dark mode, for Mode: Follow system (known before the first frame, then followed live).
    WidgetsBinding.instance.addObserver(this);
    state.settings.setPlatformBrightness(WidgetsBinding.instance.platformDispatcher.platformBrightness, quiet: true);
    state.settings.addListener(_settingsChanged);
  }

  @override
  void didChangePlatformBrightness() =>
      state.settings.setPlatformBrightness(WidgetsBinding.instance.platformDispatcher.platformBrightness);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    state.settings.removeListener(_settingsChanged);
    super.dispose();
  }

  // A Settings slider being dragged (adjust) is shown by the Settings page itself: the app around it stays as it is.
  void _settingsChanged() {
    if (!state.settings.adjusting) setState(() {});
  }

  // The update prompt and automatic updates sit above the shell (no prompt while playing, recording or rendering).
  Widget _withUpdates(Widget shell) {
    final updates = UpdateService.running;
    if (updates == null) return shell;
    return UpdatePromptHost(
      state: state,
      service: updates,
      busy: () =>
          state.meters.playing ||
          (LiveMidi.current?.recording ?? false) ||
          (AudioRecorder.current?.recording ?? false) ||
          BusyWork.any,
      child: shell,
    );
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'C.A.W',
    debugShowCheckedModeBanner: false,
    themeAnimationDuration: Duration.zero, // theme edits repaint once, with no animation frames
    theme: _themeFor(state.settings),
    navigatorObservers: [_closer],
    // The glass backdrop sits behind every route (glass off: the plain background). The theme's text size scales
    // the system's.
    builder: (context, child) {
      // Keys from a page, menu or sheet in front reach the key router; the focus ring and the hint strip draw on top.
      final body = EggLayer(settings: state.settings, state: state, child: GlassBackdrop(child: PageCloser(observer: _closer,
          child: KeyboardLayer(observer: _closer, child: child ?? const SizedBox.shrink()))));
      final scale = state.settings.textScale;
      if (scale == 1) return body;
      final mq = MediaQuery.of(context);
      return MediaQuery(
          data: mq.copyWith(textScaler: TextScaler.linear(mq.textScaler.scale(16) / 16 * scale)), child: body);
    },
    // A new key after a theme or glass change (including a profile that turns glass or blur off) rebuilds every screen, so colours fixed at build time repaint too.
    // The startup screen stays in front until the project is open, then fades away over the shell.
    home: StartupGate(
        state: state,
        // The AI's permission prompt rises over whatever is in front (ui/ai/ai_prompt_host.dart).
        child: AiPromptHost(
            connector: AiApp.current,
            child: _withUpdates(
                Shell(key: ValueKey((state.settings.lookRevision, Glass.active, Glass.blurChosen)), state: state)))),
  );
}

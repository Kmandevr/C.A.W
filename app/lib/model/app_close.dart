// Closing the app from Android's Recents (owner, 2026-12-04; AppClose.kt): playback and any take stop, everything
// unsaved is saved, notification sounds come back and the audio device closes, within a time limit, before the
// native side ends the processes.
import 'dart:async';

import 'app_state.dart';
import 'audio_record.dart';
import 'notification_silencer.dart';

class AppClose {
  /// What else holds unsaved work (the shell's dock and Build's code), registered while it is shown.
  static final savers = <Future<void> Function()>{};

  /// How long the saves get; the native side gives the whole close two seconds.
  static Duration saveLimit = const Duration(milliseconds: 1500);

  /// Runs the close for [state]. Never throws; a save still running at the limit is left behind.
  static Future<void> run(AppState state, {AudioRecorder? recorder, NotificationSilencer? silencer}) async {
    try {
      final rec = recorder ?? AudioRecorder.current;
      // A take running stops and is placed first, so the save holds it.
      if (rec != null && rec.recording) await rec.stop().timeout(saveLimit, onTimeout: () => null);
      state.stopPlayback();
      await Future.wait([for (final s in savers.toList()) s(), state.flush()]).timeout(saveLimit);
    } catch (_) {
      // A failed or slow save: the autosave already wrote what it last had; the close goes on.
    }
    try {
      await (silencer ?? NotificationSilencer.current)?.release().timeout(const Duration(milliseconds: 300));
    } catch (_) {}
    state.engine?.stopAudio();
  }
}

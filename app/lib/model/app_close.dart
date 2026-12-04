// Closing the app from Android's Recents (owner, 2026-12-04; AppClose.kt): a take running stops and is placed, the
// transport stops, everything unsaved is saved, notification sounds come back and the audio device closes, all within
// one deadline that ends well before the native side ends the processes.
import 'dart:async';

import 'app_state.dart';
import 'audio_record.dart';
import 'notification_silencer.dart';

class AppClose {
  /// What else holds unsaved work (the shell's dock and Build's code), registered while it is shown.
  static final savers = <Future<void> Function()>{};

  /// The whole close's budget on this side.
  static const limit = Duration(milliseconds: 1500);

  /// When the native side ends the processes whatever this side is doing (AppClose.kt's LIMIT_MS; kept equal).
  static const nativeLimit = Duration(milliseconds: 2500);

  /// Runs the close for [state] within [limit]. Never throws. Order: the take stops and is placed (given up after
  /// half the budget: its file stays in the recordings folder), then the savers, then the project, then the
  /// notification silence and the device; once the deadline has passed, each remaining step is skipped. [stopTake] and [flush] replace the recorder's stop and the project's save (tests).
  static Future<void> run(AppState state,
      {NotificationSilencer? silencer,
      Duration limit = limit,
      Future<void> Function()? stopTake,
      Future<void> Function()? flush}) async {
    // One deadline for every step: once it has passed, each remaining step is given up at once.
    final deadline = Completer<void>();
    final timer = Timer(limit, deadline.complete);
    Future<void> within(Future<void> Function() step, [Future<void>? sooner]) async {
      if (deadline.isCompleted) return;
      try {
        await Future.any([step().catchError((Object _) {}), deadline.future, ?sooner]);
      } catch (_) {
        // a step that threw synchronously: the close goes on
      }
    }

    // The take gets at most half the budget, so the saves always have the rest.
    final rec = AudioRecorder.current;
    final stop = stopTake ?? (rec != null && rec.recording ? () => rec.stop() : null);
    if (stop != null) {
      final half = Completer<void>();
      final t = Timer(limit ~/ 2, half.complete);
      await within(stop, half.future);
      t.cancel();
    }
    state.stopPlayback();
    // Each saver in turn, then the project, which the savers may have changed (Build's code goes into it).
    for (final s in savers.toList()) {
      await within(s);
    }
    await within(flush ?? state.flush);
    final n = silencer ?? NotificationSilencer.current;
    if (n != null) await within(n.release);  // the native side turns it off too, whatever happens here
    timer.cancel();
    state.engine?.stopAudio();
  }
}

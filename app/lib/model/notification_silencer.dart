// Silence notification sounds while C.A.W is open (owner, 2026-12-04): with the setting on, C.A.W's own Do Not Disturb
// rule silences notification sounds (they still show) while the app is in front or plays or records, and is turned off
// when it goes behind stopped, stops playing behind, or closes (lib/platform/notification_silence.dart). The user's own
// Do Not Disturb is never changed. Below Android 10 nothing is asked.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../platform/notification_silence.dart';
import 'app_state.dart';
import 'audio_record.dart';

class NotificationSilencer {
  NotificationSilencer(this.state, this.platform, {AudioRecorder? Function()? recorder})
      : _recorder = recorder ?? (() => AudioRecorder.current) {
    state.addListener(_onState);
    state.foreground.addListener(_retry);
    state.settings.addListener(_retry);
    unawaited(platform.supported().then((yes) {
      _supported = yes;
      if (yes) _sync(retry: true);
    }));
  }

  bool _supported = false;  // until the platform has said so, nothing is asked

  /// The app's one (main.dart), for the settings row and the close.
  static NotificationSilencer? current;

  final AppState state;
  final NotificationSilence platform;
  final AudioRecorder? Function() _recorder;
  AudioRecorder? _watched;
  bool _disposed = false;

  /// Whether the sounds should be silenced now: the setting on, and C.A.W in front, playing or recording.
  bool get wanted =>
      !_disposed &&
      state.settings.silenceNotifications &&
      (state.foreground.value || state.transportOn || (_recorder()?.recording ?? false));

  /// Whether the platform said C.A.W's rule is on, at the last answer (read back from Android, not assumed).
  bool get silenced => _silenced;
  bool _silenced = false;

  bool? _asked;  // what was last asked for
  Future<void>? _queue;

  void _onState() => _sync();
  // In front again (perhaps back from granting the access) or the setting changed: asked again even if unchanged.
  void _retry() => _sync(retry: true);

  void _sync({bool retry = false}) {
    if (_disposed || !_supported) return;
    final r = _recorder();
    if (!identical(r, _watched)) {
      _watched?.removeListener(_onState);
      _watched = r;
      r?.addListener(_onState);
    }
    final want = wanted;
    if (want == _asked && !(retry && want && !_silenced)) return;
    // Nothing was ever silenced: the first "off" has nothing to put back.
    if (_asked == null && !want) {
      _asked = false;
      return;
    }
    _asked = want;
    _run(want);
  }

  void _run(bool on) {
    final before = _queue;
    _queue = () async {
      if (before != null) await before;
      final now = await platform.set(on);
      if (on == _asked) _silenced = now;
      if (!on) _silenced = false;
    }();
  }

  /// The app is closing: C.A.W's rule goes off before the process ends (the native side turns it off too).
  Future<void> release() async {
    if (_asked == true || _silenced) {
      _asked = false;
      _run(false);
    }
    await settled();
  }

  /// Settles pending platform calls (tests).
  @visibleForTesting
  Future<void> settled() => _queue ?? Future<void>.value();

  void dispose() {
    if (_asked == true || _silenced) unawaited(platform.set(false));
    _disposed = true;
    state.removeListener(_onState);
    state.foreground.removeListener(_retry);
    state.settings.removeListener(_retry);
    _watched?.removeListener(_onState);
  }
}

// Other apps' audio and the media buttons (owner, 2026-12-02): when the transport starts playing or a recording starts,
// C.A.W asks for the audio focus so other apps playing media pause; losing it pauses C.A.W (no auto-resume); Stop gives
// it back. The media session follows the transport, and its buttons drive it (lib/platform/media_controls.dart).
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../platform/media_controls.dart';
import '../platform/playback_service.dart';
import 'app_state.dart';
import 'audio_record.dart';

class MediaTransport {
  /// [act] runs a media button's command on the transport (main.dart: [BackgroundPlayback.act], which keeps the
  /// playback notification right when it pauses from behind the app).
  MediaTransport(this.state, this.controls, {required this.act, AudioRecorder? Function()? recorder})
      : _recorder = recorder ?? (() => AudioRecorder.current) {
    state.addListener(_sync);
    _commands = controls.commands.listen(_onCommand);
    _focusLost = controls.focusLost.listen((_) => _onFocusLost());
    _sync();
  }

  /// The app's one (main.dart).
  static MediaTransport? current;

  final AppState state;
  final MediaControls controls;
  final void Function(PlaybackAction) act;
  final AudioRecorder? Function() _recorder;
  late final StreamSubscription<PlaybackAction> _commands;
  late final StreamSubscription<void> _focusLost;
  AudioRecorder? _watched;
  bool _disposed = false;

  /// Whether C.A.W asked for the audio focus and has not given it back or lost it.
  bool get holdsFocus => _focus;
  bool _focus = false;

  bool _active = false;  // playing or recording, at the last sync
  MediaControlState? _sent;
  String? _sentTitle;
  Future<void>? _queue;  // the platform calls, in order

  void _watchRecorder() {
    final r = _recorder();
    if (identical(r, _watched)) return;
    _watched?.removeListener(_sync);
    _watched = r;
    r?.addListener(_sync);
  }

  /// Paused keeps the focus (the documented choice for a pause the user may resume); a stop gives it back.
  MediaControlState get _state {
    if (state.transportOn || (_recorder()?.recording ?? false)) return MediaControlState.playing;
    return state.pausedStep != null ? MediaControlState.paused : MediaControlState.stopped;
  }

  void _run(Future<void> Function() call) {
    final before = _queue;
    _queue = () async {
      if (before != null) await before;
      await call();
    }();
  }

  void _sync() {
    if (_disposed) return;
    _watchRecorder();
    final now = _state;
    final active = now == MediaControlState.playing;
    if (active && !_active) {
      // Asked each time playing starts: Android 12+ keeps a player that lost the focus muted until it asks again.
      // C.A.W plays whether it is granted or not (the user pressed Play; a call in progress refuses it).
      _focus = true;
      _run(controls.requestFocus);
    } else if (now == MediaControlState.stopped && _focus) {
      _focus = false;
      _run(controls.abandonFocus);
    }
    _active = active;
    final title = state.project.name;
    if (now != _sent || title != _sentTitle) {
      _sent = now;
      _sentTitle = title;
      _run(() => controls.setState(now, title: title));
    }
  }

  void _onCommand(PlaybackAction a) {
    if (!_disposed) act(a);
  }

  // Another app plays, or a call came in: C.A.W pauses (a pause, not a duck) and stays paused until the user plays.
  void _onFocusLost() {
    if (_disposed) return;
    _focus = false;
    if (_state == MediaControlState.playing) act(PlaybackAction.pause);
  }

  /// Settles pending platform calls (tests).
  @visibleForTesting
  Future<void> settled() => _queue ?? Future<void>.value();

  void dispose() {
    _disposed = true;
    state.removeListener(_sync);
    _watched?.removeListener(_sync);
    unawaited(_commands.cancel());
    unawaited(_focusLost.cancel());
    if (_focus) unawaited(controls.abandonFocus());
  }
}

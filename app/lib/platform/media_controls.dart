// Other apps' audio and the media buttons: Android's audio focus and MediaSession (MediaControls.kt) over
// "caw/media_controls"; Windows and the test builds have none yet (docs/app.md "Other apps' audio and media buttons").
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'playback_service.dart';

/// What the media session tells headsets, cars, watches and the playback notification.
enum MediaControlState { stopped, paused, playing }

abstract class MediaControls {
  /// Asks for the system's audio focus for music playback, so other apps playing media pause. True when granted.
  Future<bool> requestFocus();

  /// Gives the audio focus back (the transport stopped).
  Future<void> abandonFocus();

  /// The transport's state and the project's name, for the media session.
  Future<void> setState(MediaControlState state, {required String title});

  /// The media buttons (headset, car, watch, the notification's media controls), as they are pressed.
  Stream<PlaybackAction> get commands;

  /// Another app took the audio focus (it plays, or a call came in): C.A.W should pause.
  Stream<void> get focusLost;
}

/// Windows (System Media Transport Controls are a follow-up) and the desktop test builds: nothing to ask or follow.
class NoMediaControls implements MediaControls {
  const NoMediaControls();
  @override
  Future<bool> requestFocus() async => true;
  @override
  Future<void> abandonFocus() async {}
  @override
  Future<void> setState(MediaControlState state, {required String title}) async {}
  @override
  Stream<PlaybackAction> get commands => const Stream.empty();
  @override
  Stream<void> get focusLost => const Stream.empty();
}

class AndroidMediaControls implements MediaControls {
  AndroidMediaControls({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('caw/media_controls') {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'command':
          final a = playbackActionNamed(call.arguments);
          if (a != null) _commands.add(a);
        case 'focusLost':
          _focusLost.add(null);
      }
      return null;
    });
  }
  final MethodChannel _channel;
  final _commands = StreamController<PlaybackAction>.broadcast();
  final _focusLost = StreamController<void>.broadcast();

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<bool> requestFocus() async => await _call<bool>('requestFocus') ?? false;
  @override
  Future<void> abandonFocus() async => _call<void>('abandonFocus');
  @override
  Future<void> setState(MediaControlState state, {required String title}) async =>
      _call<void>('setState', {'state': state.name, 'title': title});
  @override
  Stream<PlaybackAction> get commands => _commands.stream;
  @override
  Stream<void> get focusLost => _focusLost.stream;
}

MediaControls platformMediaControls() => Platform.isAndroid ? AndroidMediaControls() : const NoMediaControls();

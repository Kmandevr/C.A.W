// Back at the app's root: Android moves the task behind the others (it keeps running, playback included); elsewhere nothing happens.
import 'dart:io';

import 'package:flutter/services.dart';

/// What Back does once there is nothing left to go back from (`lib/ui/back_dispatcher.dart`).
abstract class AppTask {
  /// Puts the app behind the others without closing it; true when it went.
  Future<bool> toBackground();

  /// The one for this platform; tests swap in a fake.
  static AppTask current = Platform.isAndroid ? AndroidAppTask() : const StayingAppTask();
}

/// Android: `caw/app_task` (MainActivity) calls `Activity.moveTaskToBack(true)`, as Android's own Back does for a
/// launcher's root activity since Android 12: the activity is not finished, so the project, the engine and
/// background playback stay as they were. It never falls back to `SystemNavigator.pop`, which finishes the activity.
class AndroidAppTask implements AppTask {
  AndroidAppTask({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('caw/app_task');
  final MethodChannel _channel;

  @override
  Future<bool> toBackground() async {
    try {
      return await _channel.invokeMethod<bool>('toBackground') ?? false;
    } catch (_) {
      return false;
    }
  }
}

/// Windows and tests: a desktop window stays where it is.
class StayingAppTask implements AppTask {
  const StayingAppTask();

  @override
  Future<bool> toBackground() async => false;
}

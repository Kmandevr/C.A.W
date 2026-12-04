// Settings › Sound › Silence notification sounds while C.A.W is open: Android's Do Not Disturb policy, set with the
// user's Do Not Disturb access (NotificationSilence.kt) over "caw/notification_silence"; others have none (the row hides).
import 'dart:io';

import 'package:flutter/services.dart';

abstract class NotificationSilence {
  /// Whether C.A.W has the Do Not Disturb access it needs; null where there is no such thing.
  Future<bool?> granted();

  /// Opens the system's Do Not Disturb access page; false when none opened.
  Future<bool> openAccessSettings();

  /// Silences notification sounds ([on]) or puts the user's own setting back; answers whether they are silenced now
  /// (false without the access, or while the user's own Do Not Disturb is on).
  Future<bool> set(bool on);
}

/// Windows and the desktop test builds: nothing to silence.
class NoNotificationSilence implements NotificationSilence {
  const NoNotificationSilence();
  @override
  Future<bool?> granted() async => null;
  @override
  Future<bool> openAccessSettings() async => false;
  @override
  Future<bool> set(bool on) async => false;
}

class AndroidNotificationSilence implements NotificationSilence {
  const AndroidNotificationSilence([this._channel = const MethodChannel('caw/notification_silence')]);
  final MethodChannel _channel;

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
  Future<bool?> granted() async => await _call<bool>('granted') ?? false;
  @override
  Future<bool> openAccessSettings() async => await _call<bool>('openAccessSettings') ?? false;
  @override
  Future<bool> set(bool on) async => await _call<bool>('set', {'on': on}) ?? false;
}

NotificationSilence platformNotificationSilence() =>
    Platform.isAndroid ? const AndroidNotificationSilence() : const NoNotificationSilence();

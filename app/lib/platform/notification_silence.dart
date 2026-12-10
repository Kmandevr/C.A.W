// Settings › Audio device › Unplugging and interruptions › Silence notification sounds while C.A.W is open: C.A.W's own Do Not Disturb rule on Android 10+,
// turned on and off with the user's Do Not Disturb access (NotificationSilence.kt) over "caw/notification_silence";
// others have none (the row hides off Android, and is greyed out below Android 10).
import 'dart:io';

import 'package:flutter/services.dart';

abstract class NotificationSilence {
  /// Whether this device can silence notification sounds for C.A.W (Android 10+).
  Future<bool> supported();

  /// Whether C.A.W has the Do Not Disturb access it needs; null where there is no such thing.
  Future<bool?> granted();

  /// Opens the system's Do Not Disturb access page; false when none opened.
  Future<bool> openAccessSettings();

  /// Turns C.A.W's Do Not Disturb rule on ([on]) or off; answers whether it is on now, as Android reports it (false
  /// without the access, below Android 10, or while the user has switched the rule off).
  Future<bool> set(bool on);
}

/// Windows and the desktop test builds: nothing to silence.
class NoNotificationSilence implements NotificationSilence {
  const NoNotificationSilence();
  @override
  Future<bool> supported() async => false;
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
  Future<bool> supported() async => await _call<bool>('supported') ?? false;
  @override
  Future<bool?> granted() async => await _call<bool>('granted') ?? false;
  @override
  Future<bool> openAccessSettings() async => await _call<bool>('openAccessSettings') ?? false;
  @override
  Future<bool> set(bool on) async => await _call<bool>('set', {'on': on}) ?? false;
}

NotificationSilence platformNotificationSilence() =>
    Platform.isAndroid ? const AndroidNotificationSilence() : const NoNotificationSilence();

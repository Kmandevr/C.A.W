// The update's system notification (owner, 2026-12-08): Android shows the download's progress, then the result, in
// the notification drawer (UpdateNotification.kt over "caw/updates"); Windows and tests have none.
import 'dart:io';

import 'package:flutter/services.dart';

abstract class UpdateNotifier {
  /// Asks for the notification permission where the system has one (Android 13+), only when an update starts;
  /// answers whether notifications can show now.
  Future<bool> requestPermission();

  /// Shows or updates the notification: a [title], one line of [text], and a bar of [got] of [total] bytes
  /// ([total] -1: a moving bar; both null: no bar). [ongoing] keeps it until [hide] (while the work runs).
  Future<void> show({required String title, required String text, int? got, int? total, bool ongoing = false});

  /// Removes it.
  Future<void> hide();
}

/// The platform's notifier: Android's, or none.
UpdateNotifier platformUpdateNotifier() => Platform.isAndroid ? AndroidUpdateNotifier() : const NoUpdateNotifier();

/// Windows, the desktop test builds and tests: nothing to show.
class NoUpdateNotifier implements UpdateNotifier {
  const NoUpdateNotifier();
  @override
  Future<bool> requestPermission() async => false;
  @override
  Future<void> show({required String title, required String text, int? got, int? total, bool ongoing = false}) async {}
  @override
  Future<void> hide() async {}
}

/// Android: one notification on its own low-importance "Updates" channel; tapping it opens C.A.W.
class AndroidUpdateNotifier implements UpdateNotifier {
  AndroidUpdateNotifier({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('caw/updates');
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
  Future<bool> requestPermission() async => await _call<bool>('requestNotifications') ?? false;

  @override
  Future<void> show({required String title, required String text, int? got, int? total, bool ongoing = false}) =>
      _call<void>('notify', {
        'title': title,
        'text': text,
        // Android's bar takes ints: kilobytes keep a 300 MB download well inside them.
        'progress': got == null ? -2 : (total == null || total <= 0 ? -1 : (got * 1000 ~/ total)),
        'ongoing': ongoing,
      });

  @override
  Future<void> hide() => _call<void>('notifyHide');
}

// Telling the user the AI needs them while C.A.W is in the background (owner, 2026-12-08): Android posts one
// notification on its "AI helper" channel (AiNotification.kt over "caw/ai_attention"); Windows and tests have none.
import 'dart:io';

import 'package:flutter/services.dart';

abstract class AiAttention {
  /// Asks for the notification permission where the system has one (Android 13+), while the app is in front;
  /// answers whether notifications can show now.
  Future<bool> requestPermission();

  /// Shows or replaces the one notification: a [title] and one line of [text]. Tapping it opens C.A.W.
  Future<void> show({required String title, required String text});

  /// Removes it (the user is back in the app, or nothing waits any more).
  Future<void> hide();
}

/// The platform's: Android's, or none.
AiAttention platformAiAttention() => Platform.isAndroid ? AndroidAiAttention() : const NoAiAttention();

/// Windows, the desktop test builds and tests: nothing to show.
class NoAiAttention implements AiAttention {
  const NoAiAttention();
  @override
  Future<bool> requestPermission() async => false;
  @override
  Future<void> show({required String title, required String text}) async {}
  @override
  Future<void> hide() async {}
}

/// Android: one notification on its own "AI helper" channel.
class AndroidAiAttention implements AiAttention {
  AndroidAiAttention({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('caw/ai_attention');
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
  Future<void> show({required String title, required String text}) =>
      _call<void>('notify', {'title': title, 'text': text});
  @override
  Future<void> hide() => _call<void>('notifyHide');
}

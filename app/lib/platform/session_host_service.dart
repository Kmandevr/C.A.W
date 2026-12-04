// Hosting a live-collaboration session in the background: Android's foreground service typed connectedDevice
// (SessionHostService.kt) with its notification ("Hosting 'Song'", a Stop button), over "caw/session_host"; other
// platforms keep a hosting app running behind other windows anyway and have none.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

abstract class SessionHostService {
  /// Starts the service, or updates its notification: the session's [name] and how many [members] are
  /// connected. True when it runs (Android refuses a start from the background).
  Future<bool> show({required String name, required int members});

  /// Stops the service and removes its notification.
  Future<void> hide();

  /// The notification's Stop button, each time it is pressed.
  Stream<void> get stopRequests;
}

/// Windows and the desktop test builds.
class NoSessionHostService implements SessionHostService {
  const NoSessionHostService();
  @override
  Future<bool> show({required String name, required int members}) async => false;
  @override
  Future<void> hide() async {}
  @override
  Stream<void> get stopRequests => const Stream.empty();
}

class ChannelSessionHostService implements SessionHostService {
  ChannelSessionHostService({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('caw/session_host') {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stop') _stops.add(null);
      return null;
    });
  }

  final MethodChannel _channel;
  final _stops = StreamController<void>.broadcast();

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
  Future<bool> show({required String name, required int members}) async =>
      await _call<bool>('show', {'name': name, 'members': members}) ?? false;
  @override
  Future<void> hide() => _call<void>('hide');
  @override
  Stream<void> get stopRequests => _stops.stream;
}

SessionHostService platformSessionHostService() =>
    Platform.isAndroid ? ChannelSessionHostService() : const NoSessionHostService();

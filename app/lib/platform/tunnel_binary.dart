// Where this build keeps cloudflared, the AI connector's public tunnel: Android's nativeLibraryDir, beside the app's exe on Windows, nowhere elsewhere.
import 'dart:io';

import 'package:flutter/services.dart';

/// Finds the bundled cloudflared executable (lib/model/ai/ai_tunnel.dart runs it).
abstract class TunnelBinary {
  /// Its path, or null when this build has none.
  Future<String?> path();

  /// The one for this platform; tests swap in a fake.
  static TunnelBinary current = Platform.isAndroid
      ? AndroidTunnelBinary()
      : (Platform.isWindows ? const WindowsTunnelBinary() : const NoTunnelBinary());
}

/// Android 10+ runs only executables the APK installs: CI packs cloudflared as jniLibs/arm64-v8a/libcloudflared.so,
/// and `caw/tunnel` (MainActivity) names it in nativeLibraryDir, or null when the APK has none.
class AndroidTunnelBinary implements TunnelBinary {
  AndroidTunnelBinary({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('caw/tunnel');
  final MethodChannel _channel;

  @override
  Future<String?> path() async {
    try {
      return await _channel.invokeMethod<String>('executable');
    } on Object {
      return null;
    }
  }
}

/// Windows: cloudflared.exe beside caw.exe (CI puts the checked official build there).
class WindowsTunnelBinary implements TunnelBinary {
  const WindowsTunnelBinary();

  @override
  Future<String?> path() async {
    final f = File('${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}cloudflared.exe');
    return await f.exists() ? f.path : null;
  }
}

/// Other platforms and tests: no tunnel.
class NoTunnelBinary implements TunnelBinary {
  const NoTunnelBinary();

  @override
  Future<String?> path() async => null;
}

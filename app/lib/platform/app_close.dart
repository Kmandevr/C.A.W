// Android's swipe from Recents (AppClose.kt) asks over "caw/app_close" for the app's last save before its processes
// end; the answer tells it the save is done. Other platforms close through their own exit path (the shell's
// onExitRequested) and never call.
import 'package:flutter/services.dart';

/// Answers "close" with [onClose], bounded on the Android side (two seconds, then the process ends anyway).
void listenForAppClose(Future<void> Function() onClose, {MethodChannel channel = const MethodChannel('caw/app_close')}) {
  channel.setMethodCallHandler((call) async {
    if (call.method != 'close') return null;
    await onClose();
    return true;
  });
}

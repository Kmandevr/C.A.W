// The app's one AI connector: made once at start (it starts listening only when the user has it on), found by the
// project menu, Settings and the permission prompt through [AiApp.current], and stopped cleanly when the app closes.
import 'package:flutter/foundation.dart';

import '../app_state.dart';
import 'ai_connector.dart';

class AiApp {
  AiApp._();

  /// The running app's connector; null until it has loaded (or in tests that don't make one).
  static final ValueNotifier<AiConnector?> current = ValueNotifier(null);

  /// Makes the connector for [state] (its settings and history beside settings.json) once. Never throws: a connector
  /// that can't load leaves [current] null and the AI screens say it isn't available.
  static Future<void> start(AppState state, {required String appVersion}) async {
    if (current.value != null) return;
    try {
      current.value = await AiConnector.forApp(state, appVersion: appVersion);
    } on Object catch (e, st) {
      debugPrint('AI connector unavailable: $e\n$st');
    }
  }

  /// Stops the connector (the app is closing): waiting requests are denied and the history is written.
  static Future<void> close() async {
    final c = current.value;
    if (c == null) return;
    current.value = null;
    await c.close();
  }
}

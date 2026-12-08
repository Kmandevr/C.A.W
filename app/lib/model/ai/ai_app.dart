// The app's one AI connector: made once at start (it starts listening only when the user has it on), found by the
// project menu, Settings, the permission prompt and the activity panel ([AiApp.activity]) through [AiApp.current].
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState;

import '../../platform/ai_attention.dart';
import '../../platform/session_host_service.dart';

import '../app_state.dart';
import 'ai_activity.dart';
import 'ai_connector.dart';
import 'ai_tunnel.dart';

class AiApp {
  AiApp._();

  /// The running app's connector; null until it has loaded (or in tests that don't make one).
  static final ValueNotifier<AiConnector?> current = ValueNotifier(null);

  /// What the AI activity panel and the AI button show for [current] (ai_activity.dart); null alongside it.
  static final ValueNotifier<AiActivity?> activity = ValueNotifier(null);
  static AppLifecycleListener? _lifecycle;

  /// Makes the connector for [state] (its settings and history beside settings.json) once. Never throws: a connector
  /// that can't load leaves [current] null and the AI screens say it isn't available.
  static Future<void> start(AppState state, {required String appVersion}) async {
    if (current.value != null) return;
    try {
      final c = await AiConnector.forApp(state, appVersion: appVersion);
      current.value = c;
      keepAliveWhileLinked(c, platformSessionHostService());
      final a = AiActivity(c, attention: platformAiAttention());
      activity.value = a;
      // In front or not, for the notification when the AI needs the user while the app is in the background.
      _lifecycle = AppLifecycleListener(onStateChange: (s) => a.foreground = s == AppLifecycleState.resumed || s == AppLifecycleState.inactive);
    } on Object catch (e, st) {
      debugPrint('AI connector unavailable: $e\n$st');
    }
  }

  /// Keeps the app running while the public link is starting or up: Android pauses a backgrounded app, and with it
  /// cloudflared, so the link answered Cloudflare error 1033 as soon as the user switched to their AI app to paste it
  /// (owner's S22+, 2026-12-08). The same foreground service and notification as hosting a session; the switch that
  /// starts the link is pressed in front, where Android allows the start.
  @visibleForTesting
  static void keepAliveWhileLinked(AiConnector c, SessionHostService service) {
    var shown = false;
    void sync() {
      final phase = c.tunnel.status.value.phase;
      final want = phase == TunnelPhase.starting || phase == TunnelPhase.ready;
      if (want && !shown) {
        shown = true;
        unawaited(service.show(name: 'AI helper link', members: 0));
      } else if (!want && shown) {
        shown = false;
        unawaited(service.hide());
      }
    }

    c.tunnel.status.addListener(sync);
    sync();
  }

  /// Stops the connector (the app is closing): waiting requests are denied and the history is written.
  static Future<void> close() async {
    final c = current.value;
    if (c == null) return;
    _lifecycle?.dispose();
    _lifecycle = null;
    activity.value?.dispose();
    activity.value = null;
    current.value = null;
    await c.close();
  }
}

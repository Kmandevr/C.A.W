// Settings › Audio device's "Silence notification sounds while C.A.W is open" row (owner, 2026-12-04): the setting's switch,
// which opens Android's Do Not Disturb access page when C.A.W does not have it yet, and says what it does; greyed out
// with the reason below Android 10, never hidden there.
import 'dart:async';

import 'package:flutter/material.dart';

import '../model/app_state.dart';
import '../model/settings.dart';
import '../platform/notification_silence.dart';
import 'settings/settings_widgets.dart';

class SilenceNotificationsRow extends StatefulWidget {
  const SilenceNotificationsRow({super.key, required this.settings, required this.state, this.platform});
  final Settings settings;
  final AppState? state;

  /// The platform to ask ([platformNotificationSilence] by default).
  final NotificationSilence? platform;

  @override
  State<SilenceNotificationsRow> createState() => _SilenceNotificationsRowState();
}

class _SilenceNotificationsRowState extends State<SilenceNotificationsRow> {
  late final NotificationSilence _platform = widget.platform ?? platformNotificationSilence();
  bool? _granted;
  bool _supported = true;  // until the platform says otherwise

  @override
  void initState() {
    super.initState();
    widget.state?.foreground.addListener(_reread);
    _reread();
  }

  @override
  void dispose() {
    widget.state?.foreground.removeListener(_reread);
    super.dispose();
  }

  // Read again on return to the app (perhaps from the access page).
  void _reread() {
    if (widget.state != null && !widget.state!.foreground.value) return;
    unawaited(() async {
      final supported = await _platform.supported();
      final g = await _platform.granted();
      if (mounted) {
        setState(() {
          _supported = supported;
          _granted = g;
        });
      }
    }());
  }

  void _changed(bool on) {
    unawaited(widget.settings.update((x) => x.silenceNotifications = on));
    if (on && _granted != true) unawaited(_platform.openAccessSettings());
  }

  @override
  Widget build(BuildContext context) {
    final on = widget.settings.silenceNotifications;
    final String subtitle;
    if (!_supported) {
      subtitle = 'Needs Android 10 or newer: this phone\'s Android can\'t silence notification sounds for C.A.W alone';
    } else if (!on) {
      subtitle = 'Notifications still show but make no sound while C.A.W is in front or playing; '
          'needs Do Not Disturb access';
    } else if (_granted == false) {
      subtitle = 'Needs Do Not Disturb access: allow C.A.W on the page that opened, then come back';
    } else {
      subtitle = 'On: notification sounds are silenced while C.A.W is in front or playing, and the notifications '
          'still show; calls and alarms still ring. C.A.W\'s own Do Not Disturb rule goes off when C.A.W goes behind or '
          'closes; yours is never changed';
    }
    return settingSwitch('audio.silenceNotifications', on && _supported, _supported ? _changed : null,
        icon: on ? Icons.notifications_paused_outlined : Icons.notifications_none, subtitle: subtitle);
  }
}

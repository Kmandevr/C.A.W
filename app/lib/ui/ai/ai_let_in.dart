// "Let an AI in" (owner, 2026-12-08: one flow for every AI): turns the AI connector and its public link on together,
// after the one-time warning, or the public link off; shared by Settings › AI and the AI helper sheet.
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';

import '../../model/ai/ai_connector.dart';
import '../../model/ai/ai_tunnel.dart';
import '../../model/settings.dart';
import '../glass.dart';
import '../kit/controls.dart';
import '../tokens.dart';

/// On: the warning the first time ([Settings.tunnelWarned]; every time without [settings]), then the connector on
/// this device with its public link. Off: the public link off (the connector stays as it was).
Future<void> letAiIn(BuildContext context, AiConnector c, Settings? settings, bool on) async {
  if (on && !(settings?.tunnelWarned ?? false)) {
    final ok = await confirmTunnel(context);
    if (ok != true) return;
    settings
      ?..tunnelWarned = true
      ..save();
  }
  await c.update((x) {
    x.publicTunnel = on;
    if (on) {
      x
        ..enabled = true
        ..bind = ConnectorBind.localhost;
    }
  });
}

/// The public link's one-time warning, with Turn on and Cancel; true when confirmed.
Future<bool?> confirmTunnel(BuildContext context) => showGlassSheet<bool>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (c) => Padding(
    key: const ValueKey('ai-tunnel-warning'),
    padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.l, Space.l),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Before you let an AI in',
          style: TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: Space.s),
        const KitNote(tunnelWarning),
        const SizedBox(height: Space.m),
        Row(
          children: [
            Expanded(
              child: KitButton(label: 'Cancel', onPressed: () => Navigator.pop(c, false)),
            ),
            const SizedBox(width: Space.s),
            Expanded(
              child: KitButton(
                key: const ValueKey('ai-tunnel-confirm'),
                label: 'Turn on',
                tone: KitTone.primary,
                onPressed: () => Navigator.pop(c, true),
              ),
            ),
          ],
        ),
      ],
    ),
  ),
);

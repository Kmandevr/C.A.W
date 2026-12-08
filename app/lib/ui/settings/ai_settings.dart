// Settings › AI (owner, 2026-12-08), built with the control kit: the connector on or off, where it listens (this
// device only, or the local network with its warning), what runs without asking, the Allow-always rules with revoke,
// a new token, and the activity log on or off.
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';

import '../../model/ai/ai_app.dart';
import '../../model/ai/ai_connector.dart';
import '../../model/ai/ai_tunnel.dart';
import '../ai/ai_words.dart';
import '../kit/controls.dart';
import '../glass.dart';
import '../theme.dart';
import '../tokens.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';

class AiSettings extends StatelessWidget {
  const AiSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<AiConnector?>(
        valueListenable: AiApp.current,
        builder: (context, app, _) {
          final c = deps.ai ?? app;
          if (c == null) return _body(context, null);
          return ListenableBuilder(listenable: c, builder: (context, _) => _body(context, c));
        },
      );

  Widget _body(BuildContext context, AiConnector? c) {
    final s = c?.settings;
    void change(void Function(ConnectorSettings s) f) => c?.update(f);
    final rules = c?.rules ?? const <AllowRule>[];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SettingsCardView(card: SettingsCard.aiConnector, rows: [
        SettingRow(
          id: 'ai.enabled',
          child: KitRow(
            title: 'AI connector',
            subtitle: c == null
                ? 'Not available on this device'
                : c.problem ??
                    (s!.enabled
                        ? 'On: AI clients with the token can reach the open song'
                        : 'Off. C.A.W has no AI of its own: this lets one you already use work on the open song'),
            trailing: KitSwitch(
              key: const ValueKey('ai-enabled'),
              value: s?.enabled ?? false,
              label: 'AI connector',
              onChanged: c == null ? null : (v) => change((x) => x.enabled = v),
            ),
          ),
        ),
        SettingRow(
          id: 'ai.listen',
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const KitRow(title: 'Where it listens'),
            KitSegmented<ConnectorBind>(
              key: const ValueKey('ai-listen'),
              value: s?.bind ?? ConnectorBind.localhost,
              choices: const [(ConnectorBind.localhost, 'This device only'), (ConnectorBind.lan, 'Local network')],
              onChanged: c == null ? null : (v) => change((x) => x.bind = v),
            ),
            const KitNote(lanWarning),
          ]),
        ),
        SettingRow(
          id: 'ai.tunnel',
          child: KitRow(
            title: 'Public link for cloud AIs (Cloudflare)',
            subtitle: _tunnelLine(c),
            trailing: KitSwitch(
              key: const ValueKey('ai-tunnel'),
              value: s?.publicTunnel ?? false,
              label: 'Public link for cloud AIs',
              // On the local network it would be refused: it can only be turned off there.
              onChanged: c == null || (s!.bind == ConnectorBind.lan && !s.publicTunnel)
                  ? null
                  : (v) => _setTunnel(context, c, v),
            ),
          ),
        ),
        SettingRow(
          id: 'ai.autoAllow',
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            KitRow(title: 'Runs without asking', subtitle: (s?.autoAllow ?? AutoAllow.reads).label),
            KitSegmented<AutoAllow>(
              key: const ValueKey('ai-level'),
              value: s?.autoAllow ?? AutoAllow.reads,
              choices: [for (final a in AutoAllow.values) (a, levelShort(a))],
              onChanged: c == null ? null : (v) => change((x) => x.autoAllow = v),
            ),
            const SizedBox(height: 8),
          ]),
        ),
      ]),
      SettingsCardView(card: SettingsCard.aiAccess, rows: [
        SettingRow(
          id: 'ai.rules',
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const KitRow(title: 'Always allowed', subtitle: 'What you allowed always, on top of the level above'),
            if (rules.isEmpty)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('Nothing yet. "Always allow" on a request adds it here.',
                    key: ValueKey('ai-rules-empty'), style: TextStyle(fontSize: 12, color: Neon.dim)),
              ),
            for (final r in rules)
              KitRow(
                key: ValueKey('ai-rule-${r.id}'),
                icon: categoryIcon(r.category),
                iconColor: categoryColor(r.category),
                title: ruleWords(r).$1,
                subtitle: ruleWords(r).$2,
                trailing: KitIconButton(
                  key: ValueKey('ai-revoke-${r.id}'),
                  icon: Icons.close,
                  tooltip: 'Revoke',
                  color: Neon.pink,
                  onPressed: () => c?.revokeRule(r.id),
                ),
              ),
          ]),
        ),
        SettingRow(
          id: 'ai.token',
          child: KitRow(
            title: 'Token',
            subtitle: 'A new one stops every client using the old one; copy the prompt again after',
            trailing: KitButton(
              key: const ValueKey('ai-new-token'),
              label: 'New token',
              onPressed: c == null
                  ? null
                  : () async {
                      await c.regenerateToken();
                      if (!context.mounted) return;
                      ScaffoldMessenger.maybeOf(context)
                        ?..hideCurrentSnackBar()
                        ..showSnackBar(const SnackBar(content: Text('New token made: copy the prompt again')));
                    },
            ),
          ),
        ),
        SettingRow(
          id: 'ai.log',
          child: KitRow(
            title: 'Activity log',
            subtitle: 'Keeps which client did what and the AI\'s edits, after a restart too; never the token or '
                'what it sent. Off deletes it',
            trailing: KitSwitch(
              key: const ValueKey('ai-log'),
              value: s?.activityLog ?? true,
              label: 'Activity log',
              onChanged: c == null ? null : (v) => change((x) => x.activityLog = v),
            ),
          ),
        ),
      ]),
    ]);
  }

  /// The public link's line: what it is for, what it needs, and where it is while on.
  static String _tunnelLine(AiConnector? c) {
    final s = c?.settings;
    if (s == null) return 'Lets claude.ai and other cloud AIs reach this device; needs "This device only"';
    if (s.bind == ConnectorBind.lan) return 'Needs "This device only": it is refused on the local network';
    if (!s.publicTunnel) return 'Lets claude.ai and other cloud AIs reach this device, also on mobile data. Off by default';
    if (!s.enabled) return 'Starts with the AI connector';
    final t = c!.tunnel.status.value;
    return switch (t.phase) {
      TunnelPhase.starting => 'Starting…',
      TunnelPhase.ready => 'Ready: copy the link from the AI helper',
      TunnelPhase.failed => 'Failed: ${t.reason}',
      TunnelPhase.stopped => 'Stopped',
    };
  }

  /// Turns the public link on or off; the first time on, after the warning is confirmed (it shows once).
  Future<void> _setTunnel(BuildContext context, AiConnector c, bool on) async {
    if (on && !deps.settings.tunnelWarned) {
      final ok = await confirmTunnel(context);
      if (ok != true) return;
      deps.settings
        ..tunnelWarned = true
        ..save();
    }
    await c.update((x) => x.publicTunnel = on);
  }
}

/// The public link's one-time warning, with Turn on and Cancel; true when confirmed.
Future<bool?> confirmTunnel(BuildContext context) => showGlassSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) => Padding(
        key: const ValueKey('ai-tunnel-warning'),
        padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.l, Space.l),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Before the public link goes on',
              style: TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w700)),
          const SizedBox(height: Space.s),
          const KitNote(tunnelWarning),
          const SizedBox(height: Space.m),
          Row(children: [
            Expanded(child: KitButton(label: 'Cancel', onPressed: () => Navigator.pop(c, false))),
            const SizedBox(width: Space.s),
            Expanded(
              child: KitButton(
                key: const ValueKey('ai-tunnel-confirm'),
                label: 'Turn on',
                tone: KitTone.primary,
                onPressed: () => Navigator.pop(c, true),
              ),
            ),
          ]),
        ]),
      ),
    );

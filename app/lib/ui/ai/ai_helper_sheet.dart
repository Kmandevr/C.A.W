// The AI helper sheet (owner, 2026-12-08; the project menu's "AI helper…"): the connector on or off, the address and
// the token to copy (the token hidden until shown), the ready-made prompt and, on the local network, the certificate's
// fingerprint; who is connected, the requests waiting, and the AI's applied edits, each with its own Undo, apart
// from the user's own undo.
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/ai/ai_connector.dart';
import '../../model/ai/ai_tunnel.dart';
import '../crow.dart';
import '../glass.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import '../kit/controls.dart';
import 'ai_permission_sheet.dart';
import 'ai_words.dart';

/// Opens the AI helper sheet for [connector].
Future<void> showAiHelperSheet(BuildContext context, AiConnector connector) => showGlassSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (c) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(c).height * 0.88),
    child: AiHelperSheet(connector: connector),
  ),
);

/// The project menu's line under "AI helper…".
String aiHelperSummary(AiConnector? c) => switch (c) {
  null => 'Let an AI client you already use read and edit this song',
  final c when !c.settings.enabled => 'Off: let an AI client you already use read and edit this song',
  final c when c.pending.isNotEmpty => 'On: ${c.pending.length} waiting for you',
  _ => 'On: the address, the prompt and the AI\'s edits',
};

/// How many of the newest clients the sheet lists as connected.
const int _recentClients = 5;

class AiHelperSheet extends StatefulWidget {
  const AiHelperSheet({super.key, required this.connector});
  final AiConnector connector;

  @override
  State<AiHelperSheet> createState() => _AiHelperSheetState();
}

class _AiHelperSheetState extends State<AiHelperSheet> {
  Future<List<String>>? _urls;
  Object? _urlsFor;
  String? _undoProblem;

  AiConnector get c => widget.connector;

  Future<List<String>> _addresses() {
    final key = (c.running, c.settings.bind, c.http.port);
    if (_urls == null || _urlsFor != key) {
      _urls = c.urls();
      _urlsFor = key;
    }
    return _urls!;
  }

  Future<void> _copyPrompt() async {
    await Clipboard.setData(ClipboardData(text: await c.prompt()));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('Prompt copied: paste it into your AI client')));
  }

  void _undo(AgentRequest r) {
    try {
      c.undo(r.id);
      setState(() => _undoProblem = null);
    } on EditRefused catch (e) {
      setState(() => _undoProblem = e.message);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final level = Motion.of(context);
      final on = c.settings.enabled;
      return ListView(
        key: const ValueKey('ai-helper-sheet'),
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(Space.m, 0, Space.m, Space.m),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(Space.xs, 0, Space.xs, Space.s),
            child: Text(
              'AI helper',
              style: TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w700),
            ),
          ),
          // The public link first while it is on: on mobile data it is the way in (owner, 2026-12-08).
          if (on && c.settings.publicTunnel) _tunnel(),
          KitCard(
            children: [
              KitRow(
                title: 'AI connector',
                subtitle: !on
                    ? 'Off. C.A.W has no AI of its own: this lets one you already use work on the open song.'
                    : c.running
                    ? 'On: listening ${c.settings.bind == ConnectorBind.lan ? 'on the local network' : 'on this device only'}'
                    : 'On, but not listening',
                trailing: KitSwitch(
                  key: const ValueKey('ai-helper-enabled'),
                  value: on,
                  label: 'AI connector',
                  onChanged: (v) => c.update((s) => s.enabled = v),
                ),
              ),
              if (c.problem != null) KitNote(c.problem!, color: Neon.pink),
            ],
          ),
          AnimatedSize(
            duration: Motion.move(Motion.panel, level),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: on && c.running ? _connect() : const SizedBox(width: double.infinity),
          ),
          _waiting(),
          _connected(),
          _edits(level),
        ],
      );
    },
  );

  Widget _connect() => KitCard(
    key: const ValueKey('ai-helper-connect'),
    heading: 'Connect your AI client',
    children: [
      FutureBuilder<List<String>>(
        future: _addresses(),
        builder: (context, snap) => KitCopyField(label: 'Address', value: snap.data?.first ?? '…'),
      ),
      KitCopyField(label: 'Token', value: c.settings.token, secret: true),
      if (c.certificateFingerprint != null)
        KitCopyField(label: 'Certificate fingerprint', value: c.certificateFingerprint!),
      const SizedBox(height: Space.s),
      KitButton(
        key: const ValueKey('ai-copy-prompt'),
        label: 'Copy the prompt',
        icon: Icons.copy,
        tone: KitTone.primary,
        onPressed: _copyPrompt,
      ),
      const KitNote('Paste the prompt into your AI client. It holds the token: share it with nobody else.'),
    ],
  );

  /// The public link: starting, ready with the URL and the header to paste into claude.ai, or failed with Retry.
  Widget _tunnel() {
    final t = c.tunnel.status.value;
    return KitCard(
      key: const ValueKey('ai-helper-tunnel'),
      heading: 'Public link for cloud AIs',
      children: [
        AnimatedSwitcher(
          duration: Motion.fade(Motion.standard, Motion.of(context)),
          child: switch (t.phase) {
            TunnelPhase.ready => Column(
              key: const ValueKey('ai-tunnel-ready'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t.endpoint!,
                  style: TypeScale.number(size: TypeScale.body, color: Neon.green),
                ),
                const SizedBox(height: Space.s),
                KitButton(
                  key: const ValueKey('ai-tunnel-copy-url'),
                  label: 'Copy the URL',
                  icon: Icons.copy,
                  tone: KitTone.primary,
                  onPressed: () => _copy(t.endpoint!, 'URL copied'),
                ),
                const SizedBox(height: Space.xs),
                KitCopyField(
                  label: 'Header',
                  value: 'Authorization: Bearer ${c.settings.token}',
                  secret: true,
                  copied: 'Header copied',
                ),
                const KitNote(
                  'On claude.ai: Settings → Connectors → Add custom connector → paste the URL, then add the '
                  'header. The link changes each time, so re-add it after restarting.',
                ),
              ],
            ),
            TunnelPhase.failed => Column(
              key: const ValueKey('ai-tunnel-failed'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                KitNote('The public link failed: ${t.reason}', color: Neon.pink),
                const SizedBox(height: Space.xs),
                KitButton(
                  key: const ValueKey('ai-tunnel-retry'),
                  label: 'Retry',
                  icon: Icons.refresh,
                  onPressed: c.retryTunnel,
                ),
              ],
            ),
            _ => const Padding(
              key: ValueKey('ai-tunnel-starting'),
              padding: EdgeInsets.symmetric(vertical: Space.s),
              child: Row(
                children: [
                  SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  SizedBox(width: Space.m),
                  Expanded(
                    child: Text('Starting the public link…', style: TextStyle(fontSize: TypeScale.body)),
                  ),
                ],
              ),
            ),
          },
        ),
      ],
    );
  }

  Future<void> _copy(String text, String note) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(note)));
  }

  Widget _waiting() {
    final pending = c.pending;
    if (pending.isEmpty) return const SizedBox.shrink();
    return KitCard(
      key: const ValueKey('ai-helper-waiting'),
      heading: 'Waiting for you',
      children: [
        for (final r in pending)
          KitRow(
            key: ValueKey('ai-waiting-${r.id}'),
            icon: categoryIcon(r.category),
            iconColor: categoryColor(r.category),
            title: '${aiName(r)}: ${categoryAction(r.category)}',
            subtitle: '“${r.label}”',
            trailing: const Icon(Icons.chevron_right, color: Neon.dim),
            onTap: () => showAiPermissionSheet(context, c, r),
          ),
      ],
    );
  }

  Widget _connected() {
    final seen = <String, DateTime>{};
    for (final e in c.log.entries.reversed) {
      if (seen.length >= _recentClients) break;
      seen.putIfAbsent(e.client, () => e.at);
    }
    return KitCard(
      key: const ValueKey('ai-helper-clients'),
      heading: 'Connected',
      children: [
        if (!c.settings.activityLog)
          const KitNote('The activity log is off, so C.A.W doesn\'t keep who connected (Settings › AI).')
        else if (seen.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: Space.s),
            child: Text(
              'No AI client has connected yet.',
              style: TextStyle(fontSize: TypeScale.label, color: Neon.dim),
            ),
          )
        else
          for (final MapEntry(key: name, value: at) in seen.entries)
            KitRow(
              key: ValueKey('ai-client-$name'),
              icon: Icons.smart_toy_outlined,
              title: name,
              subtitle: 'Last request ${_time(at)}',
            ),
      ],
    );
  }

  Widget _edits(MotionLevel level) {
    final edits = [
      for (final r in c.book.all.reversed)
        if (r.isEdit && r.status == RequestStatus.applied && r.undoOf == null) r,
    ];
    return KitCard(
      key: const ValueKey('ai-helper-edits'),
      heading: 'The AI\'s edits',
      children: [
        const Text(
          'Undo here takes back one AI edit; your own undo doesn\'t include them.',
          style: TextStyle(fontSize: TypeScale.label, color: Neon.dim),
        ),
        if (_undoProblem != null) KitNote(_undoProblem!, key: const ValueKey('ai-undo-problem'), color: Neon.pink),
        AnimatedSize(
          duration: Motion.move(Motion.standard, level),
          alignment: Alignment.topCenter,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (edits.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(Space.m),
                  child: CrowEmptyState(text: 'No AI edits yet. What an AI changes shows here, to undo one by one.'),
                ),
              for (final r in edits)
                KitRow(
                  key: ValueKey('ai-edit-${r.id}'),
                  icon: categoryIcon(r.category),
                  iconColor: categoryColor(r.category),
                  title: '“${r.label}”',
                  subtitle: '${aiName(r)} · ${_time(r.at)} · ${r.lines.length} change${r.lines.length == 1 ? '' : 's'}',
                  trailing: KitButton(key: ValueKey('ai-undo-${r.id}'), label: 'Undo', onPressed: () => _undo(r)),
                ),
            ],
          ),
        ),
      ],
    );
  }

  static String _time(DateTime t) {
    final l = t.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(l.hour)}:${two(l.minute)}';
  }
}

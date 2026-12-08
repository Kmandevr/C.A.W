// The AI's permission prompt (owner, 2026-12-08): a bottom sheet naming the AI, what it wants in plain words (its
// category), its own label and change lines shown as its words, native source whole with its diff, and Deny, Allow
// once and Allow always (a rule for the whole category, for this AI). It closes itself once the request is settled.
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';

import '../../model/ai/ai_connector.dart';
import '../glass.dart';
import '../theme.dart';
import '../tokens.dart';
import '../kit/controls.dart';
import 'ai_words.dart';

/// Shows [request]'s prompt; completes when the sheet closes (answered, settled elsewhere or put off).
Future<void> showAiPermissionSheet(BuildContext context, AiConnector connector, AgentRequest request) =>
    showGlassSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(c).height * 0.88),
        child: AiPermissionSheet(connector: connector, request: request),
      ),
    );

class AiPermissionSheet extends StatefulWidget {
  const AiPermissionSheet({super.key, required this.connector, required this.request});
  final AiConnector connector;
  final AgentRequest request;

  @override
  State<AiPermissionSheet> createState() => _AiPermissionSheetState();
}

class _AiPermissionSheetState extends State<AiPermissionSheet> {
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    widget.connector.addListener(_changed);
  }

  @override
  void dispose() {
    widget.connector.removeListener(_changed);
    super.dispose();
  }

  /// Settled while shown (answered here, in the AI helper, expired, or the connector stopped): the sheet goes.
  void _changed() {
    if (widget.request.status == RequestStatus.pending) {
      if (mounted) setState(() {});
      return;
    }
    _close();
  }

  void _close() {
    if (_closing || !mounted) return;
    _closing = true;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      })
      ..ensureVisualUpdate();
  }

  void _answer(void Function(String id) act) {
    act(widget.request.id);
    _close();
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final c = widget.connector;
    final waiting = c.pending.length;
    final color = categoryColor(r.category);
    final native = r.nativeChanges;
    return ListView(
      key: ValueKey('ai-permission-${r.id}'),
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.l, Space.l),
      children: [
        Row(
          children: [
            const Expanded(child: KitHeading('AI request')),
            if (waiting > 1)
              Text(
                '1 of $waiting waiting',
                key: const ValueKey('ai-queue-count'),
                style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim),
              ),
          ],
        ),
        const SizedBox(height: Space.s),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(categoryIcon(r.category), color: color, size: 22),
            const SizedBox(width: Space.m),
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: aiName(r),
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const TextSpan(text: ' wants to '),
                    TextSpan(
                      text: categoryAction(r.category),
                      style: TextStyle(fontWeight: FontWeight.w700, color: color),
                    ),
                  ],
                ),
                key: const ValueKey('ai-permission-ask'),
                style: const TextStyle(fontSize: TypeScale.title),
              ),
            ),
          ],
        ),
        const SizedBox(height: Space.m),
        AiWords(label: r.label, lines: r.lines),
        for (final n in native) _NativeChangeView(change: n),
        const SizedBox(height: Space.m),
        Row(
          children: [
            Expanded(
              child: KitButton(
                key: const ValueKey('ai-deny'),
                label: 'Deny',
                tone: KitTone.danger,
                onPressed: () => _answer(c.deny),
              ),
            ),
            const SizedBox(width: Space.s),
            Expanded(
              child: KitButton(
                key: const ValueKey('ai-allow-once'),
                label: 'Allow once',
                onPressed: () => _answer(c.allowOnce),
              ),
            ),
          ],
        ),
        const SizedBox(height: Space.s),
        KitButton(
          key: const ValueKey('ai-allow-always'),
          label: allowAlwaysText(r),
          tone: KitTone.primary,
          onPressed: () => _answer((id) => c.allowAlways(id, wholeCategory: true)),
        ),
      ],
    );
  }
}

/// The AI's own words: its label and the change lines, quoted and marked as the AI's, in a scrolling box.
class AiWords extends StatelessWidget {
  const AiWords({super.key, required this.label, required this.lines});
  final String label;
  final List<String> lines;

  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey('ai-words'),
    padding: const EdgeInsets.all(Space.m),
    decoration: BoxDecoration(
      color: Neon.bg.withValues(alpha: 0.4),
      border: Border(left: BorderSide(color: Neon.blue.withValues(alpha: 0.7), width: 2)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'In the AI\'s words',
          style: TextStyle(fontSize: TypeScale.caption, color: Neon.dim),
        ),
        const SizedBox(height: 2),
        Text(
          '“$label”',
          style: const TextStyle(fontSize: TypeScale.body, fontStyle: FontStyle.italic),
        ),
        if (lines.isNotEmpty) ...[
          const SizedBox(height: Space.s),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 180),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final l in lines)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        l,
                        style: TypeScale.number(size: TypeScale.caption, color: Neon.text),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    ),
  );
}

/// A native source change: the component and file, a warning when it holds characters that hide what code does,
/// and the whole diff (never cut), removed lines in the danger colour and added lines in the accent.
class _NativeChangeView extends StatelessWidget {
  const _NativeChangeView({required this.change});
  final Map<String, Object?> change;

  @override
  Widget build(BuildContext context) {
    final diff = (change['diff'] as List?)?.cast<String>() ?? const [];
    final hidden = change['hiddenCharacters'] == true;
    return Padding(
      padding: const EdgeInsets.only(top: Space.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${change['component']} · ${change['file']}',
            style: TypeScale.number(size: TypeScale.label, color: Neon.pink),
          ),
          if (hidden)
            KitNote(
              'This code holds hidden characters that can make it read differently from what it does.',
              key: const ValueKey('ai-hidden-characters'),
              color: Neon.pink,
            ),
          const SizedBox(height: Space.xs),
          Container(
            key: const ValueKey('ai-native-diff'),
            constraints: const BoxConstraints(maxHeight: 260),
            color: Neon.bg.withValues(alpha: 0.5),
            padding: const EdgeInsets.all(Space.s),
            child: SingleChildScrollView(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final l in diff)
                      Text(
                        l,
                        style: TypeScale.number(
                          size: TypeScale.caption,
                          color: l.startsWith('+ ')
                              ? Neon.green
                              : l.startsWith('- ')
                              ? Neon.pink
                              : Neon.dim,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// The AI activity panel (owner, 2026-12-08: "an in-session help tool"): the AI's plan, reply and questions as its own
// words, and a chip for every change it makes (what changed, waiting/applied/undone/refused, Undo; Allow and Deny
// inline while it waits). Phones: a bottom panel over the song with a handle, swiped down to hide; tablets and
// desktop: a right-hand side panel. The AI button (in the status row and the transport) brings it back, with a
// badge when the AI needs the user. Shown only while an AI works or did recently ([AiActivity.available]).
import 'package:caw_collab/mcp.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../model/ai/ai_activity.dart';
import '../../model/ai/ai_app.dart';
import '../glass.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import '../kit/controls.dart';
import 'ai_markdown.dart';
import 'ai_permission_sheet.dart';
import 'ai_words.dart';

/// The side panel's width on tablets and desktop.
const double aiSidePanelWidth = 340;

/// The phone panel's height: this share of the room above the transport, within [_minPhoneHeight].."_maxPhoneHeight".
const double _phoneShare = 0.45, _minPhoneHeight = 200, _maxPhoneHeight = 420;

/// Puts the panel beside or over [child]: [wide] (tablets and desktop) a right-hand side panel, else a bottom panel
/// over it. [activity] defaults to the app's ([AiApp.activity]).
class AiActivityLayer extends StatelessWidget {
  const AiActivityLayer({super.key, this.activity, required this.wide, required this.child});
  final ValueListenable<AiActivity?>? activity;
  final bool wide;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<AiActivity?>(
    valueListenable: activity ?? AiApp.activity,
    builder: (context, a, _) => a == null
        ? child
        : wide
        ? _SideLayer(activity: a, child: child)
        : _PhoneLayer(activity: a, child: child),
  );
}

class _SideLayer extends StatelessWidget {
  const _SideLayer({required this.activity, required this.child});
  final AiActivity activity;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    return Row(
      children: [
        Expanded(child: child),
        ListenableBuilder(
          listenable: activity,
          builder: (context, _) {
            final shown = activity.showing;
            return AnimatedContainer(
              duration: Motion.move(Motion.panel, level),
              curve: Curves.easeOutCubic,
              width: shown ? aiSidePanelWidth : 0,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.centerLeft,
                  minWidth: aiSidePanelWidth,
                  maxWidth: aiSidePanelWidth,
                  child: AnimatedOpacity(
                    opacity: shown ? 1 : 0,
                    duration: Motion.fade(Motion.standard, level),
                    child: IgnorePointer(
                      ignoring: !shown,
                      child: DecoratedBox(
                        key: const ValueKey('ai-side-panel'),
                        decoration: BoxDecoration(
                          color: Glass.active ? Neon.panel.withValues(alpha: 0.85) : Neon.panel,
                          border: const Border(left: BorderSide(color: Neon.line)),
                        ),
                        child: AiActivityPanel(activity: activity, wide: true),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

class _PhoneLayer extends StatefulWidget {
  const _PhoneLayer({required this.activity, required this.child});
  final AiActivity activity;
  final Widget child;

  @override
  State<_PhoneLayer> createState() => _PhoneLayerState();
}

class _PhoneLayerState extends State<_PhoneLayer> {
  /// How far the user has pulled the panel down, in pixels, while dragging (null: not dragging).
  double? _drag;

  void _end(double height, double velocity) {
    final gone = (_drag ?? 0) > height * 0.3 || velocity > 700;
    setState(() => _drag = null);
    if (gone) widget.activity.hide();
  }

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    return LayoutBuilder(
      builder: (context, box) {
        final height = (box.maxHeight * _phoneShare).clamp(_minPhoneHeight, _maxPhoneHeight).clamp(0.0, box.maxHeight);
        return Stack(
          children: [
            Positioned.fill(child: widget.child),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: height,
              child: ListenableBuilder(
                listenable: widget.activity,
                builder: (context, _) {
                  final shown = widget.activity.showing;
                  final dragging = _drag != null;
                  return IgnorePointer(
                    ignoring: !shown,
                    child: AnimatedSlide(
                      // A drag follows the finger with no lag; letting go settles (or hides) at the panel's pace.
                      offset: Offset(0, shown ? (_drag ?? 0) / height : 1.05),
                      duration: dragging ? Duration.zero : Motion.move(Motion.panel, level),
                      curve: Curves.easeOutCubic,
                      child: AnimatedOpacity(
                        opacity: shown ? 1 : 0,
                        duration: Motion.fade(Motion.standard, level),
                        child: Material(
                          key: const ValueKey('ai-phone-panel'),
                          color: Glass.active ? Neon.panel.withValues(alpha: 0.94) : Neon.panel,
                          elevation: 8,
                          shape: Corners.shape(Radii.l, top: true, side: const BorderSide(color: Neon.line)),
                          clipBehavior: Clip.antiAlias,
                          child: Column(
                            children: [
                              GestureDetector(
                                key: const ValueKey('ai-panel-handle'),
                                behavior: HitTestBehavior.opaque,
                                onVerticalDragStart: (_) => setState(() => _drag = 0),
                                onVerticalDragUpdate: (d) =>
                                    setState(() => _drag = ((_drag ?? 0) + d.delta.dy).clamp(0.0, height)),
                                onVerticalDragEnd: (d) => _end(height, d.velocity.pixelsPerSecond.dy),
                                onVerticalDragCancel: () => setState(() => _drag = null),
                                child: Column(
                                  children: [
                                    const SizedBox(height: Space.s),
                                    Container(
                                      width: 36,
                                      height: 4,
                                      decoration: BoxDecoration(
                                        color: Neon.dim.withValues(alpha: 0.6),
                                        borderRadius: BorderRadius.circular(2),
                                      ),
                                    ),
                                    _Header(activity: widget.activity, wide: false),
                                  ],
                                ),
                              ),
                              Expanded(child: AiActivityPanel(activity: widget.activity, wide: false, header: false)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The panel's title row: who is working and a way to hide it.
class _Header extends StatelessWidget {
  const _Header({required this.activity, required this.wide});
  final AiActivity activity;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final client = activity.lastClient;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.l, Space.xs, Space.xs, 0),
      child: Row(
        children: [
          const Icon(Icons.auto_awesome, size: 18, color: Neon.green),
          const SizedBox(width: Space.s),
          Expanded(
            child: Text(
              client == null ? 'AI activity' : '$client in C.A.W',
              key: const ValueKey('ai-panel-title'),
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w700),
            ),
          ),
          KitIconButton(
            key: const ValueKey('ai-panel-hide'),
            icon: wide ? Icons.chevron_right : Icons.expand_more,
            tooltip: 'Hide AI activity',
            onPressed: activity.hide,
          ),
        ],
      ),
    );
  }
}

/// The panel's content: its header (unless the phone's handle holds it) and the timeline, newest at the bottom.
class AiActivityPanel extends StatefulWidget {
  const AiActivityPanel({super.key, required this.activity, required this.wide, this.header = true});
  final AiActivity activity;
  final bool wide;
  final bool header;

  @override
  State<AiActivityPanel> createState() => _AiActivityPanelState();
}

class _AiActivityPanelState extends State<AiActivityPanel> {
  String? _undoProblem;

  AiActivity get a => widget.activity;

  void _undo(AiChip chip) {
    try {
      a.undo(chip);
      setState(() => _undoProblem = null);
    } on EditRefused catch (e) {
      setState(() => _undoProblem = e.message);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: a,
    builder: (context, _) {
      final items = a.items;
      final level = Motion.of(context);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.header) _Header(activity: a, wide: widget.wide),
          AnimatedSize(
            duration: Motion.move(Motion.standard, level),
            alignment: Alignment.topCenter,
            child: _undoProblem == null
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.m),
                    child: KitNote(_undoProblem!, key: const ValueKey('ai-panel-undo-problem'), color: Neon.pink),
                  ),
          ),
          Expanded(
            child: items.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(Space.l),
                      child: Text(
                        'Your AI\'s plan, each change it makes and its reply show here.',
                        key: ValueKey('ai-panel-empty'),
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: TypeScale.label, color: Neon.dim),
                      ),
                    ),
                  )
                : ListView.builder(
                    key: const ValueKey('ai-panel-list'),
                    // Newest at the bottom, in view: the list starts from its end.
                    reverse: true,
                    padding: const EdgeInsets.fromLTRB(Space.m, Space.xs, Space.m, Space.m),
                    itemCount: items.length,
                    itemBuilder: (context, i) {
                      final item = items[items.length - 1 - i];
                      return _Appear(
                        key: ValueKey(switch (item) {
                          AiMessageItem(:final message) => 'note-${message.id}',
                          AiChipItem(:final chip) => 'chip-${chip.id}',
                        }),
                        child: switch (item) {
                          AiMessageItem(:final message) => _NoteView(note: message),
                          AiChipItem(:final chip) => _ChipView(activity: a, chip: chip, onUndo: () => _undo(chip)),
                        },
                      );
                    },
                  ),
          ),
        ],
      );
    },
  );
}

/// A new line of the timeline fades and grows in.
class _Appear extends StatelessWidget {
  const _Appear({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Motion.fade(Motion.standard, level),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, level == MotionLevel.full ? (1 - t) * 8 : 0),
          child: child,
        ),
      ),
      child: Padding(padding: const EdgeInsets.only(top: Space.s), child: child),
    );
  }
}

/// A note: its kind, then the AI's markdown, marked as its words (a question in the warning colour).
class _NoteView extends StatelessWidget {
  const _NoteView({required this.note});
  final AgentMessage note;

  @override
  Widget build(BuildContext context) {
    final (word, color) = switch (note.kind) {
      AgentMessageKind.plan => ('Plan', Neon.blue),
      AgentMessageKind.reply => ('Reply', Neon.green),
      AgentMessageKind.question => ('Question for you', Neon.yellow),
      AgentMessageKind.notes => ('Your AI notes', Neon.violet),
    };
    return Container(
      key: ValueKey('ai-note-${note.id}'),
      padding: const EdgeInsets.fromLTRB(Space.m, Space.s, Space.s, Space.s),
      decoration: BoxDecoration(
        color: Neon.bg.withValues(alpha: 0.35),
        border: Border(left: BorderSide(color: color.withValues(alpha: 0.8), width: 2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(word.toUpperCase(), style: TypeScale.heading().copyWith(color: color)),
          const SizedBox(height: 2),
          AiMarkdown(note.text),
        ],
      ),
    );
  }
}

/// A change as a chip: where it stands, what changed, and Allow/Deny while it waits or Undo once applied. A tap shows
/// the details (a waiting one opens its permission prompt).
class _ChipView extends StatelessWidget {
  const _ChipView({required this.activity, required this.chip, required this.onUndo});
  final AiActivity activity;
  final AiChip chip;
  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) {
    final c = activity.connector;
    final r = chip.request;
    final state = chip.state;
    final (icon, color) = chipLook(state);
    final level = Motion.of(context);
    final settled = state == AiChipState.undone || state == AiChipState.refused;
    return Material(
      key: ValueKey('ai-chip-${chip.id}'),
      color: Neon.bg.withValues(alpha: state == AiChipState.waiting ? 0.55 : 0.3),
      shape: Corners.shape(Radii.m, side: BorderSide(color: color.withValues(alpha: state == AiChipState.waiting ? 0.7 : 0.25))),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => state == AiChipState.waiting
            ? showAiPermissionSheet(context, c, r)
            : showAiChipDetails(context, activity, chip),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.s, Space.xs, Space.xs, Space.xs),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  AnimatedSwitcher(
                    duration: Motion.fade(Motion.standard, level),
                    child: Icon(icon, key: ValueKey(state), size: 18, color: color),
                  ),
                  const SizedBox(width: Space.s),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: Space.s),
                      child: Text(
                        chip.text,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: TypeScale.label,
                          color: settled ? Neon.dim : Neon.text,
                          decoration: state == AiChipState.undone ? TextDecoration.lineThrough : null,
                        ),
                      ),
                    ),
                  ),
                  AnimatedSwitcher(
                    duration: Motion.fade(Motion.standard, level),
                    child: chip.canUndo
                        ? KitIconButton(
                            key: ValueKey('ai-chip-undo-${chip.id}'),
                            icon: Icons.undo,
                            tooltip: 'Undo this AI edit',
                            onPressed: onUndo,
                          )
                        : Padding(
                            key: ValueKey('ai-chip-state-${chip.id}-${state.name}'),
                            padding: const EdgeInsets.symmetric(horizontal: Space.s),
                            child: Text(chipWord(state), style: TextStyle(fontSize: TypeScale.caption, color: color)),
                          ),
                  ),
                ],
              ),
              AnimatedSize(
                duration: Motion.move(Motion.standard, level),
                alignment: Alignment.topCenter,
                child: state != AiChipState.waiting
                    ? const SizedBox(width: double.infinity)
                    : Padding(
                        padding: const EdgeInsets.only(bottom: Space.xs, right: Space.xs),
                        child: Row(
                          children: [
                            Expanded(
                              child: KitButton(
                                key: ValueKey('ai-chip-deny-${chip.id}'),
                                label: 'Deny',
                                tone: KitTone.danger,
                                onPressed: () => c.deny(r.id),
                              ),
                            ),
                            const SizedBox(width: Space.s),
                            Expanded(
                              child: KitButton(
                                key: ValueKey('ai-chip-allow-${chip.id}'),
                                label: 'Allow',
                                tone: KitTone.primary,
                                onPressed: () => c.allowOnce(r.id),
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A chip state's icon and colour.
(IconData, Color) chipLook(AiChipState s) => switch (s) {
  AiChipState.waiting => (Icons.hourglass_top, Neon.yellow),
  AiChipState.applied => (Icons.check, Neon.green),
  AiChipState.undone => (Icons.undo, Neon.dim),
  AiChipState.refused => (Icons.block, Neon.pink),
};

/// A chip state in a word.
String chipWord(AiChipState s) => switch (s) {
  AiChipState.waiting => 'Waiting',
  AiChipState.applied => 'Applied',
  AiChipState.undone => 'Undone',
  AiChipState.refused => 'Refused',
};

/// A settled chip's details: the AI's words, each change, why it was refused, and Undo.
Future<void> showAiChipDetails(BuildContext context, AiActivity activity, AiChip chip) => showGlassSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (c) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(c).height * 0.8),
    child: ListenableBuilder(
      listenable: activity,
      builder: (c, _) {
        final r = chip.request;
        final (icon, color) = chipLook(chip.state);
        String two(int v) => v.toString().padLeft(2, '0');
        final t = r.at.toLocal();
        return ListView(
          key: ValueKey('ai-chip-details-${chip.id}'),
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.l, Space.l),
          children: [
            Row(
              children: [
                Icon(icon, color: color, size: 20),
                const SizedBox(width: Space.s),
                Expanded(child: KitHeading(chipWord(chip.state))),
                Text(
                  '${aiName(r)} · ${two(t.hour)}:${two(t.minute)}',
                  style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim),
                ),
              ],
            ),
            const SizedBox(height: Space.s),
            Text(chip.text, style: const TextStyle(fontSize: TypeScale.body, fontWeight: FontWeight.w700)),
            if (r.reason != null) KitNote(r.reason!, color: Neon.pink),
            const SizedBox(height: Space.s),
            AiWords(label: r.label, lines: r.lines),
            if (chip.canUndo) ...[
              const SizedBox(height: Space.m),
              KitButton(
                key: const ValueKey('ai-chip-details-undo'),
                label: 'Undo this AI edit',
                icon: Icons.undo,
                onPressed: () {
                  try {
                    activity.undo(chip);
                  } on EditRefused catch (e) {
                    ScaffoldMessenger.maybeOf(c)?.showSnackBar(SnackBar(content: Text(e.message)));
                  }
                },
              ),
            ],
          ],
        );
      },
    ),
  ),
);

/// The small AI button (the status row, the phone's landscape transport and the desktop transport): shown only while
/// the panel has something to show; a tap shows or hides the panel; its badge counts what waits for the user.
class AiActivityButton extends StatelessWidget {
  const AiActivityButton({super.key, this.activity});
  final ValueListenable<AiActivity?>? activity;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<AiActivity?>(
    valueListenable: activity ?? AiApp.activity,
    builder: (context, a, _) {
      final level = Motion.of(context);
      Widget body(bool on, AiActivity? a) => AnimatedSize(
        duration: Motion.move(Motion.standard, level),
        child: AnimatedSwitcher(
          duration: Motion.fade(Motion.standard, level),
          child: !on || a == null ? const SizedBox.shrink() : _AiButton(key: const ValueKey('ai-activity-button'), activity: a),
        ),
      );
      if (a == null) return body(false, null);
      return ListenableBuilder(listenable: a, builder: (context, _) => body(a.available || a.showing, a));
    },
  );
}

class _AiButton extends StatelessWidget {
  const _AiButton({super.key, required this.activity});
  final AiActivity activity;

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    final badge = activity.badge;
    final open = activity.showing;
    return Tooltip(
      message: open ? 'Hide AI activity' : 'Show AI activity',
      child: InkWell(
        customBorder: Corners.shape(Radii.s, extent: 32),
        onTap: activity.toggle,
        child: Semantics(
          button: true,
          label: badge > 0 ? 'AI activity, $badge waiting for you' : 'AI activity',
          child: SizedBox(
            width: 36,
            height: 32,
            child: Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                AnimatedSwitcher(
                  duration: Motion.fade(Motion.small, level),
                  child: Icon(
                    Icons.auto_awesome,
                    key: ValueKey(open),
                    size: 18,
                    color: open ? Neon.green : Neon.text,
                  ),
                ),
                Positioned(
                  top: 2,
                  right: 2,
                  child: AnimatedScale(
                    scale: badge > 0 ? 1 : 0,
                    duration: Motion.move(Motion.standard, level),
                    curve: Curves.easeOutBack,
                    child: AnimatedOpacity(
                      opacity: badge > 0 ? 1 : 0,
                      duration: Motion.fade(Motion.small, level),
                      child: Container(
                        key: const ValueKey('ai-activity-badge'),
                        constraints: const BoxConstraints(minWidth: 14),
                        height: 14,
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        decoration: BoxDecoration(color: Neon.pink, borderRadius: BorderRadius.circular(7)),
                        alignment: Alignment.center,
                        child: Text(
                          badge > 9 ? '9+' : '$badge',
                          style: const TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Colors.white),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

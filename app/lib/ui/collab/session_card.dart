// The session sheet's building blocks: a group's glass card in its colour with a small header, its everyday rows and
// an Advanced row that opens the rest in place (owner, 2026-12-03: hide no setting, keep it digestible), as Settings'
// cards do (settings_widgets.dart), and its switch, choice and count rows, each showing its default.
import 'package:flutter/material.dart';

import '../glass.dart';
import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';

class SessionCard extends StatefulWidget {
  const SessionCard(
      {super.key, required this.title, required this.icon, required this.color, required this.rows, this.advanced = const [],
      this.trailing});
  final String title;
  final IconData icon;
  final Color color;
  final List<Widget> rows, advanced;

  /// Beside the title (a count, a button).
  final Widget? trailing;

  @override
  State<SessionCard> createState() => _SessionCardState();
}

class _SessionCardState extends State<SessionCard> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.color;
    final level = Motion.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: GlassPanel(
        radius: Radii.l,
        tint: c,
        child: Material(
          type: MaterialType.transparency,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 8, 2),
              child: Row(children: [
                Icon(widget.icon, size: 15, color: c),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(widget.title.toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, letterSpacing: 1.3, fontWeight: FontWeight.w700, color: c)),
                ),
                ?widget.trailing,
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: widget.rows),
            ),
            if (widget.advanced.isEmpty)
              const SizedBox(height: 6)
            else ...[
              AnimatedSize(
                duration: Motion.move(Motion.panel, level),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: AnimatedSwitcher(
                  duration: Motion.fade(Motion.standard, level),
                  child: !_open
                      ? const SizedBox(width: double.infinity, key: ValueKey('advanced-shut'))
                      : Padding(
                          key: ValueKey('advanced-${widget.title}'),
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: widget.advanced),
                        ),
                ),
              ),
              InkWell(
                key: ValueKey('advanced-toggle-${widget.title}'),
                onTap: () {
                  Haptics.tap();
                  setState(() => _open = !_open);
                },
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                  child: Row(children: [
                    Expanded(
                      child: Text(_open ? 'Fewer settings' : 'Advanced (${widget.advanced.length})',
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.withValues(alpha: 0.9))),
                    ),
                    AnimatedRotation(
                      turns: _open ? 0.5 : 0,
                      duration: Motion.move(Motion.standard, level),
                      child: Icon(Icons.expand_more, size: 18, color: c),
                    ),
                  ]),
                ),
              ),
            ],
          ]),
        ),
      ),
    );
  }
}

/// A one-line note inside a card, dim.
class CardNote extends StatelessWidget {
  const CardNote(this.text, {super.key, this.color, this.icon});
  final String text;
  final Color? color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (icon != null) ...[Icon(icon, size: 14, color: color ?? Neon.dim), const SizedBox(width: 6)],
          Expanded(child: Text(text, style: TextStyle(fontSize: 12, color: color ?? Neon.dim))),
        ]),
      );
}

TextStyle get _sub => const TextStyle(color: Neon.dim, fontSize: 12);

/// A switch row; [defaultOn] is named under it.
Widget sessionSwitch(String id, String title, String subtitle, bool value, ValueChanged<bool>? onChanged, {required bool defaultOn}) =>
    SwitchListTile(
      key: ValueKey('session-switch-$id'),
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      title: Text(title),
      subtitle: Text('$subtitle Default: ${defaultOn ? 'on' : 'off'}.', style: _sub),
      value: value,
      onChanged: onChanged == null
          ? null
          : (v) {
              Haptics.tap();
              onChanged(v);
            },
    );

/// A few choices side by side under a title; [defaultLabel] is named under it.
Widget sessionChoice<T>(String id, String title, String? subtitle, T value, List<(T, String)> choices, ValueChanged<T>? onChanged,
        {required String defaultLabel, bool wrap = false}) =>
    ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      title: Text(title),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${subtitle == null ? '' : '$subtitle '}Default: $defaultLabel.', style: _sub),
        const SizedBox(height: 6),
        if (wrap)
          // Long labels (the rights) wrap onto lines of their own on a phone instead of scrolling sideways.
          Wrap(key: ValueKey('session-choice-$id'), spacing: 6, runSpacing: 4, children: [
            for (final (v, label) in choices)
              ChoiceChip(
                label: Text(label),
                selected: v == value,
                onSelected: onChanged == null
                    ? null
                    : (_) {
                        Haptics.tap();
                        onChanged(v);
                      },
              ),
          ])
        else
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SegmentedButton<T>(
              key: ValueKey('session-choice-$id'),
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              segments: [for (final (v, label) in choices) ButtonSegment(value: v, label: Text(label))],
              selected: {value},
              onSelectionChanged: onChanged == null
                  ? null
                  : (v) {
                      Haptics.tap();
                      onChanged(v.first);
                    },
            ),
          ),
      ]),
    );

/// A whole number with - and + buttons within [min]..[max]; [defaultValue] is named under it.
Widget sessionCount(String id, String title, String subtitle, int value, ValueChanged<int>? onChanged,
        {required int min, required int max, required int defaultValue}) =>
    ListTile(
      dense: true,
      contentPadding: const EdgeInsets.only(left: 8),
      title: Text(title),
      subtitle: Text('$subtitle Default: $defaultValue.', style: _sub),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(
          key: ValueKey('session-count-$id-less'),
          icon: const Icon(Icons.remove, size: 18),
          onPressed: onChanged == null || value <= min ? null : () => onChanged(value - 1),
        ),
        SizedBox(width: 26, child: Text('$value', key: ValueKey('session-count-$id'), textAlign: TextAlign.center)),
        IconButton(
          key: ValueKey('session-count-$id-more'),
          icon: const Icon(Icons.add, size: 18),
          onPressed: onChanged == null || value >= max ? null : () => onChanged(value + 1),
        ),
      ]),
    );

// The control kit's layout pieces (the kit mockup's .card, .heading, .note and rows): a glass card with a small-caps
// heading, a 48 dp row of a title, a line under it and a control, and a note with a warning edge.
import 'package:flutter/material.dart';

import '../glass.dart';
import '../haptics.dart';
import '../theme.dart';
import '../tokens.dart';
import 'kit_button.dart' show kitTarget;

/// A glass card (the docked panel's surface) holding [children], under an optional small-caps [heading] with
/// [trailing] beside it.
class KitCard extends StatelessWidget {
  const KitCard({super.key, this.heading, this.trailing, required this.children});
  final String? heading;
  final Widget? trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: Space.m),
        child: GlassPanel(
          radius: Radii.m,
          child: Material(
            type: MaterialType.transparency,
            child: Padding(
              padding: const EdgeInsets.all(Space.m),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (heading != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: Space.s),
                    child: Row(children: [
                      Expanded(child: KitHeading(heading!)),
                      ?trailing,
                    ]),
                  ),
                ...children,
              ]),
            ),
          ),
        ),
      );
}

/// A small-caps heading: quiet, spaced, the type scale's caption.
class KitHeading extends StatelessWidget {
  const KitHeading(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Text(text.toUpperCase(), style: TypeScale.heading());
}

/// One row, at least [kitTarget] tall: an optional [icon], the [title] with an optional [subtitle] under it, and a
/// [trailing] control. With [onTap] the whole row is the target.
class KitRow extends StatelessWidget {
  const KitRow({super.key, required this.title, this.subtitle, this.icon, this.iconColor, this.trailing, this.onTap});
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Color? iconColor;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final body = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: kitTarget),
      child: Row(children: [
        if (icon != null) ...[
          Icon(icon, size: 20, color: iconColor ?? Neon.dim),
          const SizedBox(width: Space.m),
        ],
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: Space.xs),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(title, style: const TextStyle(fontSize: TypeScale.body)),
              if (subtitle != null)
                Text(subtitle!, style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
            ]),
          ),
        ),
        ?trailing,
      ]),
    );
    if (onTap == null) return body;
    return InkWell(
      onTap: () {
        Haptics.tap();
        onTap!();
      },
      child: body,
    );
  }
}

/// A note in a card: a warning-coloured edge on the left over a faint tint, the text dim (the mockup's .note).
class KitNote extends StatelessWidget {
  const KitNote(this.text, {super.key, this.color});
  final String text;

  /// The edge's colour ([Roles.warning] when null).
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? Roles.warning;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: Space.xs),
      padding: const EdgeInsets.symmetric(horizontal: Space.m, vertical: 10),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.05),
        border: Border(left: BorderSide(color: c, width: 2)),
      ),
      child: Text(text, style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
    );
  }
}

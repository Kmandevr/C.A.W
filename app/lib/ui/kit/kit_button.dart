// The control kit's buttons (owner, 2026-12-08: the kit mockup's .btn and .ib): a labelled button in a 48 dp target
// with the theme's corners, plain, primary (the accent) or danger, and a square 48 dp icon button.
import 'package:flutter/material.dart';

import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';

/// The kit's one touch-target size: every kit control is at least this tall (the UI audit's 48 dp rule).
const double kitTarget = 48;

/// What a [KitButton] does, by meaning: a plain action, the main one (the accent), or one that removes or refuses.
enum KitTone { plain, primary, danger }

/// A labelled button, at least [kitTarget] tall. Disabled ([onPressed] null) it fades to 40%. A long [label] wraps
/// rather than being cut, so a button can say exactly what it does.
class KitButton extends StatefulWidget {
  const KitButton({super.key, required this.label, this.onPressed, this.icon, this.tone = KitTone.plain});
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final KitTone tone;

  @override
  State<KitButton> createState() => _KitButtonState();
}

class _KitButtonState extends State<KitButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final color = switch (widget.tone) {
      KitTone.plain => Neon.text,
      KitTone.primary => Roles.accent,
      KitTone.danger => Roles.danger,
    };
    final plain = widget.tone == KitTone.plain;
    final enabled = widget.onPressed != null;
    final level = Motion.usabilityOf(context);
    return AnimatedOpacity(
      opacity: enabled ? 1 : 0.4,
      duration: Motion.fade(Motion.small, level),
      child: AnimatedScale(
        scale: _down ? 0.97 : 1,
        duration: Motion.move(Motion.small, level),
        child: Material(
          color: plain ? Colors.transparent : color.withValues(alpha: 0.18),
          shape: Corners.shape(Radii.m,
              extent: kitTarget, side: BorderSide(color: plain ? Neon.line : color.withValues(alpha: 0.7))),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: enabled
                ? () {
                    Haptics.tap();
                    widget.onPressed!();
                  }
                : null,
            onHighlightChanged: (v) => setState(() => _down = v),
            splashColor: Roles.accent.withValues(alpha: 0.2),
            highlightColor: Roles.accent.withValues(alpha: 0.12),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: kitTarget),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Space.l, vertical: Space.s),
                child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, children: [
                  if (widget.icon != null) ...[
                    Icon(widget.icon, size: 18, color: color),
                    const SizedBox(width: Space.s),
                  ],
                  Flexible(
                    child: Text(widget.label,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color)),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A square icon button, [kitTarget] on each side, with its [tooltip] as its accessible name.
class KitIconButton extends StatelessWidget {
  const KitIconButton({super.key, required this.icon, required this.tooltip, this.onPressed, this.color});
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final Color? color;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: SizedBox.square(
          dimension: kitTarget,
          child: InkWell(
            customBorder: Corners.shape(Radii.s, extent: kitTarget),
            onTap: onPressed == null
                ? null
                : () {
                    Haptics.tap();
                    onPressed!();
                  },
            child: Semantics(
              button: true,
              label: tooltip,
              child: Icon(icon, size: 22, color: onPressed == null ? Neon.line : (color ?? Neon.text)),
            ),
          ),
        ),
      );
}

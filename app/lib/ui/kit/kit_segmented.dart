// The control kit's segmented choice (the kit mockup's .seg): one 48 dp segment per choice with small cut corners,
// the chosen one tinted; segments wrap onto more lines on a narrow screen instead of scrolling sideways.
import 'package:flutter/material.dart';

import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'kit_button.dart' show kitTarget;

class KitSegmented<T> extends StatelessWidget {
  const KitSegmented({super.key, required this.value, required this.choices, required this.onChanged, this.color});
  final T value;
  final List<(T, String)> choices;

  /// Null: shown, not changeable.
  final ValueChanged<T>? onChanged;

  /// The chosen segment's colour (the mockup's pink, [Roles.danger]'s hue, when null).
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? Neon.pink;
    final level = Motion.usabilityOf(context);
    return Wrap(spacing: 2, runSpacing: 2, children: [
      for (final (v, label) in choices)
        Semantics(
          selected: v == value,
          button: true,
          child: AnimatedContainer(
            key: ValueKey('kit-seg-$label'),
            duration: Motion.fade(Motion.standard, level),
            constraints: const BoxConstraints(minHeight: kitTarget, minWidth: kitTarget),
            decoration: ShapeDecoration(
              color: v == value ? c.withValues(alpha: 0.2) : Colors.transparent,
              shape: Corners.shape(Radii.s, extent: kitTarget,
                  side: BorderSide(color: v == value ? c.withValues(alpha: 0.7) : Neon.line)),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                customBorder: Corners.shape(Radii.s, extent: kitTarget),
                onTap: onChanged == null || v == value
                    ? null
                    : () {
                        Haptics.tap();
                        onChanged!(v);
                      },
                child: ConstrainedBox(
                  // The ink is the touch area: 48 dp both ways inside the outline, not 46.
                  constraints: const BoxConstraints(minHeight: kitTarget, minWidth: kitTarget),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: Space.m),
                    child: Center(
                      widthFactor: 1,
                      child: Text(label,
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: v == value ? c : (onChanged == null ? Neon.line : Neon.dim))),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
    ]);
  }
}

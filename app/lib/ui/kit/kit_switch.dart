// The control kit's switch (the kit mockup's .sw): a 36x20 track in a 48 dp target, the accent's outline, tint and
// thumb when on, moving through the motion tokens.
import 'package:flutter/material.dart';

import '../haptics.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'kit_button.dart' show kitTarget;

class KitSwitch extends StatelessWidget {
  const KitSwitch({super.key, required this.value, required this.onChanged, required this.label});
  final bool value;

  /// Null: shown, not changeable.
  final ValueChanged<bool>? onChanged;

  /// Its accessible name.
  final String label;

  @override
  Widget build(BuildContext context) {
    final level = Motion.usabilityOf(context);
    final d = Motion.fade(Motion.standard, level);
    final enabled = onChanged != null;
    final on = Roles.accent;
    return Semantics(
      toggled: value,
      enabled: enabled,
      label: label,
      child: SizedBox.square(
        dimension: kitTarget,
        child: InkResponse(
          radius: kitTarget / 2,
          onTap: enabled
              ? () {
                  Haptics.tap();
                  onChanged!(!value);
                }
              : null,
          child: Center(
            child: AnimatedOpacity(
              opacity: enabled ? 1 : 0.4,
              duration: d,
              child: AnimatedContainer(
                duration: d,
                width: 36,
                height: 20,
                decoration: BoxDecoration(
                  color: value ? on.withValues(alpha: 0.25) : Neon.line.withValues(alpha: 0.2),
                  border: Border.all(color: value ? on : Neon.line, width: 1.5),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: AnimatedAlign(
                  duration: Motion.move(Motion.standard, level),
                  curve: Curves.easeOutCubic,
                  alignment: value ? Alignment.centerRight : Alignment.centerLeft,
                  child: AnimatedContainer(
                    duration: d,
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    width: 13,
                    height: 13,
                    decoration: BoxDecoration(shape: BoxShape.circle, color: value ? on : Neon.dim),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

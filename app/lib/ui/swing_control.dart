// The Swing control (a percentage slider and the 1/8 or 1/16 grid) for the song, a track, clips or a pattern, and the sheet the track, clip and piano-roll menus open.
import 'package:flutter/material.dart';

import '../model/app_state.dart';
import '../model/project.dart';
import '../model/swing.dart';
import 'adaptive_sheet.dart';
import 'kit/controls.dart';
import 'motion.dart';
import 'theme.dart';

/// A swing setting: the slider (0 % straight to 100 %, a full triplet feel) and the grid. [value] null: the part
/// follows [inherited] ([inheritedLabel] says from where) and the slider shows it; moving the slider gives the part
/// its own. [onFollow] (null for the song) gives it back. A drag is one undo step ([onChangeStart], [onChangeEnd]).
class SwingControl extends StatelessWidget {
  const SwingControl({
    super.key,
    required this.value,
    required this.inherited,
    required this.onChanged,
    this.inheritedLabel = 'the song',
    this.onChangeStart,
    this.onChangeEnd,
    this.onFollow,
  });

  final Swing? value;
  final Swing inherited;
  final String inheritedLabel;
  final ValueChanged<Swing> onChanged;
  final VoidCallback? onChangeStart, onChangeEnd, onFollow;

  @override
  Widget build(BuildContext context) {
    final level = Motion.usabilityOf(context);
    final shown = value ?? inherited;
    final status = value == null
        ? 'Follows $inheritedLabel: ${inherited.label}'
        : !shown.on ? 'Straight' : shown.label;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      Row(children: [
        const SizedBox(width: 56, child: Text('Swing', style: TextStyle(color: Neon.dim))),
        Expanded(
          child: Slider(
            key: const ValueKey('swing-amount'),
            value: shown.amount.toDouble(),
            max: 100,
            divisions: 100,
            label: '${shown.amount} %',
            activeColor: value == null ? Neon.dim : Neon.blue,
            onChangeStart: onChangeStart == null ? null : (_) => onChangeStart!(),
            onChanged: (v) => onChanged(shown.copyWith(amount: v.round())),
            onChangeEnd: onChangeEnd == null ? null : (_) => onChangeEnd!(),
          ),
        ),
        SizedBox(
          width: 48,
          child: Text('${shown.amount} %', textAlign: TextAlign.right, style: Neon.code(size: 12, color: Neon.dim)),
        ),
      ]),
      Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
        KitSegmented<int>(
          value: shown.grid,
          color: Neon.blue,
          choices: const [(8, '1/8'), (16, '1/16')],
          onChanged: (g) {
            onChangeStart?.call();
            onChanged(shown.copyWith(grid: g));
            onChangeEnd?.call();
          },
        ),
        if (onFollow != null)
          AnimatedOpacity(
            opacity: value == null ? 0.4 : 1,
            duration: Motion.fade(Motion.standard, level),
            child: KitButton(key: const ValueKey('swing-follow'), label: 'Match $inheritedLabel',
                icon: Icons.settings_backup_restore, onPressed: value == null ? null : onFollow),
          ),
      ]),
      AnimatedSwitcher(
        duration: Motion.fade(Motion.standard, level),
        child: Padding(
          key: ValueKey(status),
          padding: const EdgeInsets.only(top: 4),
          child: Text(status, style: const TextStyle(color: Neon.dim, fontSize: 12)),
        ),
      ),
    ]);
  }
}

/// The swing sheet for parts of the project: [read] gives the parts' own setting now (the first part's), [inherited]
/// what they follow, [write] sets every part's on the project. Moving the slider moves their notes at once (a
/// playback setting: nothing is written into the notes); a drag is one undo step.
Future<void> showSwingSheet(BuildContext context, AppState s, {
  required String title,
  required Swing? Function(ProjectDoc p) read,
  required Swing Function(ProjectDoc p) inherited,
  required void Function(ProjectDoc p, Swing? value) write,
  String inheritedLabel = 'the song',
}) =>
    showDialogOrSheet<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 420,
          child: ListenableBuilder(
            listenable: s,
            builder: (context, _) => SwingControl(
              value: read(s.project),
              inherited: inherited(s.project),
              inheritedLabel: inheritedLabel,
              onChangeStart: s.endUndoStep,
              onChangeEnd: s.endUndoStep,
              onChanged: (v) => s.editProject((p) => write(p, v)),
              onFollow: () {
                s.endUndoStep();
                s.editProject((p) => write(p, null));
                s.endUndoStep();
              },
            ),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Done'))],
      ),
    );

/// The swing a track's clips follow: the track's own, else the song's.
Swing trackSwing(ProjectDoc p, LayerDoc l) => resolveSwing([l.swing, p.swing]);

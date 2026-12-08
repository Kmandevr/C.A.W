// The update's progress (owner, 2026-12-08: "Both"): one card in the control kit's style that Settings › Updates,
// Install another version and the update prompt share (the version, a bar with MB and percent, then Installing…,
// then Restart to finish or the error with Retry), and the top bar's small chip that shows it on the other screens.
import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/updates/update_service.dart';
import '../adaptive_sheet.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';

/// The card: nothing while idle or checking, else the task's state, animating between them.
class UpdateProgressCard extends StatelessWidget {
  const UpdateProgressCard({super.key, required this.service, this.state, this.margin = EdgeInsets.zero});
  final UpdateService service;

  /// Space around the card while it shows (none while it is hidden, so an idle card takes no room).
  final EdgeInsets margin;

  /// Saves the open project before Install now hands the package to Android (null: nothing to save).
  final AppState? state;

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    return ValueListenableBuilder<UpdateTask>(
      valueListenable: service.progress,
      builder: (context, t, _) {
        final shown = t.phase != UpdatePhase.idle && t.phase != UpdatePhase.checking;
        return AnimatedSize(
          duration: Motion.move(Motion.standard, level),
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: Motion.fade(Motion.standard, level),
            child: !shown
                ? const SizedBox(key: ValueKey('update-card-none'), width: double.infinity)
                : Padding(
                    key: ValueKey('update-card-${t.phase.name}'),
                    padding: margin,
                    child: KitCard(
                      heading: 'Update ${t.release?.label ?? ''}'.trim(),
                      children: _body(context, t),
                    ),
                  ),
          ),
        );
      },
    );
  }

  List<Widget> _body(BuildContext context, UpdateTask t) {
    const dim = TextStyle(fontSize: TypeScale.label, color: Neon.dim);
    Widget title(String text, {Color color = Neon.text}) => Text(text,
        key: const ValueKey('update-card-title'),
        style: TextStyle(fontSize: TypeScale.body, fontWeight: FontWeight.w600, color: color));
    Widget actions(List<Widget> buttons) => Padding(
          padding: const EdgeInsets.only(top: Space.s),
          child: Wrap(alignment: WrapAlignment.end, spacing: Space.s, runSpacing: Space.s, children: buttons),
        );
    switch (t.phase) {
      case UpdatePhase.downloading:
        return [
          title('Downloading'),
          const SizedBox(height: Space.s),
          _Bar(value: t.fraction),
          const SizedBox(height: Space.xs),
          Row(children: [
            Expanded(child: Text(t.bytesLine, key: const ValueKey('update-card-bytes'), style: TypeScale.number(color: Neon.dim))),
            if (t.percent != null)
              Text('${t.percent}%', key: const ValueKey('update-card-percent'), style: TypeScale.number()),
          ]),
          actions([KitButton(key: const ValueKey('update-cancel'), label: 'Cancel', onPressed: service.cancel)]),
        ];
      case UpdatePhase.verifying:
        return [
          title('Checking the download'),
          const SizedBox(height: Space.s),
          const _Bar(value: null),
          const SizedBox(height: Space.xs),
          const Text('Against its published checksum.', style: dim),
        ];
      case UpdatePhase.installing:
        return [
          title('Installing…'),
          const SizedBox(height: Space.s),
          // The download is whole; Android's installer has it now (it shows its own screen), so a full, still bar.
          const _Bar(value: 1),
          if (t.message != null) Padding(padding: const EdgeInsets.only(top: Space.xs), child: Text(t.message!, style: dim)),
          actions([KitButton(key: const ValueKey('update-hide'), label: 'Hide', onPressed: service.dismiss)]),
        ];
      case UpdatePhase.ready:
        return [
          Row(children: [
            const Icon(Icons.check_circle_outline, color: Roles.accent, size: 20),
            const SizedBox(width: Space.s),
            Expanded(child: title(t.canInstall ? 'Ready to install' : 'Restart to finish')),
          ]),
          if (t.message != null) Padding(padding: const EdgeInsets.only(top: Space.xs), child: Text(t.message!, style: dim)),
          actions([
            KitButton(key: const ValueKey('update-done'), label: t.canInstall ? 'Later' : 'OK', onPressed: service.dismiss),
            if (t.canInstall)
              KitButton(
                  key: const ValueKey('update-install-now'),
                  label: 'Install now',
                  tone: KitTone.primary,
                  onPressed: () => service.installNow(saveFirst: state?.flush)),
          ]),
        ];
      case UpdatePhase.failed:
        return [
          title('Update failed', color: Roles.danger),
          KitNote(t.message ?? 'The update did not finish.', color: Roles.danger),
          actions([
            KitButton(key: const ValueKey('update-close'), label: 'Close', onPressed: service.dismiss),
            if (t.needsPermission)
              KitButton(
                  key: const ValueKey('update-open-settings'),
                  label: 'Open settings',
                  onPressed: service.installer.openInstallPermission),
            KitButton(key: const ValueKey('update-retry'), label: 'Retry', tone: KitTone.primary, onPressed: service.retry),
          ]),
        ];
      case UpdatePhase.idle:
      case UpdatePhase.checking:
        return const [];
    }
  }
}

/// The progress bar: a known share slides to its new value through the motion tokens; null is a moving bar.
class _Bar extends StatelessWidget {
  const _Bar({required this.value});
  final double? value;

  @override
  Widget build(BuildContext context) {
    Widget bar(double? v) => ClipRRect(
          borderRadius: BorderRadius.circular(Radii.s),
          child: LinearProgressIndicator(
              key: const ValueKey('update-card-bar'),
              value: v,
              minHeight: 6,
              color: Roles.accent,
              backgroundColor: Neon.line),
        );
    final v = value;
    if (v == null) return bar(null);
    return TweenAnimationBuilder<double>(
      tween: Tween(end: v),
      duration: Motion.move(Motion.standard, Motion.of(context)),
      builder: (context, x, _) => bar(x),
    );
  }
}

/// The top bar's chip: the running update (a ring with its percent, Checking, Installing, Restart, Failed) when it
/// is away from its card; a tap opens the card in a sheet. Nothing while idle, checking, or without a service.
class UpdateChip extends StatelessWidget {
  const UpdateChip({super.key, this.service, this.state});

  /// The app's update service ([UpdateService.running] when null).
  final UpdateService? service;
  final AppState? state;

  @override
  Widget build(BuildContext context) {
    final s = service ?? UpdateService.running;
    if (s == null) return const SizedBox.shrink();
    final level = Motion.of(context);
    return ValueListenableBuilder<UpdateTask>(
      valueListenable: s.progress,
      builder: (context, t, _) {
        final shown = t.phase != UpdatePhase.idle && t.phase != UpdatePhase.checking;
        return AnimatedSize(
          duration: Motion.move(Motion.standard, level),
          child: AnimatedSwitcher(
            duration: Motion.fade(Motion.standard, level),
            child: shown
                ? _chip(context, s, t)
                : const SizedBox.shrink(key: ValueKey('update-chip-none')),
          ),
        );
      },
    );
  }

  Widget _chip(BuildContext context, UpdateService s, UpdateTask t) {
    final failed = t.phase == UpdatePhase.failed;
    final color = failed ? Roles.danger : Roles.accent;
    final label = switch (t.phase) {
      UpdatePhase.downloading => t.percent == null ? 'Update' : '${t.percent}%',
      UpdatePhase.verifying => 'Checking',
      UpdatePhase.installing => 'Installing',
      UpdatePhase.ready => t.canInstall ? 'Install' : 'Restart',
      _ => 'Failed',
    };
    final Widget lead = switch (t.phase) {
      UpdatePhase.installing => Icon(Icons.install_mobile, size: 14, color: color),
      UpdatePhase.downloading || UpdatePhase.verifying => SizedBox.square(
          dimension: 12,
          child: CircularProgressIndicator(
              value: t.phase == UpdatePhase.downloading ? t.fraction : null,
              strokeWidth: 2,
              color: color,
              backgroundColor: Neon.line)),
      UpdatePhase.ready => Icon(Icons.system_update_alt, size: 14, color: color),
      _ => Icon(Icons.error_outline, size: 14, color: color),
    };
    return Padding(
      key: ValueKey('update-chip-${t.phase.name}'),
      padding: const EdgeInsets.symmetric(horizontal: Space.xs),
      child: Tooltip(
        message: 'Update ${t.release?.label ?? ''}: ${t.shortLabel}',
        child: InkWell(
          key: const ValueKey('update-chip'),
          borderRadius: BorderRadius.circular(Radii.l),
          onTap: () => showDialogOrSheet<void>(context: context, builder: (c) => _CardSheet(service: s, state: state)),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: Space.s, vertical: 3),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  border: Border.all(color: color.withValues(alpha: 0.6)),
                  borderRadius: BorderRadius.circular(Radii.l),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  lead,
                  const SizedBox(width: Space.xs),
                  Text(label, style: TypeScale.number(size: TypeScale.caption, color: color)),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The chip's sheet: the card, closing by itself once the task is over (dismissed, cancelled or retried away).
class _CardSheet extends StatefulWidget {
  const _CardSheet({required this.service, this.state});
  final UpdateService service;
  final AppState? state;

  @override
  State<_CardSheet> createState() => _CardSheetState();
}

class _CardSheetState extends State<_CardSheet> {
  @override
  void initState() {
    super.initState();
    widget.service.progress.addListener(_changed);
  }

  @override
  void dispose() {
    widget.service.progress.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final p = widget.service.task.phase;
    if ((p == UpdatePhase.idle || p == UpdatePhase.checking) && mounted) Navigator.maybePop(context);
  }

  @override
  Widget build(BuildContext context) => Dialog(
        key: const ValueKey('update-sheet'),
        child: Padding(
          padding: const EdgeInsets.all(Space.m),
          child: UpdateProgressCard(service: widget.service, state: widget.state),
        ),
      );
}

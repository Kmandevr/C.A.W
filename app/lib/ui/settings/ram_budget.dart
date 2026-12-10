// The RAM budget editor (owner, 2026-12-02): a total value field (the control kit's) over one bar split into plug-ins, engine and play-ahead with two draggable dividers, each part's MB, and an Auto split switch; in Settings › App › Performance and the Performance page's Memory section.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../model/engine_memory.dart';
import '../../model/memory_budget.dart';
import '../../model/settings.dart';
import '../haptics.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';

/// One part of the bar: its name, colour, MB and what the engine does with it.
enum RamPart {
  plugins('Plug-ins', Neon.blue),
  engine('Engine', Neon.green),
  ahead('Play-ahead', Neon.violet);

  const RamPart(this.label, this.color);
  final String label;
  final Color color;

  int of(MemoryBudget b) => switch (this) {
        RamPart.plugins => b.pluginsMiB,
        RamPart.engine => b.engineMiB,
        RamPart.ahead => b.aheadMiB,
      };
}

/// The editor. Moving the slider or a divider shows the change at once ([Settings.adjust]) and saves it when let go,
/// which is when it reaches the engine ([MemoryBudgetSync]). [memory] (the app's engine by default) gives the
/// measured use, read once a second while shown.
class RamBudgetEditor extends StatefulWidget {
  const RamBudgetEditor({super.key, required this.settings, this.deviceMiB, this.memory});
  final Settings settings;

  /// The engine's work budget on this device (CawHardwareProfile.memory_budget_mib; null: unknown).
  final int? deviceMiB;
  final EngineMemory? memory;

  @override
  State<RamBudgetEditor> createState() => _RamBudgetEditorState();
}

class _RamBudgetEditorState extends State<RamBudgetEditor> {
  static const double _barHeight = 36, _handleHit = 28;
  Timer? _poll;
  MemoryUse _use = const MemoryUse();
  int? _dragging;  // the divider a finger holds

  EngineMemory? get _memory => widget.memory ?? EngineMemory.current;
  MemoryBudget get _budget => widget.settings.memoryFor(widget.deviceMiB);

  @override
  void initState() {
    super.initState();
    _read();
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _read());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _read() {
    final m = _memory;
    if (m == null) return;
    final u = m.read();
    if (!mounted) return;
    if (u.appBytes != _use.appBytes || u.aheadBytes != _use.aheadBytes || u.engineBytes != _use.engineBytes ||
        u.aheadHistorySeconds != _use.aheadHistorySeconds) {
      setState(() => _use = u);
    }
  }

  void _show(MemoryBudget b) => widget.settings.adjust((s) => s.memory = b);
  void _save(MemoryBudget b) => unawaited(widget.settings.update((s) => s.memory = b));

  static String _mb(int mib) => '$mib MB';
  static String _bytes(int b) => '${(b / (1 << 20)).toStringAsFixed(b < (10 << 20) ? 1 : 0)} MB';

  // ---- dividers ----

  int _atMiB(double dx, double width, MemoryBudget b) =>
      (dx / width * b.totalMiB / 4).round() * 4;  // 4 MB steps, so the divider stays under the finger

  void _dragStart(int index) {
    Haptics.tap();
    setState(() => _dragging = index);
  }

  void _dragUpdate(int index, double dx, double width) {
    final b = _budget;
    _show(b.moveDivider(index, _atMiB(dx, width, b)));
  }

  void _dragEnd() {
    setState(() => _dragging = null);
    Motion.tick();
    _save(_budget);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(listenable: widget.settings, builder: (context, _) => _build(context));
  }

  Widget _build(BuildContext context) {
    final b = _budget;
    final maxTotal = MemoryBudget.maxTotalFor(widget.deviceMiB);
    final level = Motion.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      // The total: a kit value field (drag, tap to type, double-tap for the device's default).
      ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: SizedBox(width: double.infinity, child: KitValueField(
          key: const ValueKey('ram-total-slider'),
          label: 'Total',
          value: b.totalMiB.clamp(MemoryBudget.minTotal, maxTotal).toDouble(),
          min: MemoryBudget.minTotal.toDouble(),
          max: maxTotal.toDouble(),
          step: MemoryBudget.step.toDouble(),
          perPixel: (maxTotal - MemoryBudget.minTotal) / 240,
          format: (v) => _mb(v.round()),
          parse: (t) => double.tryParse(t.replaceAll(RegExp(r'[^0-9.]'), '')),
          defaultValue: MemoryBudget.forDevice(widget.deviceMiB).totalMiB.toDouble(),
          onChanged: (v) => _show(_budget.withTotal(v.round())),
          onChangeEnd: (v) => _save(_budget.withTotal(v.round())),
        )),
      ),
      const SizedBox(height: Space.s),
      if (_use.appBytes != null)
        Padding(
          padding: const EdgeInsets.only(bottom: Space.xs),
          child: Text('The app holds ${_bytes(_use.appBytes!)} now (everything: screens, engine and plug-ins)',
              key: const ValueKey('ram-app-now'), style: const TextStyle(color: Neon.dim, fontSize: TypeScale.caption)),
        ),
      _bar(b, level),
      const SizedBox(height: Space.s),
      for (final p in RamPart.values) _legend(p, b),
      KitRow(
        title: 'Auto split',
        onTap: () => _save(_budget.withAuto(!b.auto)),
        trailing: ExcludeFocus(
          child: KitSwitch(
            key: const ValueKey('ram-auto'),
            value: b.auto,
            label: 'Auto split',
            onChanged: (v) => _save(_budget.withAuto(v)),
          ),
        ),
      ),
      AnimatedSwitcher(
        duration: Motion.fade(Motion.standard, level),
        layoutBuilder: (current, previous) =>
            Stack(alignment: Alignment.topLeft, children: [...previous, ?current]),
        transitionBuilder: (c, a) => SurfaceSlide(animation: a, from: const Offset(0, 0.25), level: level, child: c),
        child: Text(
          b.auto
              ? 'Play-ahead ${(MemoryBudget.autoAhead * 100).round()}% up to ${MemoryBudget.autoAheadMost} MB, '
                  'plug-ins ${(MemoryBudget.autoPlugins * 100).round()}%, the engine the rest. '
                  'Dragging a divider turns Auto off.'
              : 'Your split: a divider moves MB between its two neighbours, ${MemoryBudget.minPart} MB each at least.',
          key: ValueKey('ram-caption-${b.auto}'),
          style: const TextStyle(color: Neon.dim, fontSize: TypeScale.caption),
        ),
      ),
    ]);
  }

  // The bar: three parts, cut corners, a divider between each two that a finger drags. Off a drag the parts move
  // to a new split (Auto, the total) at the theme's pace; under a finger they follow it at once.
  Widget _bar(MemoryBudget b, MotionLevel level) {
    final to = Offset(b.divider(0) / b.totalMiB, b.divider(1) / b.totalMiB);
    final shape = Corners.shape(Radii.s, extent: _barHeight);
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      return TweenAnimationBuilder<Offset>(
        tween: Tween(end: to),
        duration: _dragging != null ? Duration.zero : Motion.move(Motion.standard, level),
        curve: Curves.easeOutCubic,
        builder: (context, f, _) {
          final x0 = f.dx * w, x1 = f.dy * w;
          Widget part(RamPart p, double left, double right) {
            final width = (right - left).clamp(0.0, w);
            return Positioned(
              left: left,
              width: width,
              top: 0,
              bottom: 0,
              child: Container(
                key: ValueKey('ram-part-${p.name}'),
                color: p.color.withValues(alpha: 0.32),
                alignment: Alignment.center,
                child: width >= 64
                    ? Text(_mb(p.of(b)),
                        maxLines: 1, overflow: TextOverflow.clip, style: TypeScale.number(size: TypeScale.caption))
                    : null,
              ),
            );
          }

          Widget handle(int index, double x) {
            final held = _dragging == index;
            final color = held ? Neon.ink : Neon.text;
            return Positioned(
              left: x - _handleHit / 2,
              width: _handleHit,
              top: 0,
              bottom: 0,
              child: GestureDetector(
                key: ValueKey('ram-divider-$index'),
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) => _dragStart(index),
                onHorizontalDragUpdate: (d) {
                  final box = context.findRenderObject() as RenderBox?;
                  if (box == null) return;
                  _dragUpdate(index, box.globalToLocal(d.globalPosition).dx, w);
                },
                onHorizontalDragEnd: (_) => _dragEnd(),
                onHorizontalDragCancel: _dragEnd,
                child: Center(
                  child: AnimatedContainer(
                    duration: Motion.move(Motion.small, Motion.usability(level)),
                    width: held ? 6 : 4,
                    height: _barHeight,
                    decoration: BoxDecoration(color: color, boxShadow: held ? Neon.glow(Neon.ink) : const []),
                  ),
                ),
              ),
            );
          }

          return SizedBox(
            height: _barHeight,
            child: Stack(clipBehavior: Clip.none, children: [
              Positioned.fill(
                child: ClipPath(
                  clipper: ShapeBorderClipper(shape: shape),
                  child: Stack(children: [
                    Positioned.fill(child: ColoredBox(color: Neon.panel)),
                    part(RamPart.plugins, 0, x0),
                    part(RamPart.engine, x0, x1),
                    part(RamPart.ahead, x1, w),
                  ]),
                ),
              ),
              Positioned.fill(child: IgnorePointer(child: DecoratedBox(decoration: ShapeDecoration(
                  shape: Corners.shape(Radii.s, extent: _barHeight, side: const BorderSide(color: Neon.line)))))),
              handle(0, x0),
              handle(1, x1),
            ]),
          );
        },
      );
    });
  }

  // A part's row under the bar: its colour, name and MB, and what it does (fact) with its measured use.
  Widget _legend(RamPart p, MemoryBudget b) {
    final u = _use;
    final note = switch (p) {
      RamPart.plugins => 'Your setting: nothing caps plug-ins, which use their own memory',
      RamPart.engine => 'Caps decoded samples and clips${u.engineBytes == null ? '' : ' · ${_bytes(u.engineBytes!)} used'}',
      RamPart.ahead => 'Reserved for its rings${u.aheadHistorySeconds == null ? '' : ' · '
          '${u.aheadHistorySeconds!.toStringAsFixed(1)} s kept behind the playhead'}'
          '${u.aheadBytes == null ? '' : ' · ${_bytes(u.aheadBytes!)} used'}',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(top: 4, right: Space.s),
          child: Container(
              width: 10, height: 10, decoration: ShapeDecoration(color: p.color, shape: Corners.shape(Radii.s, extent: 10))),
        ),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(p.label, style: const TextStyle(fontSize: TypeScale.label))),
              Text(_mb(p.of(b)), key: ValueKey('ram-mb-${p.name}'), style: TypeScale.number(color: p.color)),
            ]),
            Text(note, style: const TextStyle(color: Neon.dim, fontSize: TypeScale.caption)),
          ]),
        ),
      ]),
    );
  }
}

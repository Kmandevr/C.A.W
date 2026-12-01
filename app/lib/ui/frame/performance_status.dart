// The CPU readout's way into the Performance page (owner, 2026-12-01): a tap opens the page, and a small dot beside the readout shows while the page has at least one suggestion; nothing pops up over the work.
import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/performance_report.dart';
import '../glass.dart';
import '../motion.dart';
import '../panel_motion.dart';
import '../theme.dart';
import 'performance_page.dart';

/// Opens the Performance page full screen.
Future<void> showPerformancePage(BuildContext context, AppState s) =>
    Navigator.of(context).push(panelRoute<void>(context, (_) => GlassPage(child: PerformancePage(state: s))));

/// [child] (the CPU readout) made the way into the Performance page: a tap opens it, and a 6 dp dot just after it
/// shows while the page has a suggestion (pink after dropouts, blue for smart freeze's own).
class PerformanceStatus extends StatefulWidget {
  const PerformanceStatus({super.key, required this.state, required this.child});
  final AppState state;
  final Widget child;

  @override
  State<PerformanceStatus> createState() => _PerformanceStatusState();
}

class _PerformanceStatusState extends State<PerformanceStatus> {
  Color? _dot;
  int _checkedUs = -1 << 62;

  @override
  void initState() {
    super.initState();
    _listen(widget.state);
    _check(force: true);
  }

  @override
  void didUpdateWidget(PerformanceStatus old) {
    super.didUpdateWidget(old);
    if (old.state != widget.state) {
      _unlisten(old.state);
      _listen(widget.state);
      _check(force: true);
    }
  }

  @override
  void dispose() {
    _unlisten(widget.state);
    super.dispose();
  }

  void _listen(AppState s) {
    s.tick.addListener(_onTick);
    s.freezeHint.suggestion.addListener(_onChange);
    s.settings.addListener(_onChange);
  }

  void _unlisten(AppState s) {
    s.tick.removeListener(_onTick);
    s.freezeHint.suggestion.removeListener(_onChange);
    s.settings.removeListener(_onChange);
  }

  // The meter poll ticks about 30 times a second while playing: the suggestions are worked out at most twice a second.
  void _onTick() => _check();
  void _onChange() => _check(force: true);

  void _check({bool force = false}) {
    final s = widget.state;
    final now = s.nowUs;
    if (!force && now - _checkedUs < 500000) return;
    _checkedUs = now;
    final list = performanceSuggestions(s);
    final dot = list.isEmpty ? null : (recentDropouts(s) > 0 ? Neon.pink : Neon.blue);
    if (dot != _dot && mounted) setState(() => _dot = dot);
  }

  Future<void> _open() async {
    await showPerformancePage(context, widget.state);
    if (mounted) _check(force: true);
  }

  @override
  Widget build(BuildContext context) {
    final motion = Motion.of(context);
    final dot = _dot;
    return Tooltip(
      message: 'Performance',
      waitDuration: const Duration(milliseconds: 600),
      child: InkWell(
        key: const ValueKey('performance-status'),
        borderRadius: BorderRadius.circular(6),
        onTap: _open,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          // The dot after the readout, which is right-aligned in its box: it sits beside the text.
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            widget.child,
            const SizedBox(width: 4),
            // The key marks the state for tests; the dot itself stays one widget, so it fades in and out.
            Stack(children: [
              AnimatedContainer(
                duration: Motion.fade(Motion.standard, motion),
                width: 6,
                height: 6,
                decoration: BoxDecoration(shape: BoxShape.circle, color: dot ?? Neon.dim.withValues(alpha: 0)),
              ),
              SizedBox.shrink(key: ValueKey(dot == null ? 'performance-dot-off' : 'performance-dot')),
            ]),
          ]),
        ),
      ),
    );
  }
}

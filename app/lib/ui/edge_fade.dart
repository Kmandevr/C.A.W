// Soft edges on scroll views (owner, 2026-12-02: "a bit of gradient fade ... very subtle"): the content fades out a
// few pixels before an edge it runs past, and only at an edge that has more past it.
import 'package:flutter/widgets.dart';

import 'theme.dart';

/// Wraps one scroll view ([child], vertical or sideways: the axis comes from its scrolling) and fades its content
/// over [extent] pixels at each edge with more content past it, down to [floor] of its opacity. Nothing is drawn
/// differently while it all fits, so a short list costs no extra layer, and the Lightweight and Minimal performance
/// profiles leave it out (the mask is a layer of its own, redrawn as the content under it moves).
class EdgeFade extends StatefulWidget {
  const EdgeFade({super.key, required this.child, this.extent = 18, this.floor = 0.12});

  final Widget child;

  /// How far in from the edge the fade reaches, in logical pixels.
  final double extent;

  /// The opacity right at an edge (0 fades out fully; the default keeps a hint of what is there).
  final double floor;

  /// The keys the fade's mask shows under, for tests: `edge-fade-start` and `edge-fade-end` mark which edges fade.
  static const startKey = ValueKey('edge-fade-start'), endKey = ValueKey('edge-fade-end');

  @override
  State<EdgeFade> createState() => _EdgeFadeState();
}

class _EdgeFadeState extends State<EdgeFade> {
  bool _start = false, _end = false;
  Axis _axis = Axis.vertical;

  // The scroll view keeps its state (its position, its children's) as the mask comes and goes around it.
  final _childKey = GlobalKey();

  bool _onMetrics(ScrollMetrics m, int depth) {
    if (depth != 0) return false;
    final start = m.pixels > m.minScrollExtent + 0.5, end = m.pixels < m.maxScrollExtent - 0.5;
    if (start != _start || end != _end || m.axis != _axis) {
      // After this frame: a scroll view reports its metrics during layout.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() { _start = start; _end = end; _axis = m.axis; });
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    Widget body = KeyedSubtree(key: _childKey, child: widget.child);
    if ((_start || _end) && Neon.performanceMode < 2) {
      final opaque = const Color(0xFFFFFFFF), soft = opaque.withValues(alpha: widget.floor);
      body = ShaderMask(
        key: _start && _end ? null : (_start ? EdgeFade.startKey : EdgeFade.endKey),
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) {
          final length = _axis == Axis.vertical ? rect.height : rect.width;
          final f = length <= 0 ? 0.0 : (widget.extent / length).clamp(0.0, 0.5);
          return LinearGradient(
            begin: _axis == Axis.vertical ? Alignment.topCenter : Alignment.centerLeft,
            end: _axis == Axis.vertical ? Alignment.bottomCenter : Alignment.centerRight,
            colors: [_start ? soft : opaque, opaque, opaque, _end ? soft : opaque],
            stops: [0, f, 1 - f, 1],
          ).createShader(rect);
        },
        child: body,
      );
      if (_start && _end) body = KeyedSubtree(key: const ValueKey('edge-fade-both'), child: body);
    }
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => _onMetrics(n.metrics, n.depth),
      child: NotificationListener<ScrollNotification>(onNotification: (n) => _onMetrics(n.metrics, n.depth), child: body),
    );
  }
}

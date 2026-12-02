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

  @override
  State<EdgeFade> createState() => EdgeFadeState();
}

class EdgeFadeState extends State<EdgeFade> {
  bool _start = false, _end = false;
  Axis _axis = Axis.vertical;

  /// Whether the start (top or left) and the end edge fade now.
  bool get start => _start && _on;
  bool get end => _end && _on;

  /// Whether the mask is in the tree: only while some edge fades, and never with the Lightweight or Minimal
  /// profile, so a list that fits (or a slow phone) pays for no layer over its live content.
  bool get masked => (_start || _end) && _on;
  bool get _on => Neon.performanceMode < 2;

  // The scroll view keeps its state (its position, its children's) as the mask comes and goes around it: it comes
  // when the content first runs past an edge and goes only when it all fits again, not as it scrolls.
  final _childKey = GlobalKey();

  // The mask's shader, made again only when its size or its edges change.
  Shader? _shader;
  Object? _shaderFor;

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

  Shader _maskFor(Rect rect) {
    final key = (rect.size, _start, _end, _axis, widget.extent, widget.floor);
    if (_shader != null && _shaderFor == key) return _shader!;
    const opaque = Color(0xFFFFFFFF);
    final soft = opaque.withValues(alpha: widget.floor);
    final length = _axis == Axis.vertical ? rect.height : rect.width;
    final f = length <= 0 ? 0.0 : (widget.extent / length).clamp(0.0, 0.5);
    _shaderFor = key;
    // The mask is painted at the layer's origin, so the shader is made for the size alone.
    return _shader = LinearGradient(
      begin: _axis == Axis.vertical ? Alignment.topCenter : Alignment.centerLeft,
      end: _axis == Axis.vertical ? Alignment.bottomCenter : Alignment.centerRight,
      colors: [_start ? soft : opaque, opaque, opaque, _end ? soft : opaque],
      stops: [0, f, 1 - f, 1],
    ).createShader(Offset.zero & rect.size);
  }

  @override
  Widget build(BuildContext context) {
    // Its own layer: live content under it (meters, heroes) repaints without repainting the mask's parent.
    Widget body = RepaintBoundary(child: KeyedSubtree(key: _childKey, child: widget.child));
    if (masked) {
      // A new callback each build (a build follows an edge change), so the mask repaints with the new edges.
      body = ShaderMask(blendMode: BlendMode.dstIn, shaderCallback: (rect) => _maskFor(rect), child: body);
    }
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => _onMetrics(n.metrics, n.depth),
      child: NotificationListener<ScrollNotification>(onNotification: (n) => _onMetrics(n.metrics, n.depth), child: body),
    );
  }
}

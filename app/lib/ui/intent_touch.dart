// A finger or button down anywhere on a track's controls is play-ahead intent (PlayAheadIntent): the track is held live from the down to the up, with nothing drawn.
import 'package:flutter/widgets.dart';

import '../model/play_ahead_intent.dart';

/// [child] with every pointer down on it holding [layerId] live in play-ahead until that pointer is up again.
/// It draws nothing and takes no gesture (a plain [Listener]), so the controls under it work as before.
class IntentTouch extends StatefulWidget {
  const IntentTouch({super.key, required this.intent, required this.layerId, this.component, required this.child});
  final PlayAheadIntent intent;
  final String? layerId;  // null (the master): nothing to hold
  /// Set: the finger holds this device's stage (and those after it) near the playhead instead of the whole track live
  /// (API 52; a track ahead alone stays ahead). [Engine.setComponentParam]'s index.
  final int? component;
  final Widget child;

  @override
  State<IntentTouch> createState() => _IntentTouchState();
}

class _IntentTouchState extends State<IntentTouch> {
  final Set<int> _down = {};

  void _sync() {
    final id = widget.layerId, c = widget.component;
    if (c != null) {
      widget.intent.holdDevice(this, _down.isEmpty ? null : id, c);
      return;
    }
    widget.intent.holdSet(this, _down.isEmpty || id == null ? const {} : {id});
  }

  @override
  void didUpdateWidget(IntentTouch old) {
    super.didUpdateWidget(old);
    if (!identical(old.intent, widget.intent)) old.intent.release(this);
    _sync();
  }

  @override
  void dispose() {
    widget.intent.release(this);
    super.dispose();
  }

  void _up(PointerEvent e) {
    if (_down.remove(e.pointer)) _sync();
  }

  @override
  Widget build(BuildContext context) => Listener(
      onPointerDown: (e) {
        if (_down.add(e.pointer)) _sync();
      },
      onPointerUp: _up,
      onPointerCancel: _up,
      child: widget.child);
}

/// [child] with [layerId] held live in play-ahead while it is on screen: a keyboard, pad grid or piano roll that
/// plays the track, so a key press never meets a track rendered ahead (it would come back by the fast way, a 5 ms dip
/// and its sounding notes chased). Draws nothing.
class IntentHold extends StatefulWidget {
  const IntentHold({super.key, required this.intent, required this.layerId, required this.child});
  final PlayAheadIntent intent;
  final String? layerId;  // null: nothing to hold (the roll's notes not heard, say)
  final Widget child;

  @override
  State<IntentHold> createState() => _IntentHoldState();
}

class _IntentHoldState extends State<IntentHold> {
  void _sync() => widget.intent.holdSet(this, {?widget.layerId});

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(IntentHold old) {
    super.didUpdateWidget(old);
    if (!identical(old.intent, widget.intent)) old.intent.release(this);
    _sync();
  }

  @override
  void dispose() {
    widget.intent.release(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

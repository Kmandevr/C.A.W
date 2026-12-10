// Puts this device's live session (behind the collaboration flag) under the app: made once the app's support folder
// is known, tied to the app state's copy rule (save and export ask it), its purge (leaving drops a session-only
// copy), the song bridge (the session's song in the editor) and play together (the transport, play_together.dart), and found by the project menu and the presence marks
// through [CollabScope.of]. The session's wiring is the
// model's (model/collab/live_session.dart); with the flag off it is only its child.
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../model/app_state.dart';
import '../../model/collab/link.dart' show PlayLink;
import '../../model/collab/live_session.dart';
import '../../model/collab/play_together.dart';
import '../../model/collab/session.dart';
import '../../model/collab/song_bridge.dart';

class CollabHost extends StatefulWidget {
  const CollabHost({super.key, required this.state, required this.child, this.session, this.open = openLiveSession});
  final AppState state;
  final Widget child;

  /// A session to use instead of the live one (tests); not disposed here.
  final CollabSession? session;

  /// Opens the live session (null with the flag off).
  final Future<CollabSession?> Function() open;

  @override
  State<CollabHost> createState() => _CollabHostState();
}

class _CollabHostState extends State<CollabHost> {
  CollabSession? _session;
  SongBridge? _bridge;
  PlayTogether? _play;
  bool _owned = false;

  @override
  void initState() {
    super.initState();
    if (widget.session != null) {
      _attach(widget.session!);
    } else {
      unawaited(_open());
    }
  }

  Future<void> _open() async {
    final s = await widget.open();
    if (s == null) return;
    if (!mounted) {
      s.dispose(); // the app closed while it opened: nothing stays listening
      return;
    }
    setState(() {
      _owned = true;
      _attach(s);
    });
  }

  void _attach(CollabSession s) {
    _session = s;
    widget.state.sessionCopy = s;
    s.onPurge = widget.state.dropSessionCopy;
    _bridge = SongBridge(widget.state, s)..attach();
    if (s.link case final PlayLink l) _play = PlayTogether(l, AppPlayTransport(widget.state), changes: s.link.changes)..attach();
  }

  @override
  void dispose() {
    _bridge?.dispose();
    _play?.dispose();
    final s = _session;
    if (s != null) {
      if (identical(widget.state.sessionCopy, s)) widget.state.sessionCopy = null;
      if (s.onPurge == widget.state.dropSessionCopy) s.onPurge = null;
      if (_owned) s.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CollabScope(session: _session, child: widget.child);
}

/// The live session for the screens under it; null with the flag off.
class CollabScope extends InheritedWidget {
  const CollabScope({super.key, required this.session, required super.child});
  final CollabSession? session;

  static CollabSession? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<CollabScope>()?.session;

  /// Without listening for a change (callbacks).
  static CollabSession? read(BuildContext context) => context.getInheritedWidgetOfExactType<CollabScope>()?.session;

  @override
  bool updateShouldNotify(CollabScope old) => old.session != session;
}

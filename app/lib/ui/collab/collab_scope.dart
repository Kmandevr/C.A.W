// Puts this device's live session (behind the collaboration flag) under the app: made once the app's support folder
// is known, tied to the app state's copy rule (save and export ask it) and its purge (leaving drops a session-only
// copy), and found by the project menu and the presence marks through [CollabScope.of]. With the flag off it is
// only its child.
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../../model/app_state.dart';
import '../../model/collab/collab_flag.dart';
import '../../model/collab/hosting.dart';
import '../../model/collab/identity.dart';
import '../../model/collab/live_link.dart';
import '../../model/collab/session.dart';
import '../../platform/nsd.dart';
import '../../platform/session_host_service.dart';
import '../../version.dart';

class CollabHost extends StatefulWidget {
  const CollabHost({super.key, required this.state, required this.child, this.session});
  final AppState state;
  final Widget child;

  /// A session to use instead of the live one (tests).
  final CollabSession? session;

  @override
  State<CollabHost> createState() => _CollabHostState();
}

class _CollabHostState extends State<CollabHost> {
  CollabSession? _session;
  LiveCollabLink? _live;

  @override
  void initState() {
    super.initState();
    if (widget.session != null) {
      _attach(widget.session!);
    } else if (CollabFlag.enabled) {
      unawaited(_open());
    }
  }

  Future<void> _open() async {
    final Directory base;
    try {
      base = await getApplicationSupportDirectory();
    } on Object {
      return; // no support folder (a test without the plugin): no sessions
    }
    final sep = Platform.pathSeparator;
    final discovery = platformLanDiscovery();
    final link = _live = LiveCollabLink(
      hosting: SessionHosting(
          service: platformSessionHostService(), discovery: discovery, dataDir: Directory('${base.path}${sep}collab${sep}hosted')),
      discovery: discovery,
      identity: () => CollabIdentity.open(base: base),
      cacheRoot: Directory('${base.path}${sep}collab${sep}cache'),
      appVersion: appVersion,
    );
    if (mounted) setState(() => _attach(CollabSession(link)));
  }

  void _attach(CollabSession s) {
    _session = s;
    widget.state.sessionCopy = s;
    s.onPurge = widget.state.dropSessionCopy;
  }

  @override
  void dispose() {
    if (identical(widget.state.sessionCopy, _session)) widget.state.sessionCopy = null;
    if (widget.session == null) {
      _session?.dispose();
      unawaited(_live?.dispose());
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

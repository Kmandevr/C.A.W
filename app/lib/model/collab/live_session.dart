// This device's live session, wired once the app's support folder is known: the in-app host, LAN discovery, the
// device identity, the member's sound cache and the router mapping record under `<support>/collab/`, the settings
// for sessions across networks and the saved servers next to settings.json (network_settings.dart), behind the collaboration flag
// (collab_flag.dart). The screens get it through CollabHost (ui/collab/collab_scope.dart).
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';

import '../../platform/nsd.dart';
import '../../platform/session_host_service.dart';
import '../../version.dart';
import 'collab_flag.dart';
import 'hosting.dart';
import 'identity.dart';
import 'live_link.dart';
import 'network_settings.dart';
import 'session.dart';

/// Opens the live session under [base] (default: the app's support folder); null with the flag off or without a
/// support folder (a test without the plugin). Disposing the session tears the link down.
Future<CollabSession?> openLiveSession({Directory? base}) async {
  if (!CollabFlag.enabled) return null;
  final debug = debugOpenLiveSession;
  if (debug != null) return debug();
  final Directory root;
  try {
    root = base ?? await getApplicationSupportDirectory();
  } on Object {
    return null;
  }
  return liveSessionAt(root);
}

/// What [openLiveSession] opens instead, with the flag on (tests: a session over a fake link).
@visibleForTesting
Future<CollabSession?> Function()? debugOpenLiveSession;

/// The live session with its folders under [root].
CollabSession liveSessionAt(Directory root) {
  final sep = Platform.pathSeparator;
  final collab = '${root.path}${sep}collab';
  final discovery = platformLanDiscovery();
  final link = LiveCollabLink(
    hosting: SessionHosting(
        service: platformSessionHostService(), discovery: discovery, dataDir: Directory('$collab${sep}hosted'),
        mappingStorePath: '$collab${sep}portmap.json'),
    discovery: discovery,
    identity: () => CollabIdentity.open(base: root),
    cacheRoot: Directory('$collab${sep}cache'),
    keptRoot: Directory('$collab${sep}kept'),
    appVersion: appVersion,
    networkStore: NetworkSettingsStore(root),
  );
  return CollabSession(link, onDispose: link.dispose);
}

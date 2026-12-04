// The hidden switch for live collaboration's UI: off in every build until switch-on, on only in a build made with
// `--dart-define=CAW_COLLAB=true` (or under a test's override). Nothing a user can set turns it on.
abstract final class CollabFlag {
  static const bool _built = bool.fromEnvironment('CAW_COLLAB');

  /// A test's override; null: the build's define decides.
  static bool? debugOverride;

  /// Whether the session sheet, its project menu entry and the presence marks show.
  static bool get enabled => debugOverride ?? _built;
}

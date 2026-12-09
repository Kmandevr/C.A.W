// The switch for live collaboration's UI: on in a build made with `--dart-define=CAW_COLLAB=true` (the Android and
// Windows release builds since the switch-on of 2026-12-04) or under a test's override. Nothing a user can set changes it.
abstract final class CollabFlag {
  static const bool _built = bool.fromEnvironment('CAW_COLLAB');

  /// A test's override; null: the build's define decides.
  static bool? debugOverride;

  /// Whether the session sheet, its project menu entry and the presence marks show.
  static bool get enabled => debugOverride ?? _built;
}

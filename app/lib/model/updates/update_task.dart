// The one update state every screen reads (owner, 2026-12-08): idle, checking, downloading with its bytes,
// verifying, installing, ready (a restart or a step left) or failed with its reason; UpdateService owns it.
import 'package:flutter/foundation.dart';

import 'package:caw_services/updates/releases.dart';

enum UpdatePhase { idle, checking, downloading, verifying, installing, ready, failed }

@immutable
class UpdateTask {
  const UpdateTask(this.phase,
      {this.release, this.got = 0, this.total = -1, this.message, this.needsPermission = false, this.auto = false,
      this.canInstall = false});

  static const idle = UpdateTask(UpdatePhase.idle);

  final UpdatePhase phase;

  /// The release being fetched or installed (null when idle or checking).
  final ReleaseInfo? release;

  /// Bytes downloaded so far and the expected total (-1 when the server does not say).
  final int got, total;

  /// Ready: what is left to do ("Restart to finish…"); failed: the reason; installing: what Android shows.
  final String? message;

  /// Failed because Android's "Install unknown apps" is off for C.A.W (the card opens that setting).
  final bool needsPermission;

  /// Started by an automatic update, not by the user's press.
  final bool auto;

  /// Ready with a verified package that Install now hands to the installer (Android).
  final bool canInstall;

  /// A download, its check or an install is running: a second start is refused.
  bool get busy =>
      phase == UpdatePhase.downloading || phase == UpdatePhase.verifying || phase == UpdatePhase.installing;

  /// Whether an update may start now (not while busy or checking).
  bool get canStart => !busy && phase != UpdatePhase.checking;

  /// The download's share done, or null while unknown.
  double? get fraction => phase == UpdatePhase.downloading && total > 0 ? (got / total).clamp(0.0, 1.0) : null;

  /// The percent shown ("24%"), or null while unknown.
  int? get percent => fraction == null ? null : (fraction! * 100).floor();

  /// "12.3 of 50.0 MB" (or "12.3 MB" while the total is unknown).
  String get bytesLine =>
      total > 0 ? '${_mb(got)} of ${_mb(total)} MB' : '${_mb(got)} MB';

  static String _mb(int b) => (b / 1048576).toStringAsFixed(1);

  /// One short line for a button or the top bar's chip while busy or done ("Downloading 24%").
  String get shortLabel => switch (phase) {
        UpdatePhase.idle => 'Update',
        UpdatePhase.checking => 'Checking…',
        UpdatePhase.downloading => percent == null ? 'Downloading…' : 'Downloading $percent%',
        UpdatePhase.verifying => 'Checking download…',
        UpdatePhase.installing => 'Installing…',
        UpdatePhase.ready => canInstall ? 'Ready to install' : 'Restart to finish',
        UpdatePhase.failed => 'Update failed',
      };

  UpdateTask copyWith({UpdatePhase? phase, int? got, int? total, String? message, bool? canInstall}) => UpdateTask(
      phase ?? this.phase,
      release: release,
      got: got ?? this.got,
      total: total ?? this.total,
      message: message ?? this.message,
      needsPermission: needsPermission,
      auto: auto,
      canInstall: canInstall ?? this.canInstall);

  @override
  bool operator ==(Object other) =>
      other is UpdateTask &&
      other.phase == phase &&
      other.release?.tag == release?.tag &&
      other.got == got &&
      other.total == total &&
      other.message == message &&
      other.needsPermission == needsPermission &&
      other.auto == auto &&
      other.canInstall == canInstall;

  @override
  int get hashCode => Object.hash(phase, release?.tag, got, total, message, needsPermission, auto, canInstall);

  @override
  String toString() => 'UpdateTask($phase, ${release?.label}, $got/$total, $message)';
}

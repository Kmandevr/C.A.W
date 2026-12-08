// The update check (owner, 2026-11-12): where releases come from (a pluggable source, GitHub Releases now), the
// user's choices (automatic checks, the channel, prompts), at most one automatic check a day, the update found,
// and downloading and handing a release to the platform's installer, as one update task at a time ([progress]: the
// state every screen, the top bar's chip and the system notification read). Never forced, never at startup.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../../platform/update_installer.dart';
import '../../platform/update_notification.dart';
import '../../version.dart';
import '../atomic_file.dart';
import 'package:caw_services/sha256.dart';
import 'package:caw_services/updates/delta_update.dart';
import 'package:caw_services/updates/release_version.dart';
import 'package:caw_services/updates/releases.dart';
import 'package:caw_services/updates/update_fetch.dart';
import 'update_task.dart';

export 'update_task.dart';

/// Where releases are listed. GitHub Releases now; a later AutoStacc distribution is another implementation.
abstract class UpdateSource {
  /// Shown in Settings ("Checks GitHub Releases").
  String get name;
  Future<List<ReleaseInfo>> releases();
}

/// The repository's releases on GitHub: one unauthenticated request for the newest ten (not `/latest`, which skips
/// pre-releases, and the open alpha builds are pre-releases on GitHub).
class GitHubReleasesSource implements UpdateSource {
  GitHubReleasesSource(this.fetcher);
  final UpdateFetcher fetcher;
  static final url = Uri.parse('https://api.github.com/repos/Kmandevr/C.A.W/releases?per_page=10');

  @override
  String get name => 'GitHub Releases';

  @override
  Future<List<ReleaseInfo>> releases() async => parseGitHubReleases(await fetcher.getJson(url));
}

/// How big a step from one version to another is (semver).
enum UpdateStep { patch, minor, major }

/// [to]'s step over [from]: the first of major, minor and patch that differs. The same x.y.z with another
/// pre-release (1.0.0-alpha.1 to -alpha.2, or to 1.0.0) counts as a patch: during the open alpha a new alpha number
/// is a patch-level step ([Assumption], docs/decisions.md, until the owner says otherwise).
UpdateStep updateStep(ReleaseVersion from, ReleaseVersion to) {
  if (to.major != from.major) return UpdateStep.major;
  if (to.minor != from.minor) return UpdateStep.minor;
  return UpdateStep.patch;
}

/// What installs by itself on the Stable channel (owner, 2026-11-12).
enum AutoUpdateLevel {
  off('Off', 'Nothing installs by itself.'),
  patches('Patches only', 'x.y.Z: fixes.'),
  minor('Minor and patches', 'x.Y.z: new features without breaking changes, and fixes.'),
  all('All, including major', 'X.y.z: every new version, even ones that change how things work.');

  const AutoUpdateLevel(this.label, this.description);
  final String label;
  final String description;

  static AutoUpdateLevel byName(String? name) =>
      values.firstWhere((l) => l.name == name, orElse: () => AutoUpdateLevel.off);

  bool allows(UpdateStep step) => switch (this) {
        off => false,
        patches => step == UpdateStep.patch,
        minor => step != UpdateStep.major,
        all => true,
      };
}

/// What checking a download against its published SHA-256 found.
enum DownloadCheck { verified, unverified, mismatch }

class UpdateService extends ChangeNotifier {
  UpdateService({
    required this.source,
    required this.fetcher,
    required this.installer,
    this.notifier = const NoUpdateNotifier(),
    this.store,
    DateTime Function()? clock,
    String version = appVersion,
    this.build = appCommit,
  })  : _clock = clock ?? DateTime.now,
        current = ReleaseVersion.tryParse(version) ?? const ReleaseVersion(0, 0, 0) {
    _statusSub = installer.installStatus.listen(_onInstallStatus);
  }

  /// The service the app runs (null in tests and before main sets it).
  static UpdateService? running;

  /// A service that never reaches the network, for Settings opened without the app (tests, goldens).
  static final UpdateService inert = UpdateService(
      source: const _NoSource(), fetcher: UpdateFetcher(transport: const _NoTransport()), installer: NoUpdateInstaller());

  final UpdateSource source;
  final UpdateFetcher fetcher;
  final UpdateInstaller installer;

  /// The system notification that mirrors [progress] (Android's; none elsewhere).
  final UpdateNotifier notifier;

  final ValueNotifier<UpdateTask> _task = ValueNotifier(UpdateTask.idle);

  /// The one update task: what the progress card, the top bar's chip and the notification show.
  ValueListenable<UpdateTask> get progress => _task;
  UpdateTask get task => _task.value;

  StreamSubscription<InstallStatus>? _statusSub;
  DownloadCancel? _cancel;
  bool _askedNotifications = false;
  final Stopwatch _sinceNotify = Stopwatch();
  UpdatePhase? _notifiedPhase;

  /// Small updates (a patch from the installed build instead of the whole download).
  late final DeltaUpdater delta = DeltaUpdater(fetcher);
  final Map<String, DeltaPlan?> _plans = {};
  final Map<String, Future<DeltaPlan?>> _planning = {};

  /// Where the choices and the last result are kept (`updates.json` beside settings.json); null keeps them in memory.
  final File? store;
  final DateTime Function() _clock;
  final ReleaseVersion current;
  final String build;

  // The user's choices.
  bool auto = true;

  /// Automatic updates on the Stable channel: which steps install by themselves (owner, 2026-11-12: Off by
  /// default, "people don't like change on DAWs").
  AutoUpdateLevel autoLevel = AutoUpdateLevel.off;

  /// Automatic updates on Beta and Every change: on or off (the newest build of the channel, whatever the step).
  bool autoPreRelease = false;

  /// Whether automatic updates are on for the channel in use.
  bool get autoInstall => channel == UpdateChannel.stable ? autoLevel != AutoUpdateLevel.off : autoPreRelease;

  /// The release an automatic update would install now: on Stable the newest one within [autoLevel]'s step (a
  /// bigger step still shows through the prompt and Settings), on the other channels the update offered. Null when
  /// automatic updates are off or nothing qualifies.
  ReleaseInfo? get autoTarget {
    if (!autoInstall) return null;
    if (channel != UpdateChannel.stable) {
      final o = offer;
      return o != null && autoAllows(o) ? o : null;
    }
    ReleaseInfo? best;
    for (final r in releasesFor(releases, UpdateChannel.stable)) {
      final v = r.version;
      if (v == null || !(v > current) || !autoAllows(r)) continue;
      if (best == null || v > best.version!) best = r;
    }
    return best;
  }

  /// Whether an automatic update may install [r]: never an older one; on Stable only up to [autoLevel]'s step.
  bool autoAllows(ReleaseInfo r) {
    if (!autoInstall || isDowngrade(r)) return false;
    if (channel != UpdateChannel.stable) return true;
    final v = r.version;
    return v != null && autoLevel.allows(updateStep(current, v));
  }
  UpdateChannel channel = UpdateChannel.stable;
  bool prompts = true;

  // What the last check found.
  DateTime? lastCheck;
  String? lastError;
  List<ReleaseInfo> releases = const [];
  ReleaseInfo? offer;

  /// The label of the update found by an earlier launch's check (the startup screen's line, before any network).
  String? savedOfferLabel;

  /// The last update the prompt told the user about.
  String? lastNotified;

  /// A Windows download made by an automatic update, said once at the next start ("Downloaded to ...").
  String? downloadedNote;

  /// The update an automatic update has downloaded, ready to install when the app is idle.
  File? _ready;
  String? _readyLabel;

  /// The automatic update was staged as a small Windows update (no file to keep; the next start swaps it in).
  bool _staged = false;

  /// Versions the automatic update already showed Android's prompt for (once each).
  final Set<String> _autoPrompted = {};

  bool checking = false;
  bool _promptedThisSession = false;
  DateTime? _snoozedAt;

  static const day = Duration(days: 1);

  /// The startup screen's line: the update an earlier check found, if it is still newer than this build.
  String? get startupLine => savedOfferLabel == null ? null : 'Update available: $savedOfferLabel';

  Future<void> load() async {
    final f = store;
    if (f == null) return;
    try {
      if (!await f.exists()) return;
      final j = jsonDecode(await f.readAsString());
      if (j is! Map) return;
      auto = j['auto'] != false;
      autoLevel = AutoUpdateLevel.byName(j['auto_level'] as String?);
      autoPreRelease = j['auto_prerelease'] == true;
      downloadedNote = j['downloaded_note'] is String ? j['downloaded_note'] as String : null;
      channel = UpdateChannel.byName(j['channel'] as String?);
      prompts = j['prompts'] != false;
      lastCheck = DateTime.tryParse('${j['last_check'] ?? ''}');
      lastNotified = j['last_notified'] is String ? j['last_notified'] as String : null;
      // The first start of another build: the download that updated it is done with (it stayed in the cache).
      final ran = j['ran'];
      if (ran is String && ran != _runKey) unawaited(clearDownloads());
      final offerVersion = ReleaseVersion.tryParse('${j['offer_version'] ?? ''}');
      final offerBuild = j['offer_build'] is String ? j['offer_build'] as String : '';
      final label = j['offer_label'];
      // Still an update for this build (the user may have updated since).
      final still = offerVersion != null && (offerVersion > current || (offerBuild.isNotEmpty && offerBuild != build));
      savedOfferLabel = still && label is String && label.length <= 80 ? label : null;
    } catch (_) {
      // Unreadable: the defaults.
    }
  }

  Future<void> _save() async {
    final f = store;
    if (f == null) return;
    final o = offer;
    try {
      await f.parent.create(recursive: true);
      await writeFileAtomically(
          f,
          jsonEncode({
            'auto': auto,
            'auto_level': autoLevel.name,
            'auto_prerelease': autoPreRelease,
            if (downloadedNote != null) 'downloaded_note': downloadedNote,
            'channel': channel.name,
            'prompts': prompts,
            'ran': _runKey,
            if (lastCheck != null) 'last_check': lastCheck!.toUtc().toIso8601String(),
            if (lastNotified != null) 'last_notified': lastNotified,
            if (o != null) 'offer_label': o.label,
            if (o?.version != null) 'offer_version': o!.version.toString(),
            if (o != null && o.build.isNotEmpty) 'offer_build': o.build,
          }));
    } catch (_) {
      // Not saved: checked again next launch.
    }
  }

  /// Checks when automatic checks are on and the last check is a day old or more. Never throws.
  Future<void> checkIfDue() async {
    final last = lastCheck;
    if (!auto || (last != null && _clock().difference(last) < day)) return;
    await check();
  }

  /// Checks now. False when the check failed (offline, rate-limited, an odd answer): [lastError] says why and the
  /// last result stays.
  Future<bool> check() async {
    if (checking || task.busy) return false;
    checking = true;
    if (task.phase == UpdatePhase.idle) _set(const UpdateTask(UpdatePhase.checking));
    notifyListeners();
    try {
      releases = await source.releases();
      lastError = null;
      lastCheck = _clock();
      _pick();
      return true;
    } catch (e) {
      lastError = e is UpdateFetchError ? e.message : 'The check failed';
      lastCheck = _clock(); // a failed check also waits a day: offline or rate-limited, it would only fail again
      return false;
    } finally {
      checking = false;
      if (task.phase == UpdatePhase.checking) _set(UpdateTask.idle);
      unawaited(_save());
      notifyListeners();
    }
  }

  void _pick() {
    offer = updateFor(releases, channel, current, currentBuild: build);
    savedOfferLabel = offer?.label;
    final o = offer;
    if (o != null) unawaited(planFor(o));
  }

  static String _planKey(ReleaseInfo r, ReleaseAsset a) => '${r.tag}|${a.name}|${a.sha256}';

  /// The small update for [r] on this install, once [planFor] has looked (null: none, or not looked yet).
  DeltaPlan? planOf(ReleaseInfo r) {
    final pick = assetFor(r, installer.platform);
    return pick == null ? null : _plans[_planKey(r, pick.$1)];
  }

  /// Looks once for a small update to [r] (its manifest and patch, and whether this install is the build the patch
  /// starts from); listeners hear when it is known. Never throws.
  Future<DeltaPlan?> planFor(ReleaseInfo r) async {
    final pick = assetFor(r, installer.platform);
    if (pick == null) return null;
    final key = _planKey(r, pick.$1);
    if (_plans.containsKey(key)) return _plans[key];
    return _planning[key] ??= () async {
      DeltaPlan? plan;
      try {
        // The manifest goes beside the update folder, not in it (that folder is cleared before each download).
        final dir = await installer.downloadDir();
        plan = await delta.plan(r, pick.$1, pick.$2, installer, Directory('${dir.parent.path}${Platform.pathSeparator}update-check'));
      } catch (_) {
        plan = null;
      }
      _planning.remove(key);
      _plans[key] = plan;
      if (plan != null) notifyListeners();
      return plan;
    }();
  }

  /// The download size line for [r] ("Update 4.7 MB instead of 54.5 MB"), or null when the size is not known.
  String? sizeLine(ReleaseInfo r) {
    final pick = assetFor(r, installer.platform);
    if (pick == null) return null;
    final plan = planOf(r);
    if (plan != null) return 'Update ${megabytes(plan.downloadBytes)} instead of ${megabytes(pick.$1.size)}';
    return pick.$1.size > 0 ? 'Download ${megabytes(pick.$1.size)}' : null;
  }

  /// Gets [r]'s update ready in the update folder: first as a small update where one fits ([planFor]; Android
  /// rebuilds and verifies the APK, Windows stages the changed files for the next start), else, or on any problem
  /// with it, the whole download, checked against its published SHA-256.
  Future<_Fetched> _fetch(ReleaseInfo r, ReleaseAsset asset, AssetKind kind,
      {void Function(int got, int total)? progress, DownloadCancel? cancel, void Function()? verifying}) async {
    final dir = await installer.downloadDir();
    final target = File('${dir.path}${Platform.pathSeparator}${_safeName(asset.name)}');
    await deleteStaleDownloads(dir, keep: target);
    // This run's own earlier download of it (an install cancelled or refused, then Retry or Install now): used
    // again, checked against the published SHA-256 once more where there is one; a mismatch is deleted and
    // downloaded again. A file left by another run is never trusted.
    if (_ready?.path == target.path && _readyLabel == r.label && await target.exists()) {
      verifying?.call();
      if (asset.sha256 == null) return _Fetched(target, DownloadCheck.unverified);
      if (await verifyDownload(target, asset) == DownloadCheck.verified) return _Fetched(target, DownloadCheck.verified);
    }
    final plan = await planFor(r);
    if (plan != null) {
      // The patch downloads, then the package is rebuilt and checked: shown as verifying once the bytes are in.
      void patchProgress(int got, int total) {
        progress?.call(got, total);
        if (total > 0 && got >= total) verifying?.call();
      }
      try {
        if (kind == AssetKind.apk) {
          final file = await delta.rebuildApk(plan, installer, dir, target, progress: patchProgress, cancel: cancel);
          return _Fetched(file, DownloadCheck.verified, patchBytes: plan.downloadBytes);
        }
        await delta.stageWindows(plan, installer, dir, progress: patchProgress, cancel: cancel);
        return _Fetched(null, DownloadCheck.verified, patchBytes: plan.downloadBytes, staged: true);
      } on DownloadCancelled {
        rethrow;
      } catch (_) {
        // Any problem with the small update: the whole download instead, and no second try at the patch.
        _plans[_planKey(r, asset)] = null;
      }
    }
    final file = await fetcher.download(asset.url, target, progress: progress, cancel: cancel);
    verifying?.call();
    final check = await verifyDownload(file, asset);
    return _Fetched(check == DownloadCheck.mismatch ? null : file, check);
  }

  void setAuto(bool on) {
    auto = on;
    unawaited(_save());
    notifyListeners();
  }

  void setAutoLevel(AutoUpdateLevel level) {
    autoLevel = level;
    unawaited(_save());
    notifyListeners();
  }

  void setAutoPreRelease(bool on) {
    autoPreRelease = on;
    unawaited(_save());
    notifyListeners();
  }

  /// Takes the note an automatic download left for this start (shown once).
  String? takeDownloadedNote() {
    final n = downloadedNote;
    if (n == null) return null;
    downloadedNote = null;
    unawaited(_save());
    return n;
  }

  /// One step of automatic updating, called when the app may be idle: never with automatic updates off, never for
  /// an older version, never while [busy] (playing, recording, a render or export), and never while the user's own
  /// update runs. It downloads the update first (on Android only once installing is allowed); on Android it then
  /// installs, silently where Android allows it and only while [background] (the app would close under the user
  /// otherwise), else with the system's prompt once per version; on Windows it leaves the download with a note for
  /// the next start; elsewhere it does nothing (the prompt tells the user). [progress] shows each step; a failed
  /// automatic download goes quietly back to idle and is tried again later. [saveFirst] saves the project before
  /// anything installs. Null when nothing was handed to an installer.
  Future<UpdateOutcome?> autoStep({required bool busy, bool background = false, Future<void> Function()? saveFirst}) async {
    final r = autoTarget;
    if (r == null || busy) return null;
    final t = task;
    // Not over a check, a download, or the user's own install; an earlier automatic install may be asked again.
    if (t.phase == UpdatePhase.checking || t.phase == UpdatePhase.downloading || t.phase == UpdatePhase.verifying ||
        (t.phase == UpdatePhase.installing && !t.auto)) {
      return null;
    }
    final pick = assetFor(r, installer.platform);
    if (pick == null) return null;
    final (asset, kind) = pick;
    final android = installer.platform == UpdatePlatform.android;
    // Android without "Install unknown apps": nothing could install, so nothing is downloaded (it used to fetch the
    // whole APK at every launch and drop it).
    if (android && !await installer.canInstall()) return null;
    if (_readyLabel != r.label || (_ready == null && !_staged) || (_ready != null && !await _ready!.exists())) {
      if (asset.size > UpdateFetcher.maxDownloadBytes) return null;
      final dir = await installer.downloadDir();
      DownloadCheck check;
      final cancel = DownloadCancel();
      _cancel = cancel;
      _set(UpdateTask(UpdatePhase.downloading, release: r, total: asset.size > 0 ? asset.size : -1, auto: true));
      try {
        final got = await _fetch(r, asset, kind,
            cancel: cancel,
            progress: (g, total) => _set(UpdateTask(UpdatePhase.downloading, release: r, got: g, total: total, auto: true)),
            verifying: () => _set(UpdateTask(UpdatePhase.verifying, release: r, auto: true)));
        if (got.staged) {
          // Windows: swapped in when C.A.W next starts, which then says so.
          _ready = null;
          _staged = true;
          _readyLabel = r.label;
          final m = '${r.label} is ready: it is put in place the next time C.A.W starts.';
          _set(UpdateTask(UpdatePhase.ready, release: r, auto: true, message: m));
          return UpdateOutcome(m);
        }
        check = got.check;
        if (got.file == null) {
          _set(UpdateTask.idle);
          return null; // deleted; tried again later
        }
        _ready = got.file;
        _staged = false;
        _readyLabel = r.label;
      } catch (_) {
        _set(UpdateTask.idle);
        return null; // offline, refused or cancelled: tried again at the next idle moment
      } finally {
        _cancel = null;
      }
      if (installer.platform == UpdatePlatform.windows) {
        downloadedNote = '${check == DownloadCheck.unverified ? 'Unverified (no published checksum): ' : ''}'
            '${r.label} downloaded to ${dir.path}: close C.A.W, unzip it into a folder and run caw.exe.';
        unawaited(_save());
        _set(UpdateTask(UpdatePhase.ready, release: r, auto: true, message: downloadedNote));
        return UpdateOutcome(downloadedNote!, file: _ready);
      }
    }
    if (!android || _ready == null) {
      if (task.phase != UpdatePhase.ready) _set(UpdateTask.idle);
      return null;
    }
    UpdateTask waiting(String m) => UpdateTask(UpdatePhase.ready, release: r, auto: true, canInstall: true, message: m);
    final silent = await installer.silentPossible();
    if (silent && !background) {
      // Waits for the app to be in the background; Install now does it at once.
      _set(waiting('${r.label} is downloaded: it installs when C.A.W is in the background, or now with Install now.'));
      return null;
    }
    if (!silent && _autoPrompted.contains(r.label)) {
      if (task.phase != UpdatePhase.installing) _set(waiting('${r.label} is downloaded: press Install now.'));
      return null;
    }
    if (!silent) _autoPrompted.add(r.label);
    await saveFirst?.call();
    _set(UpdateTask(UpdatePhase.installing, release: r, auto: true,
        message: silent ? 'Installing in the background.' : 'Confirm the update in Android\'s installer.'));
    final outcome = await installer.install(_ready!, kind, silent: silent);
    _afterInstall(r, outcome, auto: true);
    return outcome;
  }

  /// Puts the result of handing a package to the installer into [progress].
  void _afterInstall(ReleaseInfo r, UpdateOutcome outcome, {required bool auto}) {
    if (outcome.needsPermission) {
      _set(UpdateTask(UpdatePhase.failed, release: r, auto: auto, needsPermission: true, message: outcome.message));
    } else if (installer.platform == UpdatePlatform.android) {
      // Started: Android's installer now has it, and reports back (installStatus). Not started: why not.
      _set(outcome.started
          ? UpdateTask(UpdatePhase.installing, release: r, auto: auto, message: outcome.message)
          : UpdateTask(UpdatePhase.failed, release: r, auto: auto, message: outcome.message));
    } else {
      // Windows (the zip shown to unzip) and the rest: nothing more C.A.W can do here.
      _set(UpdateTask(UpdatePhase.ready, release: r, auto: auto, message: outcome.message));
    }
  }

  /// What Android's installer did. Success replaces the running app (Android stops it), so it is rarely seen; a
  /// failure, or the user cancelling the system's prompt, ends the task with the reason and Retry. An automatic
  /// update whose prompt the user cancelled goes back to ready (Install now), not to a failure.
  void _onInstallStatus(InstallStatus s) {
    final t = task;
    final r = t.release;
    if (t.phase != UpdatePhase.installing || r == null || s.pending) return;
    if (s.ok) {
      _set(UpdateTask(UpdatePhase.ready, release: r, auto: t.auto, message: '${r.label} is installed: open C.A.W again.'));
    } else if (t.auto && s.code == InstallStatus.aborted && _ready != null) {
      _set(UpdateTask(UpdatePhase.ready, release: r, auto: true, canInstall: true,
          message: '${r.label} is downloaded: press Install now.'));
    } else {
      _set(UpdateTask(UpdatePhase.failed, release: r, auto: t.auto, message: s.reason));
    }
  }

  /// Puts the task in a given state (widget tests and goldens of the progress card).
  @visibleForTesting
  set debugTask(UpdateTask t) => _set(t);

  /// Sets the task and mirrors it in the notification.
  void _set(UpdateTask t) {
    if (t == _task.value) return;
    _task.value = t;
    _notify(t);
  }

  /// The system notification: every change of phase, and the download's progress at most twice a second (Android
  /// drops a notification updated faster than that).
  void _notify(UpdateTask t) {
    final changed = t.phase != _notifiedPhase;
    if (!changed && _sinceNotify.isRunning && _sinceNotify.elapsedMilliseconds < 500) return;
    _notifiedPhase = t.phase;
    _sinceNotify
      ..reset()
      ..start();
    final label = t.release?.label ?? '';
    final Future<void> sent = switch (t.phase) {
      UpdatePhase.downloading => notifier.show(
          title: 'Downloading C.A.W $label',
          text: '${t.bytesLine}${t.percent == null ? '' : ' · ${t.percent}%'}',
          got: t.got,
          total: t.total,
          ongoing: true),
      UpdatePhase.verifying =>
        notifier.show(title: 'Checking C.A.W $label', text: 'Checking the download', got: 0, total: -1, ongoing: true),
      UpdatePhase.ready => notifier.show(title: 'C.A.W $label', text: t.message ?? t.shortLabel),
      UpdatePhase.failed => notifier.show(title: 'C.A.W update failed', text: t.message ?? 'The update failed.'),
      // Android's own installer shows itself; idle and checking show nothing.
      _ => notifier.hide(),
    };
    unawaited(sent.catchError((Object _) {}));
  }

  /// The user's Update (the prompt, Settings, Install another version): the update for [r] as the one task. Null
  /// when another update is already running (refused) or it was cancelled; otherwise what it led to, which
  /// [progress] shows too. Never throws. The notification permission is asked here, once per run (Android 13+).
  Future<UpdateOutcome?> start(ReleaseInfo r) async {
    if (!task.canStart) return null;
    if (!_askedNotifications && assetFor(r, installer.platform) != null) {
      _askedNotifications = true;
      unawaited(notifier.requestPermission().catchError((Object _) => false));
    }
    try {
      final o = await downloadAndInstall(r);
      return o.refused ? null : o;
    } catch (_) {
      return null; // cancelled (back to idle) or failed ([progress] says why)
    }
  }

  /// Retry after a failure: the same release again (a verified download already here is not fetched again).
  Future<UpdateOutcome?> retry() async {
    final r = task.release;
    if (task.phase != UpdatePhase.failed || r == null) return null;
    return start(r);
  }

  /// Install now: hands a downloaded package (an automatic download waiting for the background, or one whose
  /// install was cancelled) to the installer with its prompt.
  Future<UpdateOutcome?> installNow({Future<void> Function()? saveFirst}) async {
    final t = task;
    final r = t.release;
    final file = _ready;
    if (t.phase != UpdatePhase.ready || !t.canInstall || r == null || file == null) return null;
    final pick = assetFor(r, installer.platform);
    if (pick == null) return null;
    await saveFirst?.call();
    _set(UpdateTask(UpdatePhase.installing, release: r, message: 'Confirm the update in Android\'s installer.'));
    final outcome = await installer.install(file, pick.$2);
    _afterInstall(r, outcome, auto: false);
    return outcome;
  }

  /// Cancels a running download (back to idle; the partial file is deleted).
  void cancel() => _cancel?.cancel();

  /// Closes a finished, failed or waiting task (and an install Android never answered).
  void dismiss() {
    final p = task.phase;
    if (p == UpdatePhase.downloading || p == UpdatePhase.verifying || p == UpdatePhase.checking) return;
    _set(UpdateTask.idle);
  }

  /// Deletes what is in the update folder (an update that is done with).
  Future<void> clearDownloads() async {
    try {
      await deleteStaleDownloads(await installer.downloadDir());
    } catch (_) {}
  }

  String get _runKey => '$current+$build';

  @override
  void dispose() {
    unawaited(_statusSub?.cancel());
    _task.dispose();
    super.dispose();
  }

  static String _safeName(String name) => name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  void setChannel(UpdateChannel c) {
    if (c == channel) return;
    channel = c;
    _pick();
    unawaited(_save());
    notifyListeners();
  }

  /// Prompts on or off (Settings; "Don't ask again" turns them off).
  void setPrompts(bool on) {
    prompts = on;
    if (on) _snoozedAt = null;
    unawaited(_save());
    notifyListeners();
  }

  /// Whether to show the update prompt now: an update was found, prompts are on, and this launch hasn't asked
  /// yet (or "Not now" was a day ago).
  bool get shouldPrompt {
    if (offer == null || !prompts) return false;
    if (!_promptedThisSession) return true;
    final s = _snoozedAt;
    return s != null && _clock().difference(s) >= day;
  }

  /// The prompt was shown.
  void prompted() {
    _promptedThisSession = true;
    lastNotified = offer?.label;
    unawaited(_save());
  }

  /// "Not now": asked again at the next launch, or after a day.
  void notNow() {
    _promptedThisSession = true;
    _snoozedAt = _clock();
  }

  /// "Don't ask again": no more prompts (Settings still shows the update and can turn prompts back on).
  void dontAskAgain() => setPrompts(false);

  /// Whether installing [r] here would go back to an older version.
  bool isDowngrade(ReleaseInfo r) {
    final v = r.version;
    return v != null && v < current;
  }

  /// Downloads [r]'s file for this platform into the update folder (stale downloads deleted first) and hands it to
  /// the installer, as the one update task ([progress]); a second call while one runs is refused. Only ever called
  /// from the user's Update press ([start]). Throws [DownloadCancelled] when cancelled and the download's error when
  /// it fails, after [progress] says so.
  Future<UpdateOutcome> downloadAndInstall(ReleaseInfo r,
      {void Function(int got, int total)? progress, DownloadCancel? cancel}) async {
    if (!task.canStart) return const UpdateOutcome('Another update is already running.', refused: true);
    final pick = assetFor(r, installer.platform);
    if (pick == null) {
      return const UpdateOutcome('This release has no file for this device: copy the download link instead.');
    }
    final (asset, kind) = pick;
    UpdateOutcome fail(UpdateOutcome o) {
      _set(UpdateTask(UpdatePhase.failed, release: r, message: o.message, needsPermission: o.needsPermission));
      return o;
    }
    if (asset.size > UpdateFetcher.maxDownloadBytes) {
      return fail(const UpdateOutcome('The download is larger than allowed (300 MB).'));
    }
    final c = cancel ?? DownloadCancel();
    _cancel = c;
    _set(UpdateTask(UpdatePhase.downloading, release: r, total: asset.size > 0 ? asset.size : -1));
    try {
      // The companion fetches, checks and installs an APK itself: nothing is downloaded twice.
      final handed = await installer.handOff(kind);
      if (handed != null) {
        _set(UpdateTask(UpdatePhase.ready, release: r, message: handed.message));
        return handed;
      }
      if (kind == AssetKind.apk && !await installer.canInstall()) {
        return fail(const UpdateOutcome('Allow C.A.W to install apps in Android\'s settings, then press Retry.',
            needsPermission: true));
      }
      final got = await _fetch(r, asset, kind,
          cancel: c,
          progress: (g, total) {
            _set(UpdateTask(UpdatePhase.downloading, release: r, got: g, total: total));
            progress?.call(g, total);
          },
          verifying: () => _set(UpdateTask(UpdatePhase.verifying, release: r)));
      final saved = got.patchBytes == null ? '' : ' (${megabytes(got.patchBytes!)} instead of ${megabytes(asset.size)})';
      if (got.staged) {
        final o = UpdateOutcome('${r.label} is ready$saved. Restart to finish: close C.A.W and open it again.');
        _set(UpdateTask(UpdatePhase.ready, release: r, message: o.message));
        return o;
      }
      final file = got.file;
      if (file == null) {
        return fail(const UpdateOutcome('The download did not match its published checksum, so it was deleted.'));
      }
      _ready = file;
      _readyLabel = r.label;
      _staged = false;
      _set(UpdateTask(UpdatePhase.installing, release: r, message: 'Opening the installer…'));
      var outcome = await installer.install(file, kind);
      if (got.check == DownloadCheck.unverified && kind == AssetKind.zip) {
        outcome = UpdateOutcome('Unverified: this release publishes no checksum. ${outcome.message}', file: outcome.file);
      }
      _afterInstall(r, outcome, auto: false);
      return outcome;
    } on DownloadCancelled {
      _set(UpdateTask.idle);
      rethrow;
    } catch (e) {
      _set(UpdateTask(UpdatePhase.failed,
          release: r, message: e is UpdateFetchError ? e.message : 'The update did not download.'));
      rethrow;
    } finally {
      if (identical(_cancel, c)) _cancel = null;
    }
  }

  /// Checks [file] against [asset]'s published SHA-256 (hashed off the UI isolate). A mismatch, or a digest and a
  /// notes line that disagree, deletes the file. No published checksum (older releases) is [DownloadCheck.unverified]:
  /// Android still checks the APK's signature against the installed app's; on Windows the app says so plainly.
  static Future<DownloadCheck> verifyDownload(File file, ReleaseAsset asset) async {
    final want = asset.sha256;
    if (asset.checksumConflict) {
      await _delete(file);
      return DownloadCheck.mismatch;
    }
    if (want == null) return DownloadCheck.unverified;
    final path = file.path;
    final got = await Isolate.run(() => sha256OfFileSync(path));
    if (got == want) return DownloadCheck.verified;
    await _delete(file);
    return DownloadCheck.mismatch;
  }

  static Future<void> _delete(File f) async {
    try {
      await f.delete();
    } catch (_) {}
  }

  /// Deletes everything in [dir] but [keep] (earlier or broken downloads).
  static Future<void> deleteStaleDownloads(Directory dir, {File? keep}) async {
    if (!await dir.exists()) return;
    await for (final e in dir.list()) {
      if (keep != null && e.path == keep.path) continue;
      try {
        await e.delete(recursive: true);
      } catch (_) {}
    }
  }
}

class _NoSource implements UpdateSource {
  const _NoSource();
  @override
  String get name => 'none';
  @override
  Future<List<ReleaseInfo>> releases() async => throw const UpdateFetchError('Not available here');
}

class _NoTransport implements UpdateTransport {
  const _NoTransport();
  @override
  Future<UpdateResponse> get(Uri url, {required Map<String, String> headers, required Duration timeout}) async =>
      throw const UpdateFetchError('Not available here');
}

/// What [UpdateService._fetch] got: the file to install (null after a checksum mismatch, or when [staged]), its
/// check, and the patch's size when it came as a small update.
class _Fetched {
  const _Fetched(this.file, this.check, {this.patchBytes, this.staged = false});
  final File? file;
  final DownloadCheck check;
  final int? patchBytes;
  final bool staged;
}

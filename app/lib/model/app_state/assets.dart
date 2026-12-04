// AppState's content-hashed assets (G8): the per-device hash cache, hashing on import, record and render, dedupe of
// a file imported twice, giving older projects their ids when they open, and finding a moved file by its content.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of '../app_state.dart';

final Expando<AssetPathCache> _assetCaches = Expando('asset hash cache');

extension AppStateAssets on AppState {
  /// What this device knows about the files it has hashed. Kept in a file beside the projects' folder when storage
  /// is open; in memory only without it (tests).
  AssetPathCache get assetCache {
    final s = _storage;
    return _assetCaches[this] ??= AssetPathCache(
        file: s == null ? null : File('${s.drumSamplesDirectory.parent.path}${Platform.pathSeparator}asset-hashes.json'));
  }

  /// Hashes [asset]'s file off the UI isolate and records the sha256 on it (a recording or a render just written).
  /// Quiet when the file can't be read; the next project open tries again.
  Future<void> hashAsset(AudioAssetDoc asset) async {
    final opened = project;
    final cache = assetCache;
    await cache.load();
    final path = asset.path;
    final sha = await cache.hashOf(path);
    if (sha == null || _disposed || !identical(project, opened) || asset.path != path || asset.sha256 == sha) return;
    asset.sha256 = sha;
    _bookkept();
    unawaited(cache.save());
  }

  /// The project changed by bookkeeping, not an edit (ids given, a moved file relinked): sent ([engine]: a path
  /// moved), saved and redrawn, but no undo step and redo is kept (ProjectHistory.rebase).
  void _bookkept({bool engine = false}) {
    if (engine) {
      _sync();
    } else {
      _docGen++;
    }
    _saveTimer?.cancel();
    _saveTimer = Timer(Duration(milliseconds: settings.autosaveMs), flush);
    if (!starting && !_restoring) history.rebase(_snapshot());
    notifyListeners();
  }

  /// An asset of the open project (other than the file at [except]) that holds the content [sha], or null. Its
  /// file is hashed again (from the cache while unchanged): the id it records may be stale, or from a project that
  /// came from elsewhere, and a match is about to stand in for another file.
  Future<AudioAssetDoc?> assetWithContent(String sha, {String? except}) async {
    for (final a in [for (final a in project.assets) if (a.sha256 == sha && a.path != except) a]) {
      if (isProjectFile(a.path) && await assetCache.hashOf(a.path) == sha) return a;
    }
    return null;
  }

  /// Gives every file the open project names a content id, and finds files that moved by their content. Runs when a
  /// project opens and before it is exported; old projects (paths only) gain ids here, once. Only the project's own
  /// files are read ([isProjectFile]). Returns how many references changed.
  Future<int> hashProjectFiles() async {
    final opened = project;
    final cache = assetCache;
    await cache.load();
    var changed = 0;
    // A file that is gone here but known by its content to be somewhere else on this device.
    if (relinkByContent(opened, (p) => File(p).existsSync(), (sha, except) => cache.knownPath(sha, except: except)) > 0) {
      changed++;
      _bookkept(engine: true);
    }
    final found = <String, String>{};
    for (final path in pathsWithoutId(opened, isProjectFile)) {
      if (_disposed || !identical(project, opened)) return changed;
      if (await cache.hashOf(path) case final sha?) found[path] = sha;
    }
    if (_disposed || !identical(project, opened)) return changed;
    var n = 0;
    for (final e in found.entries) {
      n += applyAssetId(opened, e.key, e.value);
    }
    if (n > 0) {
      _bookkept();
      changed += n;
    }
    if (found.isNotEmpty) unawaited(cache.save());
    return changed;
  }
}

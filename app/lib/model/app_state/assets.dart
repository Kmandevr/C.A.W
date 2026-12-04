// AppState's content-hashed assets (G8): the per-device hash cache, hashing on import, record and render, dedupe of
// a file imported twice, giving older projects their ids when they open, and finding a moved file by its content.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of '../app_state.dart';

final Expando<AssetPathCache> _assetCaches = Expando('asset hash cache');

/// The bookkeeping done on the open project (content ids given, files found by their content), put back after
/// every undo and redo so none takes it away: a step from before it holds the project without it.
final Expando<_Bookkeeping> _bookkeeping = Expando('content ids and relinks of the open project');

class _Bookkeeping {
  _Bookkeeping(this.projectId);
  final String projectId;

  /// Paths found again by their content: old path to new.
  final Map<String, String> relinks = {};

  /// Content ids given: path to sha256.
  final Map<String, String> ids = {};
}

extension AppStateAssets on AppState {
  /// What this device knows about the files it has hashed. Kept in a file beside the projects' folder when storage
  /// is open; in memory only without it (tests).
  AssetPathCache get assetCache {
    final s = _storage;
    return _assetCaches[this] ??= AssetPathCache(
        file: s == null ? null : File('${s.drumSamplesDirectory.parent.path}${Platform.pathSeparator}asset-hashes.json'))
      ..allow = isOwnRootPath;
  }

  /// Whether [path] is under one of this device's own roots, where a file may be read for its content: the
  /// projects' audio, sample packs and drum samples, the linked library folders, or a file the user picked.
  bool isOwnRootPath(String path) {
    if (userPickedFiles.contains(path)) return true;
    final s = storage;
    return isInsideFolders(path, [
      audioDirectory.parent.path,
      if (s != null) ...[s.samplePacksDirectory(project.id).parent.path, s.drumSamplesDirectory.path],
      for (final f in sampleLibrary.folders) f.location,
    ]);
  }

  /// A cache of a test's own (a hasher that steps in while a file is read).
  @visibleForTesting
  set assetCache(AssetPathCache cache) => _assetCaches[this] = cache;

  /// Hashes [asset]'s file off the UI isolate and records the sha256 on it (a recording or a render just written).
  /// Quiet when the file can't be read; the next project open tries again.
  Future<void> hashAsset(AudioAssetDoc asset) async {
    final openedId = project.id;
    final cache = assetCache;
    await cache.load();
    final path = asset.path;
    final sha = await cache.hashOf(path);
    // An undo or redo meanwhile made a new ProjectDoc of this project: the id goes to the asset as it stands now.
    if (sha == null || _disposed || project.id != openedId) return;
    _kept.ids[path] = sha;
    if (applyAssetId(project, path, sha) > 0) _bookkept();
    unawaited(cache.save());
  }

  _Bookkeeping get _kept {
    final k = _bookkeeping[this];
    if (k != null && k.projectId == project.id) return k;
    return _bookkeeping[this] = _Bookkeeping(project.id);
  }

  /// Puts the open project's bookkeeping back on it (an undo or redo loaded the project from before some of it):
  /// relinks, and ids on references that have none. No history step; the caller syncs and saves. Returns whether
  /// anything changed.
  bool _reapplyBookkeeping() {
    final k = _bookkeeping[this];
    if (k == null || k.projectId != project.id) return false;
    var n = 0;
    for (final MapEntry(key: from, value: to) in k.relinks.entries) {
      n += relinkProjectPath(project, from, to, keepId: true);
    }
    for (final MapEntry(key: path, value: sha) in k.ids.entries) {
      n += applyAssetId(project, path, sha, onlyMissing: true);
    }
    return n > 0;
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
    onProjectEdit?.call();
    notifyListeners();
  }

  /// A file of this project's that holds [sha] (one the project may name: [isProjectFile]), else a copy in its
  /// audio folder of one this device holds elsewhere (another project's folder, which goes when that project does),
  /// named after [name] ([copied]: the caller deletes it when it isn't used). Null when this device holds no such
  /// content. The copy is hashed before it is used.
  Future<({String path, bool copied})?> _fileWithContent(String sha,
      {required String name, Set<String> except = const {}, void Function(int bytes)? onRead}) async {
    final cache = assetCache;
    if (cache.knownPath(sha, except: except, allow: isProjectFile) case final own?) return (path: own, copied: false);
    final elsewhere = cache.knownPath(sha, except: except);
    if (elsewhere == null) return null;
    final dir = audioDirectory;
    final base = safeAudioName(name.split(RegExp(r'[/\\]')).last);
    var out = File('${dir.path}${Platform.pathSeparator}$base');
    var made = false;  // only a file this made is deleted
    try {
      await dir.create(recursive: true);
      for (var n = 2; await out.exists(); n++) {
        out = File('${dir.path}${Platform.pathSeparator}${numberedName(base, n)}');
      }
      made = true;
      await File(elsewhere).copy(out.path);
      if (await cache.hashOf(out.path, onRead: onRead) == sha) return (path: out.path, copied: true);
    } catch (_) {}
    try {
      if (made && await out.exists()) await out.delete();
    } catch (_) {}
    return null;
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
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

  /// Gives every file the open project names a content id, and finds files that moved by their content ([relink]).
  /// Runs in the background when a project opens (and before a plain project file is exported); old projects
  /// (paths only) gain ids here. Only the project's own files are read ([isProjectFile]), and at most [budgetBytes]
  /// of them that the cache doesn't know (the first file always): the rest wait for the next run. It stops when
  /// another project opens; an undo or redo meanwhile (a new ProjectDoc of the same project) does not stop it, and
  /// what it finds goes to the project as it stands then. Returns how many references changed.
  Future<int> hashProjectFiles({int? budgetBytes, bool relink = true}) async {
    if (foreignSongOpen) return 0;  // another device's paths: never read here
    final openedId = project.id;
    bool left() => _disposed || project.id != openedId;
    final cache = assetCache;
    await cache.load();
    var changed = 0;
    // Another project opened while the cache loaded: its folder and files are not this one's.
    if (left()) return changed;
    // A file that is gone here but known by its content to be somewhere else on this device.
    final gone = relink ? missingWithIds(project, (p) => File(p).existsSync()) : const <String, String>{};
    // The bytes this run read (a copy hashed, a file hashed), against [budgetBytes].
    var read = 0;
    void counted(int bytes) => read += bytes;
    bool spent() => budgetBytes != null && read >= budgetBytes;
    var moved = 0;
    for (final MapEntry(key: from, value: sha) in gone.entries) {
      if (spent()) break;
      final found = await _fileWithContent(sha, name: from, except: gone.keys.toSet(), onRead: counted);
      if (found == null) continue;
      final to = found.path;
      // Another project opened, or an undo took the reference away, while the file was found: a copy made for it
      // is no one's.
      final used = !left() && (to == from || relinkProjectPath(project, from, to, keepId: true) > 0);
      if (!used) {
        if (found.copied) await _deleteQuietly(to);
        if (left()) return changed;
        continue;
      }
      if (to != from) _kept.relinks[from] = to;
      moved++;
    }
    if (moved > 0) {
      changed++;
      _bookkept(engine: true);
    }
    final found = <String, String>{};
    for (final path in pathsWithoutId(project, isProjectFile)) {
      if (left()) return changed;
      if (spent()) break;
      if (await cache.hashOf(path, onRead: counted) case final sha?) found[path] = sha;
    }
    if (left()) return changed;
    var n = 0;
    _kept.ids.addAll(found);
    for (final e in found.entries) {
      n += applyAssetId(project, e.key, e.value);
    }
    if (n > 0) {
      _bookkept();
      changed += n;
    }
    if (found.isNotEmpty) unawaited(cache.save());
    return changed;
  }
}

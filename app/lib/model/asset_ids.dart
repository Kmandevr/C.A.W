// Content-hashed assets (G8, hidden groundwork for live collaboration): a file's identity is the sha256 of its bytes.
// This file holds the platform-free parts: the id's shape, the per-device path cache (path -> size, mtime, sha256, so
// an unchanged file is never hashed twice and a moved file is found by its content) and the project-wide passes that
// give every reference its id and apply hashes a package verified. The app-state side is app_state/assets.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:caw_services/sha256.dart';

import 'atomic_file.dart';
import 'audio_clips.dart';
import 'flock.dart';
import 'project.dart';
import 'project_dependencies.dart';
import 'sampler.dart';

/// Most bytes one asset may have (the package limit: 1 GiB); a larger file is never hashed.
const maxAssetBytes = 1 << 30;

/// The digest of the file at [path], read a chunk at a time off the UI isolate.
Future<String> sha256OfFile(String path) => Isolate.run(() => sha256OfFileSync(path));

/// What this device knows about files it hashed: by path, with the size and modification time the hash was made at,
/// so a file that changed is hashed again and one that did not is not. Also answers "where is the file with this
/// content on this device" ([knownPath]). Bounded; written beside the app's data when a [file] is given.
class AssetPathCache {
  AssetPathCache({this.file, this.maxEntries = 20000, Future<String> Function(String path)? hasher})
      : _hasher = hasher ?? sha256OfFile;

  final File? file;
  final int maxEntries;

  /// Which paths may be read at all: the device's own roots (projects, audio, sample packs, drum samples, linked
  /// library folders, files the user picked). Null allows any plain local file (a test's own cache).
  bool Function(String path)? allow;
  final Future<String> Function(String path) _hasher;
  final Map<String, _Seen> _byPath = {};
  final Map<String, Future<String?>> _inFlight = {};
  Future<void>? _loading;

  /// Hash lookups answered from the cache, and those that read the file (for tests and the log).
  int hits = 0, misses = 0;

  int get length => _byPath.length;

  /// The sha256 of the file at [path]: cached when its size and modification time still match, else read (a chunk
  /// at a time, off the UI isolate) and cached. Null when [path] is not a plain readable file or is over
  /// [maxAssetBytes]; never throws. [onRead] hears the bytes read when this call reads the file (not when the
  /// cache answers, or another call is already reading it).
  Future<String?> hashOf(String path, {void Function(int bytes)? onRead}) {
    if (!mayRead(path)) return Future.value();
    return _inFlight[path] ??= _hash(path, onRead).whenComplete(() {
      _inFlight.remove(path);
    });
  }

  /// Whether [path] may be read for its content: a safe local path, nothing under /proc, /dev or /sys (a handle or
  /// a link into another file system), and under [allow]'s roots. The file itself is checked when it is read.
  bool mayRead(String path) {
    if (!isSafeLocalPath(path) || isSessionPath(path)) return false;
    final s = path.replaceAll('\\', '/');
    if (s.startsWith('/dev/') || s.startsWith('/sys/')) return false;
    return allow?.call(path) ?? true;
  }

  Future<String?> _hash(String path, void Function(int bytes)? onRead) async {
    try {
      // The path itself, not where a link points: a link is never read.
      if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.file) return null;
      final before = await FileStat.stat(path);
      if (before.type != FileSystemEntityType.file || before.size > maxAssetBytes) return null;
      final seen = _byPath[path];
      if (seen != null && seen.size == before.size && seen.mtime == before.modified.millisecondsSinceEpoch) {
        hits++;
        return seen.sha;
      }
      misses++;
      onRead?.call(before.size);
      final sha = await _hasher(path);
      // Written to while it was read: not trusted for the cache (the caller still gets what was read).
      final after = await FileStat.stat(path);
      if (after.size == before.size && after.modified == before.modified) _remember(path, before, sha);
      return sha;
    } catch (_) {
      return null;
    }
  }

  void _remember(String path, FileStat stat, String sha) {
    _byPath.remove(path);
    _byPath[path] = _Seen(stat.size, stat.modified.millisecondsSinceEpoch, sha);
    while (_byPath.length > maxEntries) {
      _byPath.remove(_byPath.keys.first);
    }
  }

  /// Notes that [path] holds [sha] now (a file the app just wrote and hashed itself).
  Future<void> remember(String path, String sha) async {
    try {
      final stat = await FileStat.stat(path);
      if (stat.type == FileSystemEntityType.file) _remember(path, stat, sha);
    } catch (_) {}
  }

  /// A path on this device that holds [sha] right now (it is there and unchanged since it was hashed), else null.
  /// A file that is gone or changed is dropped from the cache.
  /// [allow] limits the answer (one it refuses is kept in the cache).
  String? knownPath(String sha, {Iterable<String> except = const [], bool Function(String path)? allow}) {
    final skip = except.toSet();
    for (final e in _byPath.entries.toList().reversed) {
      if (e.value.sha != sha || skip.contains(e.key) || (allow != null && !allow(e.key))) continue;
      try {
        final stat = FileStat.statSync(e.key);
        if (FileSystemEntity.typeSync(e.key, followLinks: false) == FileSystemEntityType.file && stat.type == FileSystemEntityType.file && stat.size == e.value.size &&
            stat.modified.millisecondsSinceEpoch == e.value.mtime) {
          return e.key;
        }
      } catch (_) {}
      _byPath.remove(e.key);
    }
    return null;
  }

  /// Reads the cache file (once: a caller while it is read waits for the same read); a missing, oversized or
  /// damaged file is an empty cache.
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    final f = file;
    if (f == null) return;
    try {
      if (!await f.exists() || await f.length() > (8 << 20)) return;
      final j = jsonDecode(await f.readAsString());
      if (j is! Map || j['v'] != 1 || j['files'] is! List) return;
      for (final e in (j['files'] as List).take(maxEntries)) {
        if (e is! Map) continue;
        final p = e['p'], s = e['s'], m = e['m'], h = cleanAssetId(e['h']);
        if (p is String && p.length <= 4096 && isSafeLocalPath(p) && s is int && s >= 0 && m is int && h != null) {
          _byPath.putIfAbsent(p, () => _Seen(s, m, h));
        }
      }
    } catch (_) {}
  }

  /// Writes the cache file, after it was read ([load]), so a save never replaces it with a part of what it held.
  Future<void> save() async {
    final f = file;
    if (f == null) return;
    await load();
    try {
      await f.parent.create(recursive: true);
      await writeFileAtomically(f, jsonEncode({
        'v': 1,
        'files': [for (final e in _byPath.entries) {'p': e.key, 's': e.value.size, 'm': e.value.mtime, 'h': e.value.sha}],
      }));
    } catch (_) {}
  }
}

class _Seen {
  const _Seen(this.size, this.mtime, this.sha);
  final int size, mtime;
  final String sha;
}

/// One file reference of a project that has a content id: where it is and what it holds.
typedef AssetRef = ({String path, String? assetId});

/// Every file reference in [p] (audio assets, sampler zones, Flock's sample, sample slots) as (path, id or null).
Iterable<AssetRef> projectAssetRefs(ProjectDoc p) sync* {
  for (final a in p.assets) {
    yield (path: a.path, assetId: a.sha256);
  }
  for (final (_, use) in projectComponentUses(p)) {
    if (use.id == samplerComponentId) {
      for (final z in SamplerState.fromBase64(use.state).zones) {
        yield (path: z.path, assetId: z.assetId);
      }
    }
    if (flockSampleOf(use) case final path?) yield (path: path, assetId: flockAssetOf(use));
    for (final s in use.samples) {
      if (s.path case final path?) yield (path: path, assetId: s.assetId);
    }
  }
}

/// Sets [sha] as the content id of every reference in [p] to the file at [path] (those with another id included: the
/// caller has verified the file; with [onlyMissing], those without one only). Returns how many references changed.
int applyAssetId(ProjectDoc p, String path, String sha, {bool onlyMissing = false}) {
  bool differs(String? id) => onlyMissing ? id == null : id != sha;
  var n = 0;
  for (final a in p.assets) {
    if (a.path == path && differs(a.sha256)) {
      a.sha256 = sha;
      n++;
    }
  }
  for (final (_, use) in projectComponentUses(p)) {
    if (use.samples.any((s) => s.path == path && differs(s.assetId))) {
      for (final s in use.samples) {
        if (s.path == path && differs(s.assetId)) {
          s.assetId = sha;
          n++;
        }
      }
    }
    if (use.id == samplerComponentId) {
      final state = SamplerState.fromBase64(use.state);
      var changed = false;
      for (final z in state.zones) {
        if (z.path == path && differs(z.assetId)) {
          z.assetId = sha;
          changed = true;
          n++;
        }
      }
      if (changed) use.state = state.toBase64();
    }
    if (flockSampleOf(use) == path && differs(flockAssetOf(use))) {
      use.state = flockStateFor(path, assetId: sha);
      n++;
    }
  }
  return n;
}

/// The id [p] already records for the file at [path] (the first reference that has one), or null.
String? assetIdAt(ProjectDoc p, String path) {
  for (final r in projectAssetRefs(p)) {
    if (r.path == path && r.assetId != null) return r.assetId;
  }
  return null;
}

/// The paths in [p] that name a file with no content id yet and that [mayRead] allows hashing.
List<String> pathsWithoutId(ProjectDoc p, bool Function(String path) mayRead) {
  final out = <String>{};
  for (final r in projectAssetRefs(p)) {
    if (r.assetId == null && mayRead(r.path)) out.add(r.path);
  }
  return out.toList();
}

/// The paths [p] names that are missing on this device ([exists]) but carry a content id, with that id: files that
/// can be found again by their content.
Map<String, String> missingWithIds(ProjectDoc p, bool Function(String path) exists) {
  final gone = <String, String>{};
  for (final r in projectAssetRefs(p)) {
    if (r.assetId != null && isSafeLocalPath(r.path) && !gone.containsKey(r.path) && !exists(r.path)) {
      gone[r.path] = r.assetId!;
    }
  }
  return gone;
}

/// The state the engine reported for [use] ([reported]) with the content ids the app keeps beside its paths: the
/// engine's Sampler reports the text it loaded and Flock its path only, so an id the app gave a file since would go
/// at the next save (ProjectDoc.storeComponentStates). An id is carried over only to the same path.
String? keepAssetIds(ComponentUseDoc use, String? reported) {
  if (reported == null || reported == use.state) return reported;
  if (use.id == samplerComponentId) {
    final had = {for (final z in SamplerState.fromBase64(use.state).zones) if (z.assetId != null) z.path: z.assetId!};
    if (had.isEmpty) return reported;
    final next = SamplerState.fromBase64(reported);
    var changed = false;
    for (final z in next.zones) {
      if (z.assetId == null && had[z.path] != null) {
        z.assetId = had[z.path];
        changed = true;
      }
    }
    return changed ? next.toBase64() : reported;
  }
  if (use.id == flockComponentId) {
    final id = flockAssetOf(use), path = flockSampleOf(use);
    if (id == null || path == null) return reported;
    final now = ComponentUseDoc(flockComponentId, {}, false, reported);
    return flockSampleOf(now) == path && flockAssetOf(now) == null ? flockStateFor(path, assetId: id) : reported;
  }
  return reported;
}

/// [projectJson] (a package's project.json) with [ids] (content ids by the path or reference the project names a
/// file by) given to its references, those with another id included: the caller hashed the files. Unchanged text
/// when nothing changes. Platform-free, so a package writer's isolate runs it.
String projectJsonWithIds(String projectJson, Map<String, String> ids) {
  if (ids.isEmpty) return projectJson;
  final p = ProjectDoc.fromJson(jsonDecode(projectJson) as Map<String, dynamic>);
  var n = 0;
  for (final MapEntry(key: path, value: sha) in ids.entries) {
    if (cleanAssetId(sha) case final id?) n += applyAssetId(p, path, id);
  }
  return n == 0 ? projectJson : const JsonEncoder.withIndent('  ').convert(p.toJson());
}

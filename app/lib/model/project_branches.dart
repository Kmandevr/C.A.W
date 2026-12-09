// A project's local branches (owner, 2026-12-09): full copies of the song kept on the device in the project's
// `branches/<id>` folder, to try something without breaking the main version, then merge it back or discard it.
// This file holds the folder's store and the merge; AppState's side is app_state/branches.dart.
//
// The open project file always holds the open branch's state, and [ProjectDoc.branch] names it (null: main), so the
// file says atomically which branch it is. Every other branch, main included while another is open, is a file here:
// `<id>.json` with its `state` and its `base` (the state it was made from, or last merged at), and `index.json` lists
// them by name.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'atomic_file.dart';
import 'audio_clips.dart' show saveSessionPaths;
import 'revision_log.dart' show RevisionLog;

/// The branch every project has: the song itself. An old project (no `branch` field) is on it.
const String mainBranch = 'main';

/// One branch as the store lists it.
class BranchInfo {
  const BranchInfo({required this.id, required this.name, this.created, this.from, this.current = false});
  final String id, name;
  final DateTime? created;

  /// The branch it was made from (its name).
  final String? from;

  /// Whether it is the branch open now.
  final bool current;

  bool get isMain => id == mainBranch;

  Map<String, Object?> toJson() => {
        'name': name,
        if (created != null) 'created': created!.toUtc().toIso8601String(),
        'from': ?from,
        if (current) 'current': true,
      };
}

/// A branch's stored state and branch point, as decoded JSON (null when it has none).
typedef BranchFile = ({Map<String, dynamic>? state, Map<String, dynamic>? base});

/// The branches folder of one project.
class ProjectBranchStore {
  ProjectBranchStore(this.dir);
  final Directory dir;

  /// The most branches a project keeps, main not counted.
  static const maxBranches = 16;

  /// A branch name: letters, digits, spaces, `_` and `-`, 1 to 32 characters.
  static final RegExp _name = RegExp(r'^[A-Za-z0-9][A-Za-z0-9 _-]{0,31}$');

  /// [name] checked: null when it is fine, else why not.
  static String? nameProblem(String name) {
    final n = name.trim();
    if (!_name.hasMatch(n)) return 'A branch name is 1-32 letters, digits, spaces, _ or -';
    if (idOf(n) == mainBranch) return '"main" is the song itself';
    return null;
  }

  /// The file id of branch [name]: lower case, spaces as `-`.
  static String idOf(String name) => name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '-');

  File _index() => File('${dir.path}${Platform.pathSeparator}index.json');
  File _file(String id) => File('${dir.path}${Platform.pathSeparator}$id.json');

  /// The listed branches (main not among them), oldest first. A damaged index lists none.
  Future<List<BranchInfo>> list() async {
    final f = _index();
    try {
      if (!await f.exists() || await f.length() > 1 << 20) return const [];
      final j = jsonDecode(await f.readAsString());
      final raw = j is Map ? j['branches'] : null;
      if (raw is! List) return const [];
      return [
        for (final b in raw.take(maxBranches))
          if (b is Map && b['name'] is String && nameProblem(b['name'] as String) == null)
            BranchInfo(
              id: idOf(b['name'] as String),
              name: b['name'] as String,
              created: b['created'] is String ? DateTime.tryParse(b['created'] as String) : null,
              from: b['from'] is String ? b['from'] as String : null,
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> _writeIndex(List<BranchInfo> branches) async {
    await dir.create(recursive: true);
    await writeFileAtomically(_index(), jsonEncode({'branches': [for (final b in branches) b.toJson()]}));
  }

  /// Adds or replaces [info] in the list.
  Future<void> remember(BranchInfo info) async {
    final all = [for (final b in await list()) if (b.id != info.id) b, info];
    await _writeIndex(all);
  }

  /// Takes branch [id] off the list and deletes its file.
  Future<void> forget(String id) async {
    await _writeIndex([for (final b in await list()) if (b.id != id) b]);
    final f = _file(id);
    if (await f.exists()) await f.delete();
  }

  /// Writes branch [id]'s [state] (the project's JSON text) and its [base] (JSON text; kept as it was when null).
  Future<void> write(String id, String state, {String? base}) async {
    await dir.create(recursive: true);
    final keep = base ?? (await _readText(id, 'base'));
    final s = saveSessionPaths(state);
    final b = keep == null ? null : saveSessionPaths(keep);
    await writeFileAtomically(_file(id), '{"caw_branch":1,"state":$s${b == null ? '' : ',"base":$b'}}');
  }

  /// One part of branch [id]'s file as JSON text, or null.
  Future<String?> _readText(String id, String part) async {
    final r = await read(id);
    final v = part == 'state' ? r.state : r.base;
    return v == null ? null : jsonEncode(v);
  }

  /// Branch [id]'s state and branch point, read off the UI isolate with a size limit; nulls when it has no file or
  /// the file does not read.
  Future<BranchFile> read(String id) async {
    final f = _file(id);
    if (!await f.exists()) return (state: null, base: null);
    final path = f.path;
    try {
      return await Isolate.run(() {
        final file = File(path);
        if (file.lengthSync() > 2 * RevisionLog.maxRecordBytes) return (state: null, base: null);
        final j = jsonDecode(file.readAsStringSync());
        if (j is! Map) return (state: null, base: null);
        final s = j['state'], b = j['base'];
        return (
          state: s is Map<String, dynamic> ? s : null,
          base: b is Map<String, dynamic> ? b : null,
        );
      });
    } catch (_) {
      return (state: null, base: null);
    }
  }

  /// Whether branch [id] has a stored state.
  Future<bool> has(String id) => _file(id).exists();

  /// Every audio file path the stored branches name, so a clean-up of the open project's renders keeps them.
  Future<Set<String>> assetPaths() async {
    final out = <String>{};
    if (!await dir.exists()) return out;
    await for (final e in dir.list()) {
      if (e is! File || !e.path.endsWith('.json') || e.path.endsWith('index.json')) continue;
      final name = e.uri.pathSegments.last;
      final r = await read(name.substring(0, name.length - 5));
      for (final j in [r.state, r.base]) {
        for (final a in (j?['assets'] as List?) ?? const []) {
          if (a is Map && a['path'] is String) out.add(a['path'] as String);
        }
      }
    }
    return out;
  }
}

/// What a merge did: the merged project's JSON, how ([replaced]: the branch's version whole, as main had not
/// changed since the branch point or it was asked for), and by name the tracks and song parts taken from each side
/// and those both sides changed ([conflicts], which take the branch's version).
class BranchMerge {
  BranchMerge(this.json, {required this.replaced, this.fromMain = const [], this.fromBranch = const [],
      this.conflicts = const []});
  final Map<String, dynamic> json;
  final bool replaced;
  final List<String> fromMain, fromBranch, conflicts;

  Map<String, Object?> toJson() => {
        'how': replaced ? 'replace' : 'by track',
        if (fromMain.isNotEmpty) 'kept_from_main': fromMain,
        if (fromBranch.isNotEmpty) 'taken_from_branch': fromBranch,
        if (conflicts.isNotEmpty) 'conflicts': conflicts,
      };
}

/// Keys that say nothing about the song: they come from main and are never compared.
const _bookkeeping = {'caw_app_project', 'id', 'saved_with', 'time_spent_s', 'last_export', 'created', 'branch'};

/// Lists merged item by item, by their id (the rest are merged whole).
const _byId = {'layers': 'id', 'modules': 'id', 'assets': 'id', 'cpp_components': 'id', 'midi_files': 'id',
  'automation': 'uid'};

/// Keys merged as one (their lists are read side by side).
const _together = [{'master_components', 'master_component_uids'}];

/// Merges branch state [branch] into [main], both from [base] (the branch point). With [replace], or when main is
/// unchanged since [base] (or there is no [base]), the branch's version replaces main's. Otherwise by item: each
/// track (and pattern, audio file, lane, C++ component, and each other song setting) comes from whichever side
/// changed it since [base]; where both did, from the branch, listed in [BranchMerge.conflicts]. Main's own
/// bookkeeping (id, time spent, last export) is kept either way.
BranchMerge mergeBranch({required Map<String, dynamic>? base, required Map<String, dynamic> main,
    required Map<String, dynamic> branch, bool replace = false}) {
  String enc(Object? v) => jsonEncode(v);
  Map<String, dynamic> keep(Map<String, dynamic> into) => {
        ...into,
        for (final k in _bookkeeping) if (main.containsKey(k)) k: main[k] else k: null,
      }..removeWhere((k, v) => v == null && !main.containsKey(k));
  bool same(Map<String, dynamic> a, Map<String, dynamic> b) {
    final keys = {...a.keys, ...b.keys}.difference(_bookkeeping);
    return keys.every((k) => enc(a[k]) == enc(b[k]));
  }

  if (replace || base == null || same(base, main)) {
    return BranchMerge(keep(Map.of(branch))..remove('branch'), replaced: true);
  }
  final out = <String, dynamic>{};
  final fromMain = <String>[], fromBranch = <String>[], conflicts = <String>[];
  String label(String key, Map? item) {
    final name = item?['name'];
    final what = switch (key) {
      'layers' => 'track', 'modules' => 'pattern', 'assets' => 'audio file', 'automation' => 'automation lane',
      'cpp_components' => 'C++ component', 'midi_files' => 'MIDI file', _ => key,
    };
    return name is String && name.isNotEmpty ? '$what "$name"' : '$what ${item?[_byId[key]] ?? ''}'.trim();
  }

  // Three ways for one value: the side that changed it since the base, else the branch's (both changed).
  (Object?, String?) pick(Object? b, Object? m, Object? r) {
    final (eb, em, er) = (enc(b), enc(m), enc(r));
    if (em == er) return (r, null);
    if (er == eb) return (m, 'main');
    if (em == eb) return (r, 'branch');
    return (r, 'both');
  }

  void note(String who, String what) => switch (who) {
        'main' => fromMain.add(what),
        'branch' => fromBranch.add(what),
        _ => conflicts.add(what),
      };

  final keys = {...main.keys, ...branch.keys, ...base.keys}.difference(_bookkeeping);
  final grouped = {for (final g in _together) ...g};
  for (final g in _together) {
    Map<String, Object?> part(Map<String, dynamic> j) => {for (final k in g) k: j[k]};
    final (v, who) = pick(part(base), part(main), part(branch));
    for (final k in g) {
      final x = (v as Map)[k];
      if (x != null) out[k] = x;
    }
    if (who != null) note(who, 'the master chain');
  }
  for (final key in keys.difference(grouped)) {
    final idKey = _byId[key];
    final b = base[key], m = main[key], r = branch[key];
    if (idKey != null && b is List? && m is List? && r is List?) {
      Map<String, Map> byId(List? l) => {
            for (final x in l ?? const []) if (x is Map && x[idKey] is String) x[idKey] as String: x,
          };
      final (bi, mi, ri) = (byId(b), byId(m), byId(r));
      final order = [...ri.keys, for (final id in mi.keys) if (!ri.containsKey(id)) id];
      final list = <Object?>[];
      for (final id in order) {
        final (v, who) = pick(bi[id], mi[id], ri[id]);
        if (v != null) list.add(v);
        if (who != null) note(who, label(key, (ri[id] ?? mi[id] ?? bi[id])));
      }
      if (list.isNotEmpty || m != null || r != null) out[key] = list;
      continue;
    }
    final (v, who) = pick(b, m, r);
    if (v != null) out[key] = v;
    if (who != null) note(who, key == 'name' ? 'the song\'s name' : 'the song\'s $key');
  }
  return BranchMerge(keep(out), replaced: false, fromMain: fromMain, fromBranch: fromBranch, conflicts: conflicts);
}

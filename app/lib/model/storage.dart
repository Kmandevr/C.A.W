// Saves projects as JSON files (and each person's view in a sidecar) in app-private storage, and the last one open.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'cpp_component.dart';
import 'project.dart';
import 'atomic_file.dart';
import 'audio_clips.dart' show saveSessionPaths;
import 'project_library.dart';
import 'project_view.dart';
import 'revision_log.dart';

class ProjectSummary {
  const ProjectSummary(this.id, this.name, this.modified);
  final String id, name;
  final DateTime modified;
}

class RestorePointSummary {
  const RestorePointSummary(this.id, this.name, this.createdAt,
      {this.seq = 0, this.kind = CheckpointKind.manual, this.author, this.label});
  final String id;
  final String name;
  final DateTime createdAt;

  /// The project's revision ([RevisionLog]) it holds (0: made before the log, or with no revision yet).
  final int seq;
  final CheckpointKind kind;
  final String? author, label;
}

class ProjectStorage {
  ProjectStorage(this._root);

  final Directory _root;
  static int _restorePointSequence = 0;

  static Future<ProjectStorage> open() async {
    final base = await getApplicationSupportDirectory();
    final root = Directory('${base.path}${Platform.pathSeparator}projects');
    await root.create(recursive: true);
    return ProjectStorage(root);
  }

  File _file(String id) => File('${_root.path}${Platform.pathSeparator}$id.json');
  File get _settings => File('${_root.path}${Platform.pathSeparator}settings.json');

  /// The project library (Files › Projects): folders, metadata and the trash, in `library.json` beside the projects.
  late final ProjectLibrary library = ProjectLibrary(_root, willTrash: _willTrash, onRestored: _gone.remove);

  /// The saved projects, newest first. The library's index keeps each project's details, so only files that changed
  /// since are read, off the UI isolate (at startup a full read would cost as much as opening every project, #174).
  Future<List<ProjectSummary>> list() async {
    final metas = await library.refresh();
    final out = [for (final m in metas) ProjectSummary(m.id, m.name, m.modified)];
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  /// Whether a file for [id] exists, readable or not ([load] returns null for both a missing and a damaged one).
  Future<bool> has(String id) => _file(id).exists();

  Future<ProjectDoc?> load(String id) async {
    final f = _file(id);
    if (!await f.exists()) return null;
    try {
      // Reading and decoding a big project runs off the UI isolate; the decoded map comes back without a copy. The
      // person's view comes from the sidecar when it has one ([ProjectView.merge]: a missing or damaged one changes
      // nothing; an old project's view fields stay in its own file until the next save moves them).
      final path = f.path, viewPath = _viewFile(id).path, logPath = _logFile(id).path;
      // The log writes queued so far, and whether any is still on its way: a read that overlaps one may be stale.
      final logBatch = _logQueued == 0 ? _logBatches : -1;
      final (decoded, shared, view, moved, seq, logEnd, recovered) = await Isolate.run(() {
        final pf = File(path);
        final t = pf.readAsStringSync();
        String? v;
        try {
          final vf = File(viewPath);
          if (vf.existsSync() && vf.lengthSync() <= ProjectView.maxBytes) v = vf.readAsStringSync();
        } catch (_) {}
        // A file that no longer reads (torn by a failing disk or another program) may still be recovered from
        // the newest state its log holds; with none, it stays unreadable.
        Map<String, dynamic>? fileJson;
        try {
          fileJson = jsonDecode(t) as Map<String, dynamic>;
        } catch (_) {
          fileJson = null;
        }
        // The revision the file was saved at; the log's revisions after it (a crash before the next save) bring
        // the project to its newest state. A log that can't be read, or holds nothing newer, changes nothing.
        final saved = switch (fileJson?[revisionKey]) { final int n when n > 0 => n, _ => 0 };
        var seq = saved;
        int? logEnd;
        Map<String, dynamic>? recovered;
        try {
          final lf = File(logPath);
          if (lf.existsSync() && lf.lengthSync() <= RevisionLog.maxLogBytes) {
            final scan = RevisionLog.scan(lf.readAsBytesSync(), id, after: saved);
            if (scan.headOk) logEnd = scan.validBytes;
            if (scan.lastSeq > seq) seq = scan.lastSeq;
            final state = scan.lastState?.$2;
            if (state != null && state['id'] == id) {
              ProjectDoc.fromJson(state);  // a state this build can't read recovers nothing
              recovered = state;
            }
          }
        } catch (_) {
          recovered = null;
        }
        if (recovered != null) return (recovered, '', '', null, seq, logEnd, true);
        if (fileJson == null) throw const FormatException('The project file does not read.');
        final merged = ProjectView.merge(fileJson, v);
        // The two files as a save of this project would write them: when the disk has them otherwise (an old
        // project's view still in its file), the next save moves it and keeps the file's modified time.
        final (s, w) = ProjectView.split(merged);
        final (st, wt) = (jsonEncode(s), jsonEncode(w));
        return (merged, st, wt, st == t && wt == v ? null : pf.lastModifiedSync(), seq, logEnd, false);
      });
      final doc = ProjectDoc.fromJson(decoded);
      // A recovered project is newer than its files: the next save writes them.
      _written = recovered ? null : (id, null, shared, view, moved);
      // Numbers this run gave never go back (revisions may still be on their way to the log), and while any are,
      // the log's end stays this run's own: what the disk shows may be from before them.
      if (seq > (_revisions[id] ?? 0)) _revisions[id] = seq;
      // Only when no log write was on its way when the read began or queued since (it may have read the log before
      // them landed), and none is left.
      if (_logQueued == 0 && _logBatches == logBatch) logEnd == null ? _logEnds.remove(id) : _logEnds[id] = logEnd;
      return doc;
    } on NewerProjectFormat {
      rethrow; // not damaged: the caller says so and leaves the file alone
    } catch (_) {
      return null;
    }
  }

  /// Writes through temporary files so a crash mid-save never leaves a half-written project. [json] is [p]'s
  /// `jsonEncode(p.toJson())` when the caller already has it (the app shares it with its undo snapshot). The view
  /// fields go to the sidecar `<id>.view.json` and the rest to `<id>.json` ([ProjectView.split], off the UI
  /// isolate); the sidecar lands first, so a crash between the two leaves at worst the last save's view.
  ///
  /// When both files would get the text last read or written for that project, nothing is written, so the file's
  /// modified time is when its content last changed: Files › Projects shows it as last edited (opening a project
  /// doesn't touch it, and moving an old project's view to the sidecar keeps its time). Saves land in call order.
  ///
  /// Once the project has revisions ([appendRevision]), the file records the newest one it holds ([revisionKey],
  /// first in it), so a load after a crash knows which of the log's revisions it lacks.
  Future<void> save(ProjectDoc p, {String? json}) {
    final id = p.id;
    final text = saveSessionPaths(json ?? jsonEncode(p.toJson()));
    final seq = _revisions[id] ?? 0;
    final last = _written;
    // The same text may still be on its way to disk (an autosave the caller didn't wait for): a save returns only
    // once it has landed.
    if (last != null && last.$1 == id && last.$2 == text) return _saving ?? Future<void>.value();
    // A future made here, in the caller's zone, as writeFileAtomically does (a test's fake clock never runs another's).
    late final Future<void> mine;
    final done = (_saving ?? Future<void>.value()).then((_) async {
      final (plain, view) = text.length < 64 << 10 ? ProjectView.splitText(text) : await _splitOffThread(text);
      final shared = seq > 0 && plain.length > 2 && plain.startsWith('{')
          ? '{"$revisionKey":$seq,${plain.substring(1)}' : plain;
      final f = _file(id), v = _viewFile(id);
      final had = _written;
      final same = had != null && had.$1 == id && had.$3 == shared && had.$4 == view;
      _written = (id, text, shared, view, null);
      if (same && had.$5 == null && await f.exists() && await v.exists()) return;
      await writeFileAtomically(v, view);
      await writeFileAtomically(f, shared);
      // Only the view moved out of an old project's file: its content didn't change, so neither does its date.
      if (same && had.$5 != null) await f.setLastModified(had.$5!);
      if (seq > 0 && (_logEnds[id] ?? 0) > RevisionLog.compactBytes) _compactLog(id, seq);
    });
    mine = done.catchError((Object _) {}).whenComplete(() {
      if (identical(_saving, mine)) _saving = null;
    });
    _saving = mine;
    return done;
  }

  /// The open project as last read or written (one project's, to keep memory down): its id, the whole project's
  /// text as saved (null after a load), the shared file's and the sidecar's texts as a save writes them, and, when
  /// a load found them laid out otherwise on disk (an old project's view in its own file), the file's modified time.
  (String, String?, String, String, DateTime?)? _written;

  /// The last save queued and not yet landed (saves run one after another).
  Future<void>? _saving;

  // A static function, so the isolate's closure holds only the text (not this storage and its pending saves).
  static Future<(String, String)> _splitOffThread(String text) => Isolate.run(() => ProjectView.splitText(text));

  File _viewFile(String id) => File('${_root.path}${Platform.pathSeparator}${ProjectView.fileName(id)}');

  // ---------- the revision log ----------

  /// The key, first in a saved project file, of the newest revision the file holds.
  static const revisionKey = 'log_seq';

  File _logFile(String id) => File('${_root.path}${Platform.pathSeparator}${RevisionLog.fileName(id)}');

  /// The newest revision of each project read or given one this run.
  final Map<String, int> _revisions = {};

  /// Each log's readable length once this run has read or written it (an append cuts what follows it).
  final Map<String, int> _logEnds = {};

  /// The log's writes and compactions, one after another, and how many are queued: with none, a new chain starts
  /// in the caller's zone (a future from another zone, such as a test's fake clock, would never run its listeners).
  Future<void> _logging = Future<void>.value();
  int _logQueued = 0;

  /// Every log write and compaction ever queued this run: a load keeps the log end it read only if none came since.
  int _logBatches = 0;

  /// Queues [work] after the log's earlier writes; its errors are dropped (the log is a safety net, never a
  /// reason for an edit or a save to fail).
  void _queueLog(Future<void> Function() work) {
    final previous = _logQueued == 0 ? Future<void>.value() : _logging;
    _logQueued++;
    _logBatches++;
    _logging = previous.then((_) => work()).catchError((Object _) {}).whenComplete(() => _logQueued--);
  }

  /// Projects moved to the trash: their revisions are numbered but not written (a log there would be no one's).
  final Set<String> _gone = {};

  /// Before projects [ids] go to the trash: the revisions on their way land first (in the log that goes with
  /// them), and later ones are not written until they come back.
  Future<void> _willTrash(List<String> ids) async {
    while (_logQueued > 0) {
      await _logging;
    }
    _gone.addAll(ids);
    for (final id in ids) {
      _logEnds.remove(id);
    }
  }

  /// The newest revision of project [id] this run knows of (0: none).
  int revisionOf(String id) => _revisions[id] ?? 0;

  /// Adds a revision to project [id]'s log: a change of kind [kind] ([RevisionLog.edit], `undo`, `redo`,
  /// `restore`, `remote`) by [author], after which the project stands at [state] (its whole JSON, kept until a save
  /// covers it, so a crash before the save loses nothing). Returns its number at once; the write follows in order,
  /// framed off the UI isolate when large. Nothing is written for a project with no file (trashed or deleted).
  int appendRevision(String id, String state, {String kind = RevisionLog.edit, String? author, String? label, DateTime? at}) {
    final seq = (_revisions[id] ?? 0) + 1;
    _revisions[id] = seq;
    final when = at ?? DateTime.now();
    final text = saveSessionPaths(state);
    _queueLog(() async {
      if (_gone.contains(id) || !await _file(id).exists()) return;
      final record = text.length < 64 << 10
          ? RevisionLog.revisionRecord(seq, when, kind, author: author, label: label, state: text)
          : await _frameOffThread(seq, when, kind, author, label, text);
      await _append(id, seq, record);
    });
    return seq;
  }

  static Future<Uint8List> _frameOffThread(int seq, DateTime at, String kind, String? author, String? label, String state) =>
      Isolate.run(() => RevisionLog.revisionRecord(seq, at, kind, author: author, label: label, state: state));

  /// Completes once every revision and compaction queued so far has landed.
  Future<void> revisionsWritten() => _logQueued == 0 ? Future<void>.value() : _logging;

  Future<void> _append(String id, int seq, Uint8List record) async {
    final f = _logFile(id);
    var end = _logEnds[id];
    // A log this run hasn't read, or that changed under it, is read again (bounded): its readable prefix stays,
    // and one that isn't this project's, can't be read or already holds this number starts over.
    if (end == null || !await f.exists() || await f.length() < end) {
      end = null;
      if (await f.exists() && await f.length() <= RevisionLog.maxLogBytes) {
        final (ok, last, valid) = await _scanOffThread(f.path, id);
        if (ok && last < seq) end = valid;
      }
    }
    // Checked again right before writing: the project may have gone to the trash while the record was framed.
    if (_gone.contains(id) || !await _file(id).exists()) return;
    if (end == null) {
      final head = RevisionLog.frame(RevisionLog.headJson(id));
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsBytes((BytesBuilder(copy: false)..add(head)..add(record)).takeBytes(), flush: true);
      await tmp.rename(f.path);
      _logEnds[id] = head.length + record.length;
      return;
    }
    final raf = await f.open(mode: FileMode.append);
    try {
      await raf.truncate(end);
      await raf.setPosition(end);
      await raf.writeFrom(record);
      await raf.flush();
    } finally {
      await raf.close();
    }
    _logEnds[id] = end + record.length;
  }

  /// Rewrites project [id]'s log without the states its file now holds (everything up to [saved]).
  void _compactLog(String id, int saved) {
    _queueLog(() async {
      final f = _logFile(id);
      if (!await f.exists() || await f.length() > RevisionLog.maxLogBytes) return;
      _logEnds[id] = await _compactOffThread(f.path, id, saved);
    });
  }

  // Static, so each isolate's closure holds only its arguments (not this storage and its pending writes).
  static Future<(bool, int, int)> _scanOffThread(String path, String id) => Isolate.run(() {
        final s = RevisionLog.scan(File(path).readAsBytesSync(), id);
        return (s.headOk, s.lastSeq, s.validBytes);
      });

  static Future<int> _compactOffThread(String path, String id, int saved) => Isolate.run(() {
        final out = RevisionLog.compact(File(path).readAsBytesSync(), id, saved);
        File('$path.tmp').writeAsBytesSync(out, flush: true);
        File('$path.tmp').renameSync(path);
        return out.length;
      });

  static Future<List<Revision>> _revisionsOffThread(String path, String id) =>
      Isolate.run(() => RevisionLog.scan(File(path).readAsBytesSync(), id).revisions);

  /// The revisions in project [id]'s log, oldest first (read off the UI isolate; an unreadable log lists none).
  Future<List<Revision>> revisions(String id) async {
    await revisionsWritten();
    final f = _logFile(_validatedProjectId(id));
    try {
      if (!await f.exists() || await f.length() > RevisionLog.maxLogBytes) return const [];
      return await _revisionsOffThread(f.path, id);
    } catch (_) {
      return const [];
    }
  }

  String _validatedProjectId(String id) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw ArgumentError.value(id, 'projectId', 'Invalid project identifier.');
    }
    return id;
  }

  Directory _restoreDirectory(String projectId) => Directory(
    '${_root.path}${Platform.pathSeparator}restore-points${Platform.pathSeparator}${_validatedProjectId(projectId)}');

  /// A restore point's id: `rp_<µs>_<n>`, then `_<kind code>` for one that isn't manual.
  static final RegExp _restorePointId = RegExp(r'^rp_([0-9]{1,20})_[0-9]{1,8}(?:_([a-z]{1,12}))?$');

  /// The key, first in a restore point's file, of what it is: `{"seq", "kind", "by"?, "label"?}`.
  static const checkpointKey = 'checkpoint';

  /// Creates a restore point (a checkpoint of the revision log) atomically: the project as [json] (its JSON text,
  /// when the caller has it) or [project], with the revision it holds ([seq]), its [kind], [author] and [label]. Manual
  /// ones (and those before an update or a restore) beyond the newest [keep] go (Settings › Projects and files; 20
  /// by default); automatic ones are thinned by age ([RevisionLog.checkpointsToDrop]).
  Future<String> createRestorePoint(ProjectDoc project, {int keep = 20, CheckpointKind kind = CheckpointKind.manual,
      String? author, String? label, String? json, DateTime? now, int? seq}) async {
    // The revision the state holds: [seq] when the caller knows it (a checkpoint made later of an earlier state),
    // else the newest now, before any write lets another revision in.
    final holds = seq ?? revisionOf(project.id);
    final directory = _restoreDirectory(project.id);
    await directory.create(recursive: true);
    final at = now ?? DateTime.now();
    final sequence = (_restorePointSequence++).toString().padLeft(4, '0');
    final id = 'rp_${at.microsecondsSinceEpoch}_$sequence${kind.code.isEmpty ? '' : '_${kind.code}'}';
    final file = File('${directory.path}${Platform.pathSeparator}$id.json');
    final temporary = File('${file.path}.tmp');
    final meta = jsonEncode({
      'seq': holds,
      'kind': kind.label,
      'by': ?author,
      if (label != null) 'label': label.length > RevisionLog.maxLabel ? label.substring(0, RevisionLog.maxLabel) : label,
    });
    // Session handles named by what they stand for, as a save names them ([saveSessionPaths]).
    final text = saveSessionPaths(json ?? jsonEncode(project.toJson()));
    await temporary.writeAsString(
      text.length > 2 && text.startsWith('{') ? '{"$checkpointKey":$meta,${text.substring(1)}' : text,
      flush: true,
    );
    await temporary.rename(file.path);

    final points = <(String, DateTime, CheckpointKind)>[];
    await for (final entity in directory.list()) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      final name = entity.uri.pathSegments.last;
      final m = _restorePointId.firstMatch(name.substring(0, name.length - 5));
      if (m == null) continue;
      final us = int.tryParse(m.group(1)!);
      if (us == null || us > 8640000000000000000) continue;
      points.add((m.group(0)!, DateTime.fromMicrosecondsSinceEpoch(us), CheckpointKind.fromCode(m.group(2))));
    }
    for (final stale in RevisionLog.checkpointsToDrop(points, keep: keep, now: at)) {
      if (stale == id) continue;
      try {
        await File('${directory.path}${Platform.pathSeparator}$stale.json').delete();
      } catch (_) {}
    }
    return id;
  }

  /// Project [projectId]'s restore points, newest first. Read off the UI isolate; a damaged one is skipped.
  Future<List<RestorePointSummary>> listRestorePoints(String projectId) async {
    final directory = _restoreDirectory(projectId);
    if (!await directory.exists()) return const [];
    final points = await _listRestorePointsOffThread(directory.path, projectId);
    points.sort((a, b) => b.id.compareTo(a.id));
    return points;
  }

  static Future<List<RestorePointSummary>> _listRestorePointsOffThread(String dir, String projectId) => Isolate.run(() {
        final points = <RestorePointSummary>[];
        for (final entity in Directory(dir).listSync(followLinks: false)) {
          if (entity is! File || !entity.path.endsWith('.json')) continue;
          try {
            if (entity.lengthSync() > RevisionLog.maxRecordBytes) continue;
            final decoded = jsonDecode(entity.readAsStringSync());
            if (decoded is! Map<String, dynamic> || decoded['id'] != projectId) continue;
            final fileName = entity.uri.pathSegments.last;
            final id = fileName.substring(0, fileName.length - 5);
            final meta = decoded[checkpointKey];
            final m = meta is Map<String, dynamic> ? meta : const <String, dynamic>{};
            final seq = m['seq'], by = m['by'], label = m['label'];
            points.add(RestorePointSummary(
              id,
              (decoded['name'] as String?) ?? 'Untitled',
              entity.lastModifiedSync(),
              seq: seq is int && seq > 0 ? seq : 0,
              kind: CheckpointKind.fromCode(m['kind'] as String? ?? _restorePointId.firstMatch(id)?.group(2)),
              author: by is String && by.length <= RevisionLog.maxAuthor ? by : null,
              label: label is String && label.length <= RevisionLog.maxLabel ? label : null,
            ));
          } catch (_) {
            // A corrupt restore point is skipped without hiding valid history.
          }
        }
        return points;
      });

  Future<ProjectDoc?> loadRestorePoint(String projectId, String restorePointId) async {
    if (!_restorePointId.hasMatch(restorePointId)) return null;
    try {
      final file = File(
        '${_restoreDirectory(projectId).path}${Platform.pathSeparator}$restorePointId.json',
      );
      if (!await file.exists()) return null;
      final path = file.path;
      final decoded = await Isolate.run(() => jsonDecode(File(path).readAsStringSync()));
      if (decoded is! Map<String, dynamic>) return null;
      final project = ProjectDoc.fromJson(decoded);
      return project.id == projectId ? project : null;
    } catch (_) {
      return null;
    }
  }

  /// Materializes saved C++ sources into a disposable app-private workspace for a local build.
  /// The project JSON remains authoritative; deleting this workspace never deletes user source.
  Future<Directory> materializeCppComponent(ProjectDoc project, CppComponentDoc component) async {
    final projectId = _validatedProjectId(project.id);
    final componentId = _validatedProjectId(component.id);
    for (final path in component.files.keys) {
      if (!CppComponentDoc.isSafeRelativePath(path)) {
        throw FormatException('Unsafe C++ project path: $path');
      }
    }

    final workspace = Directory(
      '${_root.path}${Platform.pathSeparator}cpp-workspaces'
      '${Platform.pathSeparator}$projectId${Platform.pathSeparator}$componentId',
    );
    if (await workspace.exists()) await workspace.delete(recursive: true);
    await workspace.create(recursive: true);
    try {
      for (final entry in component.files.entries) {
        final segments = entry.key.split('/');
        final file = File(
          '${workspace.path}${Platform.pathSeparator}${segments.join(Platform.pathSeparator)}',
        );
        await file.parent.create(recursive: true);
        await file.writeAsString(entry.value, flush: true);
      }
      return workspace;
    } catch (_) {
      if (await workspace.exists()) await workspace.delete(recursive: true);
      rethrow;
    }
  }

  /// Returns the persistent CMake build directory; unlike source workspaces, this is not cleared between builds.
  Future<Directory> prepareCppBuildDirectory(String projectId, String componentId) async {
    final safeProjectId = _validatedProjectId(projectId);
    final safeComponentId = _validatedProjectId(componentId);
    final directory = Directory(
      '${_root.path}${Platform.pathSeparator}cpp-builds'
      '${Platform.pathSeparator}$safeProjectId${Platform.pathSeparator}$safeComponentId',
    );
    await directory.create(recursive: true);
    return directory;
  }

  /// The project's sample packs (the sample-pack maker's renders): one folder per pack, shown in Files.
  Directory samplePacksDirectory(String projectId) => Directory(
    '${_root.path}${Platform.pathSeparator}samples${Platform.pathSeparator}${_validatedProjectId(projectId)}');

  /// The project's audio (API 18): imported files are copied here, and recordings go into its `recordings` folder.
  Directory audioDirectory(String projectId) => Directory(
    '${_root.path}${Platform.pathSeparator}audio${Platform.pathSeparator}${_validatedProjectId(projectId)}');

  /// The music video's images (cover art, logos) the user picked, copied here by name (`VideoImageAsset.file`).
  Directory videoAssetsDirectory(String projectId) => Directory(
    '${_root.path}${Platform.pathSeparator}video-assets${Platform.pathSeparator}${_validatedProjectId(projectId)}');

  /// The drum pads' own WAVs the user picked (`DrumSampleImport`), app-wide beside the projects folder.
  Directory get drumSamplesDirectory => Directory('${_root.parent.path}${Platform.pathSeparator}drum_samples');

  /// The project's local branches (project_branches.dart): each branch's state and branch point, and their list.
  Directory branchesDirectory(String projectId) => Directory(
    '${_root.path}${Platform.pathSeparator}branches${Platform.pathSeparator}${_validatedProjectId(projectId)}');

  /// Built C++ libraries that came in a project package (they load only once the user trusts each one).
  Directory nativeImportsDirectory(String projectId) => Directory(
    '${_root.path}${Platform.pathSeparator}native-imports${Platform.pathSeparator}${_validatedProjectId(projectId)}');

  Future<void> delete(String id) async {
    if (_written?.$1 == id) _written = null;
    final f = _file(id);
    if (await f.exists()) await f.delete();
    final view = _viewFile(id);
    if (await view.exists()) await view.delete();
    await revisionsWritten();
    _revisions.remove(id);
    _logEnds.remove(id);
    final log = _logFile(id);
    if (await log.exists()) await log.delete();
    if (RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      final history = _restoreDirectory(id);
      if (await history.exists()) await history.delete(recursive: true);
      final samples = samplePacksDirectory(id);
      if (await samples.exists()) await samples.delete(recursive: true);
      final audio = audioDirectory(id);
      if (await audio.exists()) await audio.delete(recursive: true);
      final video = videoAssetsDirectory(id);
      if (await video.exists()) await video.delete(recursive: true);
      final builds = nativeImportsDirectory(id);
      if (await builds.exists()) await builds.delete(recursive: true);
      final branches = branchesDirectory(id);
      if (await branches.exists()) await branches.delete(recursive: true);
    }
  }

  Future<String?> lastOpened() async {
    try {
      final j = jsonDecode(await _settings.readAsString()) as Map<String, dynamic>;
      return j['last'] as String?;
    } catch (_) {
      return null;
    }
  }

  Future<void> setLastOpened(String id) => _settings.writeAsString(jsonEncode({'last': id}));
}

/// What the app's folders take on the device, in bytes (Settings › Projects and export).
class StorageUse {
  const StorageUse({this.projects = 0, this.restorePoints = 0, this.themes = 0, this.other = 0, this.caches = 0});
  final int projects, restorePoints, themes, other, caches;
  int get total => projects + restorePoints + themes + other + caches;

  /// Measures [support] (the app support folder: projects/, its restore-points/, themes/ and the rest, such as
  /// settings and C++ builds) and [temp] (caches: renders waiting for the save picker), off the UI isolate.
  static Future<StorageUse> measure(Directory support, Directory? temp) {
    final s = support.path, t = temp?.path, sep = Platform.pathSeparator;
    return Isolate.run(() {
      var projects = 0, restore = 0, themes = 0, other = 0, caches = 0;
      int size(FileSystemEntity f) {
        try {
          return f is File ? f.lengthSync() : 0;
        } catch (_) {
          return 0;
        }
      }
      final projectsDir = '$s${sep}projects', restoreDir = '$projectsDir${sep}restore-points', themesDir = '$s${sep}themes';
      if (Directory(s).existsSync()) {
        for (final f in Directory(s).listSync(recursive: true, followLinks: false)) {
          final n = size(f);
          if (f.path.startsWith(restoreDir)) {
            restore += n;
          } else if (f.path.startsWith(projectsDir)) {
            projects += n;
          } else if (f.path.startsWith(themesDir)) {
            themes += n;
          } else {
            other += n;
          }
        }
      }
      if (t != null && Directory(t).existsSync()) {
        for (final f in Directory(t).listSync(recursive: true, followLinks: false)) {
          caches += size(f);
        }
      }
      return StorageUse(projects: projects, restorePoints: restore, themes: themes, other: other, caches: caches);
    });
  }

  /// Deletes what is in [temp] (finished renders not saved yet; never projects or settings) and returns the bytes
  /// freed. A file in use stays.
  static Future<int> clearCaches(Directory temp) {
    final t = temp.path;
    return Isolate.run(() {
      var freed = 0;
      final dir = Directory(t);
      if (!dir.existsSync()) return 0;
      for (final f in dir.listSync(followLinks: false)) {
        try {
          if (f is File) {
            final n = f.lengthSync();
            f.deleteSync();
            freed += n;
          } else if (f is Directory) {
            var n = 0;
            for (final g in f.listSync(recursive: true, followLinks: false)) {
              if (g is File) n += g.lengthSync();
            }
            f.deleteSync(recursive: true);
            freed += n;
          }
        } catch (_) {
          // In use or not ours to delete: left.
        }
      }
      return freed;
    });
  }

  static String format(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}

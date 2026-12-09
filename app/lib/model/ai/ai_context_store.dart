// The AI context on this device (owner, 2026-12-08): ai-context/ beside ai-connector.json, holding about-me.md and
// persona.md (the user writes them), notes.md (the AI's user notes, the user can edit them) and files/ (up to 20 .md or
// .txt files the user adds), each written atomically and capped. It never leaves the device: telemetry and feedback
// don't read it. Without a directory (tests) it keeps everything in memory.
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/mcp.dart';
import 'package:flutter/foundation.dart';

import '../atomic_file.dart';

class AiContextStore extends ChangeNotifier implements AgentContextStore {
  AiContextStore(this.dir);

  /// The ai-context folder; null keeps the files in memory.
  final Directory? dir;

  static const folderName = 'ai-context';
  static const filesFolder = 'files';

  /// The store beside the app settings in [settingsDir], or an in-memory one when it is null.
  factory AiContextStore.inDirectory(Directory? settingsDir) =>
      AiContextStore(settingsDir == null ? null : Directory('${settingsDir.path}${Platform.pathSeparator}$folderName'));

  final _memory = <String, String>{};

  String _path(String rel) => '${dir!.path}${Platform.pathSeparator}$rel';
  static String _rel(String name) =>
      ContextKind.values.any((k) => k.fixedName == name) ? name : '$filesFolder/$name';

  /// The kind of the file called [name], or null when it is no valid name.
  static ContextKind? kindOf(String name) {
    for (final k in ContextKind.values) {
      if (k.fixedName == name) return k;
    }
    return validContextFileName(name) ? ContextKind.file : null;
  }

  Future<String?> _load(String rel, int maxBytes) async {
    if (dir == null) return _memory[rel];
    try {
      final f = File(_path(rel));
      if (!await f.exists()) return null;
      // Read with a limit: a file put there by hand is cut, never read whole.
      final bytes = await f.openRead(0, maxBytes).fold<List<int>>(<int>[], (b, c) => b..addAll(c));
      final clean = cleanContextText(utf8.decode(bytes, allowMalformed: true));
      return clean.isEmpty ? '' : '$clean\n';
    } on FileSystemException {
      return null;
    }
  }

  Future<List<String>> _fileNames() async {
    if (dir == null) {
      return [for (final k in _memory.keys) if (k.startsWith('$filesFolder/')) k.substring(filesFolder.length + 1)]..sort();
    }
    final d = Directory(_path(filesFolder));
    if (!await d.exists()) return [];
    final names = <String>[];
    await for (final e in d.list()) {
      final n = e.uri.pathSegments.last;
      if (e is File && validContextFileName(n)) names.add(n);
    }
    names.sort();
    return names.take(ContextLimits.files).toList();
  }

  @override
  Future<List<ContextEntry>> list() async {
    final out = <ContextEntry>[];
    for (final k in const [ContextKind.aboutMe, ContextKind.persona, ContextKind.userNotes]) {
      final t = await read(k.fixedName!) ?? '';
      out.add(ContextEntry(kind: k, name: k.fixedName!, bytes: utf8.encode(t).length, firstLine: firstLineOf(t)));
    }
    for (final n in await _fileNames()) {
      final t = await _load(_rel(n), ContextLimits.fileBytes) ?? '';
      out.add(ContextEntry(kind: ContextKind.file, name: n, bytes: utf8.encode(t).length, firstLine: firstLineOf(t)));
    }
    return out;
  }

  /// [name]'s text; the user notes read as their header until written, the other single files as ''. Null for a
  /// context file that isn't there or a name that isn't one.
  @override
  Future<String?> read(String name) async {
    final k = kindOf(name);
    if (k == null) return null;
    final t = await _load(_rel(name), k.maxBytes);
    if (t != null) return t;
    if (k == ContextKind.file) return null;
    return k == ContextKind.userNotes ? userNotesHeader : '';
  }

  @override
  Future<void> writeUserNotes(String text) => write(ContextKind.userNotes.fixedName!, text);

  /// Saves [text] (cleaned) as [name]. Throws [ArgumentError] for a bad name, text over the kind's cap, or a 21st file.
  Future<void> write(String name, String text) async {
    final k = kindOf(name);
    if (k == null) throw ArgumentError('A file name is letters, digits, spaces, dots, dashes and underscores, ending .md or .txt');
    final clean = cleanContextText(text);
    final bytes = utf8.encode(clean).length;
    if (bytes > k.maxBytes) throw ArgumentError('Too long: $bytes bytes, at most ${k.maxBytes}');
    if (k == ContextKind.file && !(await _fileNames()).contains(name) && (await _fileNames()).length >= ContextLimits.files) {
      throw ArgumentError('At most ${ContextLimits.files} context files');
    }
    final body = clean.isEmpty ? '' : '$clean\n';
    if (dir == null) {
      _memory[_rel(name)] = body;
    } else {
      final f = File(_path(_rel(name)));
      await f.parent.create(recursive: true);
      await writeFileAtomically(f, body);
    }
    notifyListeners();
  }

  /// Renames the context file [from] to [to]. Throws [ArgumentError] for a bad or taken name.
  Future<void> rename(String from, String to) async {
    if (kindOf(from) != ContextKind.file || kindOf(to) != ContextKind.file) throw ArgumentError('Not a context file name');
    if (from == to) return;
    final names = await _fileNames();
    if (!names.contains(from)) throw ArgumentError('No file $from');
    if (names.contains(to)) throw ArgumentError('$to already exists');
    if (dir == null) {
      _memory[_rel(to)] = _memory.remove(_rel(from))!;
    } else {
      await atomicWritesDone(File(_path(_rel(from))));
      await File(_path(_rel(from))).rename(_path(_rel(to)));
    }
    notifyListeners();
  }

  /// Removes the context file [name].
  Future<void> remove(String name) async {
    if (kindOf(name) != ContextKind.file) throw ArgumentError('Not a context file name');
    if (dir == null) {
      _memory.remove(_rel(name));
    } else {
      final f = File(_path(_rel(name)));
      await atomicWritesDone(f);
      if (await f.exists()) await f.delete();
    }
    notifyListeners();
  }
}

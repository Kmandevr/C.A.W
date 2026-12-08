// Keeps the AI connector's activity log and its settled requests (with what an applied edit's undo needs) in
// app-private ai-history.json across restarts, bounded, only while the activity-log setting is on.
import 'dart:convert';
import 'dart:io';

import '../atomic_file.dart';

class AiHistoryStore {
  AiHistoryStore(this.file);

  /// Null: nothing is kept.
  final File? file;

  static const fileName = 'ai-history.json';

  /// The most the file may hold; past it the oldest requests go first, then the oldest log entries.
  static const maxBytes = 4 * 1024 * 1024;

  factory AiHistoryStore.inDirectory(Directory? dir) =>
      AiHistoryStore(dir == null ? null : File('${dir.path}${Platform.pathSeparator}$fileName'));

  /// What was kept: `{activity: [...], requests: [...]}`, or empty lists when there is nothing or it is damaged.
  Future<({List<Object?> activity, List<Object?> requests})> load() async {
    final f = file;
    try {
      if (f != null && await f.exists() && await f.length() <= maxBytes) {
        final j = jsonDecode(await f.readAsString());
        if (j is Map) {
          return (
            activity: j['activity'] is List ? j['activity'] as List<Object?> : const <Object?>[],
            requests: j['requests'] is List ? j['requests'] as List<Object?> : const <Object?>[],
          );
        }
      }
    } on FormatException {
      // Damaged: start empty.
    } on FileSystemException {
      // Unreadable: as damaged.
    }
    return (activity: const <Object?>[], requests: const <Object?>[]);
  }

  /// Writes [activity] and [requests] (oldest first), dropping the oldest until the file is under [maxBytes].
  Future<void> save(List<Map<String, Object?>> activity, List<Map<String, Object?>> requests) async {
    final f = file;
    if (f == null) return;
    var a = activity, r = requests;
    String text() => jsonEncode({'version': 1, 'activity': a, 'requests': r});
    var t = text();
    while (utf8.encode(t).length > maxBytes && (r.isNotEmpty || a.isNotEmpty)) {
      if (r.isNotEmpty) {
        r = r.sublist((r.length / 4).ceil());
      } else {
        a = a.sublist((a.length / 4).ceil());
      }
      t = text();
    }
    await writeFileAtomically(f, t);
  }

  /// Removes the file (the user turned the log off).
  Future<void> clear() async {
    final f = file;
    if (f == null) return;
    await atomicWritesDone(f);
    try {
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // Already gone.
    }
  }
}

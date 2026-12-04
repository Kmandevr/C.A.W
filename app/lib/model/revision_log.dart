// A project's revision log (`<id>.log` beside `<id>.json`): numbered revisions in length- and CRC-framed JSON lines,
// and the kinds and thinning of its checkpoints (the restore points).
import 'dart:convert';
import 'dart:typed_data';

/// What made a checkpoint (a restore point). Its [code] ends the restore point's id (`rp_<µs>_<n>_<code>`), so
/// thinning reads kinds from file names alone; a manual one (and every one made before kinds) has none.
enum CheckpointKind {
  manual(''),
  auto('auto'),
  preUpdate('update'),
  preRestore('restore'),
  sessionStart('start'),
  sessionEnd('end');

  const CheckpointKind(this.code);
  final String code;

  /// Thinned by age ([RevisionLog.checkpointsToDrop]) rather than counted against the number kept.
  bool get thinned => this == auto || this == sessionStart || this == sessionEnd;

  /// The name stored in the checkpoint's own file.
  String get label => this == manual ? 'manual' : code;

  static CheckpointKind fromCode(String? code) =>
      values.firstWhere((k) => k.code == code || k.label == code, orElse: () => manual);
}

/// One revision as the log lists it (its project state is not kept here).
class Revision {
  const Revision(this.seq, this.at, this.kind, {this.author, this.label});
  final int seq;
  final DateTime at;
  final String kind;
  final String? author, label;
}

/// What [RevisionLog.scan] found in a log's bytes.
class LogScan {
  const LogScan(this.validBytes, this.headOk, this.revisions, this.lastState);

  /// The length of the readable prefix: anything after it (a torn or damaged record and all that follows) is cut
  /// before the next append.
  final int validBytes;

  /// The log starts with this project's head record in a version this build reads.
  final bool headOk;

  /// Its revisions in order (seq strictly rising).
  final List<Revision> revisions;

  /// The newest revision that carries a project state: its seq and the state (the project's JSON object).
  final (int, Map<String, dynamic>)? lastState;

  int get lastSeq => revisions.isEmpty ? 0 : revisions.last.seq;
}

/// The log's format. Each record is one line: `<byte length>:<crc32 as 8 hex digits>:<JSON>\n`, the length and CRC
/// over the JSON's UTF-8 bytes. The first record is the head (`{"k":"head","caw_project_log":1,"project":<id>}`);
/// each revision is `{"k":"rev","seq":n,"at":<ms UTC>,"kind":..., "by"?, "label"?, "state"?}`, where `state` is the
/// whole project as it stood after it ([ProjectDoc.toJson]) until a save covers it and compaction drops it.
///
/// A log is untrusted when read: sizes are bounded, every record's CRC is checked, and reading stops at the first
/// record that is torn, damaged or out of order, so a bad tail costs only that tail and never a project's load.
abstract final class RevisionLog {
  static const format = 'caw_project_log';
  static const version = 1;

  /// The log's file name for project [id].
  static String fileName(String id) => '$id.log';

  /// The biggest project state a revision holds: a project's own limit ([LibraryLimits.projectBytes]).
  static const maxStateBytes = 64 << 20;

  /// The most one record may hold: a state of [maxStateBytes] and room for the revision's details.
  static const maxRecordBytes = maxStateBytes + (16 << 10);

  /// A log over this many bytes is not read (nothing is recovered from it); the next write starts a new one.
  static const maxLogBytes = 128 << 20;

  /// A log grown past this many bytes is compacted after the next save.
  static const compactBytes = 1 << 20;

  /// The most revisions a compacted log keeps (their details only; the oldest go first).
  static const maxRevisions = 4096;

  /// The longest kind, author or label kept.
  static const maxKind = 32, maxAuthor = 128, maxLabel = 200;

  /// Revision kinds this build writes (a log may hold others; they are listed as they are).
  static const edit = 'edit', undo = 'undo', redo = 'redo', restore = 'restore', remote = 'remote';

  static final Uint32List _table = () {
    final t = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      t[n] = c;
    }
    return t;
  }();

  /// CRC-32 (IEEE 802.3, as zlib's) of [bytes] from [start] to [end].
  static int crc32(List<int> bytes, [int start = 0, int? end]) {
    var c = 0xFFFFFFFF;
    for (var i = start, e = end ?? bytes.length; i < e; i++) {
      c = _table[(c ^ bytes[i]) & 0xFF] ^ (c >> 8);
    }
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  /// [json] framed as one record.
  static Uint8List frame(String json) {
    final body = utf8.encode(json);
    final head = ascii.encode('${body.length}:${crc32(body).toRadixString(16).padLeft(8, '0')}:');
    return Uint8List(head.length + body.length + 1)
      ..setRange(0, head.length, head)
      ..setRange(head.length, head.length + body.length, body)
      ..[head.length + body.length] = 0x0A;
  }

  /// The head record's JSON for project [id].
  static String headJson(String id) => jsonEncode({'k': 'head', format: version, 'project': id});

  /// A revision record's JSON. [state] is the project's JSON text (an object), placed as it is.
  static String revisionJson(int seq, DateTime at, String kind, {String? author, String? label, String? state}) {
    final meta = jsonEncode({
      'k': 'rev',
      'seq': seq,
      'at': at.toUtc().millisecondsSinceEpoch,
      'kind': _cut(kind, maxKind),
      if (author != null) 'by': _cut(author, maxAuthor),
      if (label != null) 'label': _cut(label, maxLabel),
    });
    if (state == null) return meta;
    return '${meta.substring(0, meta.length - 1)},"state":$state}';
  }

  /// A revision framed as one record ([revisionJson]). One whose state would make it bigger than a record may be
  /// is kept without its state (its details still count, and the log reads on after it).
  static Uint8List revisionRecord(int seq, DateTime at, String kind, {String? author, String? label, String? state}) {
    final whole = frame(revisionJson(seq, at, kind, author: author, label: label, state: state));
    if (state == null) return whole;
    final body = int.parse(ascii.decode(whole.sublist(0, whole.indexOf(0x3A))));
    if (body <= maxRecordBytes) return whole;
    return frame(revisionJson(seq, at, kind, author: author, label: label));
  }

  static String _cut(String s, int n) => s.length <= n ? s : s.substring(0, n);

  /// Reads [bytes] (a whole log) for project [id], keeping the states of revisions after [after] only (the newest).
  static LogScan scan(Uint8List bytes, String id, {int after = 0}) {
    final revisions = <Revision>[];
    (int, Map<String, dynamic>)? lastState;
    var pos = 0, valid = 0, headOk = false;
    while (pos < bytes.length) {
      final record = _next(bytes, pos);
      if (record == null) break;
      final (body, end) = record;
      final Object? j;
      try {
        j = jsonDecode(utf8.decode(Uint8List.sublistView(bytes, body.$1, body.$2)));
      } catch (_) {
        break;
      }
      if (j is! Map<String, dynamic>) break;
      if (!headOk) {
        // Only this project's head in a version this build reads opens the log; anything else ends it.
        if (j['k'] != 'head' || j[format] != version || j['project'] != id) break;
        headOk = true;
      } else {
        final r = _revision(j);
        if (r == null || (revisions.isNotEmpty && r.seq <= revisions.last.seq)) break;
        revisions.add(r);
        final state = j['state'];
        if (state is Map<String, dynamic> && r.seq > after) lastState = (r.seq, state);
      }
      pos = valid = end;
    }
    return LogScan(valid, headOk, revisions, lastState);
  }

  /// The record starting at [pos]: its JSON's byte range and where the next starts; null when it isn't whole and
  /// sound.
  static ((int, int), int)? _next(Uint8List b, int pos) {
    var i = pos, length = 0;
    while (i < b.length && i - pos < 10 && b[i] >= 0x30 && b[i] <= 0x39) {
      length = length * 10 + b[i] - 0x30;
      i++;
    }
    if (i == pos || i >= b.length || b[i] != 0x3A || length > maxRecordBytes) return null;
    i++;
    if (i + 9 > b.length || b[i + 8] != 0x3A) return null;
    final crc = int.tryParse(ascii.decode(b.sublist(i, i + 8), allowInvalid: true), radix: 16);
    i += 9;
    final end = i + length;
    if (crc == null || end + 1 > b.length || b[end] != 0x0A || crc32(b, i, end) != crc) return null;
    return ((i, end), end + 1);
  }

  static Revision? _revision(Map<String, dynamic> j) {
    final seq = j['seq'], at = j['at'], kind = j['kind'], by = j['by'], label = j['label'];
    if (j['k'] != 'rev' || seq is! int || seq < 1 || at is! int || kind is! String || kind.length > maxKind) return null;
    if (by != null && (by is! String || by.length > maxAuthor)) return null;
    if (label != null && (label is! String || label.length > maxLabel)) return null;
    final DateTime when;
    try {
      when = DateTime.fromMillisecondsSinceEpoch(at, isUtc: true);
    } catch (_) {
      return null;
    }
    return Revision(seq, when, kind, author: by as String?, label: label as String?);
  }

  /// A compacted copy of a log read as [scan]: the head, the newest [maxRevisions] revisions' details, and the
  /// project state only of the newest revision after [saved] (the project file already holds every one up to it).
  static Uint8List compact(Uint8List bytes, String id, int saved) {
    final s = scan(bytes, id, after: saved);
    final out = BytesBuilder(copy: false)..add(frame(headJson(id)));
    final keep = s.revisions.length > maxRevisions ? s.revisions.sublist(s.revisions.length - maxRevisions) : s.revisions;
    for (final r in keep) {
      final state = s.lastState;
      out.add(frame(revisionJson(r.seq, r.at, r.kind,
          author: r.author, label: r.label, state: state != null && state.$1 == r.seq ? jsonEncode(state.$2) : null)));
    }
    return out.takeBytes();
  }

  // ---------- checkpoints ----------

  /// How often activity makes an automatic checkpoint.
  static const autoCheckpointEvery = Duration(minutes: 5);

  /// The checkpoints to delete of [points] (id, when made, kind) once one more was made, at [now]: manual ones
  /// (and those made before an update or a restore) beyond the newest [keep]; automatic ones (and those at a
  /// session's start or end) thinned by age: every one from the last hour, then the newest of each hour for a day,
  /// then the newest of each day for 30 days, and none older.
  static Set<String> checkpointsToDrop(List<(String, DateTime, CheckpointKind)> points,
      {required int keep, required DateTime now}) {
    final drop = <String>{};
    final sorted = [...points]..sort((a, b) => b.$2.compareTo(a.$2));
    var counted = 0;
    final hours = <int>{}, days = <int>{};
    for (final (id, at, kind) in sorted) {
      if (!kind.thinned) {
        if (++counted > keep.clamp(1, 100)) drop.add(id);
        continue;
      }
      final age = now.difference(at);
      final ms = at.toUtc().millisecondsSinceEpoch;
      if (age <= const Duration(hours: 1)) continue;
      if (age <= const Duration(days: 1)) {
        if (!hours.add(ms ~/ Duration.millisecondsPerHour)) drop.add(id);
        continue;
      }
      if (age <= const Duration(days: 30)) {
        if (!days.add(ms ~/ Duration.millisecondsPerDay)) drop.add(id);
        continue;
      }
      drop.add(id);
    }
    return drop;
  }
}

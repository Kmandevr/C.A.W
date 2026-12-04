// The revision log's framing, reading (torn tails, CRC mismatches, foreign heads) and checkpoint thinning.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:caw/model/revision_log.dart';

Uint8List _log(String id, List<String> records) {
  final b = BytesBuilder()..add(RevisionLog.frame(RevisionLog.headJson(id)));
  for (final r in records) {
    b.add(RevisionLog.frame(r));
  }
  return b.takeBytes();
}

String _rev(int seq, {Map<String, Object?>? state, String kind = RevisionLog.edit}) => RevisionLog.revisionJson(
    seq, DateTime.utc(2026, 12, 3, 10, 0, seq), kind, author: 'me', state: state == null ? null : jsonEncode(state));

void main() {
  test('CRC-32 matches the standard check value', () {
    expect(RevisionLog.crc32(ascii.encode('123456789')), 0xCBF43926);
  });

  test('records frame as length:crc:json lines and read back in order', () {
    final bytes = _log('p', [_rev(1, state: {'id': 'p', 'bpm': 120}), _rev(2), _rev(3, state: {'id': 'p', 'bpm': 90})]);
    final text = utf8.decode(bytes);
    expect(text.split('\n').where((l) => l.isNotEmpty), hasLength(4));
    expect(RegExp(r'^\d+:[0-9a-f]{8}:\{').hasMatch(text), isTrue);
    final s = RevisionLog.scan(bytes, 'p');
    expect(s.headOk, isTrue);
    expect(s.validBytes, bytes.length);
    expect([for (final r in s.revisions) r.seq], [1, 2, 3]);
    expect(s.revisions.first.author, 'me');
    expect(s.lastState?.$1, 3);
    expect(s.lastState?.$2['bpm'], 90);
    expect(RevisionLog.scan(bytes, 'p', after: 3).lastState, isNull, reason: 'states up to the saved one are not needed');
  });

  test('a torn tail is cut at the last whole record', () {
    final whole = _log('p', [_rev(1, state: {'id': 'p'}), _rev(2, state: {'id': 'p', 'bpm': 100})]);
    final good = RevisionLog.scan(_log('p', [_rev(1, state: {'id': 'p'})]), 'p').validBytes;
    for (final cut in [whole.length - 1, whole.length - 5, good + 3, good + 1]) {
      final s = RevisionLog.scan(Uint8List.sublistView(whole, 0, cut), 'p');
      expect(s.validBytes, good, reason: 'cut at $cut');
      expect(s.lastSeq, 1);
      expect(s.lastState?.$1, 1);
    }
  });

  test('a CRC mismatch ends the log there, keeping what came before', () {
    final bytes = _log('p', [_rev(1), _rev(2, state: {'id': 'p', 'bpm': 1}), _rev(3)]);
    final second = RevisionLog.scan(_log('p', [_rev(1)]), 'p').validBytes;
    // Flip one byte inside the second record's JSON.
    final damaged = Uint8List.fromList(bytes);
    final at = utf8.decode(bytes).indexOf('"bpm":1');
    damaged[at + 6] = 0x32;
    final s = RevisionLog.scan(damaged, 'p');
    expect(s.validBytes, second);
    expect(s.lastSeq, 1);
    expect(s.lastState, isNull);
  });

  test('another project\'s or a newer version\'s log, junk and out-of-order seqs are not trusted', () {
    expect(RevisionLog.scan(_log('other', [_rev(1)]), 'p').headOk, isFalse);
    final newer = BytesBuilder()
      ..add(RevisionLog.frame(jsonEncode({'k': 'head', RevisionLog.format: 2, 'project': 'p'})))
      ..add(RevisionLog.frame(_rev(1)));
    expect(RevisionLog.scan(newer.takeBytes(), 'p').revisions, isEmpty);
    expect(RevisionLog.scan(Uint8List.fromList(utf8.encode('garbage\n' * 10)), 'p').validBytes, 0);
    expect(RevisionLog.scan(Uint8List.fromList(utf8.encode('99999999999:00000000:{}\n')), 'p').validBytes, 0);
    final backwards = RevisionLog.scan(_log('p', [_rev(2), _rev(1), _rev(3)]), 'p');
    expect([for (final r in backwards.revisions) r.seq], [2]);
    final badRecord = RevisionLog.scan(_log('p', [_rev(1), jsonEncode({'k': 'rev', 'seq': 'x'})]), 'p');
    expect(badRecord.lastSeq, 1);
  });

  test('a project at the size limit still fits in a record with its details; a bigger one is kept without its state', () {
    String state(int bytes) {
      const head = '{"id":"p","pad":"', tail = '"}';
      return '$head${'x' * (bytes - head.length - tail.length)}$tail';
    }
    final biggest = state(RevisionLog.maxStateBytes);
    final record = RevisionLog.revisionRecord(1, DateTime.utc(2026), RevisionLog.edit,
        author: 'a' * RevisionLog.maxAuthor, label: '\u0001' * RevisionLog.maxLabel, state: biggest);
    final b = BytesBuilder()..add(RevisionLog.frame(RevisionLog.headJson('p')))..add(record);
    expect(RevisionLog.scan(b.takeBytes(), 'p').lastState?.$1, 1);
    final over = RevisionLog.revisionRecord(2, DateTime.utc(2026), RevisionLog.edit, state: state(RevisionLog.maxRecordBytes));
    final c = BytesBuilder()..add(RevisionLog.frame(RevisionLog.headJson('p')))..add(over)..add(RevisionLog.frame(_rev(3)));
    final s = RevisionLog.scan(c.takeBytes(), 'p');
    expect([for (final r in s.revisions) r.seq], [2, 3], reason: 'the revision is kept, and the log goes on after it');
    expect(s.lastState, isNull);
  });

  test('compaction keeps every revision\'s details and only the newest unsaved state', () {
    final bytes = _log('p', [
      for (var i = 1; i <= 5; i++) _rev(i, state: {'id': 'p', 'bpm': 100 + i}),
    ]);
    final small = RevisionLog.compact(bytes, 'p', 3);
    final s = RevisionLog.scan(small, 'p');
    expect([for (final r in s.revisions) r.seq], [1, 2, 3, 4, 5]);
    expect(s.lastState?.$2['bpm'], 105);
    expect(utf8.decode(small).split('"state"'), hasLength(2), reason: 'one state left');
    expect(RevisionLog.scan(RevisionLog.compact(bytes, 'p', 5), 'p').lastState, isNull);
  });

  test('checkpoint kinds round-trip through their codes', () {
    for (final k in CheckpointKind.values) {
      expect(CheckpointKind.fromCode(k.code), k);
      expect(CheckpointKind.fromCode(k.label), k);
    }
    expect(CheckpointKind.fromCode(null), CheckpointKind.manual);
    expect(CheckpointKind.fromCode('nonsense'), CheckpointKind.manual);
  });

  test('thinning keeps manual ones by count and automatic ones by age', () {
    final now = DateTime.utc(2026, 12, 3, 12);
    final points = <(String, DateTime, CheckpointKind)>[
      for (var i = 0; i < 5; i++) ('m$i', now.subtract(Duration(days: 40 + i)), CheckpointKind.manual),
      ('r', now.subtract(const Duration(days: 50)), CheckpointKind.preRestore),
      // The last hour: all kept.
      for (var m = 0; m < 60; m += 5) ('a$m', now.subtract(Duration(minutes: m)), CheckpointKind.auto),
      // Two in one hour two hours ago: the newer stays.
      ('h1', DateTime.utc(2026, 12, 3, 9, 50), CheckpointKind.auto),
      ('h2', DateTime.utc(2026, 12, 3, 9, 10), CheckpointKind.sessionStart),
      // Two on one day a week ago: the newer stays.
      ('d1', DateTime.utc(2026, 11, 26, 20), CheckpointKind.auto),
      ('d2', DateTime.utc(2026, 11, 26, 8), CheckpointKind.sessionEnd),
      // Older than 30 days: gone.
      ('old', now.subtract(const Duration(days: 31)), CheckpointKind.auto),
    ];
    final drop = RevisionLog.checkpointsToDrop(points, keep: 3, now: now);
    expect(drop, {'m3', 'm4', 'r', 'h2', 'd2', 'old'});
  });
}

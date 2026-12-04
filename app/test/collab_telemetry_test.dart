// Anonymous collaboration telemetry (owner, 2026-12-03): what the collaboration layer counts, that it goes out only
// in the daily report while telemetry is on, only in fields the relay accepts, and that nothing identifying (ids,
// addresses, names, song data) can be in the payload.
import 'dart:convert';

import 'package:caw/model/telemetry/collab_stats.dart';
import 'package:caw/model/telemetry/day_stats.dart';
import 'package:caw/model/telemetry/telemetry.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_services/telemetry/report_schema.dart';
import 'package:flutter_test/flutter_test.dart';

import 'collab_client_sync_test.dart' show client, join;
import 'collab_host_fixture.dart';
import 'telemetry_test.dart' show Rig;

/// A secret-looking id, address and name that must never reach a report.
const _leaks = ['192.168.7.9', 'Kims Laptop', 'secret-song', 'kim', 'sess-', 'tok-'];

void main() {
  useTestFloor();

  group('the collaboration layer counts, with codes from fixed lists', () {
    test('a join, a lost connection and a rejoin', () async {
      final rig = HostRig();
      final c = client(rig, 'kim');
      final sink = CollabDayStats();
      c.diagnostics = TelemetryCollabSink(() => sink);
      final link = await join(rig, c);
      expect(sink.joined, 1);
      expect(sink.reconnects, 0);
      rig.net.hangUp(link.conn);
      c.closed(link, 'Kims Laptop dropped 192.168.7.9');
      expect(sink.drops, {'lost': 1}, reason: 'the reason text is never kept');
      await join(rig, c);
      expect(sink.joined, 1);
      expect(sink.reconnects, 1);
    });

    test('an idle drop and a malformed message', () async {
      final rig = HostRig();
      final c = client(rig, 'kim');
      final sink = CollabDayStats();
      c.diagnostics = TelemetryCollabSink(() => sink);
      final link = await join(rig, c);
      c.closed(link, 'the host went quiet');
      expect(sink.drops, {'idle': 1});
      final again = await join(rig, c);
      c.receiveText('{"not":"a message"}', again);
      expect(sink.syncFailures['malformed'], greaterThanOrEqualTo(1));
    });

    test('a diagnostics sink that throws never reaches the collaboration code', () async {
      final rig = HostRig();
      final c = client(rig, 'kim')..diagnostics = _Throwing();
      await join(rig, c);
      expect(c.joined && c.hasState, isTrue);
    });

    test('latency lands in five buckets, codes outside the lists in "other"', () {
      final s = CollabDayStats();
      for (final ms in [0, 49, 50, 149, 150, 399, 400, 999, 1000, 60000]) {
        s.addLatency(ms);
      }
      s.addLatency(-5);
      expect(s.latency, [2, 2, 2, 2, 2]);
      s
        ..joinFailed('Kims Laptop')
        ..joinFailed('unreachable')
        ..dropped('x')
        ..syncFailed('diverged');
      expect(s.joinFailures, {'other': 1, 'unreachable': 1});
      expect(s.drops, {'other': 1});
      expect(s.syncFailures, {'diverged': 1});
    });
  });

  group('the report', () {
    test('has no collab block until something happened, and keeps the day across a restart', () async {
      final rig = Rig();
      await rig.ready();
      await rig.use();
      expect((await rig.t.previewToday())!['collab'], isNull);
      final d = rig.t.collabDiagnostics;
      d
        ..sessionHosted()
        ..sessionJoined()
        ..reconnected()
        ..latency(80)
        ..joinFailed('refused')
        ..dropped('lost')
        ..syncFailed('join_timeout');
      final c = (await rig.t.previewToday())!['collab'] as Map;
      expect(c, {
        'sessions': {'hosted': 1, 'joined': 1},
        'reconnects': 1,
        'latencyMs': [0, 1, 0, 0, 0],
        'joinFailures': {'refused': 1},
        'drops': {'lost': 1},
        'syncFailures': {'join_timeout': 1},
      });
      final back = DayStats.fromJson(jsonDecode(jsonEncode(rig.t.today!.toJson())));
      expect(back!.collab.report(), c);
    });

    test('counts nothing while telemetry is off', () async {
      final rig = Rig();
      await rig.ready();
      await rig.t.setEnabled(false);
      rig.t.collabDiagnostics.sessionHosted();
      expect(rig.t.today?.collab.hosted ?? 0, 0);
    });

    test('goes in the daily report that is sent, with nothing identifying in it', () async {
      final rig = Rig();
      await rig.ready();
      await rig.use();
      rig.t.collabDiagnostics
        ..sessionJoined()
        ..latency(120)
        ..joinFailed('Kims Laptop at 192.168.7.9')
        ..dropped('tok-123')
        ..syncFailed('secret-song');
      await rig.nextDay();
      await rig.t.tick(seconds: 60, foreground: true);
      await rig.t.pump();
      final sent = rig.http.reportBodies.where((b) => b['kind'] == 'daily').toList();
      expect(sent, isNotEmpty);
      final collab = sent.first['collab'] as Map;
      expect(collab.keys.toSet(), {'sessions', 'reconnects', 'latencyMs', 'joinFailures', 'drops', 'syncFailures'});
      expect(collab['joinFailures'], {'other': 1});
      final text = jsonEncode(collab);
      for (final leak in _leaks) {
        expect(text.contains(leak), isFalse, reason: leak);
      }
    });

    test('is not repeated in a Benchmark run\'s report', () async {
      final rig = Rig();
      await rig.ready();
      rig.t.collabDiagnostics.sessionJoined();
      final r = await rig.t.buildReport(rig.t.today!, receipt: '1' * 32, deleteHash: '2' * 64, kind: ReportKind.stress);
      expect(r['collab'], isNull);
    });
  });

  group('the allow-list', () {
    final allow = TelemetryAllowList(isBuiltin: (_) => false);

    Map<String, Object?> clean(Object? collab) =>
        (allow.report({'schema': 1, 'collab': collab}) as Map).cast<String, Object?>();

    test('drops unknown fields and ids, folds unknown codes into "other", bounds the numbers', () {
      final r = clean({
        'sessions': {'hosted': 1, 'joined': 2, 'sessionId': 'sess-1'},
        'members': ['kim'],
        'host': '192.168.7.9',
        'reconnects': 3,
        'latencyMs': [1, 2, 3, 4, 5],
        'joinFailures': {'unreachable': 2, '192.168.7.9': 1},
        'drops': {'idle': 1},
        'syncFailures': {'Kims Laptop': 4},
      });
      expect(r['collab'], {
        'sessions': {'hosted': 1, 'joined': 2},
        'reconnects': 3,
        'latencyMs': [1, 2, 3, 4, 5],
        'joinFailures': {'unreachable': 2, 'other': 1},
        'drops': {'idle': 1},
        'syncFailures': {'other': 4},
      });
    });

    test('rejects out-of-range numbers, wrong-length latency and wrong types', () {
      final r = clean({'sessions': {'hosted': 5000, 'joined': -1}, 'reconnects': '3', 'latencyMs': [1, 2, 3]});
      expect(r['collab'], <String, Object?>{'sessions': <String, Object?>{}});
    });
  });
}

class _Throwing extends CollabDiagnostics {
  @override
  void sessionJoined() => throw StateError('boom');
  @override
  void reconnected() => throw StateError('boom');
}

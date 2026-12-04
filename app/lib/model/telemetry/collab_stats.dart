// The day's anonymous live-collaboration counts (owner, 2026-12-03): session counts, reconnects, bucketed ping
// latency and fixed-list failure codes. Nothing about the song, and no session, member or device id, address, name
// or time: PLAN.md's `collab` in Kmandevr/C.A.W-Telemetry is the contract, docs/decisions.md its copy here.
import 'package:caw_collab/caw_collab.dart';
import 'package:caw_services/telemetry/report_schema.dart';

/// Ping round-trip buckets, in ms: under 50, 50-149, 150-399, 400-999, 1000 and over.
const collabLatencyBounds = [50, 150, 400, 1000];


class CollabDayStats {
  int hosted = 0, joined = 0, reconnects = 0;
  final List<int> latency = List.filled(5, 0);
  final Map<String, int> joinFailures = {}, drops = {}, syncFailures = {};

  bool get empty =>
      hosted == 0 && joined == 0 && reconnects == 0 && latency.every((n) => n == 0) && joinFailures.isEmpty &&
      drops.isEmpty && syncFailures.isEmpty;

  static void _count(Map<String, int> into, Set<String> allowed, String code) {
    final key = allowed.contains(code) ? code : 'other';
    into[key] = (into[key] ?? 0) + 1;
  }

  void addLatency(int ms) {
    if (ms < 0) return;
    var i = 0;
    while (i < collabLatencyBounds.length && ms >= collabLatencyBounds[i]) {
      i++;
    }
    latency[i]++;
  }

  void joinFailed(String code) => _count(joinFailures, collabJoinFailureCodes, code);
  void dropped(String code) => _count(drops, collabDropCodes, code);
  void syncFailed(String code) => _count(syncFailures, collabSyncFailureCodes, code);

  /// The report's `collab`; null when nothing happened that day.
  Map<String, Object?>? report() => empty
      ? null
      : {
          'sessions': {'hosted': hosted, 'joined': joined},
          'reconnects': reconnects,
          'latencyMs': List.of(latency),
          'joinFailures': Map.of(joinFailures),
          'drops': Map.of(drops),
          'syncFailures': Map.of(syncFailures),
        };

Map<String, Object?> toJson() => {
        'hosted': hosted, 'joined': joined, 'reconnects': reconnects, 'latency': latency,
        'joinFailures': joinFailures, 'drops': drops, 'syncFailures': syncFailures,
      };

  static CollabDayStats fromJson(Object? j) {
    final s = CollabDayStats();
    if (j is! Map) return s;
    int n(Object? v) => v is num && v.isFinite ? v.toInt().clamp(0, 1000000) : 0;
    s
      ..hosted = n(j['hosted'])
      ..joined = n(j['joined'])
      ..reconnects = n(j['reconnects']);
    if (j['latency'] case final List l when l.length == s.latency.length) {
      for (var i = 0; i < l.length; i++) {
        s.latency[i] = n(l[i]);
      }
    }
    for (final (key, into, allowed) in [
      ('joinFailures', s.joinFailures, collabJoinFailureCodes),
      ('drops', s.drops, collabDropCodes),
      ('syncFailures', s.syncFailures, collabSyncFailureCodes),
    ]) {
      if (j[key] case final Map m) {
        for (final e in m.entries) {
          if (e.key is String && allowed.contains(e.key)) into[e.key as String] = n(e.value);
        }
      }
    }
    return s;
  }
}

/// Feeds the collaboration layer's counts into today's [CollabDayStats], or nowhere while telemetry is off.
class TelemetryCollabSink extends CollabDiagnostics {
  const TelemetryCollabSink(this._today);

  /// Today's counts, or null when telemetry is off or not yet accepted.
  final CollabDayStats? Function() _today;

  @override
  void sessionHosted() => _today()?.hosted++;
  @override
  void sessionJoined() => _today()?.joined++;
  @override
  void reconnected() => _today()?.reconnects++;
  @override
  void latency(int ms) => _today()?.addLatency(ms);
  @override
  void joinFailed(String code) => _today()?.joinFailed(code);
  @override
  void dropped(String code) => _today()?.dropped(code);
  @override
  void syncFailed(String code) => _today()?.syncFailed(code);
}

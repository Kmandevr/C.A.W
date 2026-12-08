// Seamless path switching, the member's side: a few small probes a minute to each of the host's candidates (and at
// once after a network change) for round-trip time and loss, a choice with hysteresis so a member does not flap
// between paths, and the host's announcement of its changed candidates over live links.
//
// The move itself is make-before-break (`NetClientLink.connect` to the new candidate with the same SyncClient):
// the new connection finishes its pinned TLS handshake and signed join before the old one is touched, the
// client's hello then resumes after its last confirmed seq, the host core moves the member to the newest
// connection (the older is refused as `replaced`), and unacked ops are sent again and deduplicated by clientSeq.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'address.dart';
import 'invite.dart';
import 'join.dart';

// -----------------------------------------------------------------------------------------------------------------
// The host's candidate announcement

/// The transport message type of a candidate announcement; session messages never use it.
const String netCandidatesType = 'net_candidates';

/// The host's current candidates, sent to each welcomed member before the host's paths change.
String netCandidatesMessage(List<InviteCandidate> candidates) => jsonEncode({
      't': netCandidatesType,
      'v': netProtocolVersion,
      'c': [for (final c in candidates.take(InviteLink.maxCandidates)) c.encode()],
    });

/// Whether [text] (a message from the host after admission) is a candidate announcement, cheaply, before parsing.
bool isNetCandidatesMessage(String text) => text.startsWith('{"t":"$netCandidatesType"');

/// The candidates in an announcement from untrusted [text], or null when malformed (over 4096 characters, more than
/// [InviteLink.maxCandidates], a malformed candidate, or none this build knows). Unknown kinds are skipped.
List<InviteCandidate>? parseNetCandidates(String text) {
  final m = decodeNetMessage(text);
  if (m == null || m['t'] != netCandidatesType) return null;
  final list = m['c'];
  if (list is! List || list.isEmpty || list.length > InviteLink.maxCandidates) return null;
  final out = <InviteCandidate>[];
  for (final e in list) {
    if (e is! String) return null;
    final c = InviteCandidate.tryParse(e);
    if (c == InviteCandidate.unknownKind) continue;
    if (c is! InviteCandidate) return null;
    if (!out.contains(c)) out.add(c);
  }
  return out.isEmpty ? null : out;
}

/// Whether [a] is a unicast address a member may be sent to: not unspecified, multicast, broadcast, loopback,
/// link-local, 0/8 or 240/4.
bool _routableUnicast(InternetAddress a) {
  final b = a.rawAddress;
  if (a.isLoopback || a.isLinkLocal || a.isMulticast || b.every((x) => x == 0)) return false;
  if (b.length == 4) return b[0] != 0 && b[0] < 240;
  final mapped = b.sublist(0, 10).every((x) => x == 0) && b[10] == 0xff && b[11] == 0xff;
  return !mapped; // an IPv4-mapped literal is announced as plain IPv4 or not at all
}

/// The announced [candidates] a member may use, so a host can't make its members connect anywhere (security
/// review, 2026-12-08): IP literals only (no DNS names), never loopback, link-local, multicast or unspecified ones;
/// only on [ports] (those the invite or the typed address named); `lan` only for a private literal inside one of
/// the member's own networks [local]; `v6` only for a public IPv6 literal; `ext` and `relay` only for public ones.
List<InviteCandidate> filterAnnouncedCandidates(List<InviteCandidate> candidates,
    {required Set<int> ports, required List<NetPrefix> local}) {
  final out = <InviteCandidate>[];
  for (final c in candidates) {
    final a = InternetAddress.tryParse(c.host);
    if (a == null || !_routableUnicast(a) || !ports.contains(c.port)) continue;
    final cls = netAddressClass(a, local: local);
    final ok = switch (c.kind) {
      InviteCandidateKind.lan => cls == NetAddressClass.private && local.any((p) => p.contains(a)),
      InviteCandidateKind.v6 => a.type == InternetAddressType.IPv6 && cls == NetAddressClass.public,
      InviteCandidateKind.ext || InviteCandidateKind.relay => cls == NetAddressClass.public,
    };
    if (ok && !out.contains(c)) out.add(c);
  }
  return out;
}

/// This device's own networks, for [filterAnnouncedCandidates]: each private IPv4 address's subnet (its prefix
/// length as `dart:io` reports it) and each unique local IPv6 address's ([NetPrefix.ofInterface]).
Future<List<NetPrefix>> localNetworks() async {
  try {
    final out = <NetPrefix>[];
    for (final i in await NetworkInterface.list(includeLoopback: false, type: InternetAddressType.any)) {
      for (final a in i.addresses) {
        if (a.type == InternetAddressType.IPv4 && netAddressClass(a) == NetAddressClass.private && !a.isLinkLocal) {
          out.add(NetPrefix(a.rawAddress, a.prefixLength));
        } else if (isUniqueLocal(a)) {
          out.add(NetPrefix.ofInterface(a, a.prefixLength));
        }
      }
    }
    return out;
  } on Object {
    return const [];
  }
}

// -----------------------------------------------------------------------------------------------------------------
// Probing

/// Measures one path: the time to reach [candidate], or null when it did not answer.
abstract interface class PathProber {
  Future<Duration?> probe(InviteCandidate candidate);
}

/// A TCP connection to the candidate, closed as soon as it opens: the handshake's round trip, a few dozen bytes, and
/// no TLS work on either side. It shows reachability and latency, not the host's identity (the move itself pins).
class TcpPathProber implements PathProber {
  const TcpPathProber({this.timeout = const Duration(seconds: 3)});
  final Duration timeout;

  @override
  Future<Duration?> probe(InviteCandidate candidate) async {
    final watch = Stopwatch()..start();
    try {
      final s = await RawSocket.connect(candidate.host, candidate.port, timeout: timeout);
      final took = watch.elapsed;
      await s.close();
      return took;
    } on Object {
      return null;
    }
  }
}

/// One path's recent quality: smoothed round-trip time and loss.
class PathStats {
  /// Round-trip time, smoothed (RFC 6298's 1/8 gain); null before the first answer.
  double? rttMs;

  /// The share of recent probes lost, smoothed by [lossGain] (0 to 1).
  double loss = 0;
  int samples = 0;
  int lastAt = 0;

  static const rttGain = 0.125, lossGain = 0.25;

  void record(Duration? rtt, int now) {
    samples++;
    lastAt = now;
    if (rtt == null) {
      loss += (1 - loss) * lossGain;
      return;
    }
    loss -= loss * lossGain;
    final ms = rtt.inMicroseconds / 1000;
    rttMs = rttMs == null ? ms : rttMs! + (ms - rttMs!) * rttGain;
  }

  @override
  String toString() => 'PathStats(rtt ${rttMs?.toStringAsFixed(1)} ms, loss ${(loss * 100).toStringAsFixed(0)}%, n $samples)';
}

/// When a path is worth moving to. Assumption: every number here is this package's own choice, small enough that
/// probing costs a few hundred bytes a minute per candidate.
class PathSwitchPolicy {
  const PathSwitchPolicy({
    this.probeInterval = const Duration(seconds: 20),
    this.minSamples = 3,
    this.betterRatio = 0.7,
    this.minGainMs = 15,
    this.maxLoss = 0.1,
    this.degradedLoss = 0.5,
    this.holdDown = const Duration(seconds: 60),
    this.failedBackoff = const Duration(minutes: 1),
    this.maxFailedBackoff = const Duration(minutes: 30),
  });

  /// How often each candidate is probed (three a minute by default).
  final Duration probeInterval;

  /// Probes a path needs before it can be chosen.
  final int minSamples;

  /// A candidate is clearly better when its round trip is at most [betterRatio] of the live path's and at least
  /// [minGainMs] shorter, with loss at most [maxLoss].
  final double betterRatio;
  final double minGainMs;
  final double maxLoss;

  /// The live path counts as degraded from this smoothed loss (or when the live link reports itself lost): then
  /// any candidate with loss at most [maxLoss] is better.
  final double degradedLoss;

  /// No move sooner than this after the last one, unless the live path is degraded.
  final Duration holdDown;

  /// A candidate a move to failed is not chosen again for [failedBackoff], doubling with each further failure up
  /// to [maxFailedBackoff].
  final Duration failedBackoff;
  final Duration maxFailedBackoff;
}

/// Watches the host's candidates while a member is connected through [current] and says when to move. It never
/// moves anything itself: [onBetter] is called with the candidate to move to, and the caller calls [moved] once
/// the new connection is up (or does nothing when the move failed).
class PathMonitor {
  PathMonitor({
    required List<InviteCandidate> candidates,
    required InviteCandidate current,
    this.prober = const TcpPathProber(),
    this.policy = const PathSwitchPolicy(),
    int Function()? clock,
  }) : _clock = clock ?? _wall {
    _current = current;
    setCandidates(candidates);
  }

  final PathProber prober;
  final PathSwitchPolicy policy;
  final int Function() _clock;
  static int _wall() => DateTime.now().millisecondsSinceEpoch;

  late InviteCandidate _current;
  var _candidates = <InviteCandidate>[];
  final _stats = <InviteCandidate, PathStats>{};
  Timer? _timer;
  bool _probing = false, _liveLost = false;
  int _lastMove = -1 << 52;
  final _failed = <InviteCandidate, ({int until, int count})>{};

  /// Called when a candidate is clearly better than the live path.
  void Function(InviteCandidate better)? onBetter;

  InviteCandidate get current => _current;
  List<InviteCandidate> get candidates => List.unmodifiable(_candidates);

  /// Each candidate's quality as probed so far.
  Map<InviteCandidate, PathStats> get stats => Map.unmodifiable(_stats);

  /// Replaces the candidates (the host announced new ones); the live path is kept whether or not it is listed.
  void setCandidates(List<InviteCandidate> candidates) {
    _candidates = [...candidates.take(InviteLink.maxCandidates)];
    _stats.removeWhere((c, _) => c != _current && !_candidates.contains(c));
    _failed.removeWhere((c, _) => !_candidates.contains(c));
  }

  /// Starts probing every [PathSwitchPolicy.probeInterval].
  void start() {
    _timer ??= Timer.periodic(policy.probeInterval, (_) => unawaited(probeNow()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// The network changed (another Wi-Fi, Wi-Fi to mobile data): probe at once.
  Future<void> networkChanged() => probeNow();

  /// The live link reports that it stopped answering: any working candidate is better.
  void liveDegraded() {
    _liveLost = true;
    unawaited(probeNow());
  }

  /// A move to [to] failed: it is left out for a while ([PathSwitchPolicy.failedBackoff]).
  void failed(InviteCandidate to) {
    final count = (_failed[to]?.count ?? 0) + 1;
    final base = policy.failedBackoff.inMilliseconds;
    final ms = (base * (1 << (count - 1).clamp(0, 20))).clamp(base, policy.maxFailedBackoff.inMilliseconds);
    _failed[to] = (until: _clock() + ms, count: count);
  }

  /// Whether [c] is backing off after a failed move.
  bool backingOff(InviteCandidate c) => (_failed[c]?.until ?? 0) > _clock();

  /// The move to [to] is done.
  void moved(InviteCandidate to) {
    _failed.remove(to);
    _current = to;
    _liveLost = false;
    _lastMove = _clock();
  }

  /// One probe to each candidate (the live one too, so they compare like with like), then a decision.
  Future<void> probeNow() async {
    if (_probing) return;
    _probing = true;
    try {
      final targets = {..._candidates, _current}.toList();
      final results = await Future.wait([for (final c in targets) prober.probe(c)]);
      final now = _clock();
      for (var i = 0; i < targets.length; i++) {
        (_stats[targets[i]] ??= PathStats()).record(results[i], now);
      }
    } finally {
      _probing = false;
    }
    final b = better();
    if (b != null) onBetter?.call(b);
  }

  /// The candidate to move to now, or null to stay ([PathSwitchPolicy]).
  InviteCandidate? better() {
    final live = _stats[_current];
    final degraded = _liveLost || (live != null && live.samples >= policy.minSamples && live.loss >= policy.degradedLoss);
    if (!degraded && _clock() - _lastMove < policy.holdDown.inMilliseconds) return null;
    InviteCandidate? best;
    double? bestRtt;
    for (final c in _candidates) {
      if (c == _current || backingOff(c)) continue;
      final s = _stats[c];
      if (s == null || s.samples < policy.minSamples || s.rttMs == null || s.loss > policy.maxLoss) continue;
      if (bestRtt == null || s.rttMs! < bestRtt) {
        best = c;
        bestRtt = s.rttMs;
      }
    }
    if (best == null) return null;
    if (degraded) return best;
    final liveRtt = live?.rttMs;
    if (liveRtt == null || live!.samples < policy.minSamples) return null;
    return bestRtt! <= liveRtt * policy.betterRatio && liveRtt - bestRtt >= policy.minGainMs ? best : null;
  }
}

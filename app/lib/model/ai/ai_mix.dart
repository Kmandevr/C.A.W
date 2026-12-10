// Levelling, mastering and the mix check for AI clients (caw_level, caw_master, caw_mix_check): each renders the mix
// and its tracks in one engine pass, measures them off the UI isolate (lib/model/ai/ai_render.dart's meter), plans
// the faders or the master chain on a copy of the project, measures the copy again, and returns a compact report with
// the edit for the connector to make (one undoable edit, checked like any other).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart';

import '../collab/project_tree.dart';
import '../project.dart';
import '../song_export.dart' show SongRenderStarter;
import 'ai_render.dart';
import 'ai_studio_render.dart';

/// The built-in components a mastering pass uses.
const kMasterEq = 'org.caw.eq', kMasterCompressor = 'org.caw.compressor', kMasterLimiter = 'org.caw.limiter';

/// Below this a track counts as silent in the span (BS.1770's absolute gate).
const double _silentLufs = -70;

double _r1(double v) => (v * 10).roundToDouble() / 10;
double _db(double gain) => gain <= 0 ? -200 : 20 * math.log(gain) / math.ln10;
double _gain(double db) => math.pow(10, db / 20).toDouble();

/// [LevelAction] on [copy], [current] its tree: each track's fader (which trims a volume lane where it has one).
void applyLevel(ProjectDoc copy, CollabTree current, LevelAction a) {
  for (final MapEntry(key: node, value: volume) in a.volumes.entries) {
    final id = current.node(node)?.fields['id'];
    final l = copy.layers.where((l) => l.id == id && current.node(node)?.kind == 'track').firstOrNull;
    if (l == null) throw ArgumentError('No track $node');
    l.volume = volume.clamp(0.0, kMaxMixGain).toDouble(); // the fader trims a volume lane: its points stay
  }
}

/// [MasterChainAction] on [copy]: each device tuned (its params set, un-bypassed) or added: a new limiter at the end,
/// any other before the chain's first limiter (else at the end), or at its own index.
void applyMasterChain(ProjectDoc copy, MasterChainAction a) {
  for (final d in a.devices) {
    final chain = copy.masterComponents;
    if (d.uid != null) {
      final use = chain.where((u) => u.uid == d.uid).firstOrNull;
      if (use == null) throw ArgumentError('The master has no device ${d.uid}');
      use
        ..params.addAll(d.params)
        ..bypass = false;
      continue;
    }
    final firstLimiter = chain.indexWhere((u) => u.id == kMasterLimiter);
    final at = d.index ?? (d.component != kMasterLimiter && firstLimiter >= 0 ? firstLimiter : chain.length);
    chain.insert(at.clamp(0, chain.length), ComponentUseDoc(d.component, Map.of(d.params)));
  }
}

/// One rendered file's measurements: integrated loudness (the engine's, else the meter's), peaks, crest, stereo,
/// octave bands and the phone-speaker view.
class _Measure {
  _Measure(this.m, this.lufs);
  final Map<String, Object?> m;
  final double? lufs;
  bool get silent => lufs == null || lufs! <= _silentLufs;
  double get truePeak => (m['truePeakDb'] as num).toDouble();
  double get peak => (m['peakDb'] as num).toDouble();
  double? get crest => (m['crestDb'] as num?)?.toDouble();
  double? get rms => (m['rmsDb'] as num?)?.toDouble();
  double? get phoneLufs => ((m['phoneSpeaker'] as Map?)?['lufs'] as num?)?.toDouble();
  Map<String, Object?>? get stereo => (m['stereo'] as Map?)?.cast<String, Object?>();
  Map<String, double> get bands => {
        for (final e in ((m['octaveBandsDb'] as Map?) ?? const {}).entries) '${e.key}': (e.value as num).toDouble(),
      };
}

/// The span and the measuring for one AI call.
class AgentMixTools {
  AgentMixTools(this.host, this.starter);
  final AgentRenderHost host;
  final SongRenderStarter starter;

  /// Whether this call has rendered again files that measured silent under the gate ([_measure]): once per call.
  bool _faintRetried = false;

  Future<RenderOutcome> run(String tool, Map<String, Object?> a) async {
    final blocked = host.renderBlocked;
    if (blocked != null) return RenderOutcome.unavailable(blocked);
    return switch (tool) {
      'caw_level' => _level(a),
      'caw_master' => _master(a),
      'caw_mix_check' => _check(a),
      'caw_audition' => runAudition(host, starter, a),
      'caw_compare' => runCompare(this, a),
      _ => throw ArgumentError('unknown tool $tool'),
    };
  }

  /// The span [a] names, the analysis default (the loop range, else the song) cut to 20 s; and a note when cut.
  (AgentRenderSpec, String?) _span(Map<String, Object?> a, ProjectDoc p, CollabTree tree) {
    final spanArgs = {for (final k in const ['start', 'end', 'length_beats', 'pre_roll_bars']) if (a[k] != null) k: a[k]};
    var spec = AgentRenderSpec.parse(spanArgs, p, tree, host.view);
    if (spanArgs.keys.every((k) => k == 'pre_roll_bars') && spec.seconds > AgentRenderLimits.analyseDefaultSeconds) {
      final end = p.stepAtSeconds(p.secondsAtStep(spec.startStep) + AgentRenderLimits.analyseDefaultSeconds);
      spec = spec.withEnd(end, AgentRenderLimits.analyseDefaultSeconds);
      return (spec, 'measured the first ${AgentRenderLimits.analyseDefaultSeconds.round()} s: pass start and end for another span');
    }
    return (spec, null);
  }

  /// Renders [p] over [spec]: the mix (key "mix") when [mix], and each of [layers] alone, then measures each file off
  /// the UI isolate. Silent files measure as silent.
  ///
  /// It waits for the engine to hold the project first, and a file that comes back exactly silent (every sample 0)
  /// while notes or audio play in it (seen right after many device adds, 2026-12-09: four tracks at -200 dB, right
  /// on a re-run) is rendered once more, then refused rather than reported as silence.
  Future<Map<String, _Measure>> _measure(ProjectDoc p, AgentRenderSpec spec, {List<String> layers = const [],
      bool mix = true, bool full = false, bool retried = false, bool thirdOctave = false, double? focusHz}) async {
    await host.engineSettled();
    final result = await _measureOnce(p, spec, layers: layers, mix: mix, full: full, thirdOctave: thirdOctave,
        focusHz: focusHz);
    final wrong = [
      for (final e in result.entries)
        if (e.value.peak <= -199)
          ...expectedSound(p, spec.startStep, spec.endStep, e.key == 'mix' ? null : e.key),
    ];
    if (wrong.isEmpty) {
      // A file that measures as silent (no loudness above -70 LUFS) while notes or audio play in it (AI tester,
      // 2026-12-09: a kick "silent" in one level call while the user played): only those files are rendered again,
      // once per call (a quiet but real track costs one more render, not one per measure), and kept as measured then.
      if (retried || _faintRetried) return result;
      final faint = [
        for (final e in result.entries)
          if (e.value.silent && expectedSound(p, spec.startStep, spec.endStep, e.key == 'mix' ? null : e.key).isNotEmpty)
            e.key,
      ];
      if (faint.isEmpty) return result;
      _faintRetried = true;
      final again = await _measureOnce(p, spec, layers: [for (final k in faint) if (k != 'mix') k],
          mix: faint.contains('mix'), full: full, thirdOctave: thirdOctave, focusHz: focusHz);
      return {...result, ...again};
    }
    if (!retried) {
      return _measure(p, spec, layers: layers, mix: mix, full: full, retried: true, thirdOctave: thirdOctave,
          focusHz: focusHz);
    }
    throw _Failed('The render came back silent twice although ${wrong.join(', ')} play in this span: the engine may '
        'be busy (playback, loading): try again in a moment');
  }

  Future<Map<String, _Measure>> _measureOnce(ProjectDoc p, AgentRenderSpec spec, {required List<String> layers,
      required bool mix, required bool full, bool thirdOctave = false, double? focusHz}) async {
    final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final dir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}caw-ai-mix-$stamp');
    await dir.create(recursive: true);
    try {
      final request = {
        ...spec.request(dir.path, 'm', host.sampleRate),
        'mix': mix,
        if (layers.isNotEmpty) 'layers': layers else 'layers': null,
      }..removeWhere((k, v) => v == null);
      final out = await starter(host.engineJson(p), jsonEncode(request)).result;
      Object? parsed;
      try {
        parsed = out == null ? null : jsonDecode(out);
      } on FormatException {
        parsed = null;
      }
      if (parsed is! Map || parsed['ok'] != true) {
        throw _Failed('The render failed: ${parsed is Map ? parsed['error'] : out ?? 'no result'}');
      }
      final files = [for (final f in (parsed['files'] as List?) ?? const []) if (f is Map && f['path'] is String) f];
      final paths = [for (final f in files) f['path'] as String];
      final skip = spec.skipFrames(p, host.sampleRate);
      final measured = await Isolate.run(() {
        for (final path in paths) {
          trimWavStart(path, skip);  // the pre-roll off first
        }
        return [
          for (final path in paths)
            analyseWavFile(path, full: full, onsets: false, thirdOctave: thirdOctave, focusHz: focusHz),
        ];
      });
      final result = <String, _Measure>{};
      for (var i = 0; i < files.length; i++) {
        final f = files[i], m = measured[i];
        final engine = f['lufs'];
        final lufs = skip == 0 && engine is num && engine > -200 ? engine.toDouble() : m.remove('measuredLufs') as double?;
        m.remove('measuredLufs');
        final key = f['kind'] == 'mix' || (layers.isEmpty && f['layer'] == null) ? 'mix' : f['layer'] as String?;
        if (key != null) result[key] = _Measure(m, lufs);
      }
      return result;
    } finally {
      await dir.delete(recursive: true).catchError((_) => dir);
    }
  }

  /// The span [a] names, as the other tools read it, for caw_compare (ai_studio_render.dart).
  (AgentRenderSpec, String?) spanOf(Map<String, Object?> a, ProjectDoc p, CollabTree tree) => _span(a, p, tree);

  /// [p] rendered over [spec] and measured in full (the mix as "mix", and each of [layers]): each file's measures and
  /// loudness, for caw_compare; [thirdOctave] and [focusHz] as [analyseWavFile] takes them.
  Future<Map<String, (Map<String, Object?>, double?)>> measureSpan(ProjectDoc p, AgentRenderSpec spec,
          {List<String> layers = const [], bool thirdOctave = false, double? focusHz}) async =>
      {
        for (final e in (await _measure(p, spec, layers: layers, full: true, thirdOctave: thirdOctave,
                focusHz: focusHz))
            .entries)
          e.key: (e.value.m, e.value.lufs),
      };

  /// Why track [id] measured as silent, as far as the project shows: muted, soloed out or at fader 0 (a level is
  /// measured as the track meets the others), else silent in the span.
  static String whySilent(ProjectDoc p, String id) {
    final l = p.layers.firstWhere((l) => l.id == id);
    if (l.mute) return 'is muted (unmute it to measure it)';
    // A track plays under a solo when it, a folder it is in, or a track inside it (a folder) is soloed.
    LayerDoc? parent(LayerDoc x) => p.layers.where((o) => o.id == x.parentId).firstOrNull;
    bool within(LayerDoc x, LayerDoc folder) {
      var at = parent(x);
      for (var depth = 0; at != null && depth < 64; depth++, at = parent(at)) {
        if (at.id == folder.id) return true;
      }
      return false;
    }
    final soloed = p.layers.where((o) => o.solo).toList();
    if (soloed.isNotEmpty && !soloed.any((o) => o.id == l.id || within(l, o) || within(o, l))) {
      return 'is soloed out (another track is soloed)';
    }
    if (l.volume <= 0) return 'has its fader at 0';
    return 'is silent in the span';
  }

  static ProjectDoc _copy(ProjectDoc p) =>
      ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);

  // ---------------------------------------------------------------------------------------------------------------

  Future<RenderOutcome> _level(Map<String, Object?> a) async {
    final p = host.project;
    final tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
    final (spec, note) = _span(a, p, tree);
    String layerOf(Object? node, String what) {
      final n = node is String ? tree.node(node) : null;
      final id = n?.fields['id'];
      final l = n?.kind == 'track' && tree.isVisible(node as String) ? p.layers.where((l) => l.id == id).firstOrNull : null;
      if (l == null) throw ArgumentError('$what: no track $node');
      if (l.isFolder) throw ArgumentError('$what: ${l.name} is a folder (level the tracks in it)');
      return l.id;
    }
    final nodeOf = {for (final t in tree.children(rootId, 'tracks')) tree.node(t)!.fields['id']: t};
    final targets = <String, ({double? lufs, double? db, String? ref})>{};
    final rawTargets = a['targets'];
    if (rawTargets != null && (rawTargets is! List || rawTargets.length > 64)) throw ArgumentError('targets is a list');
    for (final t in (rawTargets as List?) ?? const []) {
      if (t is! Map) throw ArgumentError('each target is {track, lufs} or {track, db, relative_to}');
      final layer = layerOf(t['track'], 'targets');
      final lufs = t['lufs'], db = t['db'], ref = t['relative_to'];
      if ((lufs == null) == (db == null) || (db != null) != (ref != null)) {
        throw ArgumentError('each target gives lufs, or db with relative_to');
      }
      if ((lufs != null && (lufs is! num || lufs < -60 || lufs > 0)) || (db != null && (db is! num || db.abs() > 40))) {
        throw ArgumentError('lufs is -60 to 0; db is -40 to 40');
      }
      targets[layer] = (lufs: (lufs as num?)?.toDouble(), db: (db as num?)?.toDouble(),
          ref: ref == null ? null : layerOf(ref, 'relative_to'));
    }
    final balance = a['balance'] == true;
    if (!balance && targets.isEmpty) throw ArgumentError('give targets, or balance: true');
    if (balance && targets.isNotEmpty) throw ArgumentError('give targets or balance, not both');
    final rawTracks = a['tracks'];
    if (rawTracks != null && (!balance || rawTracks is! List)) throw ArgumentError('tracks goes with balance: a list of track ids');
    final balanced = balance
        ? (rawTracks == null
            ? [for (final l in p.layers) if (!l.isFolder) l.id]
            : [for (final t in rawTracks as List) layerOf(t, 'tracks')])
        : const <String>[];
    final measured = {...targets.keys, for (final t in targets.values) ?t.ref, ...balanced}.toList();
    final before = await _measure(p, spec, layers: measured);

    // What each track should measure.
    final want = <String, double>{};
    final skipped = <String, String>{};
    final name = {for (final l in p.layers) l.id: l.name};
    if (balance) {
      final loud = [for (final id in balanced) if (!(before[id]?.silent ?? true)) before[id]!.lufs!];
      if (loud.isEmpty) return const RenderOutcome.unavailable('Every track is silent in that span');
      final mean = loud.reduce((x, y) => x + y) / loud.length;
      for (final id in balanced) {
        want[id] = mean;
      }
    }
    for (final MapEntry(key: id, value: t) in targets.entries) {
      if (t.lufs != null) want[id] = t.lufs!;
    }
    for (final MapEntry(key: id, value: t) in targets.entries) {
      if (t.ref == null) continue;
      final ref = want[t.ref] ?? before[t.ref]?.lufs;
      if (ref == null || ref <= _silentLufs) {
        skipped[id] = '${name[t.ref]} ${whySilent(p, t.ref!)}';
        continue;
      }
      want[id] = ref + t.db!;
    }
    final volumes = <String, double>{};
    for (final MapEntry(key: id, value: target) in want.entries) {
      final m = before[id], l = p.layers.firstWhere((l) => l.id == id);
      if (m == null || m.silent) {
        skipped[id] = '${name[id]} ${whySilent(p, id)}';
        continue;
      }
      if (l.volume <= 0) {
        skipped[id] = '${name[id]} has its fader at 0';
        continue;
      }
      volumes[id] = l.volume * _gain(target - m.lufs!);
    }
    if (volumes.isEmpty) return RenderOutcome.unavailable('Nothing to level: ${skipped.values.join('; ')}');

    // Measured again on a copy, and corrected once where effects after the fader made it miss.
    LevelAction action() => LevelAction({
          for (final e in volumes.entries) nodeOf[e.key]!: e.value.clamp(0.0, kMaxMixGain).toDouble(),
        });
    var copy = _copy(p);
    applyLevel(copy, tree, action());
    var after = await _measure(copy, spec, layers: volumes.keys.toList());
    final off = [
      for (final id in volumes.keys)
        if (!(after[id]?.silent ?? true) && (want[id]! - after[id]!.lufs!).abs() > 0.5 && volumes[id]! < kMaxMixGain) id,
    ];
    if (off.isNotEmpty) {
      for (final id in off) {
        volumes[id] = volumes[id]! * _gain(want[id]! - after[id]!.lufs!);
      }
      copy = _copy(p);
      applyLevel(copy, tree, action());
      after = await _measure(copy, spec, layers: volumes.keys.toList());
    }
    final rows = [
      for (final id in volumes.keys)
        [name[id], nodeOf[id], _r1(before[id]!.lufs!), _r1(want[id]!), after[id]?.lufs == null ? null : _r1(after[id]!.lufs!),
          _r1(_db(volumes[id]!.clamp(0.0, kMaxMixGain)) - _db(p.layers.firstWhere((l) => l.id == id).volume)),
          (volumes[id]!.clamp(0.0, kMaxMixGain) * 1000).round() / 1000],
    ];
    final automated = [
      for (final id in volumes.keys)
        if (p.layers.firstWhere((l) => l.id == id).automation.any((x) => x.target == 'volume' && x.points.isNotEmpty)) name[id],
    ];
    return RenderOutcome.done({
      'columns': ['track', 'id', 'before_lufs', 'target_lufs', 'after_lufs', 'change_db', 'volume'],
      'tracks': rows,
      if (before['mix']?.lufs != null) 'mix_lufs': [_r1(before['mix']!.lufs!), if (after['mix']?.lufs != null) _r1(after['mix']!.lufs!)],
      if (automated.isNotEmpty) 'automation_trimmed': automated,
      if (skipped.isNotEmpty) 'skipped': {for (final e in skipped.entries) name[e.key] ?? e.key: e.value},
      if (volumes.values.any((v) => v > kMaxMixGain)) 'note': 'a fader hit +12 dB, its most: that track stays under its target',
      'span_note': ?note,
    }, action: action(), actionLabel: balance ? 'Balance ${volumes.length} tracks' : 'Level ${volumes.length} tracks');
  }

  // ---------------------------------------------------------------------------------------------------------------

  Future<RenderOutcome> _master(Map<String, Object?> a) async {
    final p = host.project;
    final tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
    final target = a['target_lufs'] ?? -14, tp = a['true_peak_db'] ?? -1;
    if (target is! num || target < -30 || target > -5) throw ArgumentError('target_lufs is -30 to -5');
    if (tp is! num || tp < -9 || tp > 0) throw ArgumentError('true_peak_db is -9 to 0');
    final (spec, note) = _span(a, p, tree);
    final before = (await _measure(p, spec, full: true))['mix'];
    if (before == null || before.silent) return const RenderOutcome.unavailable('The mix is silent in that span');

    String? existing(String component) => p.masterComponents.where((u) => u.id == component).firstOrNull?.uid;
    final eq = existing(kMasterEq), comp = existing(kMasterCompressor), lim = existing(kMasterLimiter);
    // A gentle glue: 2:1 from a few dB over the mix's RMS, slow enough to keep the transients.
    final threshold = ((before.rms ?? -20) + 4).clamp(-40.0, -6.0).roundToDouble();
    var total = target.toDouble() - before.lufs!;
    MasterChainAction plan() {
      final down = total.clamp(-24.0, 0.0), up = total.clamp(0.0, 24.0);
      return MasterChainAction([
        AgentMasterDevice(uid: eq, component: kMasterEq, params: const {'b1_on': 1, 'b1_type': 4, 'b1_freq': 30}),
        AgentMasterDevice(uid: comp, component: kMasterCompressor, params: {
          'threshold': threshold, 'ratio': 2, 'knee': 6, 'attack': 30, 'release': 200, 'auto_release': 1,
          'auto_makeup': 0, 'makeup': 0, 'mix': 1, 'output': _r1(down.toDouble()),
        }),
        AgentMasterDevice(uid: lim, component: kMasterLimiter, params: {
          'gain': _r1(up.toDouble()), 'ceiling': tp.toDouble(), 'true_peak': 1, 'target_on': 0, 'release': 60,
          'lookahead': 1.5,
        }),
      ]);
    }
    _Measure? after;
    var renders = 0;
    for (; renders < 3; renders++) {
      final copy = _copy(p);
      applyMasterChain(copy, plan());
      after = (await _measure(copy, spec, full: true))['mix'];
      if (after == null || after.silent) break;
      final miss = target - after.lufs!;
      if (miss.abs() <= 0.5 || (miss > 0 && total >= 24) || (miss < 0 && total <= -24)) break;
      total = (total + miss).clamp(-24.0, 24.0).toDouble();
    }
    Map<String, Object?> sum(_Measure m) => {
          'lufs': _r1(m.lufs!), 'true_peak_db': _r1(m.truePeak), 'crest_db': ?m.crest == null ? null : _r1(m.crest!),
          'correlation': ?m.stereo?['correlation'],
        };
    final p2 = plan();
    final reached = after != null && !after.silent && (target - after.lufs!).abs() <= 0.5 && after.truePeak <= tp + 0.3;
    return RenderOutcome.done({
      'target': {'lufs': target, 'true_peak_db': tp},
      'before': sum(before),
      if (after != null && !after.silent) 'after': sum(after),
      'reached': reached,
      if (!reached && total >= 24) 'note': 'the limiter\'s gain is at its most (+24 dB): the mix is too quiet to reach the target',
      if (!reached && total <= -24) 'note': 'the mix is far louder than the target: turn tracks down first (caw_level)',
      'chain': [
        for (final d in p2.devices) {'component': d.component, 'device': d.uid ?? 'new', 'params': d.params},
      ],
      'renders': renders + 2,
      'span_note': ?note,
    }, action: p2, actionLabel: 'Master to ${target}LUFS, ${tp}dBTP');
  }

  // ---------------------------------------------------------------------------------------------------------------

  Future<RenderOutcome> _check(Map<String, Object?> a) async {
    final p = host.project;
    final tree = ProjectTree.toTree(p, author: AgentIdentity.local.id);
    final (spec, note) = _span(a, p, tree);
    final tracks = [for (final l in p.layers) if (!l.isFolder && !l.mute) l];
    final m = await _measure(p, spec, layers: [for (final l in tracks) l.id], full: true);
    final mix = m['mix'];
    if (mix == null || mix.silent) return const RenderOutcome.unavailable('The mix is silent in that span');
    final nodeOf = {for (final t in tree.children(rootId, 'tracks')) tree.node(t)!.fields['id']: t};
    final suggestions = <String>[];
    // A track with nothing of its own in the span (no note sounding, no audio clip) that still measures is a tail
    // (a reverb, a delay, a release) from before it (AI tester, 2026-12-10: an arp with no clips in the span read as
    // -49 LUFS, like a level problem): listed apart, and left out of the balance, phone, masking and clipping checks.
    final tails = [
      for (final l in tracks)
        if (!(m[l.id]?.silent ?? true) && expectedSound(p, spec.startStep, spec.endStep, l.id).isEmpty) l,
    ];
    final playing = [for (final l in tracks) if (!(m[l.id]?.silent ?? true) && !tails.contains(l)) l];

    // Clipping: the mix's true peak, and any track over full scale before the master.
    final clipping = [
      if (mix.truePeak > -0.1) 'mix true peak ${_r1(mix.truePeak)} dBTP',
      for (final l in playing) if (m[l.id]!.peak > 0) '${l.name} peaks ${_r1(m[l.id]!.peak)} dBFS',
    ];
    if (clipping.isNotEmpty) suggestions.add('Clipping: lower the loud tracks (caw_level) or limit the master (caw_master)');

    // The phone speaker: how much of each track is left above 150 Hz.
    final phone = <List<Object?>>[];
    for (final l in playing) {
      final x = m[l.id]!, drop = x.phoneLufs == null ? null : x.lufs! - x.phoneLufs!;
      phone.add([l.name, _r1(x.lufs!), x.phoneLufs == null ? null : _r1(x.phoneLufs!), drop == null ? 'gone' : _r1(drop)]);
      if (drop == null || drop > 12) {
        suggestions.add('${l.name} nearly vanishes on a phone speaker: give it harmonics above 150 Hz (drive, a click, '
            'a higher layer) rather than more level');
      }
    }

    // Masking: two tracks loud in the same octave band (each within 6 dB of its own loudest band there, within 6 dB
    // of each other, above -50 dB).
    final masking = <List<Object?>>[];
    final strong = {
      for (final l in playing)
        l.id: () {
          final b = m[l.id]!.bands;
          if (b.isEmpty) return <String>{};
          final top = b.values.reduce(math.max);
          return {for (final e in b.entries) if (e.value > top - 6 && e.value > -50) e.key};
        }(),
    };
    for (var i = 0; i < playing.length; i++) {
      for (var j = i + 1; j < playing.length; j++) {
        final x = playing[i], y = playing[j];
        final shared = [
          for (final band in strong[x.id]!.intersection(strong[y.id]!))
            if ((m[x.id]!.bands[band]! - m[y.id]!.bands[band]!).abs() <= 6) band,
        ];
        if (shared.isNotEmpty) masking.add([x.name, y.name, [for (final s in shared) '${double.parse(s).round()} Hz']]);
      }
    }
    masking.sort((x, y) => (y[2] as List).length.compareTo((x[2] as List).length));
    if (masking.isNotEmpty) {
      final top = masking.first;
      suggestions.add('${top[0]} and ${top[1]} fight around ${(top[2] as List).join(', ')}: cut one there with an EQ, '
          'move one an octave, or duck it from the other (caw_set_device key)');
    }

    // Stereo.
    final corr = (mix.stereo?['correlation'] as num?)?.toDouble();
    final side = (mix.stereo?['sideToMidDb'] as num?)?.toDouble();
    final outOfPhase = [for (final l in playing) if (((m[l.id]!.stereo?['correlation'] as num?) ?? 1) < 0) l.name];
    if (corr != null && corr < 0.2) suggestions.add('The mix is very wide or out of phase (correlation $corr): it thins on a mono phone');
    if (outOfPhase.isNotEmpty) suggestions.add('${outOfPhase.join(', ')} ${outOfPhase.length == 1 ? 'is' : 'are'} out of phase: narrow it');
    if (corr != null && corr > 0.97 && playing.length > 2) suggestions.add('The mix is almost mono: pan some tracks');

    if (mix.lufs! < -20) suggestions.add('The mix is quiet (${_r1(mix.lufs!)} LUFS): caw_master brings it up');
    final silent = [for (final l in tracks) if (m[l.id]?.silent ?? true) l.name];
    return RenderOutcome.done({
      'loudness': {'lufs': _r1(mix.lufs!), 'true_peak_db': _r1(mix.truePeak), 'peak_db': _r1(mix.peak),
        'crest_db': ?mix.crest == null ? null : _r1(mix.crest!)},
      'clipping': clipping,
      'stereo': {
        'correlation': corr,
        'side_to_mid_db': side,
        if (outOfPhase.isNotEmpty) 'out_of_phase': outOfPhase,
        // Each playing track's own stereo picture, [correlation, side_to_mid_db], from its stem (after its pan).
        'tracks': {
          for (final l in playing)
            if (m[l.id]!.stereo case final s?) l.name: [s['correlation'], s['sideToMidDb']],
        },
      },
      'phone': {'columns': ['track', 'lufs', 'phone_lufs', 'drop_db'], 'tracks': phone},
      'masking': masking.take(6).toList(),
      if (silent.isNotEmpty) 'silent': silent,
      if (tails.isNotEmpty) 'tail_only': {for (final l in tails) l.name: _r1(m[l.id]!.lufs!)},
      'ids': {for (final l in playing) l.name: nodeOf[l.id]},
      'suggestions': suggestions,
      'span_note': ?note,
    });
  }
}

class _Failed implements Exception {
  const _Failed(this.message);
  final String message;
}

/// Runs [f], answering a failed render as unavailable.
Future<RenderOutcome> mixOutcome(Future<RenderOutcome> Function() f) async {
  try {
    return await f();
  } on _Failed catch (e) {
    return RenderOutcome.unavailable(e.message);
  }
}

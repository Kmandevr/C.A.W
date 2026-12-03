// The Performance page (owner, 2026-12-01, "Summary + sections"): a status line and the suggestions (each with a Do button for one existing action), then collapsible CPU (with Play-ahead, the profile and the frame rate), Audio (buffer size and mode), Memory (the RAM budget), Heat (keep the screen awake), Top costs and Core (the Benchmark) sections, the settings changed while a project runs (owner, 2026-12-03); it polls only while open and changes nothing by itself.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../engine/execution.dart';
import '../../model/app_state.dart';
import '../../model/performance_report.dart';
import '../../model/freeze.dart';
import '../../model/routing_edit.dart';
import '../arrange/freeze_ui.dart';
import '../glass.dart';
import '../haptics.dart';
import '../motion.dart';
import '../../model/settings.dart';
import '../benchmark/benchmark_screen.dart';
import '../frame_rate.dart';
import '../settings/audio_settings.dart' show audioStatusLine;
import '../settings/performance_settings.dart' show FrameRateRow;
import '../settings/settings_widgets.dart';
import '../settings/ram_budget.dart';
import '../settings/settings_registry.dart' show AudioBufferLabel;
import '../theme.dart';
import '../tokens.dart';

/// The Performance page. The live CPU comes from the app's own meter poll; everything else from [source] (the app's
/// engine by default), read once a second while the page is open. [history] seeds the graph (tests).
class PerformancePage extends StatefulWidget {
  const PerformancePage({super.key, required this.state, this.source, this.history});
  final AppState state;
  final PerformanceSource? source;
  final List<double>? history;

  @override
  State<PerformancePage> createState() => _PerformancePageState();
}

class _PerformancePageState extends State<PerformancePage> {
  /// The graph's samples: the live CPU every 250 ms, the last 30 s.
  static const samples = 120;
  late final PerformanceSource _source = widget.source ?? AppPerformanceSource(widget.state);
  late final List<double> _history = [...?widget.history];
  PerformanceReading _reading = const PerformanceReading();
  Timer? _timer;
  int _ticks = 0;
  final Set<String> _open = {};

  AppState get s => widget.state;

  /// Changes a setting from the page: saved as Settings does, shown at once.
  void _set(void Function(Settings) change) => s.settings.update(change).then((_) {
        if (mounted) setState(() {});
      });

  @override
  void initState() {
    super.initState();
    _read();
    _timer = Timer.periodic(const Duration(milliseconds: 250), (_) => _poll());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _read() {
    try {
      _reading = _source.read();
    } catch (_) {
      // A reading that fails leaves the last one shown.
    }
  }

  void _poll() {
    if (!mounted) return;
    _history.add(s.meters.cpu);
    if (_history.length > samples) _history.removeRange(0, _history.length - samples);
    if (++_ticks % 4 == 0) _read();
    setState(() {});
  }

  void _toggle(String id) {
    Haptics.tap();
    setState(() => _open.contains(id) ? _open.remove(id) : _open.add(id));
  }

  Future<void> _do(PerformanceSuggestion p) async {
    Haptics.tap();
    if (p.kind != SuggestionKind.freeze) {
      applySettingSuggestion(s, p);
      setState(() {});
      return;
    }
    final layer = s.layerById(p.layerId!);
    if (layer == null || layer.frozen || !s.canRenderTrack(layer)) return;
    s.freezeHint.dismiss();
    await runTrackRender(context, 'Freeze ${layer.name}', () => s.freezeTrack(layer));
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final r = _reading;
    final shares = {for (final t in r.tracks) if (t.id.isNotEmpty) t.id: t.share};
    final suggestions = performanceSuggestions(s, shares: shares);
    final sections = <Widget>[
      _cpu(r),
      _audio(r),
      _memory(r),
      _heat(),
      _top(r),
      _core(r),
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('Performance'), backgroundColor: Neon.panel),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(builder: (context, box) {
          final wide = box.maxWidth >= 900;
          return ListView(padding: const EdgeInsets.fromLTRB(16, 12, 16, 32), children: [
            _summary(suggestions),
            const SizedBox(height: 6),
            if (wide)
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: Column(children: sections.sublist(0, 3))),
                const SizedBox(width: 12),
                Expanded(child: Column(children: sections.sublist(3))),
              ])
            else
              ...sections,
            const SizedBox(height: 8),
            const Text('Nothing here changes by itself: a suggestion happens only when you tap Do.',
                style: TextStyle(color: Neon.dim, fontSize: 12)),
          ]);
        }),
      ),
    );
  }

  // ---------- summary ----------

  Widget _summary(List<PerformanceSuggestion> list) {
    final level = Motion.of(context);
    final health = performanceHealth(s);
    final color = switch (health) {
      PerformanceHealth.good => Neon.green,
      PerformanceHealth.busy => Neon.yellow,
      PerformanceHealth.struggling || PerformanceHealth.noEngine => Neon.pink,
    };
    return GlassPanel(
      radius: Radii.l,
      tint: color,
      child: Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              AnimatedContainer(
                duration: Motion.fade(Motion.standard, level),
                width: 10,
                height: 10,
                decoration: BoxDecoration(shape: BoxShape.circle, color: color,
                    boxShadow: [BoxShadow(color: color.withValues(alpha: 0.6), blurRadius: 8)]),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(performanceStatusLine(s), key: const ValueKey('performance-summary'),
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              ),
            ]),
            AnimatedSize(
              duration: Motion.move(Motion.panel, level),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (list.isEmpty)
                  const Padding(
                    padding: EdgeInsets.fromLTRB(20, 6, 0, 4),
                    child: Text('No suggestions.', style: TextStyle(color: Neon.dim, fontSize: 13)),
                  )
                else
                  for (final p in list) _suggestion(p),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _suggestion(PerformanceSuggestion p) {
    final (icon, color) = switch (p.kind) {
      SuggestionKind.freeze => (Icons.ac_unit, Neon.blue),
      SuggestionKind.buffer => (Icons.unfold_more, Neon.violet),
      SuggestionKind.lightweight => (Icons.speed, Neon.green),
    };
    return Padding(
      key: ValueKey('suggestion-${p.kind.name}'),
      padding: const EdgeInsets.only(top: 8),
      child: Row(children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 10),
        Expanded(child: Text(p.text, style: const TextStyle(fontSize: 13))),
        const SizedBox(width: 8),
        FilledButton.tonal(
          key: ValueKey('suggestion-do-${p.kind.name}'),
          onPressed: () => _do(p),
          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
          child: const Text('Do'),
        ),
      ]),
    );
  }

  // ---------- sections ----------

  static String _pct(double v) => '${(v * 100).clamp(0, 999).toStringAsFixed(v < 0.1 && v > 0 ? 1 : 0)}%';

  Widget _cpu(PerformanceReading r) {
    final live = s.meters.cpu;
    final worst = _history.isEmpty ? live : _history.reduce(math.max);
    final ahead = r.aheadLoad;
    final total = s.dropouts.count;
    return _Section(
      id: 'cpu',
      icon: Icons.memory,
      title: 'CPU',
      color: live > 0.85 ? Neon.pink : Neon.green,
      open: _open.contains('cpu'),
      onToggle: _toggle,
      summary: '${_pct(live)} live${ahead == null ? '' : ' · ${_pct(ahead)} ahead'}',
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(
          height: 90,
          child: RepaintBoundary(
            child: CustomPaint(
              key: const ValueKey('performance-graph'),
              painter: CpuGraphPainter(points: List.of(_history), version: _ticks + _history.length),
              size: Size.infinite,
            ),
          ),
        ),
        const SizedBox(height: 2),
        const Text('The last 30 s of the live load: under the dashed line each block is ready in time.',
            style: TextStyle(color: Neon.dim, fontSize: 11)),
        const SizedBox(height: 6),
        _Row('Live', _pct(live), hint: 'Of the time each audio block has'),
        _Row('Worst', _pct(worst), hint: 'The highest live reading in the last 30 s'),
        _Row('Ahead', ahead == null ? '—' : '${_pct(ahead)} of a core',
            hint: 'Play-ahead\'s thread, rendering untouched tracks early'),
        _Row('Tracks ahead', r.ahead == null ? '—' : '${r.ahead!.tracks}'),
        _Row('Ahead underruns', r.ahead == null ? '—' : '${r.ahead!.underruns}', hint: 'Since the engine started'),
        _Row('Dropouts', '${recentDropouts(s)} in 2 min · $total in all', hint: 'Gaps the device reported while playing'),
        const _Label('Settings'),
        SwitchListTile(
          key: const ValueKey('performance-play-ahead'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),  // in line with the settings rows below
          dense: true,
          title: const Text('Play-ahead', style: TextStyle(fontSize: 13)),
          subtitle: Text(
              s.settings.playAhead
                  ? 'Untouched tracks render early on another thread, so the live load stays low'
                  : 'Off: every track renders live, as before 1.1.3',
              style: const TextStyle(color: Neon.dim, fontSize: 11)),
          value: s.settings.playAhead,
          onChanged: (v) {
            Haptics.tap();
            _set((x) => x.playAhead = v);
          },
        ),
        settingDropdown<PerformanceMode>('performance.profile', s.settings.performanceMode,
            [for (final m in PerformanceMode.values) (m, m.label)], (v) => _set((x) => x.performanceMode = v),
            subtitle: s.settings.performanceMode.description),
        FrameRateRow(settings: s.settings, controller: FrameRateController.current),
      ]),
    );
  }

  Widget _audio(PerformanceReading r) {
    final a = r.audio;
    final running = a != null && a.running;
    return _Section(
      id: 'audio',
      icon: Icons.graphic_eq,
      title: 'Audio',
      color: Neon.blue,
      open: _open.contains('audio'),
      onToggle: _toggle,
      summary: running
          ? '${a.periodFrames} frames · ${r.latencyMs > 0 ? r.latencyMs.toStringAsFixed(1) : a.bufferMs.toStringAsFixed(1)} ms'
          : 'Closed: it opens when something plays',
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (running) ...[
          _Row('Device', a.device.isEmpty ? a.backend : a.device),
          _Row('Buffer', '${a.periodFrames} frames × ${a.periods}'),
          _Row('Buffer length', '${a.bufferMs.toStringAsFixed(1)} ms'),
          _Row('Output latency', r.latencyMs > 0 ? '${r.latencyMs.toStringAsFixed(1)} ms' : '—'),
          _Row('Sample rate', '${a.sampleRate} Hz'),
          _Row('Buffer mode', '${s.settings.audioBuffer.label}${s.settings.bufferFrames > 0
              ? ' · ${s.settings.bufferFrames} frames chosen' : ''}'),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(audioStatusLine(a), style: const TextStyle(color: Neon.dim, fontSize: 11)),
          ),
        ] else
          const _Row('Device', 'Closed'),
        const _Label('Settings'),
        settingDropdown<int>('audio.buffer', s.settings.bufferFrames,
            [for (final f in Settings.bufferSizes) (f, f == 0 ? 'Auto (the mode)' : '$f frames')],
            (v) => _set((x) => x.bufferFrames = v)),
        settingChoice<AudioBuffer>('audio.mode', s.settings.audioBuffer,
            [for (final b in AudioBuffer.values) (b, b.label)], (v) => _set((x) => x.audioBuffer = v)),
      ]),
    );
  }

  Widget _memory(PerformanceReading r) {
    String mb(int bytes) => '${(bytes / (1 << 20)).toStringAsFixed(bytes < (10 << 20) ? 1 : 0)} MB';
    final rss = r.rssBytes, budget = r.budgetMiB;
    final share = rss != null && budget != null && budget > 0 ? rss / (budget * (1 << 20)) : null;
    return _Section(
      id: 'memory',
      icon: Icons.storage,
      title: 'Memory',
      color: share != null && share > 0.9 ? Neon.pink : Neon.violet,
      open: _open.contains('memory'),
      onToggle: _toggle,
      summary: rss == null ? 'Not reported' : '${mb(rss)}${budget == null ? '' : ' of $budget MB'}',
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (share != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(value: share.clamp(0.0, 1.0), minHeight: 4,
                  color: share > 0.9 ? Neon.pink : Neon.violet, backgroundColor: Neon.line),
            ),
          ),
        _Row('The app', rss == null ? '—' : mb(rss), hint: 'Everything C.A.W holds in memory now'),
        _Row('Budget', budget == null ? '—' : '$budget MB', hint: 'What the engine plans for on this device'),
        _Row('Play-ahead', r.aheadBytes == null ? '—' : mb(r.aheadBytes!), hint: 'What its rings hold now'),
        const SizedBox(height: Space.s),
        RamBudgetEditor(settings: s.settings, deviceMiB: budget),
      ]),
    );
  }

  Widget _heat() {
    final p = s.pressure.value;
    final h = s.thermalHeadroom.value;
    final level = switch (p) {
      EnginePressure.normal => 'Normal',
      EnginePressure.batterySaver => 'Normal · battery saver',
      EnginePressure.thermalWarm => 'Warm',
      EnginePressure.thermalHot => 'Hot',
      EnginePressure.thermalCritical => 'Very hot',
      EnginePressure.unknown => 'Not reported',
    };
    final hot = p == EnginePressure.thermalHot || p == EnginePressure.thermalCritical;
    return _Section(
      id: 'heat',
      icon: Icons.device_thermostat,
      title: 'Heat',
      color: hot ? Neon.pink : p == EnginePressure.thermalWarm ? Neon.yellow : Neon.green,
      open: _open.contains('heat'),
      onToggle: _toggle,
      summary: level,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _Row('Now', level, hint: 'As the system reports it'),
        _Row('In 10 s', h == null ? '—' : '${(h * 100).round()}% of the throttling point',
            hint: 'The system\'s forecast; at 100% it slows the phone'),
        const Padding(
          padding: EdgeInsets.only(top: 4),
          child: Text('Heat is the system\'s job: a warm phone need not stutter, and C.A.W changes nothing for it.',
              style: TextStyle(color: Neon.dim, fontSize: 11)),
        ),
        const _Label('Settings'),
        settingChoice<KeepAwake>('performance.keepAwake', s.settings.keepAwake,
            [for (final k in KeepAwake.values) (k, k.label)], (v) => _set((x) => x.keepAwake = v)),
      ]),
    );
  }

  Widget _top(PerformanceReading r) {
    final tracks = r.tracks.take(5).toList(), devices = r.devices.take(5).toList();
    return _Section(
      id: 'top',
      icon: Icons.leaderboard_outlined,
      title: 'Top costs',
      color: Neon.yellow,
      open: _open.contains('top'),
      onToggle: _toggle,
      summary: tracks.isEmpty
          ? (s.meters.playing ? 'Measuring…' : 'Measured while playing')
          : tracks.take(2).map((t) => '${t.name} ${_pct(t.share)}').join(' · '),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (tracks.isEmpty)
          const Text('Play the song to measure each track and device.', style: TextStyle(color: Neon.dim, fontSize: 12))
        else ...[
          const _Label('Tracks'),
          for (final t in tracks) _Row(t.name, '${_pct(t.share)} of a core'),
          const _Label('Devices'),
          for (final d in devices) _Row('${d.name} · ${d.track}', '${_pct(d.share)} of a core'),
        ],
      ]),
    );
  }

  Widget _core(PerformanceReading r) {
    final c = r.core;
    String khz(int k) => k <= 0 ? '—' : '${(k / 1e6).toStringAsFixed(2)} GHz';
    final kind = switch (c?.kind) {
      'big' => 'Fast core',
      'little' => 'Efficiency core',
      'other' => 'All cores alike',
      _ => 'Not reported',
    };
    return _Section(
      id: 'core',
      icon: Icons.developer_board,
      title: 'Core',
      color: c?.kind == 'little' ? Neon.yellow : Neon.blue,
      open: _open.contains('core'),
      onToggle: _toggle,
      summary: c == null || c.cpu < 0 ? 'Not reported' : '$kind · ${khz(c.clockKhz)}',
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _Row('Audio callback on', c == null || c.cpu < 0 ? '—' : 'core ${c.cpu}', hint: kind),
        _Row('Clock', c == null ? '—' : '${khz(c.clockKhz)} of ${khz(c.maxKhz)}'),
        _Row('Cores', c == null || c.cores <= 0 ? '—' : '${c.cores}${c.fastCores > 0 ? ' · ${c.fastCores} fast' : ''}'),
        _Row('Mix workers', c == null ? '—' : '${c.activeWorkers} of ${c.workers} working'),
        if (c?.waitShare != null) _Row('Waiting for workers', _pct(c!.waitShare!)),
        const _Label('Settings'),
        Builder(
            builder: (context) => settingAction('performance.benchmark', onTap: () => showBenchmark(context, host: s))),
      ]),
    );
  }
}

/// A collapsible section: its title and a few numbers collapsed, the detail ([child]) when open.
class _Section extends StatelessWidget {
  const _Section({required this.id, required this.icon, required this.title, required this.color,
      required this.summary, required this.open, required this.onToggle, required this.child});
  final String id, title, summary;
  final IconData icon;
  final Color color;
  final bool open;
  final void Function(String) onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: GlassPanel(
        radius: Radii.l,
        tint: color,
        child: Material(
          type: MaterialType.transparency,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            InkWell(
              key: ValueKey('section-$id'),
              onTap: () => onToggle(id),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                child: Row(children: [
                  Icon(icon, size: 15, color: color, shadows: [Shadow(color: color.withValues(alpha: 0.6), blurRadius: 8)]),
                  const SizedBox(width: 8),
                  Text(title.toUpperCase(),
                      style: TextStyle(fontSize: 11.5, letterSpacing: 1.3, fontWeight: FontWeight.w700, color: color)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(summary, key: ValueKey('section-$id-summary'), maxLines: 1, overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right, style: Neon.code(size: 12, color: Neon.text)),
                  ),
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: open ? 0.5 : 0,
                    duration: Motion.move(Motion.standard, level),
                    child: Icon(Icons.expand_more, size: 18, color: color),
                  ),
                ]),
              ),
            ),
            AnimatedSize(
              duration: Motion.move(Motion.panel, level),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: Motion.fade(Motion.standard, level),
                child: open
                    ? Padding(
                        key: ValueKey('section-$id-detail'),
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                        child: child,
                      )
                    : const SizedBox(width: double.infinity),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row(this.label, this.value, {this.hint});
  final String label, value;
  final String? hint;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        // The value at the right edge, up to 55% of the row; the label and its hint take the rest.
        child: LayoutBuilder(builder: (context, box) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: const TextStyle(fontSize: 13)),
              if (hint != null) Text(hint!, style: const TextStyle(fontSize: 11, color: Neon.dim)),
            ]),
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: box.maxWidth * 0.55),
            child: Text(value, textAlign: TextAlign.right, style: Neon.code(size: 12, color: Neon.text)),
          ),
        ])),
      );
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 2),
        child: Text(text.toUpperCase(),
            style: const TextStyle(fontSize: 11, letterSpacing: 1.2, fontWeight: FontWeight.w700, color: Neon.dim)),
      );
}

/// The live load over the last 30 s (a share of the block's time; the dashed line is 100%).
class CpuGraphPainter extends CustomPainter {
  CpuGraphPainter({required this.points, required this.version});
  final List<double> points;
  final int version;

  static const double top = 1.2;

  @override
  void paint(Canvas canvas, Size size) {
    final budgetY = size.height * (1 - 1 / top);
    final dash = Paint()
      ..color = Neon.dim
      ..strokeWidth = 1;
    for (double x = 0; x < size.width; x += 8) {
      canvas.drawLine(Offset(x, budgetY), Offset(math.min(size.width, x + 4), budgetY), dash);
    }
    canvas.drawLine(Offset(0, size.height - 0.5), Offset(size.width, size.height - 0.5), Paint()..color = Neon.line);
    if (points.length < 2) return;
    final dx = size.width / (_PerformancePageState.samples - 1);
    final x0 = size.width - (points.length - 1) * dx;
    final line = Path(), fill = Path()..moveTo(x0, size.height);
    for (var i = 0; i < points.length; i++) {
      final x = x0 + i * dx;
      final y = size.height * (1 - points[i].clamp(0.0, top) / top);
      i == 0 ? line.moveTo(x, y) : line.lineTo(x, y);
      fill.lineTo(x, y);
    }
    fill
      ..lineTo(x0 + (points.length - 1) * dx, size.height)
      ..close();
    final c = points.last > 0.85 ? Neon.pink : Neon.green;
    canvas.drawPath(fill, Paint()..color = c.withValues(alpha: 0.12));
    canvas.drawPath(
        line,
        Paint()
          ..color = c
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(CpuGraphPainter old) => old.version != version || old.points.length != points.length;
}

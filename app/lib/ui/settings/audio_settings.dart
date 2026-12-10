// Settings › Audio device (#244; regrouped 2026-12-10): Output (the device now, the output, the rate beside the buffer
// size, the test tone), Buffer and latency (with a live gauge of the delay), Listening and safety, and Unplugging and
// interruptions.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../engine/engine.dart';
import '../../model/audio_devices.dart';
import '../../model/settings.dart';
import '../theme.dart';
import '../background_playback_ui.dart';
import '../silence_notifications_ui.dart';
import 'latency_settings.dart';
import '../motion.dart';
import '../tokens.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import '../kit/controls.dart';
import 'settings_widgets.dart';

/// The running device in one line (Settings › Audio device's Device now, and the Performance page's Audio section): backend,
/// device, rate, period × periods and the buffer's ms, the modes granted and a fallback.
String audioStatusLine(AudioStatus st) =>
    '${st.backend} · ${st.device} · ${(st.sampleRate / 1000).toStringAsFixed(1)} kHz · '
    '${st.periodFrames} frames × ${st.periods} = ${st.bufferMs.toStringAsFixed(1)} ms'
    // AAudio reports the modes it granted; elsewhere they are what was asked.
    '${st.exclusive ? ' · exclusive' : ''}${st.lowLatency ? ' · low-latency path' : ''}'
    '${st.exclusive || st.lowLatency ? (st.modesReadBack ? '' : ' (asked)') : ''}'
    '${st.fallback ? ' · the choice did not open, so the default plays' : ''}';

class AudioDeviceSettings extends StatefulWidget {
  const AudioDeviceSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  State<AudioDeviceSettings> createState() => _AudioDeviceSettingsState();
}

class _AudioDeviceSettingsState extends State<AudioDeviceSettings> {
  AudioDeviceList? _devices;
  AudioStatus? _status;
  Timer? _poll;

  /// The platform's own outputs (#242: Android's, by type and name); empty where the backend lists them.
  List<AudioChoice> _outputs = const [];
  StreamSubscription<void>? _routeSub;

  Future<void> _readOutputs() async {
    final route = widget.deps.state?.latency.route;
    if (route == null) return;
    final lists = await route.devices();
    if (mounted) setState(() => _outputs = platformChoices(lists.outputs, input: false));
  }

  Settings get s => widget.deps.settings;

  @override
  void initState() {
    super.initState();
    final state = widget.deps.state;
    if (state?.engine == null) return;
    unawaited(_readOutputs().catchError((Object _) {}));
    _routeSub = state!.latency.route.changes.listen((_) => unawaited(_readOutputs().catchError((Object _) {})));
    // The list opens the backend, off the UI isolate; the status is re-read while the page shows (a reopen, a route
    // change by the system).
    Engine.audioDevices().then((d) {
      if (mounted) setState(() => _devices = d);
    }).catchError((Object _) {});
    _status = state.audioStatus;
    _poll = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _status = widget.deps.state?.audioStatus);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    unawaited(_routeSub?.cancel());
    super.dispose();
  }

  /// The rate the engine runs at now (fixed at its start), else the chosen one.
  int get _runningRate => widget.deps.state?.engine?.sampleRate ?? s.sampleRate;

  String _rateLabel(int r) => r % 1000 == 0 ? '${r ~/ 1000}' : (r / 1000).toStringAsFixed(1);

  String _ms(int frames, int rate) => (frames * 1000 / rate).toStringAsFixed(frames * 1000 / rate < 10 ? 1 : 0);

  // The output from the platform's own list (#242): each device by type (and product name), the saved one kept while
  // it is not connected, and the subtitle saying which one plays now.
  Widget _platformOutput(AudioStatus? st) {
    final saved = s.audioDeviceId.startsWith(platformChoicePrefix) ? s.audioDeviceId : '';
    final present = choiceFor(saved, _outputs) != null;
    final playing = st == null || !st.running ? null : choiceRouted(st.routedDeviceId, _outputs);
    return settingDropdown<String>(
      'audio.device',
      saved,
      [
        ('', 'System default'),
        for (final c in _outputs) (c.key, c.label),
        if (saved.isNotEmpty && !present) (saved, '${s.audioDevice.isEmpty ? 'The saved device' : s.audioDevice} (not connected)'),
      ],
      (v) {
        final c = choiceFor(v, _outputs);
        if (v.isNotEmpty && c == null) return;  // the saved one, not connected: stays chosen
        s.update((x) {
          x.audioDeviceId = c?.key ?? '';
          x.audioDevice = c?.label ?? '';
        });
      },
      icon: Icons.speaker,
      subtitle: [
        if (playing != null) 'Playing on ${playing.label}' else 'Where the sound plays',
        if (saved.isEmpty) 'the system default follows Android\'s route',
        if (saved.isNotEmpty && !present) 'not connected: the default plays until it is back',
        if (saved.isNotEmpty && present && playing != null && playing.key != saved) 'Android plays elsewhere for now',
      ].join('; '),
    );
  }

  @override
  Widget build(BuildContext context) {
    final st = _status;
    final devices = _devices;
    final list = devices?.devices ?? const <AudioDeviceInfo>[];
    // Each device by its id where it has one (two identical interfaces share a name), else by name; a saved choice
    // is found by id, then by name.
    String key(AudioDeviceInfo d) => d.id.isNotEmpty ? 'id:${d.id}' : 'name:${d.name}';
    final saved = (s.audioDeviceId.isNotEmpty ? list.where((d) => d.id == s.audioDeviceId).firstOrNull : null) ??
        (s.audioDevice.isNotEmpty ? list.where((d) => d.name == s.audioDevice).firstOrNull : null);
    final current = saved != null
        ? key(saved)
        : s.audioDevice.isEmpty && s.audioDeviceId.isEmpty
            ? ''
            : 'gone';
    final chosen = saved ?? list.where((d) => d.isDefault).firstOrNull;
    final nativeRates = [...?chosen?.rates.where((r) => r > 0)];
    final exclusiveOffered = devices?.exclusive ?? true;
    final status = settingAction('audio.status',
          icon: Icons.graphic_eq,
          iconColor: st?.running == true ? Neon.green : Neon.dim,
          subtitle: widget.deps.state?.engine == null
              ? 'The sound engine is not running here'
              : st == null || !st.running
                  ? 'Closed: it opens when something plays${widget.deps.state?.audioError == null ? '' : ' (${widget.deps.state!.audioError})'}'
                  : audioStatusLine(st));
    final output = _outputs.isNotEmpty ? _platformOutput(st) : settingDropdown<String>(
        'audio.device',
        current,
        [
          ('', 'System default'),
          for (final (i, d) in list.indexed)
            if (d.name.isNotEmpty)
              (
                key(d),
                // Same-named interfaces get a number, in the backend's order.
                '${d.name.length > 25 ? '${d.name.substring(0, 24)}…' : d.name}'
                    '${list.where((o) => o.name == d.name).length > 1 ? ' (${list.take(i + 1).where((o) => o.name == d.name).length})' : ''}'
              ),
          if (current == 'gone') ('gone', '${s.audioDevice.isEmpty ? 'The saved device' : s.audioDevice} (not found)'),
        ],
        (v) {
          if (v == 'gone') return;
          final d = list.where((d) => key(d) == v).firstOrNull;
          s.update((x) {
            x.audioDevice = d?.name ?? '';
            x.audioDeviceId = d?.id ?? '';
          });
        },
        icon: Icons.speaker,
        subtitle: devices == null
            ? 'Where the sound plays'
            : devices.backend == 'AAudio'
                ? 'Android routes AAudio\'s default to the speaker, headphones or a USB interface by itself'
                : '${devices.devices.length} on ${devices.backend}; a device that is gone falls back to the default',
      );
    final rate = settingChoice<int>(
        'audio.rate',
        s.sampleRate,
        [for (final r in Settings.sampleRates) (r, r % 1000 == 0 ? '${r ~/ 1000}k' : '${(r / 1000).toStringAsFixed(1)}k')],
        (v) => s.update((x) => x.sampleRate = v),
        icon: Icons.waves,
        subtitle: [
          if (s.sampleRate != _runningRate) 'Restart C.A.W to use it: it runs at ${_rateLabel(_runningRate)} kHz until then'
          else 'The rate the engine runs at; set when C.A.W starts',
          if (nativeRates.isNotEmpty) 'the device\'s own: ${nativeRates.map((r) => '${r / 1000}').join(', ')} kHz',
          if (nativeRates.isNotEmpty && !nativeRates.contains(s.sampleRate))
            devices?.backend == 'AAudio'
                ? 'another rate is converted and may leave Android\'s low-latency path'
                : 'another rate is converted',
        ].join('; '),
      );
    final buffer = settingDropdown<int>(
        'audio.buffer',
        s.bufferFrames,
        [
          for (final f in Settings.bufferSizes)
            (f, f == 0 ? 'Auto (the mode)' : '$f · ${_ms(f, _runningRate)} ms'),
        ],
        (v) => s.update((x) => x.bufferFrames = v),
        icon: Icons.timer_outlined,
        subtitle: s.bufferFrames == 0
            ? 'Chosen by Buffer mode below; Device now shows what the device gave'
            : st != null && st.running && st.periodFrames > 0 && st.periodFrames != s.bufferFrames
                ? 'Asked for ${s.bufferFrames}, the device gave ${st.periodFrames} frames '
                    '(${_ms(st.periodFrames, st.sampleRate > 0 ? st.sampleRate : _runningRate)} ms)'
                    '${devices?.backend == 'AAudio' ? '; Android 11 and older keep their own size' : ''}'
                : 'Asked for ${s.bufferFrames} frames (${_ms(s.bufferFrames, _runningRate)} ms); the device may round it'
                    '${devices?.backend == 'AAudio' ? ' or, on Android 11 and older, keep its own' : ''}',
      );
    final mode = settingChoice<AudioBuffer>(
        'audio.mode',
        s.audioBuffer,
        [for (final b in AudioBuffer.values) (b, b.label)],
        (v) => s.update((x) => x.audioBuffer = v),
        icon: Icons.battery_charging_full,
        subtitle: switch (s.audioBuffer) {
          AudioBuffer.auto => 'Larger while not recording, smallest while recording; the low-latency path',
          AudioBuffer.lowLatency => 'Always the smallest the device allows, on the low-latency path',
          AudioBuffer.battery => 'Always larger and the power-saving path: fewer wake-ups, more delay',
        } + (s.bufferFrames == 0 ? '' : ' (the size is set; the mode keeps the path)'),
      );
    final exclusive = settingSwitch(
        'audio.exclusive',
        s.exclusiveAudio,
        exclusiveOffered ? (v) => s.update((x) => x.exclusiveAudio = v) : null,
        icon: Icons.lock_outline,
        subtitle: !exclusiveOffered
            ? '${devices?.backend} takes no exclusive request here'
            : 'The device for C.A.W alone (AAudio exclusive, WASAPI exclusive) for the least delay; other apps go quiet. '
                'Falls back to shared if the device refuses',
      );
    final quality = settingChoice<SoundQuality>(
        'audio.quality',
        s.soundQuality,
        [for (final q in SoundQuality.values) (q, q.label)],
        (v) => s.update((x) => x.soundQuality = v),
        icon: Icons.high_quality_outlined,
        subtitle: switch (s.soundQuality) {
          SoundQuality.eco => 'Less oversampling, at most 4 unison copies, lighter reverbs: saves battery',
          SoundQuality.normal => 'The full sound',
          SoundQuality.high => 'More oversampling on the saturator',
        },
      );
    final test = settingAction(
        'audio.test',
        icon: Icons.volume_up_outlined,
        trailing: KitButton(
          key: const ValueKey('test-tone'),
          onPressed: widget.deps.state == null
              ? null
              : () {
                  final error = widget.deps.state!.playTestTone();
                  if (error != null) {
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('No sound: $error')));
                  }
                },
          label: 'Play',
        ),
      );
    final s2 = widget.deps.settings;
    final tuning = settingEntry('audio.bufferTuning')!;
    final silence = settingEntry('audio.silenceNotifications')!;
    final latency = widget.deps.state?.latency;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SettingsCardView(card: SettingsCard.output, rows: [
        status,
        output,
        // A pair (owner, 2026-12-10): the rate beside the buffer size where they fit.
        SettingPair(left: rate, right: buffer),
        test,
      ]),
      SettingsCardView(card: SettingsCard.buffer, rows: [
        // A live picture of the delay (owner, 2026-12-10): it follows the page's poll of the device, so it moves only
        // while the page shows.
        AudioDelayGauge(
          bufferMs: st != null && st.running ? st.bufferMs : null,
          askedMs: s.bufferFrames == 0 ? null : s.bufferFrames * 1000 / _runningRate,
          outputMs: latency?.outputTotalMs,
        ),
        mode,
        LatencySettingsRow(state: widget.deps.state),
        if (settingAvailable(tuning))
          settingSwitch('audio.bufferTuning', s2.bufferTuning, (v) => s2.update((x) => x.bufferTuning = v),
              icon: Icons.tune,
              subtitle: s2.bufferTuning
                  ? 'On: while playing, the buffer steps down while it plays steadily and back up after a dropout; '
                      'the size found is kept per kind of output'
                  : 'Off: the buffer stays at the size Buffer mode gives'),
        exclusive,
      ]),
      SettingsCardView(card: SettingsCard.listening, rows: [
        quality,
        settingSwitch('audio.safetyLimiter', s2.safetyLimiter, (v) => s2.update((x) => x.safetyLimiter = v),
            icon: Icons.hearing_outlined,
            subtitle: s2.safetyLimiter
                ? 'On: what plays is kept under -1 dBFS, gently above -4; exports are left as they are'
                : 'Off: only the master\'s own ceiling (-0.2 dBFS) stands between a loud mix and your ears'),
        settingSwitch('audio.monoCheck', s2.monoCheck, (v) => s2.update((x) => x.monoCheck = v),
            icon: Icons.call_merge,
            subtitle: s2.monoCheck
                ? 'On: you hear the mix in mono; exports stay stereo. Off again at the next start'
                : 'Hear the mix in mono to check what cancels; for listening only'),
      ]),
      SettingsCardView(card: SettingsCard.interruptions, rows: [
        settingSwitch('audio.pauseOnUnplug', s2.pauseOnUnplug, (v) => s2.update((x) => x.pauseOnUnplug = v),
            icon: Icons.headset_off_outlined,
            subtitle: s2.pauseOnUnplug
                ? 'Playback pauses when headphones or a Bluetooth output disconnect, before the speaker plays'
                : 'Off: playback carries on through whatever plays next'),
        BackgroundPlaybackRow(state: widget.deps.state),
        if (settingAvailable(silence)) SilenceNotificationsRow(settings: s2, state: widget.deps.state),
      ]),
    ]);
  }
}

/// The output's delay as a bar (owner, 2026-12-10: "live pictures"): the buffer's ms (what the device gave, else what
/// was asked) and the whole output latency, on a 0 to 100 ms scale with the feel of each stretch (under 12 ms plays
/// like an instrument, over 30 ms is felt). Painted from the values it is given; it polls nothing itself.
class AudioDelayGauge extends StatelessWidget {
  const AudioDelayGauge({super.key, this.bufferMs, this.askedMs, this.outputMs});
  final double? bufferMs, askedMs, outputMs;

  static const scaleMs = 100.0;

  @override
  Widget build(BuildContext context) {
    final buffer = bufferMs ?? askedMs;
    String ms(double v) => '${v.toStringAsFixed(v < 10 ? 1 : 0)} ms';
    final words = [
      buffer == null ? 'Buffer: the device chooses (Auto)' : 'Buffer ${ms(buffer)}${bufferMs == null ? ' (asked)' : ''}',
      if (outputMs != null && outputMs! > 0) 'output in all ${ms(outputMs!)}',
    ].join(' · ');
    final feel = switch (outputMs ?? buffer) {
      null => 'Plays once the device opens',
      final v when v <= 12 => 'Plays like an instrument',
      final v when v <= 30 => 'Fine for playing; a little late for drums',
      _ => 'Late enough to feel: a smaller buffer or a wired output plays sooner',
    };
    return Semantics(
      label: 'Output delay',
      value: words,
      child: Padding(
        key: const ValueKey('audio-delay-gauge'),
        padding: const EdgeInsets.fromLTRB(Space.s + 20 + Space.m, Space.s, Space.s, Space.s),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SizedBox(
            height: 18,
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: buffer ?? 0),
              duration: Motion.move(Motion.standard, Motion.of(context)),
              builder: (context, b, _) => CustomPaint(painter: _DelayPainter(buffer: b, output: outputMs ?? 0)),
            ),
          ),
          const SizedBox(height: Space.xs),
          Text(words, style: TypeScale.number(color: Neon.text)),
          Text(feel, style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
        ]),
      ),
    );
  }
}

class _DelayPainter extends CustomPainter {
  _DelayPainter({required this.buffer, required this.output});
  final double buffer, output;

  @override
  void paint(Canvas canvas, Size size) {
    double x(double ms) => (ms / AudioDelayGauge.scaleMs).clamp(0, 1) * size.width;
    final r = Radius.circular(size.height / 2);
    final bar = Rect.fromLTWH(0, size.height * 0.25, size.width, size.height * 0.5);
    canvas.drawRRect(RRect.fromRectAndRadius(bar, r), Paint()..color = Neon.line.withValues(alpha: 0.25));
    // The feel's stretches, faint, under the values.
    for (final (from, to, c) in [(0.0, 12.0, Neon.green), (12.0, 30.0, Neon.yellow), (30.0, 100.0, Neon.pink)]) {
      canvas.drawRect(Rect.fromLTRB(x(from), bar.bottom + 2, x(to), bar.bottom + 4), Paint()..color = c.withValues(alpha: 0.5));
    }
    if (output > buffer) {
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(0, bar.top, x(output), bar.bottom), r),
          Paint()..color = Neon.yellow.withValues(alpha: 0.45));
    }
    if (buffer > 0) {
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(0, bar.top, x(buffer), bar.bottom), r),
          Paint()..color = Neon.green);
    }
  }

  @override
  bool shouldRepaint(_DelayPainter old) => old.buffer != buffer || old.output != output;
}

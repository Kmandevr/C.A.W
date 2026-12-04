// Other apps' audio and the media buttons (owner, 2026-12-02): the audio focus is asked for when playing or recording
// starts, kept over a pause and given back on stop; losing it pauses the transport without resuming; the media
// buttons map to transport actions; the Android channel carries all of it (the transport cases need CAW_LIB).
import 'dart:async';
import 'dart:io';

import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/arrange_markers.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/audio_edit.dart';
import 'package:caw/model/audio_record.dart';
import 'package:caw/model/background_playback.dart';
import 'package:caw/model/media_transport.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/platform/media_controls.dart';
import 'package:caw/platform/mic_permission.dart';
import 'package:caw/platform/playback_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_fake.dart';
import 'background_playback_test.dart' show FakePlaybackService;

class FakeMediaControls implements MediaControls {
  final calls = <String>[];
  final commandsIn = StreamController<PlaybackAction>.broadcast();
  final focusLostIn = StreamController<void>.broadcast();
  MediaControlState? state;
  String? title;

  @override
  Future<bool> requestFocus() async {
    calls.add('request');
    return true;
  }

  @override
  Future<void> abandonFocus() async => calls.add('abandon');

  @override
  Future<void> setState(MediaControlState state, {required String title}) async {
    this.state = state;
    this.title = title;
  }

  @override
  Stream<PlaybackAction> get commands => commandsIn.stream;
  @override
  Stream<void> get focusLost => focusLostIn.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final lib = Platform.environment['CAW_LIB'];
  final noEngine = lib == null || lib.isEmpty;

  ({AppState s, FakeMediaControls media, BackgroundPlayback b, MediaTransport m}) setUp() {
    final s = AppState(settings: Settings());
    s.engine = Engine.create();
    s.project = s.demoProject();
    s.ready = true;
    s.starting = false;
    s.useAudioDevice = false;
    final media = FakeMediaControls();
    final b = BackgroundPlayback(s, FakePlaybackService(), recorder: () => null);
    final m = MediaTransport(s, media, act: b.act, recorder: () => null);
    addTearDown(() {
      m.dispose();
      b.dispose();
      s.dispose();
    });
    return (s: s, media: media, b: b, m: m);
  }

  Future<void> settle(MediaTransport m) async {
    await Future<void>.delayed(Duration.zero);
    await m.settled();
  }

  test('focus is asked for on play, kept over a pause and given back on stop; the session follows', () async {
    final t = setUp();
    await settle(t.m);
    expect(t.media.calls, isEmpty, reason: 'nothing plays');
    expect(t.media.state, MediaControlState.stopped);
    expect(t.media.title, t.s.project.name);
    t.s.togglePlay();
    await settle(t.m);
    expect(t.media.calls, ['request']);
    expect(t.m.holdsFocus, isTrue);
    expect(t.media.state, MediaControlState.playing);
    t.s.togglePlay();  // pause
    await settle(t.m);
    expect(t.media.calls, ['request'], reason: 'a pause keeps the focus');
    expect(t.media.state, MediaControlState.paused);
    t.s.togglePlay();
    await settle(t.m);
    expect(t.media.calls, ['request', 'request'], reason: 'asked again each time playing starts');
    t.s.stopPlayback();
    await settle(t.m);
    expect(t.media.calls, ['request', 'request', 'abandon']);
    expect(t.m.holdsFocus, isFalse);
    expect(t.media.state, MediaControlState.stopped);
  }, skip: noEngine);

  test('losing the focus pauses the transport and nothing resumes it; the next play asks again', () async {
    final t = setUp();
    t.s.togglePlay();
    await settle(t.m);
    t.media.focusLostIn.add(null);
    await settle(t.m);
    expect(t.s.transportOn, isFalse);
    expect(t.s.paused, isTrue, reason: 'a pause, not a stop');
    expect(t.m.holdsFocus, isFalse);
    expect(t.media.state, MediaControlState.paused);
    t.media.focusLostIn.add(null);  // a second loss while paused does nothing
    await settle(t.m);
    expect(t.s.transportOn, isFalse);
    t.s.stopPlayback();
    await settle(t.m);
    expect(t.media.calls, ['request'], reason: 'the focus was lost, so there is nothing to give back');
    t.s.togglePlay();
    await settle(t.m);
    expect(t.media.calls, ['request', 'request']);
  }, skip: noEngine);

  test('the media buttons drive the transport: play, pause, toggle, next and previous by marker or bar, stop',
      () async {
    final t = setUp();
    Future<void> press(PlaybackAction a) async {
      t.media.commandsIn.add(a);
      await settle(t.m);
    }

    t.s.editProject((p) => p.markers.clear());
    final bar = t.s.project.stepsPerBar;
    await press(PlaybackAction.pause);
    expect(t.s.transportOn, isFalse, reason: 'pause while stopped does nothing');
    await press(PlaybackAction.play);
    expect(t.s.transportOn, isTrue);
    await press(PlaybackAction.play);
    expect(t.s.transportOn, isTrue, reason: 'play while playing does nothing');
    await press(PlaybackAction.pause);
    expect(t.s.transportOn, isFalse);
    await press(PlaybackAction.playPause);
    expect(t.s.transportOn, isTrue);
    await press(PlaybackAction.playPause);
    expect(t.s.transportOn, isFalse);
    // Paused: no markers, so Next goes to the next bar and Previous to the start.
    t.s.seekTo(2);
    await press(PlaybackAction.next);
    expect(t.s.pausedStep, bar.toDouble());
    await press(PlaybackAction.next);
    expect(t.s.pausedStep, (2 * bar).toDouble());
    await press(PlaybackAction.previous);
    expect(t.s.pausedStep ?? 0, 0);
    // With a marker, Next and Previous go by it first.
    t.s.addMarker(3 * bar);
    t.s.seekTo(1);
    await press(PlaybackAction.next);
    expect(t.s.pausedStep, (3 * bar).toDouble());
    t.s.seekTo(3.0 * bar + 5);
    await press(PlaybackAction.previous);
    expect(t.s.pausedStep, (3 * bar).toDouble());
    await press(PlaybackAction.play);
    await press(PlaybackAction.stop);
    expect(t.s.transportOn, isFalse);
    expect(t.s.paused, isFalse, reason: 'a stop (it keeps the position: owner, 2026-12-04)');
    expect(t.media.calls.last, 'abandon');
  }, skip: noEngine);

  test('a recording asks for the focus too, and gives it back when it ends', () async {
    final s = AppState(settings: Settings());
    s.project = ProjectDoc(id: 'p', name: 'P', bpm: 120, loopBars: 4, layers: [
      LayerDoc(id: 'v', name: 'Vox', color: 0, input: AudioInputDoc()..armed = true),
    ]);
    s.audioIo = FakeAudioIo();
    final rec = AudioRecorder(s, permission: const NoMicPrompt(), prefs: AudioInputPrefs());
    final media = FakeMediaControls();
    final m = MediaTransport(s, media, act: (_) {}, recorder: () => rec);
    addTearDown(() {
      m.dispose();
      rec.dispose();
      s.dispose();
    });
    await rec.start();
    await settle(m);
    expect(media.calls, ['request']);
    expect(media.state, MediaControlState.playing);
    await rec.stop();
    await settle(m);
    expect(media.calls, ['request', 'abandon']);
    expect(media.state, MediaControlState.stopped);
  });

  test('the Android channel: focus and state out with their arguments, buttons and focus loss back', () async {
    const channel = MethodChannel('caw/media_controls_test');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'requestFocus' ? true : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final c = AndroidMediaControls(channel: channel);
    expect(await c.requestFocus(), isTrue);
    await c.setState(MediaControlState.paused, title: 'Song');
    await c.abandonFocus();
    expect(calls.map((c) => c.method), ['requestFocus', 'setState', 'abandonFocus']);
    expect(calls[1].arguments, {'state': 'paused', 'title': 'Song'});
    final got = <PlaybackAction>[];
    var lost = 0;
    final sub = c.commands.listen(got.add);
    final sub2 = c.focusLost.listen((_) => lost++);
    addTearDown(sub.cancel);
    addTearDown(sub2.cancel);
    Future<void> send(String method, Object? args) => messenger.handlePlatformMessage(channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)), (_) {});
    for (final name in ['play', 'pause', 'playPause', 'stop', 'next', 'previous', 'unknown']) {
      await send('command', name);
    }
    await send('focusLost', -1);
    await Future<void>.delayed(Duration.zero);
    expect(got, [
      PlaybackAction.play, PlaybackAction.pause, PlaybackAction.playPause, PlaybackAction.stop, PlaybackAction.next,
      PlaybackAction.previous,
    ]);
    expect(lost, 1);
    // Without the plugin (desktop tests), nothing runs and nothing throws.
    messenger.setMockMethodCallHandler(channel, null);
    expect(await c.requestFocus(), isFalse);
    expect(await const NoMediaControls().requestFocus(), isTrue);
  });
}

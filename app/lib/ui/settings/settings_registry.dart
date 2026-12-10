// Every setting's id, section, group, title, description and search words (old names included): the one list Settings' pages, groups and search follow.
import 'dart:io';

import 'package:flutter/material.dart';

import '../../model/ai/ai_app.dart';
import '../../model/collab/collab_flag.dart';
import '../../model/settings.dart';
import '../../model/telemetry/telemetry.dart';
import '../../model/templates.dart' show templateLabel;
import '../../model/updates/update_service.dart';
import 'package:caw_services/updates/releases.dart' show UpdateChannel;
import '../../platform/distribution.dart';
import '../../version.dart';
import '../ai/ai_words.dart' show levelShort;
import '../theme.dart';

/// The Settings sections, in the category list's order: the most used first (owner, 2026-11-18, #244). Twelve, each
/// broad enough to matter, look, feel and motion in one (owner, 2026-12-10); Collaboration only behind its flag.
enum SettingsSection {
  audio('Audio device', Icons.speaker_outlined),
  recording('Recording', Icons.fiber_manual_record_outlined),
  midi('MIDI and controllers', Icons.piano_outlined),
  roll('Piano roll', Icons.piano),
  arrange('Arrange', Icons.view_timeline_outlined),
  code('Code and keys', Icons.code),
  look('Look and feel', Icons.palette_outlined),
  projects('Projects and export', Icons.folder_outlined),
  performance('Performance', Icons.speed),
  ai('AI', Icons.smart_toy_outlined),
  collab('Collaboration', Icons.groups_outlined),
  privacy('Privacy and updates', Icons.privacy_tip_outlined),
  about('About and help', Icons.info_outline);

  const SettingsSection(this._title, this.icon);
  final String _title;
  final IconData icon;

  /// The section's name; Privacy alone in a build without the in-app updater (the Play build: the store updates it).
  String get title => this == privacy && !selfUpdates ? 'Privacy' : _title;

  /// Whether the section is in this build: Collaboration only behind the collaboration flag.
  bool get available => this != collab || CollabFlag.enabled;

  /// The section's accent, cycling through the theme's neon colours.
  Color get color => const [Neon.green, Neon.blue, Neon.pink, Neon.yellow, Neon.violet][index % 5];

  /// The section's groups, in page order.
  List<SettingsCard> get cards => [for (final c in SettingsCard.values) if (c.section == this) c];

  /// One short line of the section's current values, for the category list (written to fit one line on a phone; it
  /// wraps rather than being cut off).
  String summary(Settings s) {
    String rate(int r) => '${(r / 1000).toStringAsFixed(r % 1000 == 0 ? 0 : 1)} kHz';
    String bars(int n) => n == 1 ? '1 bar' : '$n bars';
    return switch (this) {
      audio => [
          s.audioDevice.isEmpty ? 'System default' : s.audioDevice,
          rate(s.sampleRate),
          s.bufferFrames == 0 ? 'buffer ${s.audioBuffer.label}' : '${s.bufferFrames} frames',
          if (!s.safetyLimiter) 'limiter off',
        ].join(' · '),
      recording => [
          switch (s.metronome) { Metronome.off => 'No click', Metronome.recording => 'Click when recording', Metronome.always => 'Click always' },
          if (s.countInBars > 0) '${bars(s.countInBars)} count-in',
          s.midiRecordMode.label,
        ].join(' · '),
      midi => [
          s.midiChannel == 0 ? 'Every channel' : 'Channel ${s.midiChannel}',
          'velocity ${s.velocityCurve.label.toLowerCase()}',
          s.midiThru ? 'thru on' : 'thru off',
          if (s.midiMpe) 'MPE',
        ].join(' · '),
      roll => ['Grid 1/${s.rollGrid}', s.rollSnap ? 'snap on' : 'snap off', s.rollTool.label].join(' · '),
      arrange => [
          s.followPlayhead ? 'Follows the playhead' : 'Stays put',
          s.confirmDelete ? 'asks before deleting' : 'deletes at once',
        ].join(' · '),
      code => [
          s.liveUpdate ? 'Auto-update ${s.liveDelayMs} ms' : 'Auto-update off',
          'swap ${s.swapTiming.name}',
          '${s.codeFontSize.round()} pt',
        ].join(' · '),
      look => [
          s.themeName,
          s.lookMode.label,
          s.compact ? 'Compact' : 'Comfortable',
          'motion ${s.motion.name}',
        ].join(' · '),
      projects => [
          'Autosave ${s.autosaveMs < 1000 ? '${s.autosaveMs} ms' : '${s.autosaveMs ~/ 1000} s'}',
          'new: ${templateLabel(s.newProjectTemplate)}',
          'export ${exportKindLabel(s.exportKind).toLowerCase()}',
        ].join(' · '),
      performance => [s.performanceMode.label, 'screen ${s.keepAwake.label.toLowerCase()}'].join(' · '),
      ai => switch (AiApp.current.value?.settings) {
          null => 'AI connector off',
          final a => [
              a.enabled ? 'AI connector on' : 'AI connector off',
              a.bind.wire == 'lan' ? 'local network' : 'this device only',
              if (a.publicTunnel) 'public link',
              'without asking: ${levelShort(a.autoAllow).toLowerCase()}',
            ].join(' · '),
        },
      collab => 'Hosting across networks · STUN · path switching',
      privacy => [
          if (selfUpdates) 'Updates: ${(UpdateService.running?.channel ?? UpdateChannel.stable).label}',
          (Telemetry.current?.enabled ?? false) ? 'telemetry on' : 'telemetry off',
        ].join(' · '),
      about => ['v$appVersion', 'feedback and help'].join(' · '),
    };
  }
}

/// A named group of related settings on a section's page (#244; owner, 2026-12-10: "each list should be better
/// organized"): a rounded glass card whose header folds its rows away. [folded] groups (the rarer settings, which
/// were under a More fold) start folded; a user's own choice is remembered ([Settings.settingsGroupFolded]).
enum SettingsCard {
  output(SettingsSection.audio, 'Output', Icons.speaker),
  buffer(SettingsSection.audio, 'Buffer and latency', Icons.timer_outlined),
  listening(SettingsSection.audio, 'Listening and safety', Icons.hearing),
  interruptions(SettingsSection.audio, 'Unplugging and interruptions', Icons.headset_off_outlined, folded: true),
  metronome(SettingsSection.recording, 'Metronome and count-in', Icons.timer_outlined),
  takes(SettingsSection.recording, 'Takes', Icons.layers_outlined),
  input(SettingsSection.recording, 'Audio input', Icons.mic_none),
  timing(SettingsSection.recording, 'Timing and offsets', Icons.av_timer),
  midiDevices(SettingsSection.midi, 'Devices', Icons.usb),
  playing(SettingsSection.midi, 'Playing', Icons.piano_outlined),
  screenKeys(SettingsSection.midi, 'On-screen keys', Icons.touch_app_outlined, folded: true),
  drawing(SettingsSection.roll, 'Drawing notes', Icons.draw_outlined),
  rollTouch(SettingsSection.roll, 'Touch', Icons.pan_tool_alt_outlined, folded: true),
  rollView(SettingsSection.roll, 'Sizes and labels', Icons.height, folded: true),
  playhead(SettingsSection.arrange, 'Following the playhead', Icons.keyboard_double_arrow_right),
  newTracks(SettingsSection.arrange, 'New tracks', Icons.playlist_add),
  arrangeEditing(SettingsSection.arrange, 'Editing and automation', Icons.timeline),
  arrangeView(SettingsSection.arrange, 'Zoom and track sizes', Icons.zoom_in_map),
  live(SettingsSection.code, 'Live coding', Icons.bolt),
  editor(SettingsSection.code, 'Code editor', Icons.code),
  patternEditor(SettingsSection.code, 'Pattern editor', Icons.view_agenda_outlined, folded: true),
  keys(SettingsSection.code, 'Keys and shortcuts', Icons.keyboard_alt_outlined),
  theme(SettingsSection.look, 'Theme', Icons.palette_outlined),
  glass(SettingsSection.look, 'Glass and meters', Icons.blur_on),
  layout(SettingsSection.look, 'Layout', Icons.dashboard_outlined),
  motion(SettingsSection.look, 'Motion', Icons.animation),
  editAnimations(SettingsSection.look, 'What edits animate', Icons.animation_outlined, folded: true),
  touch(SettingsSection.look, 'Touch and haptics', Icons.vibration),
  saving(SettingsSection.projects, 'Saving', Icons.save_outlined),
  newProjects(SettingsSection.projects, 'New projects', Icons.add_box_outlined),
  export(SettingsSection.projects, 'Export', Icons.ios_share),
  storage(SettingsSection.projects, 'Storage', Icons.storage),
  performance(SettingsSection.performance, 'Profile and screen', Icons.speed),
  engine(SettingsSection.performance, 'Memory and engine', Icons.memory),
  aiConnector(SettingsSection.ai, 'AI connector', Icons.smart_toy_outlined),
  aiAccess(SettingsSection.ai, 'Access', Icons.key_outlined),
  collabNetwork(SettingsSection.collab, 'Across networks', Icons.public),
  collabAdvanced(SettingsSection.collab, 'Router, relays and limits', Icons.router_outlined, folded: true),
  updates(SettingsSection.privacy, 'Updates', Icons.system_update_alt),
  privacy(SettingsSection.privacy, 'Privacy', Icons.privacy_tip_outlined),
  about(SettingsSection.about, 'C.A.W', Icons.info_outline),
  help(SettingsSection.about, 'Help and feedback', Icons.help_outline);

  const SettingsCard(this.section, this.title, this.icon, {this.folded = false});
  final SettingsSection section;
  final String title;
  final IconData icon;

  /// Whether the group starts folded (until the user opens it).
  final bool folded;

  /// The group's searchable entries, in page order.
  List<SettingEntry> get entries => [for (final e in settingEntries) if (e.card == this && e.searchable) e];
}

String exportKindLabel(String kind) => switch (kind) {
      'free' => 'Free length',
      'oneShot' => 'One-shot',
      'wavetable' => 'Wavetable',
      'midi' => 'MIDI file',
      _ => 'Loop',
    };

extension SoundQualityLabel on SoundQuality {
  String get label => switch (this) { SoundQuality.eco => 'Eco', SoundQuality.normal => 'Normal', SoundQuality.high => 'High' };
}

extension AudioBufferLabel on AudioBuffer {
  String get label => switch (this) {
        AudioBuffer.auto => 'Auto',
        AudioBuffer.lowLatency => 'Low latency',
        AudioBuffer.battery => 'Battery',
      };
}

/// One setting as the search sees it. [id] is also the row's key on its page (`SettingRow`).
class SettingEntry {
  const SettingEntry(this.id, this.card, this.title, this.description, [this.keywords = const []]) : searchable = true;

  /// A row on a page of its own inside a group (Privacy's): a title for its row, not a search result (search lists
  /// its way in instead).
  const SettingEntry.page(this.id, this.card, this.title, this.description)
      : keywords = const [],
        searchable = false;

  final String id;
  final SettingsCard card;
  final bool searchable;
  final String title, description;
  final List<String> keywords;

  SettingsSection get section => card.section;

  /// The names it had before: the ids folded into it and their titles ([mergedSettings], [formerTitles]), and the
  /// section and group it was in before the 2026-12-10 regrouping ([formerPlaces]).
  List<String> get formerNames => [
        for (final MapEntry(key: old, value: now) in mergedSettings.entries)
          if (now == id) ...[old, idWords(old), ?formerTitles[old]],
        ?formerPlaceOf[id],
      ];

  /// Whether every word of [query] is in the title, description, keywords, group or section name, or an old name.
  bool matches(String query) {
    final words = query.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
    if (words.isEmpty) return false;
    final text = '$title $description ${keywords.join(' ')} ${card.title} ${section.title} ${formerNames.join(' ')}'
        .toLowerCase();
    return words.every(text.contains);
  }
}

/// An id as words: `midi.keysFixedVelocity` is "midi keys fixed velocity".
String idWords(String id) => id
    .replaceAllMapped(RegExp(r'([a-z])([A-Z])'), (m) => '${m[1]} ${m[2]}')
    .replaceAll('.', ' ')
    .toLowerCase();

typedef _E = SettingEntry;
typedef _C = SettingsCard;

/// Every setting on every page, in page order (section, card, then the card's rows). Each id is here once: one
/// setting, one place (#244); a second way to it links here.
const List<SettingEntry> settingEntries = [
  _E('audio.status', _C.output, 'Device now', 'What the audio device runs at: backend, device, rate, buffer and latency',
      ['latency', 'ms', 'running', 'backend', 'aaudio', 'wasapi']),
  _E('audio.device', _C.output, 'Output device', 'Where the sound plays; the system default follows the phone',
      ['speaker', 'headphones', 'usb', 'interface', 'output', 'sound card']),
  _E('audio.rate', _C.output, 'Sample rate', 'The rate the engine runs at: 44.1, 48, 88.2 or 96 kHz',
      ['khz', 'hz', 'quality', '44100', '48000', '96000']),
  _E('audio.test', _C.output, 'Test tone', 'Plays 440 Hz for a moment to check the output', ['beep', 'sine', 'check', 'a4']),
  _E('audio.buffer', _C.buffer, 'Buffer size', 'The callback size in frames, down to the smallest the device gives',
      ['latency', 'frames', 'period', 'samples', 'ms', 'delay']),
  _E('audio.mode', _C.buffer, 'Buffer mode', 'Auto, Low latency or Battery: the size and power path when Buffer size is Auto',
      ['latency', 'battery', 'power', 'low latency', 'mmap']),
  _E('audio.outputLatency', _C.buffer, 'Latency', 'How late Bluetooth, USB or HDMI output and the microphone are, per device',
      ['bluetooth', 'delay', 'late', 'offset', 'compensation', 'a2dp', 'headphones', 'calibrate', 'tap along',
       'loopback', 'microphone', 'sync', 'playhead', 'meters']),
  _E('audio.bufferTuning', _C.buffer, 'Find the smallest stable buffer', 'While playing, the buffer shrinks until it plays steadily and grows after a dropout',
      ['buffer', 'latency', 'tune', 'tuner', 'automatic', 'dropout', 'glitch', 'aaudio']),
  _E('audio.exclusive', _C.buffer, 'Exclusive mode', 'Take the device for C.A.W alone: AAudio exclusive, WASAPI exclusive',
      ['latency', 'mmap', 'wasapi', 'aaudio', 'low latency', 'exclusive']),
  _E('audio.quality', _C.listening, 'Sound quality', 'Eco, Normal or High: oversampling, unison copies and reverb density',
      ['eco', 'battery', 'oversampling', 'cpu']),
  _E('audio.safetyLimiter', _C.listening, 'Safety limiter', 'A gentle limiter on what plays, to protect ears and speakers; never in exports',
      ['limiter', 'loud', 'ears', 'protect', 'clip', 'volume', 'hearing', 'speaker']),
  _E('audio.monoCheck', _C.listening, 'Mono check', 'Hear the mix in mono, to check what cancels; for listening only, never in exports',
      ['mono', 'stereo', 'phase', 'mix', 'check', 'sum']),
  _E('audio.pauseOnUnplug', _C.interruptions, 'Pause when unplugged', 'Playback stops when headphones or a Bluetooth output disconnect',
      ['headphones', 'bluetooth', 'unplug', 'disconnect', 'noisy', 'speaker', 'pause']),
  _E('audio.background', _C.interruptions, 'Background playback', 'Whether Android restricts C.A.W\'s battery behind other apps (Android). On a Samsung Galaxy, also add C.A.W '
      'to Never sleeping apps (Battery › Background usage limits)',
      ['battery', 'unrestricted', 'background', 'optimization', 'samsung', 'sleep', 'never sleeping', 'sleeping apps']),
  _E('audio.silenceNotifications', _C.interruptions, 'Silence notification sounds while C.A.W is open',
      'Notifications still show but make no sound while C.A.W is in front or playing; needs Do Not Disturb access (Android)',
      ['notification', 'notifications', 'do not disturb', 'dnd', 'silent', 'mute', 'quiet', 'sound', 'ding', 'interrupt']),
  _E('recording.metronome', _C.metronome, 'Metronome', 'Off, click while recording, or click whenever playing',
      ['click', 'beat', 'tempo']),
  _E('recording.countIn', _C.metronome, 'Count-in', 'Bars of clicks before a recording starts from a stop', ['metronome', 'bars']),
  _E('recording.clickSound', _C.metronome, 'Click sound', 'Classic, Wood or Tick', ['metronome', 'beep', 'sound']),
  _E('recording.clickVolume', _C.metronome, 'Click volume', 'How loud the metronome and count-in click', ['metronome', 'level']),
  _E('recording.mode', _C.takes, 'Record mode', 'Where a track already has clips: a new clip of takes, Overdub or Replace',
      ['takes', 'overdub', 'replace', 'record', 'loop', 'comping']),
  _E('audio.punch', _C.takes, 'Punch in and out', 'Record only over the loop range or the time selection',
      ['punch', 'loop', 'selection', 'range']),
  _E('recording.preRoll', _C.takes, 'Pre-roll', 'Bars played before the record point; heard, not recorded',
      ['punch', 'bars', 'lead in']),
  _E('audio.recordFormat', _C.takes, 'Recording format', '32-bit float or 24-bit WAV takes', ['wav', 'bits', 'float', 'format']),
  _E('audio.input', _C.input, 'Audio input', 'Record and monitor audio tracks: asks for the microphone the first time',
      ['microphone', 'mic', 'record', 'input', 'interface', 'permission']),
  _E('audio.inputDevice', _C.input, 'Input device', 'Where audio tracks record from', ['microphone', 'usb', 'interface', 'capture']),
  _E('audio.inputChannels', _C.input, 'Input channels', 'How many of the device\'s channels open (tracks pick theirs)',
      ['mono', 'stereo', 'channels']),
  _E('recording.monitor', _C.input, 'New audio tracks hear', 'A new audio track\'s monitoring: Off, Auto (while armed) or On',
      ['monitor', 'monitoring', 'input', 'hear', 'new track', 'default']),
  _E('audio.latency', _C.timing, 'Measure recording latency', 'A short noise burst finds the round trip, so takes land in time',
      ['latency', 'ping', 'calibrate', 'offset', 'delay', 'loopback']),
  _E('audio.latencyOffset', _C.timing, 'Audio take offset', 'The round trip for audio takes typed in, in milliseconds (instead of the measured one)',
      ['latency', 'offset', 'delay', 'manual', 'compensation', 'recording offset']),
  _E('recording.offset', _C.timing, 'MIDI note offset', 'Writes played MIDI notes this much earlier, for the output delay',
      ['latency', 'compensation', 'delay', 'ms', 'timing', 'recording offset']),
  _E('midi.devices', _C.midiDevices, 'MIDI devices', 'The connected keyboards and pad controllers: on or off, and a light as each plays',
      ['usb', 'bluetooth', 'controller', 'pads', 'keyboard', 'device', 'connect', 'input', 'which keyboard']),
  _E('midi.bluetooth', _C.midiDevices, 'Scan for Bluetooth MIDI', 'Find and connect a Bluetooth LE MIDI keyboard or controller',
      ['bluetooth', 'ble', 'pair', 'wireless']),
  _E('midi.mappings', _C.midiDevices, 'Controller mappings', 'Hardware knobs mapped with Learn MIDI CC; remove them here',
      ['learn', 'cc', 'knob', 'map', 'controller']),
  _E('midi.channel', _C.playing, 'MIDI channel', 'Listen on every channel or on one of 1 to 16', ['channel', 'omni']),
  _E('midi.velocity', _C.playing, 'Velocity curve', 'How hard you play becomes how loud: Linear, Soft, Hard or Fixed (at one velocity)',
      ['velocity', 'dynamics', 'touch', 'sensitivity', 'fixed velocity']),
  _E('midi.thru', _C.playing, 'MIDI thru', 'A keyboard plays the selected track when not recording',
      ['thru', 'through', 'monitor', 'play']),
  _E('midi.mpe', _C.playing, 'MPE', 'MIDI Polyphonic Expression: each note on its own channel bends and presses alone',
      ['mpe', 'expression', 'seaboard', 'linnstrument', 'per-note']),
  _E('midi.bendRange', _C.playing, 'Pitch bend range', 'Semitones a full pitch bend moves', ['bend', 'wheel', 'range', 'semitones']),
  _E('midi.keysVelocity', _C.screenKeys, 'On-screen keys velocity', 'From where a key is touched, or one fixed velocity',
      ['piano', 'pads', 'touch', 'keys', 'fixed velocity']),
  _E('midi.keysOctave', _C.screenKeys, 'On-screen keys octave', 'The octave the keys and pads open on', ['piano', 'pads', 'range']),
  _E('editing.tool', _C.drawing, 'Starting tool', 'Draw (a tap draws a note) or Select (a tap selects)',
      ['tap to draw', 'select', 'pencil', 'tool']),
  _E('editing.grid', _C.drawing, 'Piano roll grid', 'The grid the roll opens with', ['snap', 'quantize', 'resolution', '1/16']),
  _E('editing.snap', _C.drawing, 'Snap to grid', 'Whether the roll opens with snapping on', ['quantize', 'grid']),
  _E('editing.noteLength', _C.drawing, 'New note length', 'Follow the grid, or always this length', ['note', 'length', 'draw']),
  _E('editing.valueGrid', _C.drawing, 'Value grid', 'What velocity, chance and timbre snap to', ['piano roll', 'snap']),
  _E('editing.hearNotes', _C.drawing, 'Hear notes while editing', 'Notes sound as you place, move or bend them',
      ['piano roll', 'preview', 'audition']),
  _E('editing.emptyDrag', _C.rollTouch, 'Drag on empty grid', 'With Draw: scroll, select or draw', ['piano roll', 'touch', 'scroll']),
  _E('editing.grab', _C.rollTouch, 'Grab zone', 'How close to a note\'s end a touch resizes it', ['piano roll', 'resize', 'touch']),
  _E('editing.hold', _C.rollTouch, 'Hold for extras', 'How long holding a note opens its extras', ['piano roll', 'long press']),
  _E('editing.keyNames', _C.rollView, 'Key names', 'Note names on the roll\'s keyboard: none, C, or all', ['piano roll', 'labels']),
  _E('editing.rowHeight', _C.rollView, 'Row height', 'The piano roll\'s key rows', ['piano roll', 'size']),
  _E('editing.velocityLane', _C.rollView, 'Velocity lane', 'The roll\'s velocity lane height', ['piano roll', 'size']),
  _E('editing.chanceLane', _C.rollView, 'Chance lane', 'The roll\'s chance lane height', ['piano roll', 'size', 'probability']),
  _E('editing.gridLines', _C.rollView, 'Grid lines', 'How strong the roll\'s grid lines are', ['piano roll', 'contrast']),
  _E('editing.follow', _C.playhead, 'Follow the playhead', 'The arrangement scrolls to keep the playhead in view while playing',
      ['auto scroll', 'autoscroll', 'scroll', 'playback']),
  _E('editing.followStyle', _C.playhead, 'Follow style', 'Page: the view jumps on near the edge. Smooth: it scrolls on, the '
      'playhead a third in', ['smooth scroll', 'page', 'follow', 'continuous']),
  _E('editing.followResume', _C.playhead, 'Resume after',
      'After you scroll, zoom, drag or select, how long the view waits before following again; Never waits for Play',
      ['auto scroll', 'follow', 'pause', 'delay', 'playback']),
  _E('tracks.instrument', _C.newTracks, 'New MIDI track instrument', 'What a MIDI track Record makes plays; None leaves it empty',
      ['instrument', 'synth', 'default', 'new track', 'flagship']),
  _E('tracks.colors', _C.newTracks, 'Track colours', 'The next colour for each new track, or one colour per kind (MIDI, audio, sampler, folder)',
      ['colour', 'color', 'new track', 'default', 'kind']),
  _E('tracks.naming', _C.newTracks, 'Track names', 'A new track\'s kind and number (MIDI 3), or its instrument\'s name (Flagship 2)',
      ['name', 'naming', 'new track', 'default', 'rename']),
  _E('audio.autoGain', _C.newTracks, 'Auto gain on new devices', 'Each device you add starts with its auto gain on (the ear in its header)',
      ['auto gain', 'loudness', 'gain staging', 'level', 'ear', 'match', 'volume']),
  _E('editing.confirmDelete', _C.arrangeEditing, 'Ask before deleting a track', 'A question before a track or folder goes',
      ['delete', 'confirm', 'remove']),
  _E('recording.automation', _C.arrangeEditing, 'Automation write mode', 'What the transport\'s Automate writes: Touch, Latch, Write or Read',
      ['automate', 'touch', 'latch', 'write', 'read']),
  _E('editing.rememberZoom', _C.arrangeView, 'Remember zoom per project', 'Each project reopens at its arrangement\'s zoom and scroll position',
      ['zoom', 'scroll', 'view', 'position', 'project', 'reopen']),
  _E('editing.wheel', _C.arrangeView, 'Wheel zooms', 'The mouse wheel zooms the arrangement; Ctrl + wheel then scrolls',
      ['mouse', 'zoom', 'scroll', 'ctrl']),
  _E('look.trackHeight', _C.arrangeView, 'Track height', 'Every track\'s row height; Default follows the screen', ['arrange', 'size']),
  _E('look.headerWidth', _C.arrangeView, 'Track header width', 'The arrangement\'s header width; Default follows the screen',
      ['arrange', 'size', 'width']),
  _E('look.trackGap', _C.arrangeView, 'Gap between tracks', 'Space between the arrangement\'s tracks', ['arrange', 'spacing']),
  _E('code.autoUpdate', _C.live, 'Auto-update', 'Code swaps in by itself after you stop typing', ['live coding', 'run']),
  _E('code.delay', _C.live, 'Auto-update delay', 'How long after the last key the code swaps in', ['live coding', 'ms']),
  _E('code.swap', _C.live, 'Swap timing', 'When new code takes over: now, on the beat or on the bar', ['live coding', 'quantize']),
  _E('code.fontSize', _C.editor, 'Font size', 'The code editors\' text size', ['text', 'size', 'zoom']),
  _E('code.tabWidth', _C.editor, 'Tab width', 'Spaces per indent in the C++ editor', ['indent', 'spaces', 'tab']),
  _E('code.lineNumbers', _C.editor, 'Line numbers', 'Numbers in the C++ editor\'s gutter', ['gutter']),
  _E('code.wrap', _C.editor, 'Wrap long lines', 'The C++ editor wraps instead of scrolling sideways', ['word wrap', 'soft wrap']),
  _E('code.solo', _C.patternEditor, 'Solo preview button', 'The pattern editor\'s Solo button', ['audition', 'preview']),
  _E('code.scope', _C.patternEditor, 'Scope', 'The pattern editor\'s oscilloscope', ['oscilloscope', 'waveform']),
  _E('code.barOnTop', _C.patternEditor, 'Run bar on top', 'The key row and Run above the pattern text', ['layout', 'toolbar']),
  _E('keys.bindings', _C.keys, 'Key bindings', 'Choose what each key does', ['shortcuts', 'keyboard', 'hotkeys']),
  _E('keys.hints', _C.keys, 'Key hints', 'A strip of the keys that work where the keyboard focus is',
      ['which-key', 'hints', 'shortcuts', 'help', 'keyboard']),
  _E('keys.keyRow', _C.keys, 'Key row', 'The symbol keys above the phone keyboard', ['symbols', 'toolbar', 'keyboard']),
  _E('keys.vim', _C.keys, 'Vim keys in the code editor', 'With a keyboard: WASD moves, I types, Esc stops typing',
      ['vim', 'modal', 'wasd']),
  _E('keys.vimKeys', _C.keys, 'Vim keys everywhere', 'H J K L move like the arrows in effects, mixer, Files and Settings',
      ['vim', 'hjkl', 'arrows', 'navigation']),
  _E('look.family', _C.theme, 'Theme family', 'Neon, Flat, Dusk, Dawn, Amber or one of your own themes',
      ['colour', 'color', 'palette', 'neon', 'flat', 'dusk', 'dawn', 'amber']),
  _E('look.mode', _C.theme, 'Mode', 'Dark, Light or Follow system: only the palette changes',
      ['dark mode', 'light mode', 'night', 'day', 'system', 'brightness']),
  _E('look.theme', _C.theme, 'Edit theme', 'A whole profile: colours, look, layout and behaviour; edit, import or export',
      ['colour', 'color', 'dark', 'palette', 'profile', 'font', 'corners', 'roundness']),
  _E('look.corners', _C.theme, 'Corners', 'Cut (45° cuts, the default), Soft or Rounded, on panels, buttons, clips and tracks',
      ['cut', 'polygon', 'angled', 'rounded', 'soft', 'shape', 'bevel']),
  _E('look.glass', _C.glass, 'Glass', 'See-through panels over a soft background', ['transparency', 'frosted']),
  _E('look.blur', _C.glass, 'Frosted blur', 'Blur behind sheets and menus', ['glass', 'blur', 'performance']),
  _E('look.glow', _C.glass, 'Music-reactive glow', 'Clips and headers glow with their track\'s level', ['glow', 'meter', 'neon']),
  _E('look.meterFall', _C.glass, 'Meter fall', 'How fast peak meters fall', ['meters', 'peak', 'db']),
  _E('look.layout', _C.layout, 'Layout', 'Auto, Phone or Desktop frame', ['desktop', 'phone', 'tablet', 'dex', 'frame']),
  _E('look.density', _C.layout, 'Density', 'Compact or Comfortable (48 dp touch targets)', ['size', 'compact', 'touch targets']),
  _E('look.leftHanded', _C.layout, 'Left-handed layout', 'The transport\'s buttons and the side rail are mirrored',
      ['left handed', 'lefty', 'mirror', 'transport', 'rail', 'thumb']),
  _E('look.focusShare', _C.layout, 'Focus panel width', 'Phone landscape: the focus view\'s side panel share', ['landscape', 'panel']),
  _E('feel.quickActions', _C.layout, 'Quick actions bar', 'A floating row of shortcut buttons on a phone', ['shortcuts', 'buttons']),
  _E('feel.motion', _C.motion, 'Motion', 'Full, Reduced (fades only) or Off (drags, snapping and presses still move)',
      ['animation', 'reduce motion']),
  _E('feel.editStyle', _C.motion, 'Edit animations', 'How edits animate: Subtle or Playful', ['animation', 'style', 'playful']),
  _E('feel.startupAnimation', _C.motion, 'Full startup animation',
      'Plays the crow animation to its end; off, it shows only while loading', ['intro', 'splash', 'launch', 'logo']),
  _E('feel.edit.notes', _C.editAnimations, 'Animate notes', 'Notes added, deleted and moved', ['animation', 'piano roll']),
  _E('feel.edit.clips', _C.editAnimations, 'Animate clips', 'Clips added, deleted and moved', ['animation', 'arrange']),
  _E('feel.edit.tracks', _C.editAnimations, 'Animate tracks', 'Tracks added, deleted and reordered', ['animation', 'arrange']),
  _E('feel.edit.lengths', _C.editAnimations, 'Animate lengths and sizes', 'Lengths and sizes changing', ['animation', 'resize']),
  _E('feel.edit.panels', _C.editAnimations, 'Animate panels', 'Panels, menus, sheets and pages opening', ['animation', 'sheet', 'page']),
  _E('feel.haptics', _C.touch, 'Haptics', 'A light touch on presses, steps, snaps, grabs and drops', ['vibration', 'feedback']),
  _E('feel.hapticStrength', _C.touch, 'Haptic strength', 'How strong the haptics are', ['vibration', 'intensity']),
  _E('feel.knobDrag', _C.touch, 'Knobs turn with', 'A sideways drag (up and down scrolls), or up and down after a short hold',
      ['knob', 'drag', 'sideways', 'vertical', 'turn', 'scroll']),
  _E('feel.longPress', _C.touch, 'Long-press menus', 'A list near the finger, or a ring', ['menu', 'ring', 'context menu']),
  _E('projects.autosave', _C.saving, 'Autosave', 'How soon after an edit the project is saved', ['save', 'interval', 'delay']),
  _E('projects.restorePoints', _C.saving, 'Restore points kept', 'How many restore points each project keeps',
      ['history', 'backup', 'versions', 'undo']),
  _E('projects.newStart', _C.newProjects, 'New project starts from', 'Blank, or the Mid tempo template', ['template', 'new']),
  _E('projects.newTempo', _C.newProjects, 'New project tempo', 'A blank project\'s BPM', ['bpm', 'tempo', 'new']),
  _E('projects.newMeter', _C.newProjects, 'New project time signature', 'A blank project\'s beats per bar', ['meter', '4/4', 'beats']),
  _E('projects.generatedNames', _C.newProjects, 'Name new projects', 'Short generated names like "Low Roost" instead of "New project"', ['name', 'untitled', 'generated']),
  _E('export.kind', _C.export, 'Default export', 'What the exporter opens on: loop, free length, one-shot, wavetable or MIDI',
      ['format', 'render', 'wav', 'midi']),
  _E('export.rate', _C.export, 'Export sample rate', '44.1 or 48 kHz', ['khz', 'render']),
  _E('export.depth', _C.export, 'Bit depth', '24-bit PCM or 32-bit float', ['bits', 'float', 'pcm', 'wav']),
  _E('export.seconds', _C.export, 'Free length', 'How long a free-length export runs', ['duration', 'seconds', 'tail']),
  _E('export.naming', _C.export, 'File names', 'Project, tempo and length; the project alone; or with the date',
      ['name', 'file', 'naming', 'date']),
  _E('projects.storage', _C.storage, 'Storage used', 'What projects, restore points, themes and caches take', ['space', 'disk', 'size']),
  _E('projects.clearCaches', _C.storage, 'Clear caches', 'Deletes temporary renders waiting to be saved', ['cache', 'space', 'temp']),
  _E('performance.profile', _C.performance, 'Performance profile', 'Full Experience, Balanced, Lightweight or Minimal',
      ['battery', 'speed', 'light mode', 'voices']),
  _E('performance.frameRate', _C.performance, 'Frame rate',
      'Auto: the screen\'s highest rate while anything moves, its lowest when still. Or a cap, to save battery',
      ['fps', 'hz', 'refresh rate', '120', '90', '60', '144', '240', 'smooth', 'battery', 'display', 'screen']),
  _E('performance.keepAwake', _C.performance, 'Keep the screen awake', 'Off, While playing (or recording), or Always while C.A.W is in front',
      ['screen', 'sleep', 'awake', 'display', 'timeout', 'lock', 'battery', 'keep on']),
  _E('performance.memory', _C.engine, 'RAM budget',
      'How much memory C.A.W may use, split between plug-ins, the engine and play-ahead',
      ['memory', 'ram', 'mb', 'samples', 'play-ahead', 'plugins', 'cache']),
  _E('performance.benchmark', _C.engine, 'Benchmark', 'How much this device can play: tracks, voices and effects, and what takes the time',
      ['stress test', 'test', 'speed', 'cpu', 'tracks', 'voices', 'limits', 'score']),
  _E('performance.hardware', _C.engine, 'Engine hardware and plan',
      'Cores, work-memory budget, SIMD and GPU compute the engine found, and the workers, jobs and batch size it plans',
      ['cpu', 'cores', 'memory', 'simd', 'threads', 'workers', 'jobs', 'workload', 'plan']),
  _E('ai.enabled', _C.aiConnector, 'AI connector', 'Lets an AI client you already use read and edit the open song',
      ['ai', 'mcp', 'claude', 'assistant', 'agent', 'connector', 'llm']),
  _E('ai.listen', _C.aiConnector, 'Where it listens', 'This device only, or the local network over TLS',
      ['ai', 'lan', 'network', 'wifi', 'localhost', 'tls']),
  _E('ai.tunnel', _C.aiConnector, 'Let an AI in',
      'One secret link, through Cloudflare, that any AI app can use to reach this song, also on mobile data',
      ['ai', 'let in', 'chatgpt', 'tunnel', 'cloudflare', 'public', 'claude.ai', 'cloud', 'internet', 'mobile data', 'link']),
  _E('ai.autoAllow', _C.aiConnector, 'Runs without asking', 'What an AI may do before C.A.W asks you',
      ['ai', 'permission', 'allow', 'ask', 'level']),
  _E('ai.rules', _C.aiAccess, 'Always allowed', 'What you allowed always, with revoke', ['ai', 'rule', 'revoke', 'permission']),
  _E('ai.context', _C.aiAccess, 'AI context', 'About me, persona, your AI notes and context files for every AI',
      ['ai', 'context', 'persona', 'about me', 'notes', 'memory', 'files']),
  _E('ai.token', _C.aiAccess, 'Token', 'Make a new token; clients using the old one are refused', ['ai', 'token', 'key', 'secret']),
  _E('ai.log', _C.aiAccess, 'Activity log', 'Keeps which client did what and the AI\'s edits', ['ai', 'history', 'log']),
  _E('collab.portOpening', _C.collabNetwork, 'Open a port on the router',
      'When you host for people on other networks, C.A.W asks the router to let them in (UPnP, NAT-PMP, PCP)',
      ['upnp', 'nat', 'port', 'router', 'forwarding', 'internet', 'hosting', 'mobile data']),
  _E('collab.stun', _C.collabNetwork, 'Find my internet address (STUN)',
      'Ask a public STUN server which address your connection comes from: ask first, on or off',
      ['stun', 'public address', 'ip', 'nat', 'cloudflare', 'consent']),
  _E('collab.autoSwitch', _C.collabNetwork, 'Switch to a better connection by itself',
      'In a session, move to a clearly faster path to the host without a gap',
      ['path', 'switch', 'roaming', 'wifi', 'mobile data', 'seamless']),
  _E('collab.fixedPort', _C.collabAdvanced, 'Fixed port', 'Host on one port (7420) instead of any free one: for a manual router rule',
      ['port', '7420', 'router', 'forwarding']),
  _E('collab.listed', _C.collabAdvanced, 'Show the session to people who ask',
      'Off: someone who asks your address from outside learns nothing of the session', ['listed', 'unlisted', 'name', 'privacy']),
  _E('collab.kinds', _C.collabAdvanced, 'Addresses in invites', 'Which kinds of address invites carry',
      ['invite', 'ipv6', 'lan', 'relay', 'address', 'candidates']),
  _E('collab.selfTest', _C.collabAdvanced, 'Test the router port', 'Try the outside address from this device once the port is open',
      ['test', 'reachability', 'hairpin']),
  _E('collab.keyPerNetwork', _C.collabAdvanced, 'A new host key per network',
      'Harder to recognise this device across networks; people trust a new key each time', ['key', 'fingerprint', 'privacy', 'certificate']),
  _E('collab.relays', _C.collabAdvanced, 'Relays', 'Forwarders you run that pass connections through to this device',
      ['relay', 'forwarder', 'proxy', 'vps', 'server']),
  _E('collab.limits', _C.collabAdvanced, 'Connection limits', 'How many connections at once, from outside and per address',
      ['limits', 'connections', 'flood', 'rate']),
  _E('about.updates', _C.updates, 'Updates', 'This version, the last check, Check now and Update now',
      ['update', 'upgrade', 'new version', 'release', 'download']),
  _E('about.updates.check', _C.updates, 'Check for updates automatically', 'Once a day at most, after the app has opened',
      ['update', 'check', 'automatic']),
  _E('about.updates.prompts', _C.updates, 'Ask when an update is found', 'A small prompt after the app opens: Update, Not now or Don\'t ask again',
      ['update', 'prompt', 'ask', 'notify']),
  _E('about.updates.channel', _C.updates, 'Update channel', 'Stable, Beta or Every change', ['update', 'channel', 'beta', 'stable', 'alpha']),
  _E('about.updates.install', _C.updates, 'Install updates automatically', 'Off by default: downloads and installs new releases when the app is idle',
      ['update', 'automatic', 'install', 'background']),
  _E('about.updates.versions', _C.updates, 'Install another version…', 'Every release in the channel, older ones too',
      ['downgrade', 'older', 'version', 'rollback', 'release']),
  _E('about.privacy', _C.privacy, 'Privacy', 'Anonymous telemetry on or off, exactly what is sent, My data, the Privacy Policy and Terms',
      ['privacy', 'telemetry', 'analytics', 'tracking', 'data', 'delete', 'receipts', 'my data', 'gdpr', 'policy',
       'terms', 'conditions', 'legal', 'dashboard']),
  _E.page('privacy.telemetry', _C.privacy, 'Send anonymous telemetry', 'One report a day about how C.A.W runs, published openly'),
  _E.page('privacy.whatsSent', _C.privacy, 'Show exactly what\'s sent', 'The reports waiting to be sent and today\'s so far, as JSON'),
  _E.page('privacy.myData', _C.privacy, 'My data', 'Your reports: check them on the server, export the receipts, delete them'),
  _E.page('privacy.policy', _C.privacy, 'Privacy Policy', 'What is sent, where it goes and how to delete it (bundled copy)'),
  _E.page('privacy.terms', _C.privacy, 'Terms', 'The beta\'s terms of use (bundled copy)'),
  _E.page('privacy.dashboard', _C.privacy, 'Public dashboard', 'Everything collected, from every device'),  _E('about.beta', _C.about, 'Version', 'The open alpha\'s version', ['version', 'alpha', 'beta', 'build']),
  _E('about.whatsNew', _C.about, 'What\'s new', 'What changed in each version, from 1.0.0 (the changelog)',
      ['changelog', 'changes', 'release notes', 'new', 'history', 'version']),
  _E('about.licences', _C.about, 'Licences', 'Open-source licences, JetBrains Mono included', ['license', 'licence', 'open source']),
  _E('about.feedback', _C.help, 'Send feedback', 'A bug, an idea, something confusing or praise, posted publicly',
      ['feedback', 'idea', 'suggestion', 'bug', 'praise', 'contact']),
  _E('about.report', _C.help, 'Report a problem', 'Copies a report to paste into a new issue', ['bug', 'issue', 'feedback']),
  _E('about.diagnostics', _C.help, 'Engine diagnostics', 'CPU, peaks, the master scope and spectrum, and signal paths',
      ['engine', 'lab', 'diagnostics', 'cpu', 'scope', 'spectrum', 'debug']),
];

/// Ids folded into another (the settings rework, #244, and the kit rework, 2026-12-10), each to the one place it now
/// lives. Search still finds the place by the old id and its title ([formerTitles]).
const Map<String, String> mergedSettings = {
  'about.policy': 'privacy.policy',
  'about.terms': 'privacy.terms',
  'privacy.feedback': 'about.feedback',
  'performance.plan': 'performance.hardware',
  'midi.device': 'midi.devices',
  'midi.fixedVelocity': 'midi.velocity',
  'midi.keysFixedVelocity': 'midi.keysVelocity',
};

/// The titles the [mergedSettings] ids had.
const Map<String, String> formerTitles = {
  'about.policy': 'Privacy Policy',
  'about.terms': 'Terms',
  'privacy.feedback': 'Send feedback',
  'performance.plan': 'Workload plan',
  'midi.device': 'MIDI keyboard',
  'midi.fixedVelocity': 'Fixed velocity',
  'midi.keysFixedVelocity': 'On-screen keys fixed velocity',
};

/// Where each setting was before the sections were regrouped (owner, 2026-12-10), as "section › group": search finds
/// a setting by its old place too ("Quality and buffer", "Appearance and feel").
const Map<String, List<String>> formerPlaces = {
  'Sound › Audio devices': [
      'audio.status', 'audio.device', 'audio.input', 'audio.inputDevice', 'audio.inputChannels', 'audio.rate',
      'audio.pauseOnUnplug', 'audio.test'],
  'Sound › Quality and buffer': [
      'audio.quality', 'audio.buffer', 'audio.mode', 'audio.safetyLimiter', 'audio.bufferTuning', 'audio.autoGain',
      'audio.monoCheck', 'audio.exclusive', 'audio.background', 'audio.silenceNotifications'],
  'Sound › Latency and Bluetooth': ['audio.outputLatency', 'audio.latency', 'audio.latencyOffset', 'recording.offset'],
  'Sound › Recording and metronome': [
      'recording.metronome', 'recording.countIn', 'recording.mode', 'audio.punch', 'recording.clickSound',
      'recording.clickVolume', 'recording.preRoll', 'recording.monitor', 'audio.recordFormat'],
  'Sound › MIDI and controllers': [
      'midi.devices', 'midi.channel', 'midi.velocity', 'midi.thru', 'midi.bluetooth', 'midi.mpe', 'midi.bendRange',
      'midi.mappings', 'midi.keysVelocity', 'midi.keysOctave'],
  'Editing › Arrange': [
      'editing.follow', 'editing.followStyle', 'editing.confirmDelete', 'editing.rememberZoom',
      'editing.followResume', 'editing.wheel'],
  'Editing › New tracks': ['tracks.instrument', 'tracks.colors', 'tracks.naming'],
  'Editing › Piano roll': [
      'editing.grid', 'editing.snap', 'editing.tool', 'editing.noteLength', 'editing.hearNotes', 'editing.keyNames',
      'editing.emptyDrag', 'editing.valueGrid', 'editing.rowHeight', 'editing.velocityLane', 'editing.chanceLane',
      'editing.gridLines', 'editing.grab', 'editing.hold'],
  'Editing › Automation': ['recording.automation'],
  'Appearance and feel › Theme and glass': [
      'look.family', 'look.mode', 'look.theme', 'look.corners', 'look.glass', 'look.blur', 'look.glow',
      'look.meterFall'],
  'Appearance and feel › Layout and sizes': [
      'look.layout', 'look.density', 'look.leftHanded', 'look.trackGap', 'look.headerWidth', 'look.trackHeight',
      'look.focusShare'],
  'Appearance and feel › Motion': [
      'feel.motion', 'feel.editStyle', 'feel.edit.notes', 'feel.edit.clips', 'feel.edit.tracks', 'feel.edit.lengths',
      'feel.edit.panels', 'feel.startupAnimation'],
  'Appearance and feel › Haptics and menus': [
      'feel.haptics', 'feel.hapticStrength', 'feel.longPress', 'feel.knobDrag', 'feel.quickActions'],
  'Projects and export › Saving': ['projects.autosave', 'projects.restorePoints'],
  'Projects and export › New projects': [
      'projects.newStart', 'projects.newTempo', 'projects.newMeter', 'projects.generatedNames'],
  'Projects and export › Export': ['export.kind', 'export.rate', 'export.depth', 'export.seconds', 'export.naming'],
  'Projects and export › Storage': ['projects.storage', 'projects.clearCaches'],
  'AI › AI connector': ['ai.enabled', 'ai.listen', 'ai.tunnel', 'ai.autoAllow'],
  'AI › Access': ['ai.rules', 'ai.context', 'ai.token', 'ai.log'],
  'Collaboration › Across networks': [
      'collab.portOpening', 'collab.stun', 'collab.autoSwitch', 'collab.fixedPort', 'collab.listed', 'collab.kinds',
      'collab.selfTest', 'collab.keyPerNetwork', 'collab.relays', 'collab.limits'],
  'App › Performance': [
      'performance.profile', 'performance.frameRate', 'performance.keepAwake', 'performance.memory',
      'performance.benchmark', 'performance.hardware'],
  'App › Code editor': [
      'code.autoUpdate', 'code.delay', 'code.swap', 'code.fontSize', 'code.tabWidth', 'code.lineNumbers',
      'code.wrap', 'code.solo', 'code.scope', 'code.barOnTop'],
  'App › Keys and shortcuts': ['keys.bindings', 'keys.hints', 'keys.keyRow', 'keys.vim', 'keys.vimKeys'],
  'App › About': ['about.beta', 'about.whatsNew', 'about.diagnostics', 'about.licences'],
  'App › Updates': [
      'about.updates', 'about.updates.check', 'about.updates.prompts', 'about.updates.channel',
      'about.updates.install', 'about.updates.versions'],
  'App › Privacy and feedback': [
      'about.privacy', 'about.feedback', 'about.report', 'privacy.telemetry', 'privacy.whatsSent', 'privacy.myData',
      'privacy.policy', 'privacy.terms', 'privacy.dashboard'],
};

/// [formerPlaces] by id.
final Map<String, String> formerPlaceOf = {
  for (final MapEntry(key: place, value: ids) in formerPlaces.entries)
    for (final id in ids) id: place,
};

/// Settings that exist only on Android (their rows hide elsewhere, so search leaves them out there).
const androidOnlySettings = {'audio.background', 'audio.bufferTuning', 'audio.silenceNotifications'};

/// Whether [e]'s row is on its page on this platform and build (the Play build has no Updates rows).
bool settingAvailable(SettingEntry e) =>
    e.section.available &&
    (!androidOnlySettings.contains(e.id) || Platform.isAndroid) && (selfUpdates || !e.id.startsWith('about.updates'));

/// The entries matching [query], grouped by section in page order.
Map<SettingsSection, List<SettingEntry>> searchSettings(String query) {
  final out = <SettingsSection, List<SettingEntry>>{};
  for (final e in settingEntries) {
    if (e.searchable && settingAvailable(e) && e.matches(query)) (out[e.section] ??= []).add(e);
  }
  return out;
}

SettingEntry? settingEntry(String id) => settingEntries.where((e) => e.id == id).firstOrNull;

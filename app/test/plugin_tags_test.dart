// Plug-in tags: the one table mapping VST3 sub categories, LV2 classes and CLAP features to tags, the key one plug-in's formats share, and the user's tags on disk.
import 'dart:convert';
import 'dart:io';

import 'package:caw/engine/engine.dart' show PluginFormat;
import 'package:caw/model/device_names.dart';
import 'package:caw/model/plugin_discovery.dart';
import 'package:caw/model/plugin_library.dart';
import 'package:caw/model/plugin_tags.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('format tags', () {
    test('VST3 sub categories, one per entry or "|"-joined', () {
      expect(formatTags(['Fx', 'Delay']), ['Delay']);
      expect(formatTags(['Fx|Reverb']), ['Reverb']);
      expect(formatTags(['Instrument|Drum']), ['Instrument', 'Drums']);
      expect(formatTags(['Fx|Pitch Shift', 'Fx|Vocals']), ['Pitch', 'Vocals']);
      expect(formatTags(['Instrument|Synth|Sampler']), ['Instrument', 'Synth', 'Sampler']);
    });

    test('LV2 classes, by prefix or full URI', () {
      expect(formatTags(['http://lv2plug.in/ns/lv2core#ReverbPlugin']), ['Reverb']);
      expect(formatTags(['lv2:ParaEQPlugin', 'lv2:MultiEQPlugin', 'lv2:Plugin']), ['EQ']);
      expect(formatTags(['lv2:InstrumentPlugin']), ['Instrument']);
      expect(formatTags(['lv2:CompressorPlugin', 'lv2:DynamicsPlugin']), ['Compressor', 'Dynamics']);
    });

    test('CLAP features', () {
      expect(formatTags(['audio-effect', 'pitch-correction', 'de-esser', 'stereo']), ['Pitch correction', 'De-esser']);
      expect(formatTags(['instrument', 'drum-machine']), ['Instrument', 'Drums']);
    });

    test('an unknown word adds nothing', () => expect(formatTags(['acme:magic', 'Fx|Other']), isEmpty));

    // Every word of the three vocabularies, as their headers list them (read 2026-12-10).
    const vst3 = ['Fx', 'Analyzer', 'Bass', 'Channel Strip', 'Delay', 'Distortion', 'Drums', 'Dynamics', 'EQ', 'Filter',
      'Generator', 'Guitar', 'Instrument', 'External', 'Mastering', 'Microphone', 'Modulation', 'Network',
      'Pitch Shift', 'Restoration', 'Reverb', 'Spatial', 'Surround', 'Tools', 'Vocals', 'Drum', 'Piano', 'Sampler',
      'Synth'];
    const lv2 = ['Plugin', 'GeneratorPlugin', 'InstrumentPlugin', 'OscillatorPlugin', 'UtilityPlugin', 'ConverterPlugin',
      'AnalyserPlugin', 'MixerPlugin', 'SimulatorPlugin', 'DelayPlugin', 'ModulatorPlugin', 'ReverbPlugin',
      'PhaserPlugin', 'FlangerPlugin', 'ChorusPlugin', 'FilterPlugin', 'LowpassPlugin', 'BandpassPlugin',
      'HighpassPlugin', 'CombPlugin', 'AllpassPlugin', 'EQPlugin', 'ParaEQPlugin', 'MultiEQPlugin', 'SpatialPlugin',
      'SpectralPlugin', 'PitchPlugin', 'AmplifierPlugin', 'EnvelopePlugin', 'DistortionPlugin', 'WaveshaperPlugin',
      'DynamicsPlugin', 'CompressorPlugin', 'ExpanderPlugin', 'LimiterPlugin', 'GatePlugin', 'FunctionPlugin',
      'ConstantPlugin', 'MIDIPlugin'];
    const clap = ['instrument', 'audio-effect', 'note-effect', 'note-detector', 'analyzer', 'synthesizer', 'sampler',
      'drum', 'drum-machine', 'filter', 'phaser', 'equalizer', 'de-esser', 'phase-vocoder', 'granular',
      'frequency-shifter', 'pitch-shifter', 'distortion', 'transient-shaper', 'compressor', 'expander', 'gate',
      'limiter', 'flanger', 'chorus', 'delay', 'reverb', 'tremolo', 'glitch', 'utility', 'pitch-correction',
      'restoration', 'multi-effects', 'mixing', 'mastering', 'mono', 'stereo', 'surround', 'ambisonic'];
    test('the table has every word of the three formats (a tag, or none on purpose)', () {
      for (final w in [...vst3, ...lv2.map((c) => 'lv2:$c'), ...clap]) {
        expect(formatTagWords.containsKey(formatTagWord(w)), isTrue, reason: w);
      }
    });

    test('a tag says what a built-in does in its own words where one fits', () {
      final words = {for (final n in DeviceNames.table.values) ...n.words};
      // Tags no built-in has a word for (no built-in amp, surround or multi-effect yet).
      const own = {'amp', 'surround', 'channel strip', 'multi-effects', 'generator', 'instrument', 'synth', 'flanger',
        'chorus', 'frequency shift', 'utility', 'analyzer', 'dynamics', 'modulation'};
      for (final t in formatTagWords.values.nonNulls.toSet()) {
        expect(words.contains(t.toLowerCase()) || own.contains(t.toLowerCase()), isTrue, reason: t);
      }
    });

    test('a VST3 file is tagged from moduleinfo.json without loading it', () {
      final file = PluginFile(path: '/v/Echo.vst3', format: PluginFormat.vst3, size: 1, modified: 1,
          classes: const [ModuleClass(name: 'Echo', subCategories: ['Fx', 'Delay'])]);
      expect(pluginFormatTags(PluginEntry(name: 'Echo', file: file)), ['Delay']);
    });
  });

  group('keys', () {
    PluginEntry entry(String path, PluginFormat format, {String vendor = 'Acme', bool instrument = false}) =>
        PluginEntry(name: 'Acme Verb', file: PluginFile(path: path, format: format, size: 1, modified: 1),
            componentId: 'id.$path', instrument: instrument, vendor: vendor);

    test('one plug-in\'s formats share a key, which a rescan keeps', () {
      final clap = entry('/a.clap', PluginFormat.clap), vst3 = entry('/b.vst3', PluginFormat.vst3);
      final lv2 = entry('/c.lv2', PluginFormat.lv2);
      expect(tagKeyOfPlugin(clap), tagKeyOfPlugin(vst3));
      expect(tagKeyOfPlugin(clap), tagKeyOfPlugin(lv2));
      expect(tagKeyOfPlugin(entry('/moved/a.clap', PluginFormat.clap)), tagKeyOfPlugin(clap));
    });

    test('an instrument and an effect of one name don\'t; an unknown vendor keeps the row\'s key', () {
      expect(tagKeyOfPlugin(entry('/a.clap', PluginFormat.clap)),
          isNot(tagKeyOfPlugin(entry('/a.clap', PluginFormat.clap, instrument: true))));
      final anon = entry('/a.clap', PluginFormat.clap, vendor: '');
      expect(tagKeyOfPlugin(anon), anon.key);
    });
  });

  group('the user\'s tags', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('caw-tags'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('added, removed and hidden tags are kept across a restart', () async {
      final file = File('${dir.path}/plugin-tags.json');
      final a = PluginTags(file);
      await a.load();
      expect(a.add('k', '  warm  pad '), TagAdd.added);
      expect(a.add('k', 'WARM PAD'), TagAdd.duplicate);
      expect(a.add('k', '   '), TagAdd.empty);
      expect(a.add('k', 'shimmer'), TagAdd.added);
      a.remove('k', 'shimmer');
      a.setHidden('k', 'Reverb', true);
      await a.saved;

      final b = PluginTags(file);
      await b.load();
      expect(b.userOf('k'), ['warm pad']);
      expect(b.hiddenOf('k'), ['Reverb']);
      expect(b.shown('k', ['Reverb', 'Delay']), ['Delay', 'warm pad']);
      b.setHidden('k', 'Reverb', false);
      expect(b.shown('k', ['Reverb']), ['Reverb', 'warm pad']);
      await b.saved; // its write ends before the folder goes
    });

    test('an edit made before the file is read is merged, not overwritten, and the file keeps its tags', () async {
      final file = File('${dir.path}/plugin-tags.json');
      file.writeAsStringSync('{"v": 1, "user": {"k": ["old"], "j": ["kept"]}, "hidden": {}}');
      final t = PluginTags(file);
      expect(t.add('k', 'early'), TagAdd.added, reason: 'before load() is even called');
      await t.load();
      expect(t.userOf('k'), ['old', 'early']);
      expect(t.userOf('j'), ['kept']);
      await t.saved;
      final again = PluginTags(file);
      await again.load();
      expect(again.userOf('k'), ['old', 'early']);
      expect(again.userOf('j'), ['kept'], reason: 'the early write did not drop the file\'s tags');
    });

    test('a damaged or hostile file is read with limits', () async {
      final file = File('${dir.path}/plugin-tags.json');
      final many = [for (var i = 0; i < 40; i++) '"t$i"'].join(',');
      file.writeAsStringSync('{"user": {"k": ["a\\u0000b", "", "AB", $many, 5], '
          '"${'k' * (PluginTags.maxKeyLength + 1)}": ["long key"]}, "hidden": "nope"}');
      final t = PluginTags(file);
      await t.load();
      expect(t.userOf('k'), hasLength(PluginTags.maxTags), reason: 'distinct tags, cut at the count');
      expect(t.userOf('k').take(2), ['ab', 't0'], reason: 'control characters dropped, "AB" the same as "ab"');
      expect(t.user, hasLength(1), reason: 'a key over the length is skipped');
      expect(t.hidden, isEmpty);

      final keys = {for (var i = 0; i < PluginTags.maxKeys + 10; i++) '"k$i"': '["x"]'};
      file.writeAsStringSync('{"user": {${keys.entries.map((e) => '${e.key}: ${e.value}').join(',')}}}');
      final k = PluginTags(file);
      await k.load();
      expect(k.user, hasLength(PluginTags.maxKeys));

      file.writeAsStringSync('not json');
      final u = PluginTags(file);
      await u.load();
      expect(u.user, isEmpty);

      file.writeAsStringSync('{"user": {"k": ["x"]}, "pad": "${'x' * (2 * PluginTags.maxFileBytes)}"}');
      final big = PluginTags(file);
      await big.load();
      expect(big.user, isEmpty, reason: 'over the read cap');
    });

    test('a tag is cut by characters; a device keeps at most its count', () {
      final t = PluginTags(null);
      t.add('k', 'x' * 100);
      expect(t.userOf('k').single.length, PluginTags.maxLength);
      final emoji = '\u{1F3B8}' * 40; // a guitar, two UTF-16 units each
      t.add('e', emoji);
      expect(t.userOf('e').single, '\u{1F3B8}' * PluginTags.maxLength, reason: 'never half a character');
      for (var i = 0; i < 40; i++) {
        t.add('k', 'tag $i');
      }
      expect(t.userOf('k'), hasLength(PluginTags.maxTags));
      expect(t.add('k', 'one more'), TagAdd.full);
    });

    test('edits keep the read\'s limits: key length, key count and the file size', () {
      final t = PluginTags(null);
      expect(t.add('k' * (PluginTags.maxKeyLength + 1), 'x'), TagAdd.noRoom);
      expect(t.setHidden('k' * (PluginTags.maxKeyLength + 1), 'Delay', true), isFalse);
      for (var i = 0; i < PluginTags.maxKeys; i++) {
        t.user['k$i'] = ['x'];
      }
      expect(t.add('one more', 'x'), TagAdd.noRoom, reason: 'at the key count');
      expect(t.add('k0', 'y'), TagAdd.added, reason: 'a device already kept still takes one');

      // Long keys with full tags reach the size cap before the counts.
      final f = PluginTags(null);
      final full = [for (var n = 0; n < PluginTags.maxTags; n++) '${'\u{1F3B8}' * 30}$n'];
      for (var i = 0; i < 410; i++) {
        f.user['${'k' * (PluginTags.maxKeyLength - 6)}$i'] = full; // about 2.7 KB each, about 1 MB in all
      }
      var refused = false;
      for (var i = 0; i < 40 && !refused; i++) {
        for (var n = 0; n < PluginTags.maxTags && !refused; n++) {
          refused = f.add('last $i', '${'\u{1F3B8}' * 30}$n') == TagAdd.noRoom;
        }
      }
      expect(f.user.length, lessThan(PluginTags.maxKeys));
      expect(refused, isTrue, reason: 'the size cap, before the counts');
      expect(utf8.encode(jsonEncode({'v': 1, 'user': f.user, 'hidden': f.hidden})).length,
          lessThanOrEqualTo(PluginTags.maxFileBytes));
    });

    test('tags set on a file before it loads move to the plug-ins it holds', () {
      final file = PluginFile(path: '/p/Verb.clap', format: PluginFormat.clap, size: 1, modified: 1);
      final before = PluginEntry(name: 'Verb', file: file);
      final t = PluginTags(null);
      t.add(tagKeyOfPlugin(before), 'plate');
      t.setHidden(tagKeyOfPlugin(before), 'Reverb', true);
      final loaded = PluginEntry(name: 'Verb', file: file, componentId: 'com.acme.verb', instrument: false,
          vendor: 'Acme');
      t.adopt([loaded]);
      expect(t.userOf(tagKeyOfPlugin(loaded)), ['plate']);
      expect(t.hiddenOf(tagKeyOfPlugin(loaded)), ['Reverb']);
      expect(t.userOf(tagKeyOfPlugin(before)), isEmpty, reason: 'moved, not copied');
    });

    test('a moduleinfo.json key another row still has is copied, not moved', () {
      ModuleClass echo() => const ModuleClass(name: 'Echo', vendor: 'Acme', subCategories: ['Fx', 'Delay']);
      final one = PluginFile(path: '/a/Echo.vst3', format: PluginFormat.vst3, size: 1, modified: 1, classes: [echo()]);
      final two = PluginFile(path: '/b/Echo.vst3', format: PluginFormat.vst3, size: 1, modified: 1, classes: [echo()]);
      final shared = tagKeyOfFile(one);
      expect(tagKeyOfFile(two), shared);
      final t = PluginTags(null);
      t.add(shared, 'slapback');
      // The first copy loads and names its vendor differently, so its key differs; the second isn't loaded.
      final loaded = PluginEntry(name: 'Echo', file: one, componentId: 'vst3.01', instrument: false, vendor: 'Acme Inc');
      final waiting = PluginEntry(name: 'Echo', file: two, instrument: false, vendor: 'Acme');
      t.adopt([loaded, waiting]);
      expect(t.userOf(tagKeyOfPlugin(loaded)), ['slapback']);
      expect(t.userOf(shared), ['slapback'], reason: 'the second copy still shows it');
      // Copied once: a tag removed from the loaded plug-in doesn't come back.
      t.remove(tagKeyOfPlugin(loaded), 'slapback');
      t.add(tagKeyOfPlugin(loaded), 'own');
      t.adopt([loaded, waiting]);
      expect(t.userOf(tagKeyOfPlugin(loaded)), ['own']);
      // With no row left keeping it, it moves.
      t.adopt([loaded]);
      expect(t.userOf(shared), isEmpty);
      expect(t.userOf(tagKeyOfPlugin(loaded)), ['own', 'slapback']);
    });

    /// Fills [t] with long keys of full tags to within [room] bytes of [PluginTags.maxFileBytes].
    void fill(PluginTags t, int room) {
      final full = [for (var n = 0; n < PluginTags.maxTags; n++) '${'\u{1F3B8}' * 30}$n'];
      for (var i = 0; ; i++) {
        t.user['${'k' * 390}$i'] = full;
        if (utf8.encode(jsonEncode({'v': 1, 'user': t.user, 'hidden': t.hidden})).length >
            PluginTags.maxFileBytes - room) {
          t.user.remove('${'k' * 390}$i');
          return;
        }
      }
    }

    int size(PluginTags t) => utf8.encode(jsonEncode({'v': 1, 'user': t.user, 'hidden': t.hidden})).length;

    test('a move that would take the file over its size waits', () {
      final file = PluginFile(path: '/p/Trio.clap', format: PluginFormat.clap, size: 1, modified: 1);
      final t = PluginTags(null);
      final fileKey = tagKeyOfPlugin(PluginEntry(name: 'Trio', file: file));
      fill(t, 4000);
      t.user[fileKey] = [for (var n = 0; n < PluginTags.maxTags; n++) '${'\u{1F3B8}' * 30}$n'];
      final three = [
        for (final id in ['a', 'b', 'c'])
          PluginEntry(name: 'Trio $id', file: file, componentId: 'com.trio.$id', instrument: false, vendor: 'Trio'),
      ];
      t.adopt(three); // three copies of 2 KB of tags: over
      expect(t.userOf(fileKey), hasLength(PluginTags.maxTags), reason: 'left where it was');
      expect(t.userOf(tagKeyOfPlugin(three.first)), isEmpty);
      expect(size(t), lessThanOrEqualTo(PluginTags.maxFileBytes));
    });

    test('a file and edits made before it was read that don\'t fit together: the file wins, and stays readable',
        () async {
      final file = File('${dir.path}/plugin-tags.json');
      final a = PluginTags(file);
      await a.load();
      fill(a, 1500);
      a.add('last', 'x'); // a write, within the limits
      await a.saved;
      expect(file.lengthSync(), lessThanOrEqualTo(PluginTags.maxFileBytes));

      final b = PluginTags(file);
      // About 6 KB: fits on its own, not with the file (at most about 4 KB from its cap).
      for (final key in ['early', 'early 2', 'early 3']) {
        for (var n = 0; n < PluginTags.maxTags; n++) {
          b.add(key, '${'\u{1F3B8}' * 30}$n');
        }
      }
      await b.load();
      expect(b.userOf('early'), isEmpty, reason: 'the file won');
      expect(b.userOf('last'), ['x']);
      expect(size(b), lessThanOrEqualTo(PluginTags.maxFileBytes));
      await b.saved;
      expect(file.lengthSync(), lessThanOrEqualTo(PluginTags.maxFileBytes));
      final c = PluginTags(file);
      await c.load();
      expect(c.userOf('last'), ['x'], reason: 'it still reads');
    });

    test('a VST3 file not loaded is keyed by its moduleinfo.json vendor and name, as it will be once loaded', () {
      final file = PluginFile(path: '/p/Echo.vst3', format: PluginFormat.vst3, size: 1, modified: 1,
          classes: const [ModuleClass(name: 'Echo', vendor: 'Acme', subCategories: ['Fx', 'Delay'])]);
      final loaded = PluginEntry(name: 'Echo', file: file, componentId: 'vst3.00', instrument: false, vendor: 'Acme');
      expect(tagKeyOfFile(file), tagKeyOfPlugin(loaded));
      final (_, classes) = parseModuleInfo('{"Name": "m", "Factory Info": {"Vendor": "Acme"}, "Classes": ['
          '{"Category": "Audio Module Class", "Name": "Echo"}, '
          '{"Category": "Audio Module Class", "Name": "Other", "Vendor": "Else"}]}');
      expect([for (final c in classes) c.vendor], ['Acme', 'Else'], reason: 'the class\'s vendor, else the factory\'s');
    });
  });
}

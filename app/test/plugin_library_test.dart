// Installed plug-ins: folder discovery (CLAP files, VST3 bundles and their moduleinfo.json), the cache of what each file held, the per-file trust and load, and the effect browser's plug-in rows.
import 'dart:async';
import 'dart:io';

import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/arrange_fx.dart';
import 'package:caw/model/effect_recents.dart';
import 'package:caw/model/files_catalog.dart';
import 'package:caw/model/native_trust.dart';
import 'package:caw/model/plugin_discovery.dart';
import 'package:caw/model/plugin_library.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/capability_text.dart';
import 'package:caw/ui/files/asset_picker.dart';
import 'package:caw/ui/frame/sections.dart';
import 'package:caw/ui/motion.dart';
import 'package:caw/ui/native_trust_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

PluginLoadResult _loaded(List<LoadedPlugin> plugins) => PluginLoadResult(ok: true, sha256: 'ab', plugins: plugins);

const _fx = LoadedPlugin(id: 'com.acme.delay', name: 'Acme Delay', role: 'effect', format: 'clap');
const _synth = LoadedPlugin(id: 'com.acme.synth', name: 'Acme Synth', role: 'instrument', format: 'clap');

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('caw-plugins-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  String p(String rel) => '${tmp.path}/$rel';
  File touch(String rel, [String text = 'x']) => File(p(rel))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  group('discovery', () {
    test('finds .clap files and .vst3 bundles, to a bounded depth, without following links', () async {
      touch('clap/A.clap');
      touch('clap/vendor/B.clap');
      touch('clap/1/2/3/4/5/Deep.clap');  // deeper than pluginScanDepth
      Directory(p('clap/Mac.clap/Contents')).createSync(recursive: true);  // a macOS bundle: not loaded here
      touch('clap/readme.txt');
      Link(p('clap/Linked.clap')).createSync(p('clap/A.clap'));
      touch('vst3/Echo.vst3/Contents/x86_64-linux/Echo.so');
      touch('vst3/Echo.vst3/Contents/Resources/moduleinfo.json', '''
        {"Name": "Echo module", "Classes": [
          {"CID": "1", "Category": "Audio Module Class", "Name": "Echo\\u0007 Pro", "Sub Categories": ["Fx", "Delay"],},
          {"CID": "2", "Category": "Component Controller Class", "Name": "Echo Controller"},
        ],}''');
      touch('vst3/Broken.vst3/Contents/Resources/moduleinfo.json', '{"Name": ');
      touch('vst3/Legacy.vst3');  // the old single-file form: Windows only
      final found = await discoverPluginFiles(clapRoots: [p('clap'), p('missing')], vst3Roots: [p('vst3')], windows: false);
      final names = {for (final f in found) f.path.substring(tmp.path.length + 1): f};
      expect(names.keys, unorderedEquals(['clap/A.clap', 'clap/vendor/B.clap', 'vst3/Broken.vst3', 'vst3/Echo.vst3']));
      final echo = names['vst3/Echo.vst3']!;
      expect(echo.format, PluginFormat.vst3);
      expect(echo.displayName, 'Echo Pro', reason: 'its one audio class, control characters dropped');
      expect(echo.classes.single.subCategories, ['Fx', 'Delay']);
      expect(echo.instrumentHint, isFalse);
      expect(echo.size, greaterThan(0));
      expect(names['vst3/Broken.vst3']!.displayName, 'Broken', reason: 'malformed moduleinfo.json: the file name');
      expect(names['clap/A.clap']!.displayName, 'A');
      expect(names['clap/A.clap']!.instrumentHint, isNull);
      final win = await discoverPluginFiles(vst3Roots: [p('vst3')], windows: true);
      expect(win.map((f) => f.fileStem), contains('Legacy'));
      final few = await discoverPluginFiles(clapRoots: [p('clap')], maxFiles: 1);
      expect(few, hasLength(1));
    });

    test('moduleinfo.json is untrusted: garbage, wrong shapes and oversized text read as nothing', () {
      for (final text in ['', 'null', '[]', '{"Classes": 5}', '{"Name": 7, "Classes": [1, "x", {"Category": 3}]}',
          '{"Name": "${'x' * (moduleInfoMaxBytes + 1)}"}']) {
        final (name, classes) = parseModuleInfo(text);
        expect(name.length, lessThanOrEqualTo(128), reason: text.length > 40 ? 'oversized' : text);
        expect(classes, isEmpty, reason: text.length > 40 ? 'oversized' : text);
      }
      final (name, classes) = parseModuleInfo('{"Name": "${'n' * 500}", "Classes": [{"Category": "Audio Module Class", '
          '"Name": "Pad", "Sub Categories": "Instrument|Synth"}]}');
      expect(name, hasLength(128));
      expect(classes.single.instrument, isTrue);
    });

    test('each platform\'s folders, with CLAP_PATH and LV2_PATH', () {
      final w = pluginSearchFolders(os: 'windows', env: {'COMMONPROGRAMFILES': r'C:\CF', 'LOCALAPPDATA': r'C:\L',
          'APPDATA': r'C:\A', 'CLAP_PATH': r'D:\a;D:\b'});
      expect(w.clap, [r'C:\CF\CLAP', r'C:\L\Programs\Common\CLAP', r'D:\a', r'D:\b']);
      expect(w.vst3, [r'C:\CF\VST3']);
      expect(w.lv2, [r'C:\A\LV2', r'C:\CF\LV2'], reason: "lilv's default path");
      final l = pluginSearchFolders(os: 'linux', env: {'HOME': '/h', 'CLAP_PATH': '/x:/y'});
      expect(l.clap, ['/h/.clap', '/usr/lib/clap', '/x', '/y']);
      expect(l.vst3, contains('/h/.vst3'));
      expect(l.lv2, ['/h/.lv2', '/usr/local/lib/lv2', '/usr/lib/lv2']);
      expect(pluginSearchFolders(os: 'linux', env: {'HOME': '/h', 'LV2_PATH': '/p:/q'}).lv2, ['/p', '/q'],
          reason: 'LV2_PATH replaces the default, as in lilv');
      final a = pluginSearchFolders(os: 'android', appPlugins: '/data/plugins');
      expect(a.clap, ['/data/plugins']);
      expect(a.vst3, isEmpty, reason: 'VST3 has no Android format');
      expect(a.lv2, isEmpty, reason: 'the Android engine has no LV2');
      expect(pluginSearchFolders(os: 'ios').clap, isEmpty);
    });

    test('an .lv2 folder is a bundle when it holds a manifest.ttl file', () async {
      touch('lv2/Amp.lv2/manifest.ttl', '@prefix lv2: <http://lv2plug.in/ns/lv2core#> .');
      touch('lv2/Amp.lv2/amp.so');
      touch('lv2/sub/Deeper.lv2/manifest.ttl');
      touch('lv2/NoManifest.lv2/amp.ttl');  // not a bundle
      touch('lv2/File.lv2');  // a file, not a bundle
      Directory(p('lv2/Linked.lv2')).createSync(recursive: true);
      Link(p('lv2/Linked.lv2/manifest.ttl')).createSync(p('lv2/Amp.lv2/manifest.ttl'));  // a link: not read
      final found = await discoverPluginFiles(lv2Roots: [p('lv2')], windows: false);
      final names = {for (final f in found) f.path.substring(tmp.path.length + 1): f};
      expect(names.keys, unorderedEquals(['lv2/Amp.lv2', 'lv2/sub/Deeper.lv2']));
      expect(names['lv2/Amp.lv2']!.format, PluginFormat.lv2);
      expect(names['lv2/Amp.lv2']!.size, greaterThan(0));
      expect(names['lv2/Amp.lv2']!.displayName, 'Amp');
      expect((await pluginFileAt(p('lv2/Amp.lv2'), PluginFormat.lv2))?.format, PluginFormat.lv2);
      expect(await pluginFileAt(p('lv2/NoManifest.lv2'), PluginFormat.lv2), isNull);
      expect(await pluginFileAt(p('lv2/File.lv2'), PluginFormat.lv2), isNull);
    });
  });

  group('cache', () {
    PluginFile file(String path, {int size = 10, int modified = 1}) =>
        PluginFile(path: path, format: PluginFormat.clap, size: size, modified: modified);

    test('round trip; a changed size or time is stale; ids find their file', () async {
      final c = PluginCache(File(p('cache.json')));
      final f = file('/p/A.clap');
      c.remember(f, const [CachedPlugin(id: 'a.fx', name: 'A FX', vendor: 'Acme', role: 'effect'),
        CachedPlugin(id: 'a.syn', name: 'A Syn', role: 'instrument', instrument: true)]);
      await c.save();
      final back = PluginCache(File(p('cache.json')));
      await back.load();
      expect(back.pluginsOf(f)!.map((x) => x.name), ['A FX', 'A Syn']);
      expect(back.pluginsOf(f)!.map((x) => x.vendor), ['Acme', '']);
      expect(back.pluginsOf(f)!.last.instrument, isTrue);
      expect(back.pluginsOf(file('/p/A.clap', size: 11)), isNull);
      expect(back.pluginsOf(file('/p/A.clap', modified: 2)), isNull);
      expect(back.fileOf('a.syn'), ('/p/A.clap', PluginFormat.clap));
      expect(back.fileOf('nope'), isNull);
    });

    test('garbage is tolerated', () async {
      final c = PluginCache(null);
      for (final text in ['', 'nonsense', '[]', '{"v": 2, "files": {}}', '{"v": 1, "files": []}',
          '{"v": 1, "files": {"/a": 3, "/b": {"format": "x"}, "/c": {"format": "clap", "size": "1", "modified": 1, "plugins": []}}}']) {
        c.loadText(text);
        expect(c.fileOf('x'), isNull, reason: text);
      }
      c.loadText('{"v": 1, "files": {"/d": {"format": "vst3", "size": 1, "modified": 1, '
          '"plugins": [5, {"id": ""}, {"id": "ok", "name": 3}]}}}');
      expect(c.fileOf('ok'), ('/d', PluginFormat.vst3));
      expect(c.plugin('ok')!.name, '');
      expect(c.plugin('ok')!.vendor, '', reason: 'a cache written before vendors were kept');
      c.loadText('{"v": 1, "files": {"/e.lv2": {"format": "lv2", "size": 1, "modified": 1, '
          '"plugins": [{"id": "lv2.urn:x", "name": "X", "vendor": "V\\u0007end"}]}}}');
      expect(c.fileOf('lv2.urn:x'), ('/e.lv2', PluginFormat.lv2));
      expect(c.plugin('lv2.urn:x')!.vendor, 'Vend', reason: 'untrusted text, control characters dropped');
      final big = File(p('big.json'))..writeAsStringSync(' ' * (PluginCache.maxBytes + 1));
      final b = PluginCache(big);
      await b.load();
      expect(b.fileOf('ok'), isNull);
    });
  });

  group('library', () {
    test('a file is one row until loaded, then each plug-in by name; the idle pump runs only while loaded', () async {
      var idles = 0;
      final requests = <(String, NativeComponentTrust)>[];
      final lib = PluginLibrary(
        cache: PluginCache(File(p('cache.json'))),
        trust: NativeTrustStore(File(p('trust.json'))),
        load: (path, {required format, required trust, sha256}) async {
          requests.add((path, trust));
          return _loaded(const [_fx, _synth]);
        },
        idle: () async => ++idles,
      );
      await lib.ready();
      final f = PluginFile(path: p('Acme.clap'), format: PluginFormat.clap, size: 3, modified: 4);
      lib.files = [f];
      expect(lib.entries.single.name, 'Acme');
      expect(lib.entries.single.componentId, isNull);
      expect(lib.idleRunning, isFalse);
      final r = await lib.loadFile(f, NativeComponentTrust.trusted);
      expect(r.ok, isTrue);
      expect(requests.single.$2, NativeComponentTrust.trusted);
      expect([for (final e in lib.entries) (e.name, e.instrument)], [('Acme Delay', false), ('Acme Synth', true)]);
      expect(lib.loaded.keys, {'com.acme.delay', 'com.acme.synth'});
      expect(lib.idleRunning, isTrue);
      await Future<void>.delayed(PluginLibrary.idleEvery * 3);
      expect(idles, greaterThan(0));
      lib.dispose();
      expect(lib.idleRunning, isFalse);
      expect(() => lib.loadFile(f, NativeComponentTrust.blocked), throwsArgumentError);
    });

    test('the choice is per exact file; a failed Isolated load drops it so it is asked again', () async {
      final trust = NativeTrustStore(File(p('trust.json')));
      final lib = PluginLibrary(cache: PluginCache(null), trust: trust,
          load: (path, {required format, required trust, sha256}) async =>
              const PluginLoadResult(ok: false, error: 'the isolated host refused it'));
      await lib.ready();
      final f = PluginFile(path: p('X.clap'), format: PluginFormat.clap, size: 1, modified: 1);
      await lib.remember(f.path, 'sha1', NativeComponentTrust.isolated);
      expect(lib.decide(f.path, 'sha1'), NativeComponentTrust.isolated);
      expect(lib.decide(f.path, 'sha2'), isNull, reason: 'a changed file asks again');
      final r = await lib.loadFile(f, NativeComponentTrust.isolated, sha256: 'sha1');
      expect(r.ok, isFalse);
      expect(lib.decide(f.path, 'sha1'), isNull);
      expect(lib.loaded, isEmpty);
    });

    test('a project\'s plug-in plays once loaded (playable on a device with the C++ compiler too)', () async {
      final s = AppState(settings: Settings());
      addTearDown(s.dispose);
      final lib = PluginLibrary(cache: PluginCache(null),
          load: (path, {required format, required trust, sha256}) async => _loaded(const [_fx]));
      s.plugins = lib;
      lib.problems['com.acme.delay'] = (PluginProblem.needsTrust, '');
      expect(s.nativeEffectState('com.acme.delay'), NativeEffectState.needsTrust);
      await lib.loadFile(PluginFile(path: '/x.clap', format: PluginFormat.clap, size: 1, modified: 1),
          NativeComponentTrust.trusted);
      expect(lib.problems, isEmpty);
      expect(s.componentPlayable('com.acme.delay'), isTrue);
      lib.dispose();
    });

    // API 60: exports play loaded plug-ins. The allow-list names a file's plug-ins while its choice for the bytes it
    // loaded is still the trust it loaded under; a Block (or Isolated after Trusted, or a forgotten choice) withholds
    // them in the engine at once and leaves them off until the file loads again.
    test('exports may borrow a loaded plug-in only while its file is still trusted as it loaded', () async {
      final trust = NativeTrustStore(File(p('trust.json')));
      final withheld = <String>[];
      final lib = PluginLibrary(cache: PluginCache(null), trust: trust,
          load: (path, {required format, required trust, sha256}) async =>
              const PluginLoadResult(ok: true, sha256: 'sha1', plugins: [_fx, _synth]),
          withhold: (id) async {
            withheld.add(id);
            return true;
          });
      await lib.ready();
      final f = PluginFile(path: p('Acme.clap'), format: PluginFormat.clap, size: 1, modified: 1);
      final g = PluginFile(path: p('Other.clap'), format: PluginFormat.clap, size: 1, modified: 1);
      expect(lib.exportable, isEmpty, reason: 'nothing loaded');
      await lib.remember(f.path, 'sha1', NativeComponentTrust.isolated);
      expect((await lib.loadFile(f, NativeComponentTrust.isolated, sha256: 'sha1')).ok, isTrue);
      expect(lib.exportable, {'com.acme.delay', 'com.acme.synth'});
      expect(withheld, isEmpty, reason: 'trusting never withholds');

      final s = AppState(settings: Settings());
      addTearDown(s.dispose);
      s.plugins = lib;
      final project = ProjectDoc(id: 'p', name: 'n', layers: [
        LayerDoc(id: 'a', name: 'A', color: 0, components: [ComponentUseDoc('com.acme.delay')]),
      ]);
      expect(s.exportableComponents(project), {'com.acme.delay', 'com.acme.synth'},
          reason: 'the engine lends of these only what the render names');

      // Blocked while loaded: withheld in the engine at once, and off the allow-list (playback keeps it meanwhile).
      await lib.remember(f.path, 'sha1', NativeComponentTrust.blocked);
      expect(withheld, ['com.acme.delay', 'com.acme.synth']);
      expect(lib.exportable, isEmpty);
      expect(s.exportableComponents(project), isEmpty);
      expect(lib.loaded.keys, contains('com.acme.delay'), reason: 'still in the engine until playback lets it go');
      // Chosen again as it loaded: still withheld in the engine (the entry stays withdrawn), so still off the list.
      await lib.remember(f.path, 'sha1', NativeComponentTrust.isolated);
      expect(lib.exportable, isEmpty);

      // Another file, Trusted then Isolated (trust taken away): withheld; a forgotten choice is the same.
      withheld.clear();
      await lib.remember(g.path, 'sha2', NativeComponentTrust.trusted);
      final other = PluginLibrary(cache: PluginCache(null), trust: NativeTrustStore(File(p('trust2.json'))),
          load: (path, {required format, required trust, sha256}) async =>
              const PluginLoadResult(ok: true, sha256: 'sha2',
                  plugins: [LoadedPlugin(id: 'com.other.fx', name: 'Fx', role: 'effect', format: 'clap')]),
          withhold: (id) async {
            withheld.add(id);
            return true;
          });
      await other.ready();
      await other.remember(g.path, 'sha2', NativeComponentTrust.trusted);
      expect((await other.loadFile(g, NativeComponentTrust.trusted, sha256: 'sha2')).ok, isTrue);
      expect(other.exportable, {'com.other.fx'});
      await other.remember(g.path, 'sha2', NativeComponentTrust.isolated);
      expect(withheld, ['com.other.fx']);
      expect(other.exportable, isEmpty, reason: 'loaded Trusted, chosen Isolated since');
      other.trust!.forget('plugin:${g.path}');
      expect(other.exportable, isEmpty);
      lib.dispose();
      other.dispose();
    });

    test('Isolated plays dry over a 512-frame period', () {
      expect(isolatedPlaysDry(512), isFalse);
      expect(isolatedPlaysDry(513), isTrue);
      expect(isolatedPlaysDry(0), isFalse);
    });
  });

  group('loading', () {
    PluginFile fileAt(String path) {
      File(path)
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
      final st = File(path).statSync();
      return PluginFile(path: path, format: PluginFormat.clap, size: st.size, modified: st.modified.millisecondsSinceEpoch);
    }

    test('two loads of one path at once make one engine load; the engine\'s "already loaded" keeps the choice', () async {
      var calls = 0;
      final gate = Completer<PluginLoadResult>();
      final trust = NativeTrustStore(File(p('trust.json')));
      final lib = PluginLibrary(cache: PluginCache(null), trust: trust,
          load: (path, {required format, required trust, sha256}) {
            calls++;
            return gate.future;
          });
      await lib.ready();
      final f = fileAt(p('One.clap'));
      await lib.remember(f.path, 'sha1', NativeComponentTrust.isolated);
      final a = lib.loadFile(f, NativeComponentTrust.isolated, sha256: 'sha1');
      final b = lib.loadFile(f, NativeComponentTrust.isolated, sha256: 'sha1');
      gate.complete(const PluginLoadResult(ok: true, sha256: 'SHA1', plugins: [_fx]));
      expect(((await a).ok, (await b).ok), (true, true));
      expect(calls, 1);
      expect((await lib.loadFile(f, NativeComponentTrust.isolated, sha256: 'sha1')).ok, isTrue);
      expect(calls, 1, reason: 'loaded: answered at once');
      expect(lib.decide(f.path, 'sha1'), NativeComponentTrust.isolated);

      // A library that didn't load it meets the engine's ALREADY_LOADED: what the cache knows stands, the choice too.
      final cache = PluginCache(null)..remember(f, const [CachedPlugin(id: 'com.acme.delay', name: 'Acme Delay')]);
      final other = PluginLibrary(cache: cache, trust: trust,
          load: (path, {required format, required trust, sha256}) async =>
              const PluginLoadResult(ok: false, error: 'already loaded', errorCode: 16));
      final r = await other.loadFile(f, NativeComponentTrust.isolated, sha256: 'sha1');
      expect(r.ok, isTrue);
      expect(other.loaded.keys, ['com.acme.delay']);
      expect(trust.decide('plugin:${f.path}', 'sha1'), NativeComponentTrust.isolated);
      lib.dispose();
      other.dispose();
    });

    test('a file whose bytes changed is refused, its choice kept, and its project plug-in asks again', () async {
      final trust = NativeTrustStore(File(p('trust.json')));
      final asked = <String?>[];
      var answer = 'other';
      final f = fileAt(p('Changed.clap'));
      final cache = PluginCache(null)..remember(f, const [CachedPlugin(id: 'com.acme.delay', name: 'Acme Delay')]);
      final lib = PluginLibrary(cache: cache, trust: trust,
          scan: (path, {required format}) async => const ComponentScan(ok: true, sha256: 'sha1'),
          load: (path, {required format, required trust, sha256}) async {
            asked.add(sha256);
            return answer == 'refused'
                ? const PluginLoadResult(ok: false, error: 'the binary\'s SHA-256 differs: scan it again', errorCode: 4)
                : PluginLoadResult(ok: true, sha256: answer, plugins: const [_fx]);
          });
      await lib.ready();
      await lib.remember(f.path, 'sha1', NativeComponentTrust.isolated);
      final r = await lib.loadFile(f, NativeComponentTrust.isolated, sha256: 'sha1');
      expect((r.ok, r.errorCode), (false, PluginLibrary.fileChangedCode));
      expect(asked, ['sha1'], reason: 'the approved hash goes to the engine');
      expect(lib.loaded, isEmpty);
      expect(lib.decide(f.path, 'sha1'), NativeComponentTrust.isolated, reason: 'not withdrawn');

      answer = 'refused';
      final s = AppState(settings: Settings());
      addTearDown(s.dispose);
      s.project = ProjectDoc(id: 'p', name: 'n', layers: [
        LayerDoc(id: 'a', name: 'A', color: 0, components: [ComponentUseDoc('com.acme.delay')]),
      ]);
      s.plugins = lib;
      await s.loadProjectPlugins();
      expect(lib.problems['com.acme.delay'], (PluginProblem.needsTrust, PluginLibrary.fileChanged));
      expect(lib.decide(f.path, 'sha1'), NativeComponentTrust.isolated);
      lib.dispose();
    });

    test('opening a project clears the last one\'s problems', () async {
      final f = fileAt(p('Proj.clap'));
      final cache = PluginCache(null)..remember(f, const [CachedPlugin(id: 'com.acme.delay', name: 'Acme Delay')]);
      final lib = PluginLibrary(cache: cache, trust: NativeTrustStore(File(p('trust.json'))),
          scan: (path, {required format}) async => const ComponentScan(ok: true, sha256: 'sha1'),
          load: (path, {required format, required trust, sha256}) async => _loaded(const [_fx]));
      final s = AppState(settings: Settings());
      addTearDown(s.dispose);
      s.plugins = lib;
      lib.problems['old.project.plugin'] = (PluginProblem.blocked, '');
      s.project = ProjectDoc(id: 'p', name: 'n', layers: [
        LayerDoc(id: 'a', name: 'A', color: 0, components: [ComponentUseDoc('com.acme.delay'), ComponentUseDoc('not.known')]),
      ]);
      await s.loadProjectPlugins();
      expect(lib.problems, {'com.acme.delay': (PluginProblem.needsTrust, '')});
      lib.dispose();
    });

    test('the idle pump runs only while the open project uses a loaded plug-in and the app is in front', () async {
      final s = AppState(settings: Settings());
      addTearDown(s.dispose);
      s.project = ProjectDoc(id: 'p', name: 'n', layers: [LayerDoc(id: 'a', name: 'A', color: 0)]);
      final lib = PluginLibrary(cache: PluginCache(null), idle: () async => 0,
          load: (path, {required format, required trust, sha256}) async => _loaded(const [_fx]));
      s.plugins = lib;
      await lib.loadFile(PluginFile(path: '/x.clap', format: PluginFormat.clap, size: 1, modified: 1),
          NativeComponentTrust.trusted);
      expect(lib.idleRunning, isFalse, reason: 'loaded, but the project uses none');
      s.project.layers.first.components.add(ComponentUseDoc('com.acme.delay'));
      lib.updateIdle();
      expect(lib.idleRunning, isTrue);
      s.foreground.value = false;
      expect(lib.idleRunning, isFalse, reason: 'in the background');
      s.foreground.value = true;
      expect(lib.idleRunning, isTrue);
      s.project.layers.first.components.clear();
      lib.updateIdle();
      expect(lib.idleRunning, isFalse);
      lib.dispose();
      s.project.layers.first.components.add(ComponentUseDoc('com.acme.delay'));
      lib.updateIdle();
      expect(lib.idleRunning, isFalse, reason: 'never again after dispose');
    });

    test('a star on a file moves to its plug-ins on load; a long path keeps a short key', () async {
      final s = AppState(settings: Settings());
      addTearDown(s.dispose);
      final lib = PluginLibrary(cache: PluginCache(null),
          load: (path, {required format, required trust, sha256}) async => _loaded(const [_fx, _synth]));
      s.plugins = lib;
      final long = '/${'deep/' * 120}Acme.clap';
      expect(pluginFileKey(long).length, lessThan(400));
      final f = PluginFile(path: long, format: PluginFormat.clap, size: 1, modified: 1);
      s.filesFavourites.keys.add(pluginFileKey(long));
      await s.loadPluginFile(f, NativeComponentTrust.trusted);
      expect(s.filesFavourites.keys, containsAll(['plugin:com.acme.delay', 'plugin:com.acme.synth']));
      expect(s.filesFavourites.keys, isNot(contains(pluginFileKey(long))));
      lib.dispose();
    });
  });

  group('browser', () {
    late AppState s;
    late PluginLibrary lib;
    setUp(() {
      Motion.setting = MotionLevel.off;
      s = AppState(settings: Settings());
      s.project = ProjectDoc(id: 'p', name: 'n', layers: [LayerDoc(id: 'a', name: 'Track', color: 0)]);
      s.nativeCatalog = const [];
      lib = PluginLibrary(cache: PluginCache(null),
          load: (path, {required format, required trust, sha256}) async => _loaded(const [_fx, _synth]));
      s.plugins = lib;
    });
    tearDown(() {
      lib.dispose();
      s.dispose();
    });

    final fresh = PluginFile(path: '/plugins/Fresh.clap', format: PluginFormat.clap, size: 1, modified: 1);
    final acme = PluginFile(path: '/plugins/Acme.clap', format: PluginFormat.clap, size: 2, modified: 2);

    /// Opens the browser; the returned function reads what it gave back once closed.
    Future<AssetDrag? Function()> open(WidgetTester tester, {bool effects = true}) async {
      AssetDrag? picked;
      tester.view.physicalSize = const Size(640, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () async => picked = await showAssetPicker(context, s, kinds: {AssetKind.nativeEffect},
            effects: effects, title: effects ? 'Add FX' : 'Instrument'),
        child: const Text('open'))))));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return () => picked;
    }

    testWidgets('an unloaded file is one row in Plug-ins; a loaded one lists its plug-ins like built-ins', (tester) async {
      lib.files = [fresh, acme];
      await lib.loadFile(acme, NativeComponentTrust.trusted);
      await open(tester);
      expect(find.byKey(ValueKey('fx-browser-Plug-ins-${pluginFileKey('/plugins/Fresh.clap')}')), findsOneWidget);
      expect(find.text('Fresh'), findsOneWidget);
      expect(find.text('CLAP plug-in'), findsOneWidget);
      expect(find.byKey(const ValueKey('fx-browser-Plug-ins-plugin:com.acme.delay')), findsOneWidget);
      expect(find.byKey(const ValueKey('fx-browser-Instruments-plugin:com.acme.synth')), findsOneWidget);
      expect(find.text('CLAP instrument'), findsOneWidget);
      // A search finds them by name.
      await tester.enterText(find.byKey(const ValueKey('fx-browser-search')), 'acme d');
      await tester.pump();
      expect(find.text('Acme Delay'), findsOneWidget);
      expect(find.text('Acme Synth'), findsNothing);
    });

    testWidgets('picking a loaded plug-in adds its component like a built-in', (tester) async {
      lib.files = [acme];
      await lib.loadFile(acme, NativeComponentTrust.trusted);
      final picked = await open(tester);
      await tester.tap(find.text('Acme Delay'));
      await tester.pumpAndSettle();
      final drag = picked();
      expect(drag, isNotNull);
      expect((drag!.kind, drag.id, drag.instrument), (AssetKind.nativeEffect, 'com.acme.delay', false));
      expect(s.effectRecents.ids.first, 'com.acme.delay', reason: 'recently used, like a built-in');
    });

    testWidgets('a plug-in\'s own row whose file no longer holds it says so and adds nothing', (tester) async {
      final cache = PluginCache(null)..remember(acme, const [CachedPlugin(id: 'com.acme.gone', name: 'Gone FX')]);
      final gone = PluginLibrary(cache: cache,
          scan: (path, {required format}) async => const ComponentScan(ok: true, sha256: 'ab'),
          load: (path, {required format, required trust, sha256}) async => _loaded(const [_fx, _synth]));
      gone.files = [acme];
      s.plugins = gone;
      final picked = await open(tester);
      await tester.tap(find.text('Gone FX'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('trust-trusted')));  // the first pick asks how it runs
      await tester.pumpAndSettle();
      expect(picked(), isNull, reason: 'no other plug-in is added in its place');
      expect(find.text('Gone FX is no longer in its file.'), findsOneWidget);
      gone.dispose();
    });

    testWidgets('the instrument picker lists plug-in instruments and files not loaded yet, not effects', (tester) async {
      lib.files = [fresh, acme];
      await lib.loadFile(acme, NativeComponentTrust.trusted);
      await open(tester, effects: false);
      expect(find.text('Acme Synth'), findsOneWidget);
      expect(find.text('Acme Delay'), findsNothing);
      expect(find.text('Fresh'), findsOneWidget);
    });
  });

  testWidgets('the trust sheet warns that Isolated plays dry over 512 frames', (tester) async {
    Motion.setting = MotionLevel.off;
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: NativeTrustSheet(name: 'X', isolatedDry: true))));
    expect(find.byKey(const ValueKey('trust-isolated-dry')), findsOneWidget);
    expect(find.text(CapabilityText.isolatedDry), findsOneWidget);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: NativeTrustSheet(name: 'X'))));
    expect(find.byKey(const ValueKey('trust-isolated-dry')), findsNothing);
  });

}

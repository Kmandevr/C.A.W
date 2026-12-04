// Content-hashed assets (G8): the sha256 id on audio assets, sample slots, sampler zones and Flock's sample; the
// per-device path cache (hit, miss, changed file); hashing on import and record; dedupe; older projects gaining ids;
// a missing file; and the package round trip carrying the ids.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/asset_ids.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/audio_edit.dart';
import 'package:caw/model/collab/project_ops.dart';
import 'package:caw/model/flock.dart';
import 'package:caw/model/history.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_dependencies.dart';
import 'package:caw/model/project_package.dart';
import 'package:caw/model/sampler.dart';
import 'package:caw/model/user_presets.dart';
import 'package:caw/model/zip_archive.dart';
import 'package:caw_services/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_fake.dart';

Uint8List _bytes(int n, int seed) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed) & 0xFF]);

void main() {
  late Directory tmp;
  late AppState state;
  late FakeAudioIo io;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('caw-asset-test');
    state = AppState()..starting = false;
    state.userPresets = UserPresetStore(null);
    io = FakeAudioIo();
    state.audioIo = io;
    // The test's folder stands for the device's own storage (its projects' audio, recordings and other projects).
    state.assetCache.allow = (p) => p.startsWith('${tmp.path}/') || state.isOwnRootPath(p);
  });
  tearDown(() {
    state.dispose();
    tmp.deleteSync(recursive: true);
  });

  String file(String name, List<int> bytes) {
    final f = File('${tmp.path}/$name')..createSync(recursive: true);
    f.writeAsBytesSync(bytes);
    return f.path;
  }

  group('the id', () {
    test('is 64 lower-case hex digits; anything else is not an id', () {
      final good = sha256Hex([1, 2, 3]);
      expect(cleanAssetId(good), good);
      expect(cleanAssetId(good.toUpperCase()), good);
      for (final bad in [null, 5, '', 'abc', '${good}0', good.substring(1), '${good.substring(2)}zz', '../$good']) {
        expect(cleanAssetId(bad), isNull, reason: '$bad');
      }
    });

    test('rides in the project file and is dropped when it is not well formed', () {
      final sha = sha256Hex([9]);
      final p = ProjectDoc(id: 'p', name: 'x', assets: [AudioAssetDoc(id: 'a', path: '/x/a.wav', name: 'a', sha256: sha)], layers: [
        LayerDoc(id: 'l', name: 'Drums', color: 0,
            instrument: ComponentUseDoc('org.caw.drums')..samples = [ComponentSampleDoc(0, path: '/x/k.wav', assetId: sha)]),
        LayerDoc(id: 'm', name: 'Keys', color: 1,
            instrument: ComponentUseDoc(samplerComponentId, {}, false, SamplerState([SamplerZone(path: '/x/z.wav', assetId: sha)]).toBase64())),
        LayerDoc(id: 'f', name: 'Flock', color: 2,
            instrument: ComponentUseDoc(flockComponentId, {}, false, flockStateFor('/x/f.wav', assetId: sha))),
      ]);
      final again = ProjectDoc.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect(jsonEncode(again.toJson()), jsonEncode(p.toJson()));
      expect(projectAssetRefs(again).map((r) => r.assetId), [sha, sha, sha, sha]);
      expect(p.assets.single.toJson()['sha256'], sha);
      // The engine is never told: it plays by id and path.
      expect(p.assets.single.toEngineJson().containsKey('sha256'), isFalse);

      final json = jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>;
      (json['assets'] as List).single['sha256'] = 'not-a-hash';
      final bogus = ProjectDoc.fromJson(json);
      expect(bogus.assets.single.sha256, isNull);
      expect(bogus.assets.single.path, '/x/a.wav');
    });

    test('a project from before ids loads unchanged and writes none', () {
      final old = {'id': 'p', 'name': 'Old', 'assets': [{'id': 'a', 'path': '/x/a.wav', 'name': 'a'}]};
      final p = ProjectDoc.fromJson(old);
      expect(p.assets.single.sha256, isNull);
      expect((p.toJson()['assets'] as List).single.containsKey('sha256'), isFalse);
    });

    test('Flock states without an id read as before', () {
      final use = ComponentUseDoc(flockComponentId, {}, false, flockStateFor('/x/f.wav'));
      expect((flockSampleOf(use), flockAssetOf(use)), ('/x/f.wav', null));
    });
  });

  group('the path cache', () {
    test('hashes a file once while it is unchanged, and again when it changes', () async {
      var reads = 0;
      final cache = AssetPathCache(hasher: (p) async {
        reads++;
        return sha256OfFileSync(p);
      });
      final path = file('a.wav', _bytes(500, 1));
      final sha = sha256Hex(_bytes(500, 1));
      expect(await cache.hashOf(path), sha);
      expect(await cache.hashOf(path), sha);
      expect((reads, cache.hits, cache.misses), (1, 1, 1), reason: 'the second answer came from the cache');
      File(path).writeAsBytesSync(_bytes(501, 2));
      expect(await cache.hashOf(path), sha256Hex(_bytes(501, 2)), reason: 'a changed file is read again');
      expect(reads, 2);
    });

    test('a missing file, a folder, a relative or device path give null, never an error', () async {
      final cache = AssetPathCache();
      expect(await cache.hashOf('${tmp.path}/nope.wav'), isNull);
      expect(await cache.hashOf(tmp.path), isNull);
      expect(await cache.hashOf('relative.wav'), isNull);
      expect(await cache.hashOf('//host/share/a.wav'), isNull);
    });

    test('a link, anything under /proc, /dev or /sys, or a file outside its roots is never read', () async {
      final real = file('own/real.wav', _bytes(800, 9));
      final link = Link('${tmp.path}/own/link.wav')..createSync(real);
      final cache = AssetPathCache();
      expect(await cache.hashOf(real), sha256Hex(_bytes(800, 9)));
      expect(await cache.hashOf(link.path), isNull, reason: 'a symbolic link is not followed');
      expect(await cache.hashOf('/proc/self/root$real'), isNull);
      expect(await cache.hashOf('/dev/zero'), isNull);
      expect(await cache.hashOf('/sys/kernel/notes'), isNull);
      cache.allow = (p) => p.startsWith('${tmp.path}/own/');
      expect(await cache.hashOf(file('elsewhere/x.wav', _bytes(10, 1))), isNull, reason: 'outside the device\'s roots');
      expect(await cache.hashOf(real), isNotNull);
      // A cached file that became a link is no longer where the content is.
      File(real).deleteSync();
      Link(real).createSync(file('own/other.wav', _bytes(800, 9)));
      expect(cache.knownPath(sha256Hex(_bytes(800, 9)), except: ['${tmp.path}/own/other.wav']), isNull);
    });

    test('streams the file instead of reading it whole (a file bigger than one chunk gives the right digest)', () async {
      final big = _bytes((1 << 16) * 5 + 123, 4);
      final path = file('big.bin', big);
      expect(await AssetPathCache().hashOf(path), sha256Hex(big));
    });

    test('finds where this device holds a content, and forgets a file that went or changed', () async {
      final cache = AssetPathCache();
      final a = file('a.wav', _bytes(100, 1)), b = file('b.wav', _bytes(100, 1)), c = file('c.wav', _bytes(100, 2));
      final sha = (await cache.hashOf(a))!;
      await cache.hashOf(b);
      await cache.hashOf(c);
      expect(cache.knownPath(sha, except: [b]), a);
      File(a).deleteSync();
      expect(cache.knownPath(sha, except: [b]), isNull, reason: 'a is gone, b is excluded');
      expect(cache.knownPath(sha), b);
      File(b).writeAsBytesSync(_bytes(100, 3));
      expect(cache.knownPath(sha), isNull, reason: 'b changed since it was hashed');
      expect(cache.knownPath(sha256Hex([0])), isNull);
    });

    test('is bounded', () async {
      final cache = AssetPathCache(maxEntries: 3);
      for (var i = 0; i < 6; i++) {
        await cache.hashOf(file('f$i.bin', _bytes(10, i)));
      }
      expect(cache.length, 3);
    });

    test('is saved and read back; a damaged or oversized file is an empty cache', () async {
      final f = File('${tmp.path}/cache.json');
      final path = file('a.wav', _bytes(64, 1));
      final one = AssetPathCache(file: f);
      final sha = await one.hashOf(path);
      await one.save();
      final two = AssetPathCache(file: f);
      await two.load();
      expect(two.knownPath(sha!), path);
      expect(await two.hashOf(path), sha);
      expect((two.hits, two.misses), (1, 0), reason: 'a restart does not hash an unchanged file again');
      f.writeAsStringSync('{"v":1,"files":[{"p":"/x","s":1,"m":1,"h":"bad"},{"p":"relative","s":1,"m":1,"h":"$sha"},7]}');
      final three = AssetPathCache(file: f);
      await three.load();
      expect(three.length, 0);
      f.writeAsStringSync('not json');
      final four = AssetPathCache(file: f);
      await four.load();
      expect(four.length, 0);
    });
  });

  group('importing and recording', () {
    test('an import records the sha256 of the copy', () async {
      final src = writeTestWav('${tmp.path}/in/loop.wav', seconds: 0.5);
      final asset = await state.importAudioPath(src.path);
      expect(asset.sha256, sha256Hex(src.readAsBytesSync()));
      expect(state.assetCache.length, greaterThan(0));
    });

    test('the same content imported twice is one asset and one file; other content is its own', () async {
      final a = writeTestWav('${tmp.path}/in/loop.wav', seconds: 0.5);
      final copy = File(a.path.replaceFirst('loop.wav', 'same bytes.wav'))..writeAsBytesSync(a.readAsBytesSync());
      final other = writeTestWav('${tmp.path}/in/other/loop.wav', seconds: 0.25);
      final first = await state.importAudioPath(a.path);
      final again = await state.importAudioPath(copy.path);
      expect(again, same(first));
      expect(state.project.assets.where((x) => x.sha256 == first.sha256), hasLength(1));
      expect(state.audioDirectory.listSync().whereType<File>(), hasLength(1), reason: 'the second copy was removed');
      final third = await state.importAudioPath(other.path);
      expect(third.id, isNot(first.id));
      expect(third.path, isNot(first.path), reason: 'same name, other bytes: its own file');
      expect(third.sha256, isNot(first.sha256));
    });

    test('a content whose file went is imported again and found at its old place', () async {
      final a = writeTestWav('${tmp.path}/in/loop.wav', seconds: 0.5);
      final first = await state.importAudioPath(a.path);
      File(first.path).deleteSync();
      final again = await state.importAudioPath(a.path);
      expect(File(again.path).existsSync(), isTrue);
      expect(again.sha256, first.sha256);
      expect(state.project.assets.where((x) => x.sha256 == first.sha256), hasLength(1),
          reason: 'the copy lands on the old name, which the project already names: still one asset');
    });

    test('a recorded or rendered file is hashed after it is added', () async {
      final path = file('rec/take.wav', _bytes(2000, 5));
      final asset = AudioAssetDoc(id: 'r', path: path, name: 'take', recorded: true);
      state.project.assets.add(asset);
      await state.hashAsset(asset);
      expect(asset.sha256, sha256Hex(_bytes(2000, 5)));
      // A file that isn't there stays unhashed and nothing throws.
      final gone = AudioAssetDoc(id: 'g', path: '${tmp.path}/gone.wav', name: 'gone');
      state.project.assets.add(gone);
      await state.hashAsset(gone);
      expect(gone.sha256, isNull);
    });
  });

  group('older projects', () {
    test('gain ids for every file they name, once, and the project plays as before', () async {
      final audio = file('audio/loop.wav', _bytes(900, 1)), kick = file('audio/kick.wav', _bytes(300, 2));
      final zone = file('audio/zone.wav', _bytes(700, 3)), flock = file('audio/flock.wav', _bytes(400, 4));
      state.userPickedFiles.addAll([audio, kick, zone, flock]);
      state.project = ProjectDoc(id: 'old', name: 'Old', assets: [AudioAssetDoc(id: 'a', path: audio, name: 'loop')], layers: [
        LayerDoc(id: 'l1', name: 'Drums', color: 0,
            instrument: ComponentUseDoc('org.caw.drums')..samples = [ComponentSampleDoc(0, path: kick), ComponentSampleDoc(1, builtin: 'kick')]),
        LayerDoc(id: 'l2', name: 'Keys', color: 1,
            instrument: ComponentUseDoc(samplerComponentId, {}, false, SamplerState([SamplerZone(path: zone)]).toBase64())),
        LayerDoc(id: 'l3', name: 'Flock', color: 2, instrument: ComponentUseDoc(flockComponentId, {}, false, flockStateFor(flock))),
      ]);
      final engineAssets = (jsonDecode(state.project.toEngineJson()) as Map)['assets'];
      expect(await state.hashProjectFiles(), 4);
      expect(state.project.assets.single.sha256, sha256Hex(_bytes(900, 1)));
      final refs = {for (final r in projectAssetRefs(state.project)) r.path: r.assetId};
      expect(refs, {
        audio: sha256Hex(_bytes(900, 1)), kick: sha256Hex(_bytes(300, 2)),
        zone: sha256Hex(_bytes(700, 3)), flock: sha256Hex(_bytes(400, 4)),
      });
      expect(state.project.layers[0].instrument!.samples[1].assetId, isNull, reason: 'a built-in sound has no file');
      expect((jsonDecode(state.project.toEngineJson()) as Map)['assets'], engineAssets,
          reason: 'the engine plays by id and path; the ids only ride beside them');
      final misses = state.assetCache.misses;
      expect(await state.hashProjectFiles(), 0, reason: 'nothing is left to do');
      expect(state.assetCache.misses, misses);
      // And it saves: the ids are in the project file.
      final again = ProjectDoc.fromJson(jsonDecode(jsonEncode(state.project.toJson())) as Map<String, dynamic>);
      expect(projectAssetRefs(again).every((r) => r.assetId != null), isTrue);
    });

    test('a missing file, or one outside the project, gets no id and nothing is read', () async {
      state.project = ProjectDoc(id: 'old', name: 'Old', assets: [
        AudioAssetDoc(id: 'a', path: '${tmp.path}/audio/gone.wav', name: 'gone'),
        AudioAssetDoc(id: 'b', path: file('elsewhere/secret.wav', _bytes(10, 1)), name: 'outside'),
      ]);
      expect(await state.hashProjectFiles(), 0);
      expect(state.project.assets.every((a) => a.sha256 == null), isTrue);
    });

    test('a file that moved is found by its content', () async {
      final here = file('audio/loop.wav', _bytes(600, 7));
      state.userPickedFiles.add(here);
      state.project = ProjectDoc(id: 'p', name: 'P', assets: [AudioAssetDoc(id: 'a', path: here, name: 'loop')]);
      await state.hashProjectFiles();
      // The file is renamed: the project's path is stale, the cache knows the content at the new place.
      final moved = file('audio/renamed.wav', _bytes(600, 7));
      state.userPickedFiles.add(moved);
      await state.assetCache.hashOf(moved);
      File(here).deleteSync();
      expect(await state.hashProjectFiles(), greaterThan(0));
      expect(state.project.assets.single.path, moved);
      expect(state.project.assets.single.sha256, sha256Hex(_bytes(600, 7)));
    });

    test('a relink to a file with other content drops the id; a verified one keeps it', () {
      final sha = sha256Hex([1]);
      final p = ProjectDoc(id: 'p', name: 'P', assets: [AudioAssetDoc(id: 'a', path: '/a.wav', name: 'a', sha256: sha)]);
      relinkProjectPath(p, '/a.wav', '/b.wav', keepId: true);
      expect(p.assets.single.sha256, sha);
      relinkProjectPath(p, '/b.wav', '/c.wav');
      expect((p.assets.single.path, p.assets.single.sha256), ('/c.wav', null));
    });
  });

  group('export and import', () {
    test('the ids travel in the package and come back on the other side, whatever project.json claimed', () async {
      final loop = _bytes(3000, 1), kick = _bytes(300, 2), zone = _bytes(500, 3);
      final audio = file('src/loop.wav', loop), kickPath = file('src/kick.wav', kick), zonePath = file('src/zone.wav', zone);
      state.userPickedFiles.addAll([audio, kickPath, zonePath]);
      state.project = ProjectDoc(id: 'p', name: 'Packed', assets: [AudioAssetDoc(id: 'a', path: audio, name: 'loop')], layers: [
        LayerDoc(id: 'l1', name: 'Loop', color: 0, audioClips: [AudioClipDoc(id: 'c', assetId: 'a')]),
        LayerDoc(id: 'l2', name: 'Drums', color: 1,
            instrument: ComponentUseDoc('org.caw.drums')..samples = [ComponentSampleDoc(0, path: kickPath)]),
        LayerDoc(id: 'l3', name: 'Keys', color: 2,
            instrument: ComponentUseDoc(samplerComponentId, {}, false, SamplerState([SamplerZone(path: zonePath)]).toBase64())),
      ]);
      final deps = await state.projectDependencies();
      final out = Directory('${tmp.path}/out')..createSync();
      final caw = await state.writeProjectFile(deps, {for (final d in deps) d.key}, into: out);
      // The exported project.json carries the ids and no device path.
      final zip = ZipReader.open(caw.path);
      final packed = utf8.decode(zip.readBytes(zip['project.json']!));
      final manifest = jsonDecode(utf8.decode(zip.readBytes(zip['manifest.json']!))) as Map<String, dynamic>;
      zip.close();
      expect(packed, isNot(contains(tmp.path)));
      final shas = {for (final d in manifest['dependencies'] as List) (d as Map)['name']: d['sha256']};
      expect(shas['loop.wav'], sha256Hex(loop));
      final inFile = ProjectDoc.fromJson(jsonDecode(packed) as Map<String, dynamic>);
      expect({for (final r in projectAssetRefs(inFile)) r.path.split('/').last: r.assetId},
          {'loop.wav': sha256Hex(loop), 'kick.wav': sha256Hex(kick), 'zone.wav': sha256Hex(zone)});

      // The other device: the originals are gone.
      for (final f in [audio, kickPath, zonePath]) {
        File(f).deleteSync();
      }
      final result = await state.importProjectFile(caw.path);
      expect(result!.filesUnpacked, 3);
      final imported = state.project;
      final refs = {for (final r in projectAssetRefs(imported)) r.path.split('/').last: r.assetId};
      expect(refs, {'loop.wav': sha256Hex(loop), 'kick.wav': sha256Hex(kick), 'zone.wav': sha256Hex(zone)});
      // The unpacked files really hold those contents.
      for (final r in projectAssetRefs(imported)) {
        expect(sha256OfFileSync(r.path), r.assetId);
      }
      expect(imported.assets.single.id, 'a', reason: 'the asset keeps its project id; its content id is the sha256');
    });

    test('a project.json that lies about an id is corrected by the hash the package verified', () async {
      final loop = _bytes(1200, 8);
      final audio = file('src/loop.wav', loop);
      state.userPickedFiles.add(audio);
      state.project = ProjectDoc(id: 'p', name: 'Lie', assets: [
        AudioAssetDoc(id: 'a', path: audio, name: 'loop', sha256: sha256Hex([0, 0, 0])),
      ]);
      final deps = await state.projectDependencies();
      final caw = await state.writeProjectFile(deps, {for (final d in deps) d.key}, into: Directory('${tmp.path}/out')..createSync());
      File(audio).deleteSync();
      await state.importProjectFile(caw.path);
      expect(state.project.assets.single.sha256, sha256Hex(loop));
    });

    test('Locate… accepts the right file quietly, and a file other than the id the project recorded with a warning', () async {
      final good = _bytes(800, 3);
      final gone = '${tmp.path}/elsewhere/kick.wav';
      state.project = ProjectDoc(id: 'm-${tmp.path.split('/').last}', name: 'Missing', assets: [
        AudioAssetDoc(id: 'a', path: gone, name: 'kick', sha256: sha256Hex(good)),
        AudioAssetDoc(id: 'b', path: '${tmp.path}/elsewhere/snare.wav', name: 'snare', sha256: sha256Hex(good)),
      ]);
      await state.checkMissingFiles();
      final kick = state.missingFiles.firstWhere((m) => m.name == 'kick.wav');
      expect(await state.relinkMissingFile(kick, file('r/kick.wav', good)), isNull);
      expect(state.project.assets.first.sha256, sha256Hex(good));
      expect(File(state.project.assets.first.path).readAsBytesSync(), good);
      // The id a project file records may be stale or come from elsewhere: it warns, never refuses (only a hash a
      // package verified refuses, project_package_test.dart).
      final snare = state.missingFiles.single;
      final other = _bytes(800, 4);
      expect(await state.relinkMissingFile(snare, file('w/snare.wav', other)), isNotNull);
      expect(File(state.project.assets.last.path).readAsBytesSync(), other);
      expect(state.project.assets.last.sha256, sha256Hex(other), reason: 'the id is the content it has now');
      expect(state.missingFiles, isEmpty);
      if (state.audioDirectory.existsSync()) state.audioDirectory.deleteSync(recursive: true);
    });
  });

  group('review fixes', () {
    test('an autosave keeps the ids although the engine reports its states without them', () async {
      final zone = file('audio/zone.wav', _bytes(700, 3)), flock = file('audio/flock.wav', _bytes(400, 4));
      state.userPickedFiles.addAll([zone, flock]);
      final samplerOld = SamplerState([SamplerZone(path: zone)]).toBase64(), flockOld = flockStateFor(flock);
      state.project = ProjectDoc(id: 'old', name: 'Old', layers: [
        LayerDoc(id: 'l2', name: 'Keys', color: 1, instrument: ComponentUseDoc(samplerComponentId, {}, false, samplerOld)),
        LayerDoc(id: 'l3', name: 'Flock', color: 2, instrument: ComponentUseDoc(flockComponentId, {}, false, flockOld)),
      ]);
      // The engine still holds what it loaded (Sampler) or writes the path only (Flock, builtin_flock.cpp).
      state.engine = _StatesEngine({
        'l2': {ProjectDoc.instrumentIndex: (state: samplerOld, version: 0)},
        'l3': {ProjectDoc.instrumentIndex: (state: flockOld, version: 0)},
      });
      await state.hashProjectFiles();
      await state.flush();
      final refs = {for (final r in projectAssetRefs(state.project)) r.path: r.assetId};
      expect(refs, {zone: sha256Hex(_bytes(700, 3)), flock: sha256Hex(_bytes(400, 4))});
      final misses = state.assetCache.misses;
      expect(await state.hashProjectFiles(), 0, reason: 'nothing is hashed again on the next open');
      expect(state.assetCache.misses, misses);
      state.engine = null;
    });

    test('giving ids is no undo step: opening an old project leaves nothing to undo', () async {
      final audio = file('audio/loop.wav', _bytes(900, 1));
      state.userPickedFiles.add(audio);
      state.project = ProjectDoc(id: 'old', name: 'Old', assets: [AudioAssetDoc(id: 'a', path: audio, name: 'loop')]);
      state.history.reset(jsonEncode(state.project.toJson()));
      expect(await state.hashProjectFiles(), 1);
      state.endUndoStep();
      expect((state.canUndo, state.canRedo), (false, false));
      expect(state.history.undoSteps, isEmpty);
    });

    test('a recording hashed after it was placed: the first undo takes the recording away, redo brings it back', () async {
      state.project = ProjectDoc(id: 'p', name: 'P');
      state.history.reset(jsonEncode(state.project.toJson()));
      final path = file('rec/take.wav', _bytes(2000, 5));
      final asset = AudioAssetDoc(id: 'r', path: path, name: 'take', recorded: true);
      state.editProject((p) => p.assets.add(asset));
      state.endUndoStep();
      await state.hashAsset(asset);
      state.endUndoStep();
      expect(asset.sha256, sha256Hex(_bytes(2000, 5)));
      expect(state.history.undoSteps, hasLength(1));
      expect(state.undo(), isTrue);
      expect(state.project.assets, isEmpty);
      expect(state.canUndo, isFalse);
      expect(state.redo(), isTrue);
      expect(state.project.assets.single.sha256, sha256Hex(_bytes(2000, 5)));
    });

    test('ids given after an undo keep redo, and op steps undo and redo as before', () async {
      final audio = file('audio/loop.wav', _bytes(900, 1));
      state.userPickedFiles.add(audio);
      state.project = ProjectDoc(id: 'p', name: 'P', assets: [AudioAssetDoc(id: 'a', path: audio, name: 'loop')],
          layers: [LayerDoc(id: 'l', name: 'L', color: 0, volume: 1)])..settleIds();
      state.history.reset(jsonEncode(state.project.toJson()));
      state.applyAll([const ProjectSet('l', OpField.volume, 0.5)]);
      state.endUndoStep();
      state.applyAll([const ProjectSet('l', OpField.volume, 0.25)]);
      state.endUndoStep();
      expect(state.history.undoSteps, everyElement(isA<OpStep>()));
      expect(state.undo(), isTrue);
      expect(state.project.layers.single.volume, 0.5);
      await state.hashProjectFiles();
      state.endUndoStep();
      expect(state.project.assets.single.sha256, sha256Hex(_bytes(900, 1)));
      expect((state.canUndo, state.canRedo), (true, true), reason: 'no step was added and redo was kept');
      expect(state.history.undoSteps, everyElement(isA<OpStep>()));
      expect(state.redo(), isTrue);
      expect(state.project.layers.single.volume, 0.25);
      expect(state.undo(), isTrue);
      expect(state.undo(), isTrue);
      expect(state.project.layers.single.volume, 1.0);
      expect(state.canUndo, isFalse);
      expect(state.project.assets.single.sha256, sha256Hex(_bytes(900, 1)), reason: 'op steps leave the id alone');
    });

    test('an import is not deduped onto an asset whose recorded id is not its file\'s content', () async {
      final wav = writeTestWav('${tmp.path}/in/loop.wav', seconds: 0.5);
      final other = file('audio/other.wav', _bytes(500, 9));
      final stale = AudioAssetDoc(id: 's', path: other, name: 'other', sha256: sha256Hex(wav.readAsBytesSync()));
      state.project.assets.add(stale);
      final asset = await state.importAudioPath(wav.path);
      expect(asset, isNot(same(stale)));
      expect(File(asset.path).readAsBytesSync(), wav.readAsBytesSync());
      expect(asset.sha256, sha256Hex(wav.readAsBytesSync()));
      expect(File(other).readAsBytesSync(), _bytes(500, 9));
    });

    test('a file found by its content in another project\'s folder is copied in, never linked there', () async {
      final bytes = _bytes(600, 7);
      final theirs = file('other-project/audio/loop.wav', bytes);
      await state.assetCache.hashOf(theirs);
      final gone = '${state.audioDirectory.path}/loop.wav';
      state.project.assets.add(AudioAssetDoc(id: 'a', path: gone, name: 'loop', sha256: sha256Hex(bytes)));
      expect(await state.hashProjectFiles(), greaterThan(0));
      final now = state.project.assets.single.path;
      expect(now, isNot(theirs));
      expect(state.isProjectFile(now), isTrue, reason: 'the copy is in this project\'s own folder');
      expect(File(now).readAsBytesSync(), bytes);
      expect(state.project.assets.single.sha256, sha256Hex(bytes));
      File(theirs).deleteSync();  // the other project is deleted: this one still plays
      expect(File(now).existsSync(), isTrue);
    });

    test('a project left while the cache loads is not relinked or copied into the next one', () async {
      final bytes = _bytes(600, 7);
      final theirs = file('other-project/audio/loop.wav', bytes);
      await state.assetCache.hashOf(theirs);
      final gone = '${tmp.path}/gone/loop.wav';
      final first = ProjectDoc(id: 'first', name: 'First', assets: [
        AudioAssetDoc(id: 'a', path: gone, name: 'loop', sha256: sha256Hex(bytes)),
      ]);
      state.project = first;
      final hashing = state.hashProjectFiles();
      state.project = ProjectDoc(id: 'second-${tmp.path.split('/').last}', name: 'Second');
      expect(await hashing, 0);
      expect(first.assets.single.path, gone);
      expect(state.audioDirectory.existsSync() && state.audioDirectory.listSync().isNotEmpty, isFalse,
          reason: 'nothing was copied into the project opened since');
    });

    test('an import whose project was left meanwhile is not deduped against or added to the next one', () async {
      final wav = writeTestWav('${tmp.path}/in/loop.wav', seconds: 0.5);
      final bytes = wav.readAsBytesSync();
      final kept = file('next/audio/loop.wav', bytes);
      state.userPickedFiles.add(kept);
      final next = ProjectDoc(id: 'next-${tmp.path.split('/').last}', name: 'Next',
          assets: [AudioAssetDoc(id: 'n', path: kept, name: 'loop', sha256: sha256Hex(bytes))]);
      final firstDir = state.audioDirectory;
      Stream<List<int>> read() async* {
        yield bytes;
        state.project = next;  // the user opened another project while the file was copied
      }
      await expectLater(state.importAudio('loop.wav', read), throwsA(isA<FormatException>()));
      expect(next.assets.single.id, 'n');
      expect(File(kept).readAsBytesSync(), bytes, reason: 'nothing of the next project was deleted');
      expect(state.audioDirectory.existsSync() && state.audioDirectory.listSync().isNotEmpty, isFalse);
      if (firstDir.existsSync()) firstDir.deleteSync(recursive: true);
    });

    test('the cache file is read once; callers meanwhile wait for it, and a save never writes a part of it', () async {
      final f = File('${tmp.path}/cache.json');
      final path = file('a.wav', _bytes(64, 1));
      final one = AssetPathCache(file: f);
      final sha = (await one.hashOf(path))!;
      await one.save();
      final two = AssetPathCache(file: f);
      final first = two.load();
      await two.load();  // a second caller while the first reads
      expect(two.knownPath(sha), path, reason: 'the second caller waited for the read');
      await first;
      final three = AssetPathCache(file: f);
      final loading = three.load();
      await three.save();  // saved while the read is still going
      await loading;
      final four = AssetPathCache(file: f);
      await four.load();
      expect(four.knownPath(sha), path, reason: 'the file still has what it had');
      final five = AssetPathCache(file: f);
      await five.save();  // saved before anything read the file
      final six = AssetPathCache(file: f);
      await six.load();
      expect(six.knownPath(sha), path);
    });

    test('opening a project hashes at most a budget of its files; the next open goes on', () async {
      final paths = [for (var i = 0; i < 3; i++) file('audio/f$i.wav', _bytes(1000, i))];
      state.userPickedFiles.addAll(paths);
      ProjectDoc old() => ProjectDoc(id: 'old', name: 'Old',
          assets: [for (var i = 0; i < 3; i++) AudioAssetDoc(id: 'a$i', path: paths[i], name: 'f$i')]);
      final budget = AppState.openHashBudgetBytes;
      AppState.openHashBudgetBytes = 1500;
      addTearDown(() => AppState.openHashBudgetBytes = budget);
      Future<int> hashed() async {
        // The hashing runs in the background after the open: wait until it has settled.
        var n = -1;
        for (var tries = 0; tries < 100; tries++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          final now = state.project.assets.where((a) => a.sha256 != null).length;
          if (now == n && n > 0) break;
          n = now;
        }
        return n;
      }
      await state.importProject(old());
      expect(await hashed(), 2, reason: 'two files read reach the budget of 1500 bytes');
      await state.importProject(old());
      expect(await hashed(), 3, reason: 'the two known files come from the cache; the third is read now');
    });

    test('an export reads no file to give ids: the package\'s own hashes go into its project.json', () async {
      final loop = _bytes(3000, 1), kick = _bytes(300, 2);
      final audio = file('src/loop.wav', loop), kickPath = file('src/kick.wav', kick);
      state.userPickedFiles.addAll([audio, kickPath]);
      state.project = ProjectDoc(id: 'p', name: 'Packed', assets: [
        AudioAssetDoc(id: 'a', path: audio, name: 'loop', sha256: sha256Hex([0, 0, 0])),  // stale
      ], layers: [
        LayerDoc(id: 'l1', name: 'Loop', color: 0, audioClips: [AudioClipDoc(id: 'c', assetId: 'a')]),
        LayerDoc(id: 'l2', name: 'Drums', color: 1,
            instrument: ComponentUseDoc('org.caw.drums')..samples = [ComponentSampleDoc(0, path: kickPath)]),
      ]);
      final deps = await state.projectDependencies();
      final misses = state.assetCache.misses;
      final caw = await state.writeProjectFile(deps, {for (final d in deps) d.key}, into: Directory('${tmp.path}/out')..createSync());
      expect(state.assetCache.misses, misses, reason: 'nothing was hashed beside what the package writer reads');
      final zip = ZipReader.open(caw.path);
      final packed = ProjectDoc.fromJson(jsonDecode(utf8.decode(zip.readBytes(zip['project.json']!))) as Map<String, dynamic>);
      zip.close();
      expect({for (final r in projectAssetRefs(packed)) r.path.split('/').last: r.assetId},
          {'loop.wav': sha256Hex(loop), 'kick.wav': sha256Hex(kick)}, reason: 'the stale id is corrected too');
    });

    test('an undo during an import is no other project: the import lands in the project as it now stands', () async {
      final wav = writeTestWav('${tmp.path}/in/loop.wav', seconds: 0.5);
      final bytes = wav.readAsBytesSync();
      state.project = ProjectDoc(id: 'u-${tmp.path.split('/').last}', name: 'U', layers: [LayerDoc(id: 'l', name: 'L', color: 0)]);
      state.history.reset(jsonEncode(state.project.toJson()));
      state.editProject((p) => p.layers.single.name = 'Renamed');
      state.endUndoStep();
      Stream<List<int>> read() async* {
        yield bytes;
        expect(state.undo(), isTrue);  // a new ProjectDoc, the same project
      }
      final asset = await state.importAudio('loop.wav', read);
      expect(state.project.assets.single, same(asset));
      expect(state.project.layers.single.name, 'L');
      if (state.audioDirectory.existsSync()) state.audioDirectory.deleteSync(recursive: true);
    });

    test('an undo while files are hashed: the ids go to the project as it now stands', () async {
      final audio = file('audio/loop.wav', _bytes(900, 1));
      state.userPickedFiles.add(audio);
      state.project = ProjectDoc(id: 'p', name: 'P', assets: [AudioAssetDoc(id: 'a', path: audio, name: 'loop')],
          layers: [LayerDoc(id: 'l', name: 'L', color: 0)]);
      state.history.reset(jsonEncode(state.project.toJson()));
      state.editProject((p) => p.layers.single.name = 'Renamed');
      state.endUndoStep();
      final hashing = state.hashProjectFiles();
      expect(state.undo(), isTrue);
      expect(await hashing, greaterThan(0));
      expect(state.project.assets.single.sha256, sha256Hex(_bytes(900, 1)));
    });

    group('bookkeeping survives every undo', () {
      late String gone, moved, plain;
      setUp(() {
        gone = '${tmp.path}/audio/old-place.wav';
        moved = file('audio/new-place.wav', _bytes(600, 7));
        plain = file('audio/plain.wav', _bytes(500, 8));
        state.userPickedFiles.addAll([moved, plain]);
        state.project = ProjectDoc(id: 'b', name: 'B', assets: [
          AudioAssetDoc(id: 'm', path: gone, name: 'moved', sha256: sha256Hex(_bytes(600, 7))),
          AudioAssetDoc(id: 'p', path: plain, name: 'plain'),
        ], layers: [LayerDoc(id: 'l', name: 'L', color: 0)]);
        state.history.reset(jsonEncode(state.project.toJson()));
      });
      void kept() {
        expect(state.project.assets.first.path, moved, reason: 'the relink stays');
        expect(state.project.assets.last.sha256, sha256Hex(_bytes(500, 8)), reason: 'the id stays');
      }

      test('undo past a step from before the bookkeeping', () async {
        await state.assetCache.hashOf(moved);
        state.editProject((p) => p.layers.single.name = 'Renamed');
        state.endUndoStep();
        await state.hashProjectFiles();
        kept();
        expect(state.undo(), isTrue);
        expect(state.project.layers.single.name, 'L');
        kept();
        expect(state.redo(), isTrue);
        expect(state.project.layers.single.name, 'Renamed');
        kept();
      });

      test('a burst open while files are hashed', () async {
        await state.assetCache.hashOf(moved);
        state.editProject((p) => p.layers.single.name = 'Renamed');
        await state.hashProjectFiles();
        state.endUndoStep();
        expect(state.undo(), isTrue);
        expect(state.project.layers.single.name, 'L');
        kept();
      });

      test('a change outside ops pending (an autosave stored a state) while files are hashed', () async {
        await state.assetCache.hashOf(moved);
        state.changedOutsideOps();
        await state.hashProjectFiles();
        state.editProject((p) => p.layers.single.name = 'Renamed');
        state.endUndoStep();
        while (state.undo()) {}
        expect(state.project.layers.single.name, 'L');
        kept();
      });

      test('an op step undone and redone', () async {
        await state.assetCache.hashOf(moved);
        state.applyAll([const ProjectSet('l', OpField.volume, 0.5)]);
        state.endUndoStep();
        await state.hashProjectFiles();
        expect(state.undo(), isTrue);
        kept();
        expect(state.redo(), isTrue);
        expect(state.project.layers.single.volume, 0.5);
        kept();
      });
    });

    group('a copy found by content that is not used is deleted', () {
      late List<int> bytes;
      late String theirs;
      void Function()? whenCopyHashed;
      setUp(() async {
        bytes = _bytes(600, 7);
        theirs = file('other-project/audio/loop.wav', bytes);
        whenCopyHashed = null;
        state.assetCache = AssetPathCache(hasher: (p) async {
          if (p != theirs) whenCopyHashed?.call();
          return sha256OfFileSync(p);
        });
        await state.assetCache.hashOf(theirs);
      });
      List<FileSystemEntity> copies(Directory dir) => dir.existsSync() ? dir.listSync() : const [];

      test('when another project opened meanwhile', () async {
        state.project = ProjectDoc(id: 'c1-${tmp.path.split('/').last}', name: 'C', assets: [
          AudioAssetDoc(id: 'a', path: '${tmp.path}/gone/loop.wav', name: 'loop', sha256: sha256Hex(bytes)),
        ]);
        final dir = state.audioDirectory;
        whenCopyHashed = () => state.project = ProjectDoc(id: 'c2-${tmp.path.split('/').last}', name: 'Next');
        expect(await state.hashProjectFiles(), 0);
        expect(copies(dir), isEmpty);
      });

      test('when an undo took the reference away meanwhile', () async {
        state.project = ProjectDoc(id: 'c3-${tmp.path.split('/').last}', name: 'C');
        state.history.reset(jsonEncode(state.project.toJson()));
        state.editProject((p) => p.assets.add(
            AudioAssetDoc(id: 'a', path: '${tmp.path}/gone/loop.wav', name: 'loop', sha256: sha256Hex(bytes))));
        state.endUndoStep();
        final dir = state.audioDirectory;
        whenCopyHashed = () => state.undo();
        await state.hashProjectFiles();
        expect(state.project.assets, isEmpty);
        expect(copies(dir), isEmpty);
        expect(state.redo(), isTrue);
        expect(state.project.assets.single.path, '${tmp.path}/gone/loop.wav', reason: 'no relink was kept for it');
      });
    });

    test('a name taken in the folder gets a number before its extension', () async {
      expect(numberedName('kick.wav', 2), 'kick 2.wav');
      expect(numberedName('noext', 3), 'noext 3');
      expect(numberedName('assets/kit.v1/kick', 2), 'assets/kit.v1/kick 2');
      expect(numberedName('assets/kick.wav', 4), 'assets/kick 4.wav');
      final a = writeTestWav('${tmp.path}/in/loop.wav', seconds: 0.5);
      final b = writeTestWav('${tmp.path}/in/other/loop.wav', seconds: 0.25);
      await state.importAudioPath(a.path);
      final second = await state.importAudioPath(b.path);
      expect(second.path.split('/').last, 'loop 2.wav');
    });

    test('a copy found by content counts against the budget too, and only this run\'s own reads count', () async {
      final bytes = _bytes(1000, 7);
      final theirs = file('other-project/audio/loop.wav', bytes);
      await state.assetCache.hashOf(theirs);
      final own = [for (var i = 0; i < 2; i++) file('audio/f$i.wav', _bytes(1000, 10 + i))];
      state.userPickedFiles.addAll(own);
      state.project = ProjectDoc(id: 'bud-${tmp.path.split('/').last}', name: 'B', assets: [
        AudioAssetDoc(id: 'g', path: '${tmp.path}/gone/loop.wav', name: 'loop', sha256: sha256Hex(bytes)),
        for (var i = 0; i < 2; i++) AudioAssetDoc(id: 'a$i', path: own[i], name: 'f$i'),
      ]);
      final dir = state.audioDirectory;
      // Another hash running at the same time reads a file of its own: not this run's bytes.
      final other = state.assetCache.hashOf(file('elsewhere/big.bin', _bytes(5000, 3)));
      await state.hashProjectFiles(budgetBytes: 1500);
      await other;
      expect(state.project.assets.first.path, isNot(contains('gone')), reason: 'the copy was made and linked');
      expect(state.project.assets.skip(1).where((a) => a.sha256 != null), hasLength(1),
          reason: 'the copy (1000 bytes) and one file (1000) reach the budget of 1500');
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
  });
}

/// An engine that reports the component states it is given (the rest is never called here).
class _StatesEngine implements Engine {
  _StatesEngine(this.states);
  final Map<String, Map<int, ({String state, int version})>> states;

  @override
  Map<int, ({String state, int version})> componentStates(String? layerId) => states[layerId] ?? const {};

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

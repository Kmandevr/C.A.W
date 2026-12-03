// The per-person view sidecar: split at a save, merged at a load, old projects migrated, bad sidecars ignored.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:caw/model/collab/project_tree.dart';
import 'package:caw/model/midi_mapping.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_library.dart';
import 'package:caw/model/project_view.dart';
import 'package:caw/model/storage.dart';

ProjectDoc viewed() {
  final p = ProjectDoc(id: 'viewed', name: 'Viewed', libraryFolders: ['Drums', 'Drums/Kicks'], modules: [
    ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n', folderPath: 'Drums/Kicks'),
  ], layers: [
    LayerDoc(id: 'band', name: 'Band', color: 1, isFolder: true, collapsed: true, spaceBelow: 12),
    LayerDoc(id: 'drums', name: 'Drums', color: 0, parentId: 'band', volume: 0.9,
        automation: [AutomationLaneDoc(target: 'pan', height: 80, points: [AutomationPointDoc(step: 4, value: -0.5)])],
        showLanes: true, showTakes: true, takeHeight: 64, collapse: TrackCollapse.compact, height: 120),
    LayerDoc(id: 'gtr', name: 'Guitar', color: 3),
  ], automation: [
    ProjectAutomationLaneDoc(targetType: 'instrument', target: 'level', layerId: 'drums', height: 96,
        points: [AutomationPointDoc(step: 0, value: 0.5)]),
  ]);
  return p
    ..savedLibrarySearches = {'kicks': 'kick'}
    ..recentAutomation = ['track:drums:volume']
    ..midiMappings = [const MidiCcMapping(channel: 1, cc: 7, layerId: 'drums', slot: 0, paramId: 'level')];
}

String whole(ProjectDoc p) => jsonEncode(p.toJson());

void main() {
  test('the collab tree and the sidecar share one list of view fields', () {
    expect(identical(ProjectTree.viewProjectFields, ProjectView.projectFields), isTrue);
    expect(identical(ProjectTree.viewTrackFields, ProjectView.trackFields), isTrue);
    expect(identical(ProjectTree.viewLaneFields, ProjectView.laneFields), isTrue);
  });

  test('split keeps view fields out of the shared file and merge puts them back exactly', () {
    final p = viewed();
    final full = p.toJson();
    final (shared, view) = ProjectView.split(jsonDecode(jsonEncode(full)) as Map<String, dynamic>);
    final text = jsonEncode(shared);
    for (final k in [...ProjectView.projectFields, ...ProjectView.trackFields]) {
      expect(text.contains('"$k"'), isFalse, reason: k);
    }
    expect(text.contains('"volume":0.9'), isTrue);
    final back = ProjectDoc.fromJson(ProjectView.merge(jsonDecode(text) as Map<String, dynamic>, jsonEncode(view)));
    expect(whole(back), whole(p));
  });

  group('storage', () {
    late Directory root;
    late ProjectStorage storage;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('caw-view-');
      storage = ProjectStorage(root);
    });
    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    File file(String name) => File('${root.path}${Platform.pathSeparator}$name');

    test('a save writes the shared file and the sidecar; a load reads both back', () async {
      final p = viewed();
      await storage.save(p);
      final shared = await file('viewed.json').readAsString();
      expect(shared.contains('"height"'), isFalse);
      expect(shared.contains('library_folders'), isFalse);
      expect(await file('viewed.view.json').exists(), isTrue);
      final loaded = (await ProjectStorage(root).load('viewed'))!;
      expect(whole(loaded), whole(p));
      expect(loaded.layers[1].height, 120);
      expect(loaded.layers[0].collapsed, isTrue);
      expect(loaded.automation.single.height, 96);
      expect(loaded.midiMappings.single.cc, 7);
    });

    test('an old project keeps its view fields and the next save moves them to the sidecar', () async {
      final p = viewed();
      await file('viewed.json').writeAsString(whole(p));  // as a C.A.W before the sidecar saved it
      final edited = DateTime(2021, 3, 4);
      await file('viewed.json').setLastModified(edited);
      final loaded = (await storage.load('viewed'))!;
      expect(whole(loaded), whole(p));
      await storage.save(loaded);
      expect((await file('viewed.json').readAsString()).contains('"take_height"'), isFalse);
      expect(await file('viewed.view.json').exists(), isTrue);
      // Only the layout changed, not the content: Files › Projects still dates it from its last edit.
      expect(await file('viewed.json').lastModified(), edited);
      await storage.save(loaded);
      expect(await file('viewed.json').lastModified(), edited);
      loaded.name = 'Renamed';
      await storage.save(loaded);
      expect((await file('viewed.json').lastModified()).isAfter(edited), isTrue);
      expect(whole((await ProjectStorage(root).load('viewed'))!), whole(loaded));
    });

    test('a missing, corrupt, oversized or other project\'s sidecar gives the defaults, never a failed load', () async {
      final p = viewed();
      await storage.save(p);
      final bare = ProjectDoc.fromJson(ProjectView.split(p.toJson()).$1);
      final sidecar = file('viewed.view.json');
      final good = await sidecar.readAsString();
      for (final bad in <String?>[
        null,
        '{not json',
        '[]',
        jsonEncode({'caw_project_view': 99, 'project': 'viewed'}),
        jsonEncode({...jsonDecode(good) as Map, 'project': 'another'}),
        ' ' * (ProjectView.maxBytes + 1),
      ]) {
        if (bad == null) {
          await sidecar.delete();
        } else {
          await sidecar.writeAsString(bad);
        }
        final loaded = await ProjectStorage(root).load('viewed');
        expect(loaded, isNotNull, reason: bad?.substring(0, bad.length.clamp(0, 40)));
        expect(whole(loaded!), whole(bare));
      }
    });

    test('a sidecar\'s values are checked: wrong types are dropped, the rest of the project loads', () async {
      final p = viewed();
      await storage.save(p);
      await file('viewed.view.json').writeAsString(jsonEncode({
        'caw_project_view': 1,
        'project': 'viewed',
        'fields': {'library_folders': 'not a list', 'saved_library_searches': [1], 'recent_automation': {'a': 1},
            'midi_mappings': [{'channel': 99}, 'x']},
        'tracks': [
          {'id': 'drums', 'height': {'deep': [1]}, 'collapse': 'x' * 100, 'show_lanes': true, 'take_height': 1e9},
          'junk',
          {'id': 7},
        ],
        'lanes': [{'uid': p.layers[1].automation.single.uid, 'height': 'tall'}, 3],
      }));
      final loaded = (await ProjectStorage(root).load('viewed'))!;
      expect(loaded.libraryFolders, ['Drums', 'Drums/Kicks']);  // rebuilt from the pattern's own folder
      expect(loaded.savedLibrarySearches, isEmpty);
      expect(loaded.recentAutomation, isEmpty);
      expect(loaded.midiMappings, isEmpty);
      expect(loaded.layers[1].height, isNull);
      expect(loaded.layers[1].collapse, TrackCollapse.normal);
      expect(loaded.layers[1].showLanes, isTrue);
      expect(loaded.layers[1].takeHeight, kMaxLaneHeight);
      expect(loaded.layers[1].automation.single.height, isNull);
      expect(loaded.layers[1].volume, 0.9);
    });

    test('a track the sidecar doesn\'t name keeps its own file\'s view', () async {
      final p = viewed();
      await storage.save(p);
      final j = jsonDecode(await file('viewed.json').readAsString()) as Map<String, dynamic>;
      (j['layers'] as List).add(LayerDoc(id: 'new', name: 'New', color: 2, height: 90).toJson());
      await file('viewed.json').writeAsString(jsonEncode(j));
      final loaded = (await ProjectStorage(root).load('viewed'))!;
      expect(loaded.layers.last.height, 90);
      expect(loaded.layers[1].height, 120);
    });

    test('opening a project and saving it unchanged writes nothing; a view change writes both files', () async {
      final p = viewed();
      await storage.save(p);
      final again = ProjectStorage(root);
      final loaded = (await again.load('viewed'))!;
      final old = DateTime(2020);
      await file('viewed.json').setLastModified(old);
      await file('viewed.view.json').setLastModified(old);
      await again.save(loaded);
      expect(await file('viewed.json').lastModified(), old);
      expect(await file('viewed.view.json').lastModified(), old);
      loaded.layers[1].height = 150;
      await again.save(loaded);
      expect((await file('viewed.json').lastModified()).isAfter(old), isTrue);
      expect((await ProjectStorage(root).load('viewed'))!.layers[1].height, 150);
    });

    test('saves land in call order', () async {
      final p = viewed();
      final saves = <Future<void>>[];
      for (var h = 100; h < 120; h++) {
        p.layers[1].height = h.toDouble();
        saves.add(storage.save(p));
      }
      await Future.wait(saves);
      expect((await ProjectStorage(root).load('viewed'))!.layers[1].height, 119);
    });

    test('deleting a project, and its trash and restore, take the sidecar with it', () async {
      final p = viewed();
      await storage.save(p);
      final library = ProjectLibrary(root);
      await library.refresh();
      expect((await library.refresh()).map((m) => m.id), ['viewed']);
      final batch = await library.trash(['viewed']);
      expect(await file('viewed.view.json').exists(), isFalse);
      expect(await library.restore(batch), 1);
      expect((await ProjectStorage(root).load('viewed'))!.layers[1].height, 120);
      await storage.delete('viewed');
      expect(await file('viewed.view.json').exists(), isFalse);
    });
  });
}

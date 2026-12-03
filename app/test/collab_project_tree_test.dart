// The project tree adapter (lib/model/collab/project_tree.dart): every fixture and template round-trips through the
// shared tree (and its snapshot, as a peer gets it) to the same saved JSON; a node per track, clip, device, send and
// lane; view-only fields stay out of the tree and come from the reader's own project; the schema hash is pinned.
import 'dart:convert';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/audio_clips.dart';
import 'package:caw/model/clip_automation.dart';
import 'package:caw/model/collab/project_tree.dart';
import 'package:caw/model/default_project.dart';
import 'package:caw/model/midi_mapping.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/routing.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/templates.dart';
import 'package:caw/model/vca.dart';
import 'package:caw_collab/caw_collab.dart';
import 'package:flutter_test/flutter_test.dart';

import 'perf_fixture.dart';

/// A project that uses every kind of node and every view-only field.
ProjectDoc everything() {
  final p = ProjectDoc(id: 'everything', name: 'Everything', bpm: 101.5, modules: [
    ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 D2 1/2 0.5\n'),
    ModuleDoc(id: 'm0000take', name: 'Take', source: '---\nkind: pattern\nlength: 16\n---\n2 E3 1 1\n'),
  ], assets: [
    AudioAssetDoc(id: 'asset1', path: 'audio/loop.wav', name: 'Loop', seconds: 2, channels: 2, sourceRate: 48000),
  ], masterComponents: [
    ComponentUseDoc('org.caw.limiter', {'ceiling': -1.0}),
    ComponentUseDoc('org.caw.meters'),
  ], libraryFolders: ['Drums', 'Drums/Kicks'], layers: [
    LayerDoc(id: 'band', name: 'Band', color: 1, isFolder: true, collapsed: true, hideChildren: true, spaceBelow: 12,
        components: [ComponentUseDoc('org.caw.reverb.pro', {'mix': 1.0})]),
    LayerDoc(id: 'drums', name: 'Drums', color: 0, parentId: 'band', volume: 0.9, pan: -0.25, mute: true,
        instrument: ComponentUseDoc('org.caw.drums', {}, false, null, 1, 'Kit: 808')
          ..samples = [ComponentSampleDoc(3, builtin: 'kick-1')],
        components: [ComponentUseDoc('org.caw.eq', {'low_gain': 2.0}, true), ComponentUseDoc('org.caw.delay')..autoGain = true],
        noteComponents: [ComponentUseDoc('org.caw.note.velocity')],
        sends: [SendDoc('band', level: 0.3, pre: true), SendDoc('bus', mute: true)],
        clips: [
          ClipDoc(id: 'c1', patternId: 'pat', lengthSteps: 16, name: 'Intro', color: 2, takes: ['m0000take', 'pat'],
              automation: [
                ClipAutomationLaneDoc(targetType: 'track', target: 'volume', points: [AutomationPointDoc(step: 0, value: 0.5)]),
              ]),
          ClipDoc(id: 'c2', patternId: 'pat', startSteps: 16, lengthSteps: 32, loopSteps: 8, mute: true, lock: true),
        ],
        automation: [
          AutomationLaneDoc(target: 'pan', height: 80, points: [AutomationPointDoc(step: 4, value: -0.5)]),
        ],
        showLanes: true, showTakes: true, takeHeight: 64, collapse: TrackCollapse.compact, height: 120),
    LayerDoc(id: 'gtr', name: 'Guitar', color: 3, input: AudioInputDoc(channel: 1),
        audioClips: [AudioClipDoc(id: 'a1', assetId: 'asset1', startSteps: 8, lengthSteps: 16, lengthSeconds: 2)]),
    LayerDoc(id: 'bus', name: 'Bus', color: 4, isFolder: true),
  ], automation: [
    ProjectAutomationLaneDoc(targetType: 'instrument', target: 'level', layerId: 'drums', height: 96,
        points: [AutomationPointDoc(step: 0, value: 0.5), AutomationPointDoc(step: 8, value: 0.75)]),
    ProjectAutomationLaneDoc(targetType: 'component', target: 'ceiling', component: 0,
        points: [AutomationPointDoc(step: 2, value: 0.1)]),
  ], markers: [
    MarkerDoc(id: 'mk1', name: 'Verse', startSteps: 0, endSteps: 64),
    MarkerDoc(id: 'mk2', name: 'Drop', startSteps: 32),
  ]);
  p
    ..savedLibrarySearches = {'kicks': 'kick'}
    ..recentAutomation = ['track:drums:volume']
    ..midiMappings = [const MidiCcMapping(channel: 1, cc: 7, layerId: 'drums', slot: 0, paramId: 'level')]
    ..vcaGroups = [VcaGroupDoc(id: 'v1', name: 'Rhythm', members: ['drums', 'gtr'])];
  return p;
}

String saved(ProjectDoc p) => jsonEncode(p.toJson());

/// The tree as a peer gets it: its snapshot through JSON text.
CollabTree overTheWire(CollabTree t) => CollabTree.fromSnapshot(projectSchema, jsonDecode(jsonEncode(t.snapshot())));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadDefaultProject);
  late AppState s;
  setUp(() => s = AppState(settings: Settings()));
  tearDown(() => s.dispose());

  /// Every fixture project and template, by name.
  Map<String, ProjectDoc Function()> fixtures() => {
        'everything': everything,
        'blank': s.blankProject,
        'starter (default.json)': s.starterProject,
        'demo': s.demoProject,
        'big (perf fixture)': () => bigProject(s),
        for (final t in s.projectTemplates) 'project template ${t.name}': () => s.projectFromTemplate(t),
        for (final t in s.trackTemplates)
          'track template ${t.name}': () {
            final p = s.blankProject();
            for (final raw in (t.json['layers'] as List)) {
              p.layers.add(LayerDoc.fromJson(jsonDecode(jsonEncode(raw)) as Map<String, dynamic>));
            }
            return p;
          },
      };

  test('every fixture and template saves the same after toTree and fromTree, also over the wire', () {
    final all = fixtures();
    expect(all.length, greaterThanOrEqualTo(16));
    for (final MapEntry(key: name, value: make) in all.entries) {
      final doc = make();
      final want = saved(doc);
      final tree = ProjectTree.toTree(doc);
      expect(saved(ProjectTree.fromTree(tree, local: doc)), want, reason: name);
      expect(saved(ProjectTree.fromTree(overTheWire(tree), local: doc)), want, reason: '$name over the wire');
      // Settled ids make the tree itself stable: the same project gives the same tree.
      expect(canonicalJson(ProjectTree.toTree(doc).snapshot()), canonicalJson(tree.snapshot()), reason: name);
    }
  });

  test('a node per track, clip, audio clip, pattern, device, send and lane, by its stable id', () {
    final doc = everything();
    final t = ProjectTree.toTree(doc);
    final drums = doc.layers[1];
    expect(t.children(rootId, 'tracks').length, 4);
    expect(t.children(rootId, 'patterns').length, 2);
    expect(t.children(rootId, 'master_devices'), [for (final c in doc.masterComponents) c.uid]);
    expect(t.children(rootId, 'lanes'), [for (final l in doc.automation) l.uid]);
    final node = t.children(rootId, 'tracks')[1];
    expect(t.node(node)!.fields['id'], 'drums');
    expect(t.node(node)!.fields['volume'], 0.9);
    expect(t.children(node, 'instrument'), [drums.instrument!.uid]);
    expect(t.children(node, 'devices'), [for (final c in drums.components) c.uid]);
    expect(t.children(node, 'note_devices'), [for (final c in drums.noteComponents) c.uid]);
    expect(t.children(node, 'sends'), [for (final x in drums.sends) x.uid]);
    expect(t.children(node, 'lanes'), [for (final l in drums.automation) l.uid]);
    expect(t.children(node, 'clips').map((c) => t.node(c)!.fields['id']), ['c1', 'c2']);
    expect(t.children(t.children(node, 'clips').first, 'lanes'), [drums.clips.first.automation.single.uid]);
    expect(t.children(t.children(rootId, 'tracks')[2], 'audio_clips').length, 1);
    expect(t.node(drums.components.first.uid)!.fields['bypass'], true);
    // A clip's notes stay a value on its pattern node.
    expect(t.node(t.children(rootId, 'patterns').first)!.fields['midi'], isA<String>());
  });

  test('ids that are not node ids get one derived from them, the same every time', () {
    final a = ProjectTree.toTree(everything()), b = ProjectTree.toTree(everything());
    expect(a.children(rootId, 'tracks'), b.children(rootId, 'tracks'));
    expect(a.children(rootId, 'tracks').every(NodeIds.isValid), isTrue);
    expect(a.children(rootId, 'patterns').last, 'm0000take');  // a well-formed id is kept
  });

  test('edits to different tracks, devices and sends write different nodes and commute', () {
    final doc = everything();
    final drums = doc.layers[1];
    final ops = [
      SetOp(node: ProjectTree.toTree(doc).children(rootId, 'tracks')[2], field: 'volume', value: 0.5, author: 'ana', clientSeq: 1, baseSeq: 0),
      SetOp(node: drums.components.first.uid, field: 'params', value: {'low_gain': 4.0}, author: 'ben', clientSeq: 1, baseSeq: 0),
      SetOp(node: drums.sends.first.uid, field: 'level', value: 0.6, author: 'ana', clientSeq: 2, baseSeq: 0),
      SetOp(node: drums.clips.first.automation.single.uid, field: 'points', value: [{'step': 1.0, 'value': 0.25}], author: 'ben', clientSeq: 2, baseSeq: 0),
    ];
    final forward = ProjectTree.toTree(doc), backward = ProjectTree.toTree(doc);
    for (final op in ops) {
      forward.apply(op);
    }
    for (final op in ops.reversed) {
      backward.apply(op);
    }
    expect(canonicalJson(forward.snapshot()), canonicalJson(backward.snapshot()));
    final back = ProjectTree.fromTree(forward, local: doc);
    expect(back.layers[2].volume, 0.5);
    expect(back.layers[1].components.first.params['low_gain'], 4.0);
    expect(back.layers[1].sends.first.level, 0.6);
    expect(back.layers[1].clips.first.automation.single.points.single.value, 0.25);
    expect(back.layers[1].components.first.uid, drums.components.first.uid);
  });

  test('view-only fields stay out of the tree; fromTree takes them from the local project', () {
    final doc = everything();
    final t = ProjectTree.toTree(doc);
    final text = jsonEncode(t.snapshot());
    for (final k in [...ProjectTree.viewProjectFields, ...ProjectTree.viewTrackFields]) {
      expect(text.contains('"$k"'), isFalse, reason: k);
    }
    // Without a local project they are at their defaults; the shared fields are all there.
    final bare = ProjectTree.fromTree(t);
    expect(bare.libraryFolders, isEmpty);
    expect(bare.savedLibrarySearches, isEmpty);
    expect(bare.recentAutomation, isEmpty);
    expect(bare.midiMappings, isEmpty);
    final drums = bare.layers[1];
    expect((drums.height, drums.collapse, drums.showLanes, drums.showTakes, drums.takeHeight), (null, TrackCollapse.normal, false, false, null));
    expect((bare.layers[0].collapsed, bare.layers[0].spaceBelow, bare.layers[0].hideChildren), (false, 0, true));
    expect(drums.automation.single.height, isNull);
    expect(bare.automation.first.height, isNull);
    expect(drums.volume, 0.9);
    expect(bare.vcaGroups.single.members, ['drums', 'gtr']);
    // Another person's own view: theirs is kept, track by track and lane by lane.
    final mine = ProjectDoc.fromJson(jsonDecode(saved(doc)) as Map<String, dynamic>);
    mine.layers[1]
      ..height = 150
      ..showLanes = false
      ..automation.single.height = 40;
    mine.layers[1].volume = 0.1;  // not a view field: the tree's value wins
    mine.libraryFolders = ['Mine'];
    final read = ProjectTree.fromTree(t, local: mine);
    expect(read.layers[1].height, 150);
    expect(read.layers[1].showLanes, isFalse);
    expect(read.layers[1].automation.single.height, 40);
    expect(read.layers[1].volume, 0.9);
    expect(read.libraryFolders, contains('Mine'));
  });

  test('keys a peer sets that the lists or the view decide change nothing', () {
    final doc = everything();
    final t = ProjectTree.toTree(doc);
    final tracks = t.children(rootId, 'tracks');
    final drums = tracks[1], gtr = tracks[2];
    final lane = doc.layers[1].automation.single.uid;
    final clip = t.children(drums, 'clips').first;
    var cs = 0;
    void put(String node, String field, Object? value) =>
        t.apply(SetOp(node: node, field: field, value: value, author: 'eve', clientSeq: ++cs, baseSeq: 0));
    put(rootId, 'library_folders', ['Theirs']);
    put(rootId, 'midi_mappings', [{'channel': 2, 'cc': 1, 'layer': 'drums', 'slot': 0, 'param': 'level'}]);
    put(rootId, 'recent_automation', ['theirs']);
    put(rootId, 'layers', []);
    put(rootId, 'master_components', ['org.caw.eq']);
    put(gtr, 'instrument', 'org.caw.drums');
    put(gtr, 'instrument_uid', 'd0000dead');
    put(gtr, 'components', ['org.caw.eq']);
    put(gtr, 'height', 150);
    put(gtr, 'show_lanes', true);
    put(drums, 'collapse', 'thin');
    put(lane, 'height', 200);
    put(lane, 'uid', 'al0000dead');
    put(clip, 'automation', []);
    for (final local in [null, doc]) {
      final read = ProjectTree.fromTree(t, local: local);
      expect(read.libraryFolders, local == null ? isEmpty : doc.libraryFolders);
      expect(read.midiMappings.length, local == null ? 0 : 1);
      expect(read.recentAutomation, local == null ? isEmpty : doc.recentAutomation);
      expect(read.layers.length, 4);
      expect(read.masterComponents.length, 2);
      expect(read.layers[2].instrument, isNull);
      expect(read.layers[2].components, isEmpty);
      expect((read.layers[2].height, read.layers[2].showLanes), (null, false));
      expect(read.layers[1].collapse, local == null ? TrackCollapse.normal : TrackCollapse.compact);
      expect(read.layers[1].automation.single.uid, lane);
      expect(read.layers[1].automation.single.height, local == null ? isNull : 80);
      expect(read.layers[1].clips.first.automation.length, 1);
    }
  });

  test('the schema hash is pinned, and a tree of another schema is refused', () {
    // Changing the project schema changes this hash: peers with different schemas then refuse each other.
    expect(ProjectTree.schemaHash, projectSchema.hash);
    expect(ProjectTree.schemaHash, '656b0b54db1c0c43b3f991789204964478c728f49965d3a401d45696bb0513a7');
    final other = CollabTree(Schema(version: 1, rootKind: 'project', kinds: const [KindSpec('project')]));
    expect(() => ProjectTree.fromTree(other), throwsArgumentError);
  });
}

// A project's C++ components: own code builds and loads, other code waits for a choice, builds are reused.
import 'dart:convert';
import 'dart:io';

import 'package:caw/engine/component_bench.dart';
import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/component_bench.dart';
import 'package:caw/model/cpp_component.dart';
import 'package:caw/model/native_components.dart';
import 'package:caw/model/native_trust.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/platform/cpp_build.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late NativeTrustStore trust;
  late List<String> builds;
  late List<({String path, String id, bool reload})> loads;
  late List<String?> graces;
  late List<String> withheld;
  late NativeComponentManager manager;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('caw-native-components');
    trust = NativeTrustStore(File('${dir.path}/trust.json'));
    builds = [];
    loads = [];
    graces = [];
    withheld = [];
    var n = 0;
    manager = NativeComponentManager(
      trust: trust,
      cacheFile: File('${dir.path}/builds.json'),
      build: (project, component) async {
        builds.add(component.componentId);
        if (component.files['src/x.cpp'] == 'broken') {
          return const CppBuildResult(success: false, exitCode: 1, output: 'error', diagnostics: []);
        }
        final path = '${dir.path}/${component.componentId}-$n.so';
        await File(path).writeAsString('ELF ${n++}'); // each build its own bytes, as a real rebuild
        return CppBuildResult(success: true, exitCode: 0, output: '', diagnostics: const [], artifactPath: path);
      },
      load: ({required artifactPath, required expectedComponentId, required trust, bool reload = false, String? legacyGraceSha256}) async {
        loads.add((path: artifactPath, id: expectedComponentId, reload: reload));
        graces.add(legacyGraceSha256);
        return NativeComponentLoadResult(ok: true, componentId: expectedComponentId, graceApplied: legacyGraceSha256 != null);
      },
      withhold: (id) async {
        withheld.add(id);
        return true;
      },
    );
  });
  tearDown(() => dir.delete(recursive: true));

  CppComponentDoc component(String id, String source) =>
      CppComponentDoc(id: id, name: id, componentId: 'org.me.$id', files: {'src/x.cpp': source});

  test('own code builds and loads; code from elsewhere waits for the user; blocked code never builds', () async {
    final mine = component('delay', 'int a;');
    final theirs = component('fuzz', 'int b;');
    final banned = component('evil', 'int c;');
    trust.markAuthored(mine);
    trust.remember('org.me.evil', NativeTrustStore.sourceFingerprint(banned), NativeComponentTrust.blocked);
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [mine, theirs, banned]);
    final status = await manager.prepare(project);
    expect(status.loaded, ['org.me.delay']);
    expect(status.needsTrust.single.componentId, 'org.me.fuzz');
    expect(status.blocked, ['org.me.evil']);
    expect(builds, ['org.me.delay']);
    expect(loads.single.reload, isFalse);
    // Trusting it lets the next pass build and load it.
    trust.remember('org.me.fuzz', NativeTrustStore.sourceFingerprint(theirs), NativeComponentTrust.trusted);
    final again = await manager.prepare(project);
    expect(again.loaded, containsAll(['org.me.delay', 'org.me.fuzz']));
    expect(builds, ['org.me.delay', 'org.me.fuzz']);  // the loaded one wasn't rebuilt
  });

  test('at launch only builds made already load, and the count goes up as each is done', () async {
    final built = component('delay', 'int a;'), unbuilt = component('verb', 'int v;'), theirs = component('fuzz', 'int b;');
    for (final c in [built, unbuilt]) {
      trust.markAuthored(c);
    }
    // A build of the delay from an earlier run.
    await manager.prepare(ProjectDoc(id: 'p0', name: 'P0', bpm: 120, cppComponents: [built]));
    final cached = NativeComponentManager(trust: trust, cacheFile: manager.cacheFile, build: manager.build,
        load: manager.load);
    builds.clear();
    loads.clear();
    final counts = <int>[];
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [built, unbuilt, theirs]);
    final status = await cached.prepare(project, buildMissing: false, onProgress: counts.add);
    expect(builds, isEmpty); // the verb is built once the app is open
    expect(loads.map((l) => l.id), ['org.me.delay']);
    expect(status.loaded, ['org.me.delay']);
    expect(counts, [1, 2, 3]);
    // Afterwards the usual pass builds what was left and doesn't load the delay again.
    await cached.prepare(project);
    expect(builds, ['org.me.verb']);
    expect(loads.map((l) => l.id), ['org.me.delay', 'org.me.verb']);
  });

  // Security review (2026-11-13): revoking trust stops the plug-in benchmark at once.
  test('a trusted component loads and is benchable; blocked or forgotten, it is neither listed nor run', () async {
    final theirs = component('fuzz', 'int b;');
    final fp = NativeTrustStore.sourceFingerprint(theirs);
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.trusted);
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [theirs]);
    expect((await manager.prepare(project)).loaded, ['org.me.fuzz']);
    final state = AppState(settings: Settings());
    addTearDown(state.dispose);
    state.project = project;
    state.nativeComponents = manager;
    final listed = componentBenchTargets(state);
    expect(listed.single.componentId, 'org.me.fuzz');
    expect(listed.single.request.trusted, isTrue);

    // Blocked after the target was listed: starting it sends no trust, and the engine's binding refuses it unrun.
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.blocked);
    expect(listed.single.request.trusted, isFalse);
    final refused = await const EngineComponentBench().start(listed.single.request).result;
    expect(refused['ok'], isFalse);
    expect('${refused['error']}', contains('Trust'));
    expect(componentBenchTargets(state), isEmpty);
    // The next pass drops what the engine had of it: no artifact for the Build tools or the bench.
    final status = await manager.prepare(project);
    expect(status.blocked, ['org.me.fuzz']);
    expect(manager.artifactOf('org.me.fuzz'), isNull);
    expect(manager.loaded, isEmpty);
    expect(componentBenchTargets(state), isEmpty);

    // Forgotten (asks again): the same.
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.trusted);
    await manager.prepare(project);
    expect(componentBenchTargets(state), hasLength(1));
    trust.forget('org.me.fuzz');
    expect(componentBenchTargets(state), isEmpty);
    expect((await manager.prepare(project)).needsTrust.single.componentId, 'org.me.fuzz');
    expect(manager.artifactOf('org.me.fuzz'), isNull);
    // Trusted again, it reloads (the engine still has the old load).
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.trusted);
    await manager.prepare(project);
    expect(loads.last.reload, isTrue);
  });

  // The export gap's allow-list (API 58): an export borrows from the live engine only what the user's trust allows for
  // the project's current sources, so a component Blocked since it loaded (still in the engine) is never lent, and
  // the export JSON leaves it out as playback does.
  test('exports may borrow only components loaded and trusted for their current sources', () async {
    final theirs = component('fuzz', 'int b;'), mine = component('delay', 'int a;');
    final fp = NativeTrustStore.sourceFingerprint(theirs);
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.trusted);
    trust.markAuthored(mine);
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [theirs, mine], layers: [
      LayerDoc(id: 'l', name: 'L', color: 0, components: [ComponentUseDoc('org.me.fuzz'), ComponentUseDoc('org.me.delay')]),
    ]);
    expect(manager.exportable(project), isEmpty, reason: 'nothing loaded yet');
    await manager.prepare(project);
    expect(manager.exportable(project), {'org.me.fuzz', 'org.me.delay'});
    final state = AppState(settings: Settings());
    addTearDown(state.dispose);
    state.project = project;
    state.nativeComponents = manager;
    expect(state.exportableComponents(project), {'org.me.fuzz', 'org.me.delay'});
    expect(state.engineJsonOf(project, voices: AppStateEngineSync.exportVoices), contains('org.me.fuzz'));

    // Blocked: at once off the allow-list, before any pass unloads it, and the engine is told to lend it no more
    // (a render already submitted but not started fails "not loaded").
    expect(withheld, isEmpty);
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.blocked);
    expect(withheld, ['org.me.fuzz']);
    expect(manager.exportable(project), {'org.me.delay'});
    await manager.prepare(project);
    expect(manager.exportable(project), {'org.me.delay'});
    expect(state.engineJsonOf(project, voices: AppStateEngineSync.exportVoices), isNot(contains('org.me.fuzz')), reason: "playback's filter");
    // Its sources edited since the load: not the code the user trusted.
    final edited = component('delay', 'int a2;');
    expect(manager.exportable(ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [edited])), isEmpty);
    // A queued export is checked against its own project's code: another project open now, with a different build
    // of the same id, never lends this one's (and the reverse).
    final otherDelay = component('delay', 'int other;');
    final queued = NativeComponentManager.sourcesOf(project);
    expect(manager.exportableFor(queued), {'org.me.delay'});
    expect(manager.exportableFor(NativeComponentManager.sourcesOf(
        ProjectDoc(id: 'q', name: 'Q', bpm: 120, cppComponents: [otherDelay]))), isEmpty);
    // Forgotten: withheld too; trusted again, the next pass reloads it (the engine's entry is lendable again).
    trust.forget('org.me.delay');
    expect(withheld, ['org.me.fuzz', 'org.me.delay']);
    expect(manager.exportable(project), isEmpty);
    trust.markAuthored(mine);
    await manager.prepare(project);
    expect(loads.last, (path: loads.last.path, id: 'org.me.delay', reload: true));
    expect(manager.exportable(project), {'org.me.delay'});
  });

  test('an Isolated choice loads the component Isolated; changing it to Trusted loads it again', () async {
    final trusts = <NativeComponentTrust>[];
    final m = NativeComponentManager(trust: trust, cacheFile: manager.cacheFile, build: manager.build,
        load: ({required artifactPath, required expectedComponentId, required trust, bool reload = false, String? legacyGraceSha256}) async {
      trusts.add(trust);
      return NativeComponentLoadResult(ok: true, componentId: expectedComponentId);
    });
    final theirs = component('fuzz', 'int b;');
    final fp = NativeTrustStore.sourceFingerprint(theirs);
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [theirs]);
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.isolated);
    expect((await m.prepare(project)).loaded, ['org.me.fuzz']);
    expect(trusts, [NativeComponentTrust.isolated]);
    expect(m.exportable(project), {'org.me.fuzz'}, reason: 'the engine lends Isolated components to exports (API 58)');
    await m.prepare(project);
    expect(trusts, hasLength(1), reason: 'loaded under the trust it has: not again');
    trust.remember('org.me.fuzz', fp, NativeComponentTrust.trusted);
    expect(m.exportable(project), isEmpty, reason: 'loaded Isolated, now Trusted: not what the engine has');
    await m.prepare(project);
    expect(trusts, [NativeComponentTrust.isolated, NativeComponentTrust.trusted]);
    expect(m.exportable(project), {'org.me.fuzz'});
  });

  test('Trusted to Isolated stops the in-process load at once; an Isolated load that fails is asked again', () async {
    var isolatedFails = true;
    final m = NativeComponentManager(trust: trust, cacheFile: manager.cacheFile, build: manager.build,
        withhold: (id) async {
          withheld.add(id);
          return true;
        },
        load: ({required artifactPath, required expectedComponentId, required trust, bool reload = false, String? legacyGraceSha256}) async {
      if (trust == NativeComponentTrust.isolated && isolatedFails) {
        return NativeComponentLoadResult(ok: false, componentId: expectedComponentId, errorCode: 4,
            error: 'Isolated runs components with a stereo output ..., and it is an instrument; choose Trusted to run this one.');
      }
      return NativeComponentLoadResult(ok: true, componentId: expectedComponentId);
    });
    final theirs = component('synth', 'int s;');
    final fp = NativeTrustStore.sourceFingerprint(theirs);
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [theirs]);
    trust.remember('org.me.synth', fp, NativeComponentTrust.trusted);
    expect((await m.prepare(project)).loaded, ['org.me.synth']);
    expect(m.loaded, {'org.me.synth'});

    // Isolated after Trusted: withheld and no longer playable before the Isolated load is even tried.
    trust.remember('org.me.synth', fp, NativeComponentTrust.isolated);
    expect(withheld, ['org.me.synth']);
    expect(m.loaded, isEmpty);
    expect(m.exportable(project), isEmpty);
    // The Isolated load fails: the in-process build does not come back, the error is kept, and the choice is dropped.
    final failed = await m.prepare(project);
    expect(failed.loadFailed['org.me.synth'], contains('choose Trusted'));
    expect(m.loaded, isEmpty);
    expect(trust.decide('org.me.synth', fp), isNull);
    final reloaded = NativeTrustStore(trust.file);
    await reloaded.load();
    expect(reloaded.decide('org.me.synth', fp), isNull, reason: 'the dropped choice is saved too');
    expect((await m.prepare(project)).needsTrust.single.componentId, 'org.me.synth');
    // An Isolated load that works is kept.
    isolatedFails = false;
    trust.remember('org.me.synth', fp, NativeComponentTrust.isolated);
    expect((await m.prepare(project)).loaded, ['org.me.synth']);
    expect(trust.decide('org.me.synth', fp), NativeComponentTrust.isolated);
  });

  test('an unchanged component reuses its build; an edit rebuilds and reloads', () async {
    final mine = component('delay', 'int a;');
    trust.markAuthored(mine);
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [mine]);
    await manager.prepare(project);
    mine.files['src/x.cpp'] = 'int a = 1;';
    trust.markAuthored(mine);  // the editor marks the user's edit
    await manager.prepare(project);
    expect(builds.length, 2);
    expect(loads.last.reload, isTrue);
    // A new session (a reopened app) with the same sources reuses the cached build.
    final next = NativeComponentManager(trust: trust, cacheFile: File('${dir.path}/builds.json'),
        build: manager.build, load: manager.load);
    await next.prepare(project);
    expect(builds.length, 2);
    expect(loads.last.path, loads[1].path);
  });

  test('a build that fails is reported with its result', () async {
    final mine = component('delay', 'broken');
    trust.markAuthored(mine);
    final status = await manager.prepare(ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [mine]));
    expect(status.buildFailed.keys, ['org.me.delay']);
    expect(status.ready, isFalse);
    expect(loads, isEmpty);
  });

  test('a build trusted before 1.0.7 loads with legacy grace while its hash is unchanged; a rebuild never does',
      () async {
    final delay = component('delay', 'int a;'), verb = component('verb', 'int v;');
    trust.markAuthored(delay);
    trust.markAuthored(verb);
    final project = ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [delay]);
    // 1.0.6 built the delay and saved its store (no "scan" marker).
    await manager.prepare(project);
    final old = loads.single.path;
    final store = jsonDecode(await trust.file.readAsString().catchError((_) => '{}')) as Map;
    await trust.file.writeAsString(jsonEncode({...store, 'authored': {
      'org.me.delay': [NativeTrustStore.sourceFingerprint(delay)],
      'org.me.verb': [NativeTrustStore.sourceFingerprint(verb)],
    }}..remove('scan')));

    // 1.0.7 starts: the migration records the delay's build, the one trusted then.
    final trust2 = NativeTrustStore(trust.file);
    await trust2.load();
    expect(trust2.needsLegacyMigration, isTrue);
    final m = NativeComponentManager(trust: trust2, cacheFile: manager.cacheFile, build: manager.build, load: manager.load);
    await m.migrateLegacyTrust();
    expect(trust2.needsLegacyMigration, isFalse);
    final status = await m.prepare(ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [delay, verb]));
    expect(loads[1].path, old);
    expect(graces[1], await NativeTrustStore.libraryFingerprint(old));
    expect(status.graceApplied, {'org.me.delay'});
    // The verb was never built before 1.0.7: no grace.
    expect(loads[2].id, 'org.me.verb');
    expect(graces[2], isNull);

    // Edited and rebuilt: a new file, a new hash, no grace.
    delay.files['src/x.cpp'] = 'int b;';
    trust2.markAuthored(delay);
    await m.prepare(ProjectDoc(id: 'p', name: 'P', bpm: 120, cppComponents: [delay]));
    expect(loads.last.path, isNot(old));
    expect(graces.last, isNull);
  });
}

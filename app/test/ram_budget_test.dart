// The RAM budget (owner, 2026-12-02): the split's maths and defaults, settings.json's "memory" block, the editor at 360x800 and 1280x800 driven by its total slider, both dividers and the Auto switch, with what reaches the engine (a fake EngineMemory), goldens, and (with CAW_LIB) the real engine taking both parts.
import 'dart:io';

import 'package:caw/engine/engine.dart';
import 'package:caw/model/engine_memory.dart';
import 'package:caw/model/memory_budget.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/settings/ram_budget.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

class _FakeMemory implements EngineMemory {
  final applied = <MemoryBudget>[];
  @override
  void apply(MemoryBudget budget) => applied.add(budget);
  @override
  MemoryUse read() =>
      const MemoryUse(appBytes: 412 << 20, aheadBytes: 9 << 20, aheadHistorySeconds: 20, engineBytes: 37 << 20);
}

void main() {
  group('MemoryBudget', () {
    test('the default total follows the device and never leaves the engine less than the old 1 GiB', () {
      expect(MemoryBudget.defaultTotalFor(null), 1600);
      expect(MemoryBudget.defaultTotalFor(0), 1600);
      expect(MemoryBudget.defaultTotalFor(100), 1600);
      expect(MemoryBudget.defaultTotalFor(3000), 3008);
      expect(MemoryBudget.defaultTotalFor(8192), 4096);
      expect(MemoryBudget.maxTotalFor(900), 3600);
      expect(MemoryBudget.maxTotalFor(300), 2048);
      for (final device in [null, 0, 512, 768, 3000, 8192]) {
        final d = MemoryBudget.forDevice(device);
        expect(d.engineMiB, greaterThanOrEqualTo(1024), reason: 'device $device');
        expect(d.aheadMiB, lessThanOrEqualTo(MemoryBudget.autoAheadMost));
      }
      final b = MemoryBudget.forDevice(null);
      expect([b.pluginsMiB, b.engineMiB, b.aheadMiB], [320, 1024, 256]);
      expect(b.pluginsMiB + b.engineMiB + b.aheadMiB, b.totalMiB);
      expect(b.auto, isTrue);
    });

    test('a divider moves MB between its neighbours only, keeps the minimum and turns Auto off', () {
      final b = MemoryBudget.autoSplit(1024);
      final m = b.moveDivider(0, 100);
      expect([b.pluginsMiB, b.engineMiB, b.aheadMiB], [205, 563, 256]);
      expect([m.pluginsMiB, m.engineMiB, m.aheadMiB], [100, 668, 256]);
      expect(m.auto, isFalse);
      final n = m.moveDivider(1, 2000);  // past the end: play-ahead keeps its minimum
      expect([n.pluginsMiB, n.engineMiB, n.aheadMiB], [100, 1024 - 100 - MemoryBudget.minPart, MemoryBudget.minPart]);
      final o = n.moveDivider(0, 0);
      expect(o.pluginsMiB, MemoryBudget.minPart);
      expect(o.totalMiB, 1024);
      expect(o.withAuto(true), MemoryBudget.autoSplit(1024));
    });

    test('a new total keeps a manual split\'s shares, and every part its minimum', () {
      final m = MemoryBudget.parts(100, 400, 500).withTotal(2000);
      expect(m.totalMiB, 2000);
      expect([m.pluginsMiB, m.engineMiB], [200, 800]);
      expect(m.aheadMiB, 1000);
      final small = MemoryBudget.parts(32, 32, 936).withTotal(256);
      expect(small.pluginsMiB + small.engineMiB + small.aheadMiB, 256);
      expect([small.pluginsMiB, small.engineMiB].every((v) => v >= MemoryBudget.minPart), isTrue);
      final tight = MemoryBudget.parts(200, 32, 32).withTotal(256);  // play-ahead short: the largest part gives
      expect([tight.pluginsMiB, tight.engineMiB, tight.aheadMiB], [192, 32, 32]);
    });

    test('settings.json keeps it under "memory"; a missing or broken block is the device default', () {
      final s = Settings();
      expect(s.toJson().containsKey('memory'), isFalse);
      expect(s.memoryFor(2048), MemoryBudget.forDevice(2048));
      s.memory = MemoryBudget.parts(64, 128, 512);
      final j = s.toJson();
      expect(j['memory'], {'total_mib': 704, 'plugins_mib': 64, 'engine_mib': 128, 'ahead_mib': 512, 'auto': false});
      final t = Settings()..fromJson(j);
      expect(t.memory, s.memory);
      final u = Settings()..fromJson({'memory': 'nonsense'});
      expect(u.memory, isNull);
      final v = Settings()..fromJson({'memory': {'total_mib': 1e9, 'auto': true}});
      expect(v.memory!.totalMiB, 1 << 20);
    });
  });

  test('over the engine (CAW_LIB): play-ahead\'s part sizes its rings and the engine\'s the asset store', () {
    final e = Engine.create();
    addTearDown(e.dispose);
    e.setPlayAhead(true);
    final before = Engine.assetStore();
    final m = NativeEngineMemory(e, sampleRate: () => 48000);
    m.apply(MemoryBudget.parts(64, 96, 128));
    final a = e.playAheadMemory()!;
    expect(a.budgetBytes, 128 << 20);
    expect(a.historyFrames / 48000, closeTo(8.6, 0.1));  // docs/engine.md, Memory budget
    expect(Engine.assetStore()!.budget, 96 << 20);
    final use = m.read();
    expect(use.aheadHistorySeconds, closeTo(8.6, 0.1));
    expect(use.engineBytes, isNotNull);
    if (before != null) Engine.setAssetBudget(before.budget);  // one store per process
  }, skip: (Platform.environment['CAW_LIB'] ?? '').isEmpty ? 'set CAW_LIB to the built engine library' : null);

  for (final size in const [Size(360, 800), Size(1280, 800)]) {
    final name = size.width < 600 ? 'phone' : 'desktop';
    testWidgets('the editor at ${size.width.round()}x${size.height.round()}: slider, dividers and Auto reach the engine',
        (tester) async {
      final dir = Directory.systemTemp.createTempSync('ram_budget_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      final settings = Settings(dir: dir);
      final fake = _FakeMemory();
      final sync = MemoryBudgetSync(settings, fake, deviceMiB: 1024);
      addTearDown(sync.dispose);
      expect(fake.applied.single, MemoryBudget.forDevice(1024));  // the default, at once

      await pumpGolden(
          tester,
          Scaffold(
              body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: RamBudgetEditor(settings: settings, deviceMiB: 1024, memory: fake))),
          size);
      expect(find.text('412 MB'), findsNothing);
      expect(find.textContaining('The app holds 412 MB now'), findsOneWidget);
      expect(find.textContaining('20.0 s kept behind the playhead'), findsOneWidget);
      expect(find.textContaining('37 MB used'), findsOneWidget);
      await expectLater(goldenScreen, matchesGoldenFile('goldens/ram_budget_$name.png'));

      // The total (a kit value field, dragged sideways): shown while it moves, sent once when let go (auto split of
      // the new total).
      final slider = find.byKey(const ValueKey('ram-total-slider'));
      final r = tester.getRect(slider);
      final g = await tester.startGesture(r.centerLeft + const Offset(24, 0));
      await g.moveBy(const Offset(20, 0));
      await g.moveBy(Offset(r.width * 0.3, 0));
      await tester.pump();
      expect(fake.applied, hasLength(1), reason: 'nothing sent while the slider moves');
      await g.up();
      await tester.pumpAndSettle();
      expect(fake.applied, hasLength(2));
      final total = fake.applied.last.totalMiB;
      expect(total, isNot(MemoryBudget.forDevice(1024).totalMiB));
      expect(fake.applied.last, MemoryBudget.autoSplit(total));
      expect(find.text('$total MB'), findsWidgets);

      // Divider 0 dragged left: plug-ins give MB to the engine, play-ahead keeps its own; Auto turns off.
      final before = fake.applied.last;
      final d0 = find.byKey(const ValueKey('ram-divider-0'));
      await tester.timedDrag(d0, const Offset(-40, 0), const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      final a = fake.applied.last;
      expect(a.auto, isFalse);
      expect(a.pluginsMiB, lessThan(before.pluginsMiB));
      expect(a.engineMiB, before.engineMiB + before.pluginsMiB - a.pluginsMiB);
      expect(a.aheadMiB, before.aheadMiB);
      expect(tester.widget<KitSwitch>(find.byKey(const ValueKey('ram-auto'))).value, isFalse);

      // Divider 1 dragged right: play-ahead gives MB to the engine, plug-ins keep theirs.
      final d1 = find.byKey(const ValueKey('ram-divider-1'));
      await tester.timedDrag(d1, const Offset(30, 0), const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      final c = fake.applied.last;
      expect(c.pluginsMiB, a.pluginsMiB);
      expect(c.aheadMiB, lessThan(a.aheadMiB));
      expect(c.engineMiB + c.aheadMiB, a.engineMiB + a.aheadMiB);
      expect(find.text('${c.aheadMiB} MB'), findsWidgets);
      expect(settings.memory, c);

      // Auto back on: the dividers follow the auto split again.
      await tester.tap(find.byKey(const ValueKey('ram-auto')));
      await tester.pumpAndSettle();
      expect(fake.applied.last, MemoryBudget.autoSplit(total));
      final p0 = tester.getCenter(find.byKey(const ValueKey('ram-divider-0'))).dx;
      final bar = tester.getRect(find.byKey(const ValueKey('ram-part-plugins')));
      expect(p0, closeTo(bar.right, 1));
      await tester.pumpWidget(const SizedBox());  // the editor's poll stops
    });
  }
}

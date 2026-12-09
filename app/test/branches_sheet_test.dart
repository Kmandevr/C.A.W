// The Branches sheet at 360x800: the open branch marked, New makes and opens a branch, Switch, Merge into main and
// Discard (each with its confirm) act on the picked one, and nothing overflows.
import 'dart:io';

import 'package:caw/model/app_state.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/project_branches.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/model/storage.dart';
import 'package:caw/ui/branches_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the sheet lists, creates, switches, merges and discards at 360x800', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late Directory root;
    late AppState s;
    await tester.runAsync(() async {
      root = await Directory.systemTemp.createTemp('caw-branch-sheet-');
      final storage = ProjectStorage(root);
      await storage.save(ProjectDoc(id: 'p', name: 'Song', bpm: 120, layers: [LayerDoc(id: 'a', name: 'Drums', color: 0)]));
      await storage.setLastOpened('p');
      s = AppState(settings: Settings()..autosaveMs = 30000);
      await s.openStorage(storage);
    });
    addTearDown(() async {
      s.dispose();
      await root.delete(recursive: true);
    });

    // Settles the sheet: file work runs for real, frames in between.
    Future<void> settle() async {
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f);
      // The tap runs for real, so its file work (isolates, disk) can finish.
      await tester.runAsync(() async {
        await tester.tap(f);
        await Future<void>.delayed(const Duration(milliseconds: 400));
      });
      await settle();
    }

    await tester.pumpWidget(MaterialApp(home: Scaffold(body: BranchesSheet(state: s))));
    await settle();
    expect(find.text('main'), findsOneWidget);
    expect(find.text('Open · the song itself'), findsOneWidget);

    await tap(find.byKey(const ValueKey('branch-new')));
    await tester.enterText(find.byKey(const ValueKey('branch-name')), 'idea');
    await tap(find.text('Create'));
    expect(s.currentBranch, 'idea');
    expect(find.textContaining('On branch idea'), findsOneWidget);
    expect(find.text('Open · from main'), findsOneWidget);

    await tester.runAsync(() async => s.editProject((p) => p.bpm = 90));
    await tap(find.byKey(const ValueKey('branch-main')));
    await tap(find.byKey(const ValueKey('branch-switch')));
    expect((s.currentBranch, s.project.bpm), (mainBranch, 120));

    await tap(find.byKey(const ValueKey('branch-idea')));
    await tap(find.byKey(const ValueKey('branch-merge')));
    await tap(find.widgetWithText(FilledButton, 'Merge'));
    expect(s.project.bpm, 90);
    expect(find.textContaining('Merged into main'), findsOneWidget);

    await tap(find.byKey(const ValueKey('branch-idea')));
    await tap(find.byKey(const ValueKey('branch-discard')));
    await tap(find.widgetWithText(FilledButton, 'Discard'));
    expect(find.byKey(const ValueKey('branch-idea')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

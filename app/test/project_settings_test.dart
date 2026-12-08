// Arrange's project settings sheet: the AI note (owner, 2026-12-08) shown, edited and saved as a project edit.
import 'package:caw/model/app_state.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/arranger_screen/project_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the AI note shows in the project settings and the user can change it', (tester) async {
    final s = AppState(settings: Settings());
    s.project = ProjectDoc(id: 'p', name: 'Song', bpm: 120, modules: [], layers: [LayerDoc(id: 'a', name: 'Keys', color: 3)])
      ..aiNote = 'Likes dry drums';
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(
        child: ListenableBuilder(listenable: s, builder: (_, _) => ProjectSettingsSheet(state: s))))));
    expect(find.text('Likes dry drums'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('project-ai-note')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('project-ai-note-field')), 'Likes dry drums and a wide pad');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(s.project.aiNote, 'Likes dry drums and a wide pad');
    expect(find.text('Likes dry drums and a wide pad'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10)); // the edit's history step settles
  });
}

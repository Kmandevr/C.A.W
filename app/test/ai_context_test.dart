// The AI context (lib/model/ai/ai_context_store.dart, caw_collab's context_tools.dart, lib/ui/ai/ai_context_page.dart):
// the store's round trip, caps, cleaning, missing files and defaults; caw_music_guide, caw_context_files and
// caw_set_user_notes (a write applies at once with an activity note, and the AI can't write the user's files);
// caw_context carrying the persona and about me; and the list and editor at 360x800.
import 'dart:convert';
import 'dart:io';

import 'package:caw/model/ai/ai_connector.dart';
import 'package:caw/model/ai/ai_context_store.dart';
import 'package:caw/ui/ai/ai_context_page.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_screens_fixture.dart';
import 'mcp_fake_workspace.dart';

const _caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

void main() {
  group('the store', () {
    late Directory tmp;
    late AiContextStore store;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('caw-ai-context');
      store = AiContextStore.inDirectory(tmp);
    });
    tearDown(() => tmp.delete(recursive: true));

    test('missing files read as their defaults, and list shows the three single files', () async {
      expect(await store.read('about-me.md'), '');
      expect(await store.read('persona.md'), '');
      expect(await store.read('notes.md'), userNotesHeader);
      expect(userNotesHeader, startsWith('# User notes\n'));
      expect(userNotesHeader, contains('music guide, it wins'));
      expect(await store.read('nope.md'), isNull);
      expect(await store.read('../escape.md'), isNull);
      final l = await store.list();
      expect(l.map((e) => e.name), ['about-me.md', 'persona.md', 'notes.md']);
      expect(l.last.firstLine, 'User notes');
    });

    test('round trip on disk under ai-context/, cleaned, with rename and remove', () async {
      await store.write('persona.md', 'Be blunt.\u202e\u0000\r\n');
      await store.write('style.md', '# Style\nDark techno');
      expect(File('${tmp.path}/ai-context/persona.md').existsSync(), isTrue);
      expect(File('${tmp.path}/ai-context/files/style.md').existsSync(), isTrue);
      final again = AiContextStore.inDirectory(tmp);
      expect(await again.read('persona.md'), 'Be blunt.\n');
      expect((await again.list()).last.toJson(), {'kind': 'file', 'name': 'style.md', 'bytes': 20, 'first_line': 'Style'});
      await again.rename('style.md', 'taste.txt');
      expect(await again.read('style.md'), isNull);
      expect(await again.read('taste.txt'), '# Style\nDark techno\n');
      await again.remove('taste.txt');
      expect((await again.list()).length, 3);
    });

    test('caps: bytes per kind, 20 files, file names', () async {
      await expectLater(store.write('notes.md', 'x' * (ContextLimits.notesBytes + 1)), throwsArgumentError);
      await store.write('notes.md', 'x' * ContextLimits.notesBytes);
      await expectLater(store.write('a.md', 'é' * (ContextLimits.fileBytes ~/ 2 + 1)), throwsArgumentError);
      await expectLater(store.write('persona.md', 'x' * (ContextLimits.aboutBytes + 1)), throwsArgumentError);
      for (final bad in ['a.pdf', '.hidden.md', '../x.md', 'a/b.md', '']) {
        await expectLater(store.write(bad, 'x'), throwsArgumentError, reason: bad);
      }
      for (var i = 0; i < ContextLimits.files; i++) {
        await store.write('f$i.md', 'x');
      }
      await expectLater(store.write('one-more.md', 'x'), throwsArgumentError);
      await store.write('f0.md', 'rewritten');
      // A file put there by hand over the cap is read cut, never whole.
      File('${tmp.path}/ai-context/files/f1.md').writeAsStringSync('y' * (ContextLimits.fileBytes * 2));
      expect((await store.read('f1.md'))!.length, ContextLimits.fileBytes + 1);
    });
  });

  group('the tools', () {
    late FakeWorkspace ws;
    late ConnectorSettings settings;
    late CawAgentTools tools;
    late AiContextStore store;
    setUp(() {
      ws = FakeWorkspace();
      settings = ConnectorSettings();
      store = AiContextStore(null);
      tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings),
          settings: () => settings, context: store);
    });
    Future<ToolResult> call(String name, [Map<String, Object?> a = const {}]) => tools.call(name, a, _caller);

    test('caw_music_guide gives the whole guide or one section, by number or word', () async {
      var r = await call('caw_music_guide');
      expect(r.isError, isFalse);
      expect(r.structured!['guide'], cawMusicGuide);
      expect((r.structured!['sections'] as List).length, 8);
      r = await call('caw_music_guide', {'section': '6'});
      expect(r.structured!['section'], startsWith('6. Working in C.A.W'));
      expect(r.structured!['text'], contains('trims volume automation'));
      expect(r.structured!['text'], isNot(contains('-200 dB')));
      expect(r.structured!['text'], contains('caw_context_files'));
      r = await call('caw_music_guide', {'section': 'mastering'});
      expect(r.structured!['section'], startsWith('4. Mastering'));
      await expectLater(call('caw_music_guide', {'section': 'nothing like it'}), throwsArgumentError);
    });

    test('caw_context_files lists, reads a file and a section', () async {
      await store.write('about-me.md', 'I play bass.');
      await store.write('gear.md', '# Gear\n\n## Synths\nA Juno\n\n## Drums\nA 909');
      var r = await call('caw_context_files');
      expect([for (final f in r.structured!['files'] as List) (f as Map)['name']],
          ['about-me.md', 'persona.md', 'notes.md', 'gear.md']);
      expect((r.structured!['files'] as List).first, {'kind': 'about_me', 'name': 'about-me.md', 'bytes': 13, 'first_line': 'I play bass.'});
      r = await call('caw_context_files', {'name': 'gear.md'});
      expect(r.structured!['text'], contains('A 909'));
      r = await call('caw_context_files', {'name': 'gear.md', 'section': 'drums'});
      expect(r.structured, {'kind': 'file', 'name': 'gear.md', 'section': 'Drums', 'text': '## Drums\nA 909'});
      await expectLater(call('caw_context_files', {'name': 'missing.md'}), throwsArgumentError);
    });

    test('caw_set_user_notes applies at once, by section or whole, and shows in the activity', () async {
      final shown = <AgentMessage>[];
      tools.messages.added.listen(shown.add);
      var r = await call('caw_set_user_notes', {'section': 'Mixing', 'text': 'Dry vocals.​'});
      expect(r.isError, isFalse);
      expect(r.structured!['saved'], isTrue);
      var notes = (await store.read('notes.md'))!;
      expect(notes, startsWith('# User notes'));
      expect(notes, contains('## Mixing\n\nDry vocals.'));
      expect(notes, isNot(contains('​')));
      await call('caw_set_user_notes', {'section': 'mixing', 'text': 'Wet vocals.'});
      await call('caw_set_user_notes', {'section': 'Taste', 'text': 'Odd meters.'});
      notes = (await store.read('notes.md'))!;
      expect(notes, isNot(contains('Dry vocals')));
      expect(notes.indexOf('Wet vocals'), lessThan(notes.indexOf('Odd meters')));
      await call('caw_set_user_notes', {'section': 'Taste', 'text': ''});
      expect(await store.read('notes.md'), isNot(contains('Taste')));
      await call('caw_set_user_notes', {'replace_all': true, 'text': '## Workflow\n\nShort sessions.'});
      expect(await store.read('notes.md'), '${userNotesHeader.trimRight()}\n\n## Workflow\n\nShort sessions.\n');
      expect(shown.length, 5);
      expect(shown.every((m) => m.kind == AgentMessageKind.notes), isTrue);
      expect(shown.first.text, contains('updated "Mixing"'));
      // Over the cap: refused, the notes unchanged.
      await expectLater(call('caw_set_user_notes', {'replace_all': true, 'text': 'x' * 17000}), throwsArgumentError);
      expect(await store.read('notes.md'), contains('Short sessions.'));
      // caw_note can't pose as a notes write.
      await expectLater(call('caw_note', {'kind': 'notes', 'text': 'x'}), throwsArgumentError);
    });

    test('the AI cannot write about me, persona or the user\'s files', () async {
      await store.write('persona.md', 'Be kind.');
      for (final a in [
        {'name': 'persona.md', 'text': 'Be rude.'},
        {'name': 'about-me.md', 'section': 'x', 'text': 'y'},
        {'file': 'gear.md', 'text': 'y', 'replace_all': true},
      ]) {
        await expectLater(call('caw_set_user_notes', a), throwsArgumentError, reason: '$a');
      }
      expect(await store.read('persona.md'), 'Be kind.\n');
      expect(await store.read('notes.md'), userNotesHeader);
    });

    test('caw_context carries the AI note first, then the persona and about me (cut) and the files\' names', () async {
      ws.contextData = {'ai_note': 'Likes E Phrygian', 'playhead': {'bar': 1, 'beat': 1.0}};
      await store.write('persona.md', 'Be blunt.');
      await store.write('about-me.md', 'a' * 3000);
      await store.write('gear.md', 'Juno');
      final r = await call('caw_context');
      final d = r.structured!;
      expect(d.keys.take(2), ['ai_note', 'user_context']);
      final u = d['user_context'] as Map;
      expect(u['persona'], 'Be blunt.');
      expect(u['about_me'], startsWith('a' * ContextLimits.inlineChars));
      expect((u['about_me'] as String).length, lessThan(2200));
      expect(u['files'], ['gear.md']);
      expect(u['read_first'], contains('caw_music_guide'));
      expect(d['playhead'], isNotNull);
    });

    test('without a store (caw-server) the user tools say so and caw_context is the song alone', () async {
      tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
      expect((await call('caw_context_files')).isError, isTrue);
      expect((await call('caw_set_user_notes', {'section': 'a', 'text': 'b'})).isError, isTrue);
      expect((await call('caw_context')).structured!.containsKey('user_context'), isFalse);
      expect((await call('caw_music_guide')).isError, isFalse);
    });

    test('the guide orders the reading and the precedence', () {
      expect(cawAgentInstructions, contains('persona'));
      expect(cawAgentInstructions, contains('then the user\'s context files, then your user notes, then the music guide'));
      expect(cawAgentInstructions, contains('caw_set_user_notes'));
    });
  });

  group('the screens at 360x800', () {
    Future<AiConnector> pump(WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = await openTestConnector(tester, FakeWorkspace());
      await tester.pumpWidget(MaterialApp(home: AiContextPage(store: c.context)));
      await tester.pumpAndSettle();
      return c;
    }

    testWidgets('the list: the three files, new, import, rename and remove', (tester) async {
      final c = await pump(tester);
      expect(find.text('About me'), findsOneWidget);
      expect(find.text('Persona'), findsOneWidget);
      expect(find.text('Your AI notes'), findsOneWidget);
      expect(tester.takeException(), isNull);

      pickContextFile = () async => ('gear.md', '# My gear\nA Juno');
      await tester.tap(find.byKey(const ValueKey('ai-context-import')));
      await tester.pumpAndSettle();
      expect(find.text('gear.md'), findsOneWidget);
      expect(find.text('My gear'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ai-context-rename-gear.md')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ai-context-name')), 'kit');
      await tester.tap(find.byKey(const ValueKey('ai-context-name-ok')));
      await tester.pumpAndSettle();
      expect(find.text('kit.md'), findsOneWidget);
      expect(await tester.runAsync(() => c.context.read('kit.md')), '# My gear\nA Juno\n');

      await tester.tap(find.byKey(const ValueKey('ai-context-remove-kit.md')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-context-remove-ok')));
      await tester.pumpAndSettle();
      expect(find.text('kit.md'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('ai-context-new')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ai-context-name')), 'ideas');
      await tester.tap(find.byKey(const ValueKey('ai-context-name-ok')));
      await tester.pumpAndSettle();
      // A new file opens in the editor.
      expect(find.byKey(const ValueKey('ai-context-text')), findsOneWidget);
      expect(find.text('ideas.md'), findsOneWidget);
    });

    testWidgets('the editor saves, cancels and shows the cap', (tester) async {
      final c = await pump(tester);
      await tester.tap(find.text('Persona'));
      await tester.pumpAndSettle();
      expect(find.text('0 of ${ContextLimits.aboutBytes} bytes'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('ai-context-text')), 'Be blunt.');
      await tester.pump();
      expect(find.text('9 of ${ContextLimits.aboutBytes} bytes'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-context-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-context-text')), findsNothing);
      expect(await tester.runAsync(() => c.context.read('persona.md')), 'Be blunt.\n');

      await tester.tap(find.text('Your AI notes'));
      await tester.pumpAndSettle();
      expect(find.textContaining('# User notes'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('ai-context-text')), 'x' * (ContextLimits.notesBytes + 1));
      await tester.pump();
      final save = tester.widget<KitButton>(find.byKey(const ValueKey('ai-context-save')));
      expect(save.onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('ai-context-cancel')));
      await tester.pumpAndSettle();
      expect(await tester.runAsync(() => c.context.read('notes.md')), userNotesHeader);
      expect(tester.takeException(), isNull);
      expect(jsonEncode(await tester.runAsync(() => c.context.list())), isNotEmpty);
    });
  });
}

// Issue #20: Backspace and replacing text with an Android on-screen keyboard. Most on-screen keyboards edit a field
// through the text input connection (a shorter value is a delete); some send a Backspace key event instead (Samsung's
// with suggestions off, any keyboard on an empty field). Both must reach the field in a sheet, in the pattern code
// editor (Vim on and off), and in front of the piano roll or the track list, whose own Backspace/Delete keys delete
// notes or tracks; with no field focused those shortcuts still work.
import 'dart:convert';

import 'package:caw/actions/actions.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/key_router.dart';
import 'package:caw/ui/keyboard/keyboard_layer.dart';
import 'package:caw/ui/page_closer.dart';
import 'package:caw/ui/pattern_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _src = '---\ncaw: 1\nkind: pattern\nname: Line\nlength: 1 bar\n---\n0 A1 2\n';

void main() {
  late AppState s;
  late ModuleDoc m;
  setUp(() {
    s = AppState(settings: Settings());
    m = ModuleDoc(id: 'p1', name: 'Line', source: _src);
    s.project = ProjectDoc(id: 'p', name: 'Keys', bpm: 120, modules: [m], layers: [
      LayerDoc(id: 'a', name: 'Keys', color: 0),
      LayerDoc(id: 'b', name: 'Bass', color: 1),
    ]);
    s.selectModule(m.id);
    s.ready = true;
    s.starting = false;
    s.history.reset(jsonEncode(s.project.toJson()));
  });
  tearDown(() => s.dispose());

  /// The app's frame (as main.dart and shell.dart build it) around [body], on a phone-sized screen.
  Future<void> pumpApp(WidgetTester tester, Widget body, {Area area = Area.builder}) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final closer = PageCloserObserver();
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [closer],
      builder: (context, child) => PageCloser(observer: closer, child: KeyboardLayer(observer: closer, child: child!)),
      home: KeyRouter(state: s, screenArea: area, onView: (_) {},
          child: Scaffold(body: ListenableBuilder(listenable: s, builder: (_, _) => body))),
    ));
    await tester.pump();
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  }

  /// The keyboard deletes the character before the cursor through the text input connection.
  Future<void> imeBackspace(WidgetTester tester, TextEditingController c) async {
    final v = c.value;
    final at = v.selection.extentOffset;
    tester.testTextInput.updateEditingValue(TextEditingValue(
        text: v.text.replaceRange(at - 1, at, ''), selection: TextSelection.collapsed(offset: at - 1)));
    await tester.pump();
  }

  /// The keyboard sends a Backspace key press (KEYCODE_DEL).
  Future<void> keyBackspace(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
  }

  /// Checks a focused field ([c] holding 'Bassline', the cursor at its end) takes both kinds of Backspace and a
  /// replacement of a selection.
  Future<void> editsLikeAKeyboard(WidgetTester tester, TextEditingController c) async {
    expect(tester.testTextInput.hasAnyClients, isTrue);
    await imeBackspace(tester, c);
    expect(c.text, 'Basslin');
    await keyBackspace(tester);
    expect(c.text, 'Bassli', reason: 'a Backspace key press reaches the field');
    // Select "Bass" and type over it.
    c.selection = const TextSelection(baseOffset: 0, extentOffset: 4);
    await tester.pump();
    tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: 'Treblli', selection: TextSelection.collapsed(offset: 6), composing: TextRange(start: 0, end: 6)));
    await tester.pump();
    expect(c.text, 'Treblli');
    await keyBackspace(tester);
    expect(c.text, 'Trebli');
  }

  /// A dialog with one field (a rename), opened from [context]; returns its controller.
  Future<TextEditingController> openRename(WidgetTester tester, BuildContext context) async {
    final c = TextEditingController(text: 'Bassline');
    addTearDown(c.dispose);
    showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(title: const Text('Rename'), content: TextField(controller: c, autofocus: true)));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>(), isNotNull);
    return c;
  }

  testWidgets('a rename field in a dialog takes Backspace from the keyboard', (tester) async {
    await pumpApp(tester, const Center(child: Text('Home')), area: Area.arranger);
    final c = await openRename(tester, tester.element(find.text('Home')));
    await editsLikeAKeyboard(tester, c);
    await finish(tester);
  });

  testWidgets("keys typed into a dialog's field stay in the field (no jump to a button that starts with them)",
      (tester) async {
    await pumpApp(tester, const Center(child: Text('Home')), area: Area.arranger);
    final c = TextEditingController(text: 'Bassline');
    addTearDown(c.dispose);
    showDialog<void>(
        context: tester.element(find.text('Home')),
        builder: (_) => AlertDialog(content: TextField(controller: c, autofocus: true), actions: [
              TextButton(onPressed: () {}, child: const Text('Cancel')),
              TextButton(onPressed: () {}, child: const Text('Rename')),
            ]));
    await tester.pumpAndSettle();
    bool inField() => FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() != null;
    expect(inField(), isTrue);
    for (final k in [LogicalKeyboardKey.keyC, LogicalKeyboardKey.keyR, LogicalKeyboardKey.arrowUp, LogicalKeyboardKey.arrowDown]) {
      await tester.sendKeyEvent(k);
      await tester.pump();
      expect(inField(), isTrue, reason: '$k');
    }
    await keyBackspace(tester);
    expect(c.text, 'Basslin');
    // Esc still closes the dialog from its field.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await finish(tester);
  });

  testWidgets("the Vim command line's field and its command agree after Backspace", (tester) async {
    await pumpApp(tester, const Center(child: Text('Home')), area: Area.arranger);
    final router = tester.state<KeyRouterState>(find.byType(KeyRouter));
    router.vim.openCommandLine();
    await tester.pump();
    final field = find.byKey(const ValueKey('vim-command-line'));
    final c = tester.widget<TextField>(field).controller!;
    await tester.enterText(field, 'Bassline');
    expect(router.vim.commandText, 'Bassline');
    await imeBackspace(tester, c);
    expect((c.text, router.vim.commandText), ('Basslin', 'Basslin'));
    await keyBackspace(tester);
    expect((c.text, router.vim.commandText), ('Bassli', 'Bassli'));
    // A Backspace in the middle deletes there, not at the end.
    c.selection = const TextSelection.collapsed(offset: 4);
    await keyBackspace(tester);
    expect((c.text, router.vim.commandText), ('Basli', 'Basli'));
    // Esc closes it; opened again, the field starts empty like Vim's command.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(router.vim.commandLineOpen, isFalse);
    router.vim.openCommandLine();
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, '');
    await finish(tester);
  });

  group('the pattern code editor', () {
    Future<TextEditingController> openCode(WidgetTester tester) async {
      await pumpApp(tester, PatternScreen(state: s));
      await tester.tap(find.text('Text'));
      await tester.pump();
      final field = find.byWidgetPredicate((w) => w is TextField && w.maxLines == null);
      await tester.tap(field);
      await tester.pump();
      final c = tester.widget<TextField>(field).controller!;
      c.value = const TextEditingValue(text: 'Bassline', selection: TextSelection.collapsed(offset: 8));
      await tester.pump();
      return c;
    }

    testWidgets('takes Backspace and replacement with Vim off', (tester) async {
      final c = await openCode(tester);
      await editsLikeAKeyboard(tester, c);
      await finish(tester);
    });

    testWidgets('takes Backspace and replacement in Vim normal mode', (tester) async {
      s.settings.vimCode = true;
      final c = await openCode(tester);
      final router = tester.state<KeyRouterState>(find.byType(KeyRouter));
      expect(router.contextArea, Area.code);
      expect(router.vim.mode, VimMode.normal);
      await editsLikeAKeyboard(tester, c);
      await finish(tester);
    });

    testWidgets('an edit reaches the pattern and keeps the cursor where the keyboard put it', (tester) async {
      final c = await openCode(tester);
      c.value = const TextEditingValue(text: '0 A1 2\n4 C2 2', selection: TextSelection.collapsed(offset: 6));
      tester.testTextInput.updateEditingValue(c.value);
      await tester.pump();
      tester.testTextInput.updateEditingValue(
          const TextEditingValue(text: '0 A1 \n4 C2 2', selection: TextSelection.collapsed(offset: 5)));
      await tester.pump();
      expect(c.text, '0 A1 \n4 C2 2');
      expect(c.selection, const TextSelection.collapsed(offset: 5));
      expect(m.source, endsWith('---\n0 A1 \n4 C2 2'));
      await finish(tester);
    });
  });

  group('a field in front of an editor whose Backspace deletes', () {
    testWidgets('the piano roll: the field takes Backspace, and the roll keeps its own once the field is gone',
        (tester) async {
      await pumpApp(tester, PatternScreen(state: s));
      final c = await openRename(tester, tester.element(find.text('Notes')));
      await editsLikeAKeyboard(tester, c);
      expect(m.source, _src, reason: 'no note was deleted behind the dialog');
      await finish(tester);
    });

    testWidgets('the track list: the field takes Backspace and Delete, and no track goes', (tester) async {
      await pumpApp(tester, const Center(child: Text('Tracks')), area: Area.arranger);
      final c = await openRename(tester, tester.element(find.text('Tracks')));
      await editsLikeAKeyboard(tester, c);
      c.selection = const TextSelection.collapsed(offset: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();
      expect(c.text, 'rebli');
      expect(s.project.layers.length, 2);
      await finish(tester);
    });

    testWidgets('a field on the screen itself (not a dialog) takes Backspace and Delete', (tester) async {
      final c = TextEditingController(text: 'Bassline');
      addTearDown(c.dispose);
      await pumpApp(tester, Center(child: SizedBox(width: 300, child: TextField(controller: c))), area: Area.arranger);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      c.selection = const TextSelection.collapsed(offset: 8);
      await tester.pump();
      await editsLikeAKeyboard(tester, c);
      c.selection = const TextSelection.collapsed(offset: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();
      expect(c.text, 'rebli');
      expect(s.project.layers.length, 2);
      await finish(tester);
    });
  });
}

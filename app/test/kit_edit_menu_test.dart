// The control kit's one edit menu: the five commands always first and in order, then the tools; disabled entries
// do nothing, each entry runs once; a sheet on a phone and a popover when wide; Esc and the arrow keys; goldens.
import 'package:caw/actions/actions.dart';
import 'package:caw/actions/keymap.dart';
import 'package:caw/actions/keys.dart';
import 'package:caw/actions/macro.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

const _phone = Size(360, 800), _wide = Size(1280, 800);

/// A page with one button that opens [menu] at a fixed point.
Widget _page(EditMenu Function() menu, {bool? touch}) => Scaffold(
      backgroundColor: Colors.transparent,
      body: Builder(builder: (context) => Align(alignment: Alignment.topLeft, child: Padding(
        padding: const EdgeInsets.all(40),
        child: TextButton(key: const ValueKey('open'), child: const Text('Open'),
          onPressed: () => menu().show(context, at: const Offset(120, 120), touch: touch))))),
    );

Future<void> _open(WidgetTester tester, Size size, EditMenu Function() menu, {bool? touch}) async {
  await pumpGolden(tester, _page(menu, touch: touch), size);
  await tester.tap(find.byKey(const ValueKey('open')));
  await tester.pumpAndSettle();
}

Finder _item(String label) => find.byKey(ValueKey('menu-item-$label'));

void main() {
  final calls = <String>[];
  setUp(calls.clear);

  EditMenu menu({bool paste = true}) => EditMenu(
        selection: '3 notes',
        onCut: () => calls.add('cut'),
        onCopy: () => calls.add('copy'),
        onPaste: paste ? () => calls.add('paste') : null,
        onDuplicate: () => calls.add('duplicate'),
        onDelete: () => calls.add('delete'),
        onUndo: () => calls.add('undo'),
        tools: [
          EditTool('Quantize', Icons.grid_on, () => calls.add('quantize'), shortcut: 'Q'),
          EditTool('Legato', Icons.linear_scale, () => calls.add('legato')),
          EditTool('Humanize', Icons.blur_on, () => calls.add('humanize'), enabled: false),
        ],
      );

  test('the five commands come first, in order, then the tools after a line', () {
    final a = menu(paste: false).actions;
    expect(a.map((e) => e.label), ['Cut', 'Copy', 'Paste', 'Duplicate', 'Delete', 'Quantize', 'Legato', 'Humanize']);
    expect(a[2].enabled, isFalse);
    expect(a[4].danger, isTrue);
    expect([for (final e in a) e.divided], [false, false, false, false, false, true, false, false]);
    expect(a.take(5).map((e) => e.shortcut), ['Ctrl+X', 'Ctrl+C', 'Ctrl+V', 'Ctrl+D', 'Delete']);
    // With no tools the five stand alone, still in order.
    expect(const EditMenu(selection: 'x').actions.map((e) => e.label), ['Cut', 'Copy', 'Paste', 'Duplicate', 'Delete']);
  });

  testWidgets('on screen the rows run in the same order', (tester) async {
    await _open(tester, _wide, menu);
    final ys = [for (final l in ['Cut', 'Copy', 'Paste', 'Duplicate', 'Delete', 'Quantize', 'Legato', 'Humanize'])
      tester.getTopLeft(_item(l)).dy];
    expect([...ys]..sort(), ys);
  });

  for (final (label, call) in [('Cut', 'cut'), ('Copy', 'copy'), ('Paste', 'paste'), ('Duplicate', 'duplicate'),
      ('Delete', 'delete'), ('Quantize', 'quantize'), ('Legato', 'legato')]) {
    testWidgets('$label runs its callback once and closes', (tester) async {
      await _open(tester, _wide, menu);
      await tester.tap(_item(label));
      await tester.pumpAndSettle();
      expect(calls, [call]);
      expect(find.byKey(const ValueKey('kit-menu-popover')), findsNothing);
    });
  }

  testWidgets('disabled entries do nothing and leave the menu open', (tester) async {
    await _open(tester, _wide, () => menu(paste: false));
    await tester.tap(_item('Paste'), warnIfMissed: false);
    await tester.tap(_item('Humanize'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    expect(find.byKey(const ValueKey('kit-menu-popover')), findsOneWidget);
  });

  testWidgets('Delete and Cut show a toast whose Undo undoes', (tester) async {
    await _open(tester, _wide, menu);
    await tester.tap(_item('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Deleted 3 notes'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(calls, ['delete', 'undo']);
  });

  testWidgets('a phone gets the sheet with its subtitle and no shortcut hints', (tester) async {
    await _open(tester, _phone, menu);
    expect(find.byKey(const ValueKey('kit-menu-sheet')), findsOneWidget);
    expect(find.byKey(const ValueKey('kit-menu-popover')), findsNothing);
    expect(find.text('3 notes'), findsOneWidget);
    expect(find.byKey(const ValueKey('menu-shortcut-Cut')), findsNothing);
    expect(tester.getSize(_item('Cut')).height, greaterThanOrEqualTo(48));
    // The sheet sits on the bottom edge.
    expect(tester.getBottomLeft(find.byKey(const ValueKey('kit-menu-sheet'))).dy, _phone.height);
  });

  testWidgets('dragging the sheet down by its handle closes it', (tester) async {
    await _open(tester, _phone, menu);
    await tester.drag(find.byKey(const ValueKey('kit-menu-handle')), const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('kit-menu-sheet')), findsNothing);
    expect(calls, isEmpty);
  });

  testWidgets('a short drag lets the sheet settle back', (tester) async {
    await _open(tester, _phone, menu);
    final g = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('kit-menu-handle'))));
    await g.moveBy(const Offset(0, 20));
    await g.moveBy(const Offset(0, 10));
    await tester.pump(const Duration(milliseconds: 300));
    await g.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('kit-menu-sheet')), findsOneWidget);
  });

  testWidgets('wide gets the popover at the pointer, 38 dp rows and shortcut hints', (tester) async {
    await _open(tester, _wide, menu);
    expect(find.byKey(const ValueKey('kit-menu-popover')), findsOneWidget);
    expect(find.byKey(const ValueKey('kit-menu-sheet')), findsNothing);
    expect(tester.getTopLeft(find.byKey(const ValueKey('kit-menu-popover'))), const Offset(120, 120));
    expect(tester.getSize(_item('Cut')).height, 38);
    expect(find.byKey(const ValueKey('menu-shortcut-Cut')), findsOneWidget);
    expect(find.text('Ctrl+D'), findsOneWidget);
    expect(find.text('Q'), findsOneWidget);
  });

  testWidgets('opened by a finger, the popover has 48 dp rows', (tester) async {
    await _open(tester, _wide, menu, touch: true);
    expect(tester.getSize(_item('Cut')).height, 48);
  });

  testWidgets('Esc closes the popover and the sheet', (tester) async {
    for (final size in [_wide, _phone]) {
      await _open(tester, size, menu);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('kit-menu-popover')), findsNothing);
      expect(find.byKey(const ValueKey('kit-menu-sheet')), findsNothing);
    }
    expect(calls, isEmpty);
  });

  testWidgets('arrow keys move over the enabled entries, wrapping, and Enter picks', (tester) async {
    await _open(tester, _wide, () => menu(paste: false));
    bool focused(String l) => Focus.of(tester.element(find.descendant(of: _item(l), matching: find.byType(Row)).first))
        .hasPrimaryFocus;
    expect(focused('Cut'), isTrue, reason: 'opened by a mouse, the first entry takes the keyboard');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(focused('Copy'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(focused('Duplicate'), isTrue, reason: 'Paste is disabled and skipped');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(focused('Legato'), isTrue, reason: 'up from the first wraps to the last enabled entry');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(calls, ['legato']);
  });

  test('shortcutsFrom shows the keymap\'s keys: a rebound key as rebound, an unbound action with none', () {
    final k = Keymap()
      ..bind(Area.arranger, KeySeq.parse('Ctrl+C'), const ActionRef.action('arranger.clip.copy'))
      ..bind(Area.arranger, KeySeq.parse('Shift+X'), const ActionRef.action('arranger.clip.cut'));
    final keys = EditMenu.shortcutsFrom(k, Area.arranger, {
      EditCommand.cut: 'arranger.clip.cut',
      EditCommand.copy: 'arranger.clip.copy',
      EditCommand.paste: 'arranger.clip.paste',
    });
    expect(keys, {EditCommand.cut: 'Shift+X', EditCommand.copy: 'Ctrl+C'});
    final a = EditMenu(selection: 'Clip', shortcuts: keys).actions;
    expect(a.take(5).map((e) => e.shortcut), ['Shift+X', 'Ctrl+C', null, null, null]);
  });

  testWidgets('edit menu, phone sheet', (tester) async {
    await _open(tester, _phone, () => menu(paste: false));
    await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_edit_menu_phone.png'));
  });

  testWidgets('edit menu, desktop popover', (tester) async {
    await _open(tester, _wide, () => menu(paste: false));
    await expectLater(goldenScreen, matchesGoldenFile('goldens/kit_edit_menu_desktop.png'));
  });
}

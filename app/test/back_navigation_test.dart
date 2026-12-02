// Back goes back one step (lib/ui/back_dispatcher.dart): Android's button and predictive gesture, the mouse's Back button and Alt+Left; menus and sheets, modes, pages, sections, then the background, never a closed app.
import 'package:caw/engine/engine.dart' show ModuleInfo;
import 'package:caw/model/app_state.dart';
import 'package:caw/model/project.dart';
import 'package:caw/platform/app_task.dart';
import 'package:caw/ui/back_dispatcher.dart';
import 'package:caw/ui/file_manager_screen.dart';
import 'package:caw/ui/frame/sections.dart';
import 'package:caw/ui/page_closer.dart';
import 'package:caw/ui/track_cards_screen.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeTask implements AppTask {
  int sent = 0;
  @override
  Future<bool> toBackground() async {
    sent++;
    return true;
  }
}

/// What the app asked of Android's platform channel: SystemNavigator.pop (finishing the activity) must never come.
class _Platform {
  final calls = <MethodCall>[];
  bool get popped => calls.any((c) => c.method == 'SystemNavigator.pop');
  bool? get frameworkHandlesBack =>
      calls.lastWhere((c) => c.method == 'SystemNavigator.setFrameworkHandlesBack', orElse: () => const MethodCall('-'))
          .arguments as bool?;
}

_Platform _watchPlatform(WidgetTester tester) {
  final p = _Platform();
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    p.calls.add(call);
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return p;
}

/// Android's Back button, as the engine sends it.
Future<void> _systemBack(WidgetTester tester) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage('flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(const MethodCall('popRoute')), (_) {});
  await tester.pumpAndSettle();
}

/// Android 14+'s predictive back gesture, swiped in from the left edge and let go.
Future<void> _gestureBack(WidgetTester tester) async {
  Future<void> send(String method, [Object? args]) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/backgesture', const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)), (_) {});
  final event = {'touchOffset': [0.0, 300.0], 'progress': 0.0, 'swipeEdge': 0};
  await send('startBackGesture', event);
  await tester.pump();
  await send('updateBackGestureProgress', {...event, 'touchOffset': [120.0, 300.0], 'progress': 0.5});
  await tester.pump();
  await send('commitBackGesture');
  await tester.pumpAndSettle();
}

Future<void> _mouseBack(WidgetTester tester) async {
  final g = await tester.startGesture(const Offset(5, 5), kind: PointerDeviceKind.mouse, buttons: kBackMouseButton);
  await g.up();
  await tester.pumpAndSettle();
}

Future<void> _altLeft(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
  await tester.pumpAndSettle();
}

/// A screen with a Select mode, like Files and Arrange.
class _Modes extends StatefulWidget {
  const _Modes();
  @override
  State<_Modes> createState() => _ModesState();
}

class _ModesState extends State<_Modes> {
  bool selecting = false;
  @override
  Widget build(BuildContext context) => BackStep(
        active: selecting,
        onBack: () => setState(() => selecting = false),
        child: Column(children: [
          Text(selecting ? 'selecting' : 'browsing'),
          TextButton(onPressed: () => setState(() => selecting = true), child: const Text('select')),
          const SizedBox(width: 200, child: TextField(key: Key('field'))),
          Builder(builder: (c) => TextButton(
              onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const Scaffold(
                  body: Center(child: _PageWithMode())))),
              child: const Text('open page'))),
          Builder(builder: (c) => TextButton(
              onPressed: () => showModalBottomSheet<void>(context: c, builder: (_) => const Text('sheet')),
              child: const Text('open sheet'))),
          Builder(builder: (c) => TextButton(
              onPressed: () => showMenu<int>(context: c, position: const RelativeRect.fromLTRB(10, 10, 10, 10),
                  items: const [PopupMenuItem(value: 1, child: Text('menu item'))]),
              child: const Text('open menu'))),
        ]),
      );
}

class _PageWithMode extends StatefulWidget {
  const _PageWithMode();
  @override
  State<_PageWithMode> createState() => _PageWithModeState();
}

class _PageWithModeState extends State<_PageWithMode> {
  bool selecting = false;
  @override
  Widget build(BuildContext context) => BackStep(
        active: selecting,
        onBack: () => setState(() => selecting = false),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(selecting ? 'page selecting' : 'page'),
          TextButton(onPressed: () => setState(() => selecting = true), child: const Text('page select')),
        ]),
      );
}

class _Harness {
  _Harness(this.dispatcher, this.task, this.sections);
  final BackDispatcher dispatcher;
  final _FakeTask task;
  final SectionController sections;
}

Future<_Harness> _pump(WidgetTester tester, {Widget? home}) async {
  final task = _FakeTask();
  final dispatcher = BackDispatcher(fixedTask: task);
  final sections = SectionController();
  dispatcher.root = sections.back;
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await tester.pumpWidget(MaterialApp(
    navigatorObservers: [dispatcher],
    builder: (_, child) => PageCloser(observer: dispatcher, child: child!),
    home: SectionScope(controller: sections, child: Scaffold(body: home ?? const _Modes())),
  ));
  await tester.pumpAndSettle();
  return _Harness(dispatcher, task, sections);
}

void main() {
  testWidgets('Android Back at the root never closes the app: Flutter takes it and the task goes behind', (tester) async {
    final platform = _watchPlatform(tester);
    final h = await _pump(tester);
    expect(platform.frameworkHandlesBack, isTrue, reason: 'the system must hand Back to Flutter on the first page');
    await _systemBack(tester);
    expect(h.task.sent, 1);
    expect(platform.popped, isFalse);
    await _gestureBack(tester);
    expect(h.task.sent, 2, reason: 'the predictive gesture does the same');
    expect(platform.popped, isFalse);
    expect(find.text('browsing'), findsOneWidget);
  });

  testWidgets('a menu, then a sheet, closes before anything else', (tester) async {
    final h = await _pump(tester);
    await tester.tap(find.text('select'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('open menu'));
    await tester.pumpAndSettle();
    expect(find.text('menu item'), findsOneWidget);
    await _systemBack(tester);
    expect(find.text('menu item'), findsNothing);
    expect(find.text('selecting'), findsOneWidget, reason: 'the mode under the menu stays');

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    expect(find.text('sheet'), findsOneWidget);
    await _gestureBack(tester);
    expect(find.text('sheet'), findsNothing);
    expect(find.text('selecting'), findsOneWidget);
    expect(h.task.sent, 0);
  });

  testWidgets('Select mode, then a text field, let go before the section changes', (tester) async {
    final h = await _pump(tester);
    h.sections.show(Section.files);
    await tester.tap(find.text('select'));
    await tester.pumpAndSettle();
    await _systemBack(tester);
    expect(find.text('browsing'), findsOneWidget);
    expect(h.sections.current, Section.files);

    await tester.tap(find.byKey(const Key('field')));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>(), isNotNull);
    expect(h.dispatcher.back(), BackDone.unfocused);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>(), isNull);

    await _systemBack(tester);
    expect(h.sections.current, Section.arrange, reason: 'back to the section the user came from');
    expect(h.task.sent, 0);
    await _systemBack(tester);
    expect(h.task.sent, 1);
  });

  testWidgets('a page leaves its own mode, then pops; the mode under it waits', (tester) async {
    final h = await _pump(tester);
    await tester.tap(find.text('select'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('open page'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('page select'));
    await tester.pumpAndSettle();
    await _systemBack(tester);
    expect(find.text('page'), findsOneWidget, reason: 'the page\'s mode went first');
    await _gestureBack(tester);
    expect(find.text('page'), findsNothing, reason: 'then the page');
    expect(find.text('selecting'), findsOneWidget, reason: 'the frame\'s mode was not touched while the page was up');
    await _systemBack(tester);
    expect(find.text('browsing'), findsOneWidget);
    expect(h.task.sent, 0);
  });

  testWidgets('sections go back through where the user came from, the focus view first, home last', (tester) async {
    final s = SectionController();
    s.show(Section.files);
    s.show(Section.build);
    s.show(Section.files);
    expect(s.back(), isTrue);
    expect(s.current, Section.build);
    expect(s.back(), isTrue);
    expect(s.current, Section.arrange);
    expect(s.back(), isFalse, reason: 'Arrange is home');
    s.focusLayer('l1');
    expect(s.back(), isTrue);
    expect(s.focusedLayer, isNull);
    expect(s.current, Section.arrange);
    s.openBuild(const BuildTab(BuildTabKind.cpp, 'x'));
    expect(s.back(), isTrue);
    expect(s.current, Section.arrange);
  });

  testWidgets('a section behind another keeps its mode: Back there changes section', (tester) async {
    final h = await _pump(tester, home: Builder(builder: (context) {
      final sections = SectionController.of(context);
      return TickerMode(enabled: sections.current == Section.files, child: const _Modes());
    }));
    h.sections.show(Section.files);
    await tester.pumpAndSettle();
    await tester.tap(find.text('select'));
    await tester.pumpAndSettle();
    h.sections.show(Section.build);
    await tester.pumpAndSettle();
    await _systemBack(tester);
    expect(h.sections.current, Section.files);
    expect(find.text('selecting'), findsOneWidget);
    await _systemBack(tester);
    expect(find.text('browsing'), findsOneWidget);
  });

  testWidgets('desktop: the mouse Back button and Alt+Left go back the same way; Esc still closes a sheet',
      (tester) async {
    final h = await _pump(tester);
    await tester.tap(find.text('select'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('open page'));
    await tester.pumpAndSettle();
    await _mouseBack(tester);
    expect(find.text('page'), findsNothing);
    await _altLeft(tester);
    expect(find.text('browsing'), findsOneWidget);
    h.sections.show(Section.build);
    await _altLeft(tester);
    expect(h.sections.current, Section.arrange);

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('sheet'), findsNothing);
  });

  testWidgets('Files: Back leaves Select mode, then goes up a folder, then changes section', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final s = AppState();
    s.project = ProjectDoc(id: 'back', name: 'Back', modules: [
      ModuleDoc(id: 'riff', name: 'Riff', source: '---\nkind: pattern\n---\n0 A2 1 1'),
    ]);
    s.info['riff'] = const ModuleInfo(ok: true, kind: 'pattern');
    final h = await _pump(tester, home: FileManagerScreen(state: s, folder: 'audio/patterns', onOpenBuilder: () {}));
    h.sections.show(Section.arrange);
    h.sections.show(Section.files);
    await tester.pumpAndSettle();
    expect(find.text('Riff'), findsWidgets);
    await tester.tap(find.byTooltip('Select'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Done selecting'), findsOneWidget);
    await _systemBack(tester);
    expect(find.byTooltip('Done selecting'), findsNothing);
    expect(find.text('Riff'), findsWidgets, reason: 'still in Patterns');
    await _gestureBack(tester);
    expect(find.text('Riff'), findsNothing, reason: 'up to Audio & MIDI');
    expect(h.sections.current, Section.files);
    await _systemBack(tester);
    expect(h.sections.current, Section.arrange);
    expect(h.task.sent, 0);
  });

  testWidgets('a page that refuses to pop (PopScope canPop: false) neither hangs, loops nor pops', (tester) async {
    final h = await _pump(tester, home: Builder(builder: (c) => TextButton(
        onPressed: () => Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => const _Refusing())),
        child: const Text('open refusing'))));
    await tester.tap(find.text('open refusing'));
    await tester.pumpAndSettle();
    _Refusing.asked = 0;
    await _systemBack(tester);
    expect(find.text('refusing'), findsOneWidget);
    expect(_Refusing.asked, 1, reason: 'its own handler runs once');
    await _mouseBack(tester);
    await _altLeft(tester);
    expect(find.text('refusing'), findsOneWidget);
    expect(_Refusing.asked, 3);
    expect(h.task.sent, 0);
  });

  testWidgets("a frame screen's own step is one step: Back closes only the browser, then leaves the focus view",
      (tester) async {
    final h = await _pump(tester, home: const _Browser());
    await _systemBack(tester);
    expect(find.text('browser closed, focused'), findsOneWidget);
    expect(h.task.sent, 0);
    await _systemBack(tester);
    expect(find.text('browser closed, all tracks'), findsOneWidget);
    expect(h.task.sent, 0);
    await _systemBack(tester);
    expect(h.task.sent, 1);
  });

  testWidgets('the track cards close with one Back and nothing else happens', (tester) async {
    var closed = 0;
    final s = AppState();
    final h = await _pump(tester, home: TrackCardsScreen(state: s, onOpenModule: (_) {}, onBack: () => closed++));
    h.sections.show(Section.files);
    h.sections.show(Section.arrange);
    await _systemBack(tester);
    expect(closed, 1);
    expect(h.sections.current, Section.arrange, reason: 'the same Back must not also change section');
    expect(h.task.sent, 0);
  });
}

class _Refusing extends StatelessWidget {
  const _Refusing();
  static int asked = 0;
  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) asked++;
        },
        child: const Scaffold(body: Text('refusing')),
      );
}

/// Like Arrange's browser over the focus view: a BackStep closes the browser, then leaves the focus view.
class _Browser extends StatefulWidget {
  const _Browser();
  @override
  State<_Browser> createState() => _BrowserState();
}

class _BrowserState extends State<_Browser> {
  bool browser = true, focused = true;
  @override
  Widget build(BuildContext context) => BackStep(
        active: browser || focused,
        onBack: () => setState(() => browser ? browser = false : focused = false),
        child: Text('${browser ? 'browser open' : 'browser closed'}, ${focused ? 'focused' : 'all tracks'}'),
      );
}


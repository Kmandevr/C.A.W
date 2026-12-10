// The effect browser on the control kit: opened from "+ FX" and "Instrument…" at a phone and a desktop size, search,
// picking a built-in and a plug-in onto the chain, the keyboard, the empty states, and its goldens.
import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/arrange_fx.dart';
import 'package:caw/model/files_catalog.dart';
import 'package:caw/model/plugin_discovery.dart';
import 'package:caw/model/plugin_library.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/arrange/fx_stack.dart' show addEffectTo, pickInstrument;
import 'package:caw/ui/motion.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'device_ui_fixture.dart' show builtinInfos;
import 'golden_util.dart';

const _phone = Size(360, 800), _desktop = Size(1280, 800);

PluginLoadResult _loaded(List<LoadedPlugin> plugins) => PluginLoadResult(ok: true, sha256: 'ab', plugins: plugins);
const _fx = LoadedPlugin(id: 'com.acme.delay', name: 'Acme Delay', role: 'effect', format: 'clap');
const _synth = LoadedPlugin(id: 'com.acme.synth', name: 'Acme Synth', role: 'instrument', format: 'clap');
final _acme = PluginFile(path: '/plugins/Acme.clap', format: PluginFormat.clap, size: 2, modified: 2);
final _fresh = PluginFile(path: '/plugins/Fresh Verb.clap', format: PluginFormat.clap, size: 1, modified: 1);

void main() {
  late AppState s;
  late PluginLibrary lib;
  setUp(() {
    Motion.setting = MotionLevel.off;
    s = AppState(settings: Settings());
    s.project = ProjectDoc(id: 'p', name: 'n', layers: [LayerDoc(id: 'a', name: 'Bass', color: 0)]);
    s.componentCatalog.set(builtinInfos());
    s.nativeCatalog = builtinInfos();
    lib = PluginLibrary(cache: PluginCache(null),
        load: (path, {required format, required trust, sha256}) async => _loaded(const [_fx, _synth]));
    s.plugins = lib;
  });
  tearDown(() {
    lib.dispose();
    s.dispose();
  });

  LayerDoc layer() => s.project.layers.first;

  /// Installs two plug-in files: Acme loaded (an effect and an instrument), Fresh Verb not loaded yet.
  Future<void> install() async {
    lib.files = [_fresh, _acme];
    await lib.loadFile(_acme, NativeComponentTrust.trusted);
  }

  /// Pumps a screen with "+ FX" and "Instrument…" buttons that open the browser as the FX stack does.
  Future<void> pump(WidgetTester tester, Size size) => pumpGolden(tester, Scaffold(body: Builder(
      builder: (context) => Column(children: [
            TextButton(onPressed: () => addEffectTo(context, s, layer()), child: const Text('+ FX')),
            TextButton(onPressed: () => pickInstrument(context, s, layer()), child: const Text('Instrument…')),
          ]))), size);

  Future<void> open(WidgetTester tester, String button) async {
    await tester.tap(find.text(button));
    await tester.pumpAndSettle();
  }

  Future<void> search(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const ValueKey('fx-browser-search')), text);
    await tester.pumpAndSettle();
  }

  /// After a pick: the edit's save is put off half a second; let it run.
  Future<void> picked(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
  }

  bool wideShown() => find.byKey(const ValueKey('fx-browser-panel')).evaluate().isNotEmpty;

  for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
    group(name, () {
      testWidgets('"+ FX": a search, then a built-in goes on the chain', (tester) async {
        await pump(tester, size);
        await open(tester, '+ FX');
        expect(find.text('Add FX'), findsOneWidget);
        expect(find.text('Adds to Bass'), findsOneWidget, reason: 'it says where the pick goes');
        expect(wideShown(), size == _desktop, reason: 'a sheet on a phone, a panel on a desktop');
        await search(tester, 'compressor');
        final row = find.byKey(const ValueKey('fx-browser-Dynamics-org.caw.compressor'));
        expect(row, findsOneWidget);
        expect(tester.getSize(row).height, greaterThanOrEqualTo(48));
        await tester.tap(row);
        await picked(tester);
        expect(find.text('Add FX'), findsNothing, reason: 'closed');
        expect(layer().components.map((c) => c.id), contains('org.caw.compressor'));
        expect(tester.takeException(), isNull);
      });

      testWidgets('"+ FX": a plug-in is a row like a built-in and goes on the chain', (tester) async {
        await install();
        await pump(tester, size);
        await open(tester, '+ FX');
        await search(tester, 'delay');
        // The built-in Delay and the plug-in side by side, drawn the same way.
        expect(find.text('Acme Delay'), findsOneWidget);
        expect(find.text('CLAP effect'), findsOneWidget);
        expect(find.byKey(const ValueKey('fx-fav-plugin:com.acme.delay')), findsOneWidget);
        await tester.tap(find.text('Acme Delay'));
        await picked(tester);
        expect(layer().components.map((c) => c.id), contains('com.acme.delay'));
      });

      testWidgets('"Instrument…": instruments only, a built-in one becomes the track\'s', (tester) async {
        await install();
        await pump(tester, size);
        await open(tester, 'Instrument…');
        expect(find.text('Plays on Bass'), findsOneWidget);
        expect(find.text('INSTRUMENTS'), findsOneWidget);
        expect(find.text('Acme Synth'), findsOneWidget);
        expect(find.text('Acme Delay'), findsNothing);
        expect(find.byKey(const ValueKey('fx-tab-dynamics')), findsNothing, reason: 'no kinds of effect');
        expect(find.byKey(const ValueKey('fx-purpose-guitar')), findsNothing, reason: 'no purposes');
        await search(tester, 'drums');
        await tester.tap(find.text('Rook · Drums'));
        await picked(tester);
        expect(layer().instrument?.id, 'org.caw.drums');
      });

      testWidgets('"Instrument…": a plug-in instrument becomes the track\'s', (tester) async {
        await install();
        await pump(tester, size);
        await open(tester, 'Instrument…');
        await search(tester, 'acme');
        await tester.tap(find.text('Acme Synth'));
        await picked(tester);
        expect(layer().instrument?.id, 'com.acme.synth');
      });

      testWidgets('a search that finds nothing says so and offers a way back', (tester) async {
        await pump(tester, size);
        await open(tester, '+ FX');
        await search(tester, 'zzzz');
        expect(find.byKey(const ValueKey('fx-browser-empty')), findsOneWidget);
        expect(find.textContaining('Nothing matches "zzzz"'), findsOneWidget);
        await tester.tap(find.text('Clear the search'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('fx-browser-empty')), findsNothing);
        expect(find.text('INSTRUMENTS'), findsOneWidget);
      });
    });
  }

  testWidgets('Plug-ins with none installed says how to add some, and looks again', (tester) async {
    await pump(tester, _phone);
    await open(tester, '+ FX');
    await tester.tap(find.byKey(const ValueKey('fx-tab-plugins')));
    await tester.pumpAndSettle();
    expect(find.textContaining('No plug-ins found'), findsOneWidget);
    lib.files = [_fresh];
    await tester.tap(find.byKey(const ValueKey('fx-browser-plugins-rescan')));
    await tester.pumpAndSettle();
    expect(find.text('Fresh Verb'), findsOneWidget);
    expect(find.text('CLAP plug-in'), findsOneWidget);
  });

  testWidgets('a search narrowed by a kind offers to search everything', (tester) async {
    await pump(tester, _desktop);
    await open(tester, '+ FX');
    await tester.tap(find.byKey(const ValueKey('fx-tab-dynamics')));
    await tester.pumpAndSettle();
    await search(tester, 'reverb');
    expect(find.textContaining('Nothing here matches'), findsOneWidget);
    await tester.tap(find.text('Search everything'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('fx-browser-Space-org.caw.reverb')), findsOneWidget);
  });

  testWidgets('desktop keyboard: typed text searches, the arrows move, Enter picks, Escape closes', (tester) async {
    await pump(tester, _desktop);
    await open(tester, '+ FX');
    // The search has the keyboard as the panel opens.
    expect(tester.widget<TextField>(find.byKey(const ValueKey('fx-browser-search'))).focusNode!.hasFocus, isTrue);
    await search(tester, 'eq');
    // Enter with nothing highlighted picks the best match: Plume, the EQ.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await picked(tester);
    expect(layer().components.map((c) => c.id).last, 'org.caw.eq');

    await open(tester, '+ FX');
    await search(tester, 'delay');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await picked(tester);
    expect(layer().components.map((c) => c.id).last, 'org.caw.delay', reason: 'down, down, up: the first');

    await open(tester, '+ FX');
    // A key typed while the search hasn't the keyboard still goes to it.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyG);
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(const ValueKey('fx-browser-search')));
    expect(field.controller!.text, 'g');
    expect(field.focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Add FX'), findsNothing);
  });

  group('goldens', () {
    testWidgets('phone: the plug-ins', (tester) async {
      await install();
      await pump(tester, goldenSizes['phone']!);
      await open(tester, '+ FX');
      await tester.tap(find.byKey(const ValueKey('fx-tab-plugins')));
      await tester.pumpAndSettle();
      await expectLater(goldenScreen, matchesGoldenFile('goldens/fx_browser_plugins_phone.png'));
    });

    testWidgets('desktop: a search finding a built-in and a plug-in', (tester) async {
      await install();
      await pump(tester, goldenSizes['desktop']!);
      await open(tester, '+ FX');
      await search(tester, 'delay');
      await expectLater(goldenScreen, matchesGoldenFile('goldens/fx_browser_search_desktop.png'));
    });

    for (final name in ['phone', 'desktop']) {
      testWidgets('$name: a search that finds nothing', (tester) async {
        await pump(tester, goldenSizes[name]!);
        await open(tester, '+ FX');
        await search(tester, 'zzzz');
        await expectLater(goldenScreen, matchesGoldenFile('goldens/fx_browser_nomatch_$name.png'));
      });
    }
  });
}

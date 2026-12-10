// The effect browser on the control kit: opened from "+ FX" and "Instrument…" at a phone and a desktop size, search,
// picking a built-in and a plug-in onto the chain, the keyboard, the empty states, and its goldens.
import 'package:caw/engine/engine.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/arrange_fx.dart';
import 'package:caw/model/effect_recents.dart';
import 'package:caw/model/files_catalog.dart';
import 'package:caw/model/mixer_fx.dart' show masterLayerOf;
import 'package:caw/model/plugin_discovery.dart';
import 'package:caw/model/plugin_library.dart';
import 'package:caw/model/plugin_tags.dart';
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
        await tester.tap(find.text('Rook'));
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

  /// The device rows' ids, top to bottom, among those built.
  List<String> rowIds(WidgetTester tester) {
    final rows = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith('fx-browser-') &&
        RegExp(r'(org\.caw\.|plugin:)').hasMatch((w.key! as ValueKey<String>).value));
    final els = rows.evaluate().toList()
      ..sort((a, b) => tester.getTopLeft(find.byWidget(a.widget)).dy.compareTo(tester.getTopLeft(find.byWidget(b.widget)).dy));
    return [for (final e in els) (e.widget.key! as ValueKey<String>).value.split('-').last];
  }

  double top(WidgetTester tester, String text) => tester.getTopLeft(find.text(text)).dy;

  group('order and sorting (owner, 2026-12-10: "Effects first, with filters and sorting")', () {
    testWidgets('"+ FX" on a track that has an instrument lists the effects first', (tester) async {
      layer().instrument = ComponentUseDoc('org.caw.drums');
      await pump(tester, _phone);
      await open(tester, '+ FX');
      expect(find.text('DYNAMICS'), findsOneWidget);
      expect(find.text('INSTRUMENTS'), findsNothing, reason: 'below every effect');
      await tester.scrollUntilVisible(find.text('INSTRUMENTS'), 400, scrollable: find.descendant(
          of: find.byKey(const ValueKey('fx-browser-list')), matching: find.byType(Scrollable)).first);
      expect(find.text('INSTRUMENTS'), findsOneWidget);
    });

    testWidgets('"+ FX" on a track with nothing to play it lists the instruments first', (tester) async {
      await pump(tester, _phone);
      await open(tester, '+ FX');
      expect(find.text('INSTRUMENTS'), findsOneWidget);
      expect(top(tester, 'INSTRUMENTS'), lessThan(top(tester, 'DYNAMICS')));
    });

    testWidgets('"+ FX" on a track that sends MIDI out lists the effects first', (tester) async {
      layer().midiOut = MidiOutDoc(channel: 2);
      await pump(tester, _phone);
      await open(tester, '+ FX');
      expect(find.text('DYNAMICS'), findsOneWidget);
      expect(find.text('INSTRUMENTS'), findsNothing, reason: 'an outside synth plays it: effects first');
    });

    testWidgets('the master lists effects only', (tester) async {
      await pumpGolden(tester, Scaffold(body: Builder(builder: (context) => TextButton(
          onPressed: () => addEffectTo(context, s, masterLayerOf(s.project)), child: const Text('+ FX')))), _phone);
      await open(tester, '+ FX');
      expect(find.text('DYNAMICS'), findsOneWidget);
      expect(find.text('INSTRUMENTS'), findsNothing);
    });

    Future<void> sortBy(WidgetTester tester, String label) async {
      await tester.tap(find.byKey(const ValueKey('fx-browser-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('menu-item-$label')));
      await tester.pumpAndSettle();
    }

    for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
      testWidgets('$name: Name A–Z is one list by name, kept for the next opening', (tester) async {
        layer().instrument = ComponentUseDoc('org.caw.drums');
        await install();
        await pump(tester, size);
        await open(tester, '+ FX');
        expect(find.text('Suggested'), findsOneWidget, reason: 'the default');
        await sortBy(tester, 'Name A–Z');
        expect(s.effectRecents.sort, 'name');
        expect(find.text('A–Z'), findsWidgets);
        expect(find.text('DYNAMICS'), findsNothing, reason: 'no groups');
        await search(tester, 'acme');
        expect(rowIds(tester), ['plugin:com.acme.delay', 'plugin:com.acme.synth'], reason: 'by name, either kind');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        await open(tester, '+ FX');
        expect(find.byKey(const ValueKey('fx-browser-sort')), findsOneWidget);
        expect(find.descendant(of: find.byKey(const ValueKey('fx-browser-sort')), matching: find.text('A–Z')),
            findsOneWidget, reason: 'kept between openings');
      });
    }

    testWidgets('Kind groups by kind, by name inside, without Favourites; Suggested puts a favourite first', (tester) async {
      layer().instrument = ComponentUseDoc('org.caw.drums');
      s.filesFavourites.keys.add('native:org.caw.reverb');
      await pump(tester, _desktop);
      await open(tester, '+ FX');
      expect(find.text('FAVOURITES'), findsOneWidget);
      expect(rowIds(tester).first, 'org.caw.reverb');
      await sortBy(tester, 'Kind');
      expect(s.effectRecents.sort, 'kind');
      expect(find.text('FAVOURITES'), findsNothing);
      expect(find.text('DYNAMICS'), findsOneWidget);
      final ids = rowIds(tester);
      final dynamics = [for (final id in ids) if (['org.caw.compressor', 'org.caw.limiter', 'org.caw.gate'].contains(id)) id];
      String nameOf(String id) => s.builtinAssets.firstWhere((a) => a.native!.id == id).name;
      expect([for (final id in dynamics) nameOf(id)], [for (final id in dynamics) nameOf(id)]..sort(), reason: 'by name');
      await sortBy(tester, 'Suggested');
      expect(find.text('FAVOURITES'), findsOneWidget);
    });
  });

  group('common names (owner, 2026-12-10: tags with the common names)', () {
    for (final (query, id) in [('reverb', 'org.caw.reverb'), ('distortion', 'org.caw.drive'), ('echo', 'org.caw.delay'),
      ('de-esser', 'org.caw.deesser'), ('compressor', 'org.caw.compressor'), ('autotune', 'org.caw.pitchfix'),
      ('bitcrusher', 'org.caw.bits'), ('equalizer', 'org.caw.eq')]) {
      testWidgets('"$query" finds $id first', (tester) async {
        layer().instrument = ComponentUseDoc('org.caw.drums');
        await pump(tester, _phone);
        await open(tester, '+ FX');
        await search(tester, query);
        expect(rowIds(tester).first, id);
      });
    }

    testWidgets('"808" finds Rook in the instrument picker', (tester) async {
      await pump(tester, _phone);
      await open(tester, 'Instrument…');
      await search(tester, '808');
      expect(rowIds(tester).first, 'org.caw.drums');
      expect(find.text('Rook'), findsOneWidget, reason: 'the title is its own name');
      expect(find.text('Drums'), findsOneWidget, reason: 'its common name is a tag');
      expect(find.text('Rook · Drums'), findsNothing);
    });
  });

  group('tags (owner, 2026-12-10: "add tags to existing plugins", recognised from the format)', () {
    /// Opens [row]'s hold menu and its "Edit tags…" sheet.
    Future<void> editTags(WidgetTester tester, Finder row) async {
      await tester.longPress(row);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('menu-item-Edit tags…')));
      await tester.pumpAndSettle();
    }

    Future<void> closeSheet(WidgetTester tester) async {
      await tester.tap(find.byTooltip('Close').last);
      await tester.pumpAndSettle();
    }

    Future<void> addTag(WidgetTester tester, String tag) async {
      await tester.enterText(find.byKey(const ValueKey('tag-add-field')), tag);
      await tester.tap(find.byKey(const ValueKey('tag-add')));
      await tester.pumpAndSettle();
    }

    for (final (name, size) in [('phone', _phone), ('desktop', _desktop)]) {
      testWidgets('$name: a tag of the user\'s own shows on the row, search finds it, and it can be removed',
          (tester) async {
        await install();
        await pump(tester, size);
        await open(tester, '+ FX');
        await search(tester, 'acme');
        await editTags(tester, find.text('Acme Delay'));
        expect(find.byKey(const ValueKey('tag-none')), findsOneWidget);
        await addTag(tester, ' zebra crossing ');
        expect(find.byKey(const ValueKey('tag-mine-zebra crossing')), findsOneWidget);
        await addTag(tester, 'Zebra  Crossing');
        expect(find.text('It has that tag already.'), findsOneWidget);
        await closeSheet(tester);
        expect(find.text('zebra crossing'), findsOneWidget, reason: 'a chip on the row');

        // Closed and opened again, search finds it by the tag.
        await tester.tap(find.byTooltip('Close'));
        await tester.pumpAndSettle();
        await open(tester, '+ FX');
        await search(tester, 'zebra');
        expect(find.text('Acme Delay'), findsOneWidget);
        expect(find.byKey(const ValueKey('fx-browser-empty')), findsNothing);

        await editTags(tester, find.text('Acme Delay'));
        await tester.tap(find.byKey(const ValueKey('tag-remove-zebra crossing')));
        await tester.pumpAndSettle();
        await closeSheet(tester);
        expect(find.byKey(const ValueKey('fx-browser-empty')), findsOneWidget, reason: 'nothing has it now');
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a built-in takes tags too, and can hide its common name', (tester) async {
      await pump(tester, _phone);
      await open(tester, '+ FX');
      await search(tester, 'talon');
      await editTags(tester, find.text('Talon'));
      expect(find.byKey(const ValueKey('tag-own-Compressor')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('tag-hide-Compressor')));
      await tester.pumpAndSettle();
      await addTag(tester, 'vocal glue');
      await closeSheet(tester);
      final row = find.byKey(const ValueKey('fx-browser-Dynamics-org.caw.compressor'));
      expect(find.descendant(of: row, matching: find.text('Compressor')), findsNothing, reason: 'hidden');
      expect(find.descendant(of: row, matching: find.text('vocal glue')), findsOneWidget);
      await search(tester, 'vocal glue');
      expect(row, findsOneWidget);
      await search(tester, 'compressor');
      expect(row, findsNothing, reason: 'its hidden common name finds it no more');
    });

    testWidgets('a hidden common name stops matching only itself', (tester) async {
      s.pluginTags.hidden[tagKeyOfBuiltin('org.caw.eq')] = ['EQ'];
      s.pluginTags.hidden[tagKeyOfBuiltin('org.caw.drive')] = ['Drive'];
      s.pluginTags.hidden[tagKeyOfBuiltin('org.caw.compressor')] = ['Compressor'];
      await pump(tester, _phone);
      await open(tester, '+ FX');
      Finder row(String group, String id) => find.byKey(ValueKey('fx-browser-$group-$id'));
      // Plume: its tab is "EQ & Filter" and its tag "equalizer"; hiding "EQ" leaves both.
      await search(tester, 'filter');
      expect(row('EQ & Filter', 'org.caw.eq'), findsOneWidget);
      await search(tester, 'equalizer');
      expect(row('EQ & Filter', 'org.caw.eq'), findsOneWidget);
      // Ember: "overdrive" is one of its own tags, a word that holds "drive" but is not it.
      await search(tester, 'overdrive');
      expect(row('Drive', 'org.caw.drive'), findsOneWidget);
      // Talon: neither "Compressor" nor its "bus compressor" tag nor its id finds it for "compressor".
      await search(tester, 'compressor');
      expect(row('Dynamics', 'org.caw.compressor'), findsNothing);
      await search(tester, 'bus');
      expect(row('Dynamics', 'org.caw.compressor'), findsOneWidget, reason: 'what is left of "bus compressor"');
    });

    testWidgets('the editor says why a tag was refused', (tester) async {
      s.pluginTags.user[tagKeyOfBuiltin('org.caw.compressor')] = [for (var i = 0; i < PluginTags.maxTags; i++) 't$i'];
      await pump(tester, _phone);
      await open(tester, '+ FX');
      await search(tester, 'talon');
      await editTags(tester, find.text('Talon'));
      await addTag(tester, 't3');
      expect(find.text('It has that tag already.'), findsOneWidget);
      await addTag(tester, 'one more');
      expect(find.text('At most ${PluginTags.maxTags} tags.'), findsOneWidget);
      expect(find.text('It has that tag already.'), findsNothing);
    });

    testWidgets('a VST3 plug-in is tagged from its sub categories; the tag can be hidden, not removed', (tester) async {
      lib.files = [
        PluginFile(path: '/vst3/Echo Pro.vst3', format: PluginFormat.vst3, size: 1, modified: 1,
            classes: const [ModuleClass(name: 'Echo Pro', subCategories: ['Fx', 'Delay', 'Spatial'])]),
      ];
      await pump(tester, _phone);
      await open(tester, '+ FX');
      await tester.tap(find.byKey(const ValueKey('fx-tab-plugins')));
      await tester.pumpAndSettle();
      expect(find.text('Echo Pro'), findsOneWidget);
      expect(find.text('Delay'), findsOneWidget, reason: 'its "Fx|Delay" as a tag');
      expect(find.text('Stereo'), findsOneWidget, reason: 'its "Fx|Spatial" as a tag');
      await search(tester, 'stereo');
      expect(find.text('Echo Pro'), findsOneWidget);
      await editTags(tester, find.text('Echo Pro'));
      expect(find.byKey(const ValueKey('tag-remove-Delay')), findsNothing, reason: 'the format says it');
      await tester.tap(find.byKey(const ValueKey('tag-hide-Stereo')));
      await tester.pumpAndSettle();
      await closeSheet(tester);
      expect(find.text('Echo Pro'), findsNothing, reason: 'hidden, so "stereo" finds it no more');
      expect(find.byKey(const ValueKey('fx-browser-empty')), findsOneWidget);
      // "Delay" is also its raw sub category: hidden, that finds it no more either.
      await search(tester, 'delay');
      await editTags(tester, find.text('Echo Pro'));
      await tester.tap(find.byKey(const ValueKey('tag-hide-Delay')));
      await tester.pumpAndSettle();
      await closeSheet(tester);
      expect(find.text('Echo Pro'), findsNothing, reason: 'search finds only the tags it shows');
    });

    testWidgets('a tag set on a file before it loads stays once it has loaded', (tester) async {
      const verb = LoadedPlugin(id: 'com.fresh.verb', name: 'Fresh Verb', vendor: 'Fresh', role: 'effect', format: 'clap');
      final fresh = PluginLibrary(cache: PluginCache(null),
          load: (path, {required format, required trust, sha256}) async => _loaded(const [verb]));
      addTearDown(fresh.dispose);
      s.plugins = fresh;
      fresh.files = [_fresh];
      await pump(tester, _phone);
      await open(tester, '+ FX');
      await search(tester, 'fresh');
      expect(find.text('CLAP plug-in'), findsOneWidget, reason: 'not loaded yet');
      await editTags(tester, find.text('Fresh Verb'));
      await addTag(tester, 'big hall');
      await closeSheet(tester);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      await fresh.loadFile(_fresh, NativeComponentTrust.trusted);
      await open(tester, '+ FX');
      await search(tester, 'big hall');
      expect(find.text('CLAP effect'), findsOneWidget, reason: 'loaded now');
      expect(find.text('Fresh Verb'), findsOneWidget);
      expect(find.descendant(of: find.byKey(ValueKey('fx-browser-Plug-ins-${fresh.entries.single.key}')),
          matching: find.text('big hall')), findsOneWidget, reason: 'its chip');
      expect(s.pluginTags.userOf(tagKeyOfPlugin(fresh.entries.single)), ['big hall']);
    });

    testWidgets('one plug-in in two formats shares its tags', (tester) async {
      const clap = LoadedPlugin(id: 'com.acme.verb', name: 'Acme Verb', vendor: 'Acme', role: 'effect', format: 'clap');
      const vst3 = LoadedPlugin(id: 'vst3.0011', name: 'Acme Verb', vendor: 'Acme', role: 'effect', format: 'vst3');
      final clapFile = PluginFile(path: '/p/Acme Verb.clap', format: PluginFormat.clap, size: 1, modified: 1);
      final vst3File = PluginFile(path: '/p/Acme Verb.vst3', format: PluginFormat.vst3, size: 1, modified: 1);
      final both = PluginLibrary(cache: PluginCache(null),
          load: (path, {required format, required trust, sha256}) async =>
              _loaded([path.endsWith('.clap') ? clap : vst3]));
      addTearDown(both.dispose);
      s.plugins = both;
      both.files = [clapFile, vst3File];
      await both.loadFile(clapFile, NativeComponentTrust.trusted);
      await both.loadFile(vst3File, NativeComponentTrust.trusted);
      final keys = {for (final e in both.entries) tagKeyOfPlugin(e)};
      expect(keys, hasLength(1), reason: 'one key for both formats');

      await pump(tester, _phone);
      await open(tester, '+ FX');
      await search(tester, 'acme verb');
      expect(find.text('Acme Verb'), findsNWidgets(2), reason: 'a row per format');
      await editTags(tester, find.text('Acme Verb').first);
      await addTag(tester, 'plate');
      await closeSheet(tester);
      expect(find.text('plate'), findsNWidgets(2), reason: 'both rows show it');
    });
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

// The motion polish and the polygonal look (owner, 2026-12-02): each Corners choice on surfaces, chips, clips and the
// theme, its setting saved, the shared slide and edge fade, Motion Off, and goldens of cut corners and the folder
// button at 360x800 and 1280x800.
import 'package:caw/model/app_state.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/arranger_screen.dart';
import 'package:caw/ui/devices/device_inline.dart';
import 'package:caw/ui/edge_fade.dart';
import 'package:caw/ui/frame/sections.dart';
import 'package:caw/ui/glass.dart';
import 'package:caw/ui/motion.dart';
import 'package:caw/ui/presence.dart';
import 'package:caw/ui/theme.dart';
import 'package:caw/ui/tokens.dart';
import 'package:caw/ui/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_util.dart';

ProjectDoc _project() => ProjectDoc(id: 'p', name: 'Corners', modules: [
      ModuleDoc(id: 'pat', name: 'Beat', source: '---\nkind: pattern\nlength: 16\n---\n0 C2 1 1\n4 E2 1 1\n8 G2 1 1\n'),
    ], layers: [
      LayerDoc(id: 'a', name: 'Drums', color: 0, clips: [ClipDoc(id: 'c1', patternId: 'pat', startSteps: 0, lengthSteps: 16)]),
      LayerDoc(id: 'f', name: 'Band', color: 1, isFolder: true),
      LayerDoc(id: 'b', name: 'Bass', color: 2, parentId: 'f',
          clips: [ClipDoc(id: 'c2', patternId: 'pat', startSteps: 16, lengthSteps: 16)]),
      LayerDoc(id: 'k', name: 'Keys', color: 3, parentId: 'f',
          clips: [ClipDoc(id: 'c3', patternId: 'pat', startSteps: 8, lengthSteps: 24)]),
      LayerDoc(id: 'g', name: 'Strings', color: 4, isFolder: true, collapsed: true),
      LayerDoc(id: 'h', name: 'Cello', color: 5, parentId: 'g'),
      LayerDoc(id: 'c', name: 'Lead', color: 6, clips: [ClipDoc(id: 'c4', patternId: 'pat', startSteps: 32, lengthSteps: 16)]),
    ]);

void main() {
  tearDown(() {
    Corners.style = CornerStyle.cut;
    Motion.setting = MotionLevel.full;
  });

  group('Corners', () {
    Widget chip() => MaterialApp(home: Scaffold(body: Center(child: ToggleChip(label: 'M', on: true, color: Neon.yellow, onTap: () {}))));
    Decoration chipDecoration(WidgetTester tester) => tester.widget<AnimatedContainer>(find.descendant(
        of: find.byType(ToggleChip), matching: find.byType(AnimatedContainer))).decoration!;

    testWidgets('Cut (the default): 45° cuts at the top-left and bottom-right, scaled down on a small chip', (tester) async {
      expect(Settings().corners, CornerStyle.cut);
      await tester.pumpWidget(chip());
      final shape = (chipDecoration(tester) as ShapeDecoration).shape as BeveledRectangleBorder;
      final r = shape.borderRadius as BorderRadius;
      expect(r.topLeft.x, greaterThan(0));
      expect(r.bottomRight.x, r.topLeft.x);
      expect(r.topRight, Radius.zero);
      expect(r.bottomLeft, Radius.zero);
      expect(r.topLeft.x, lessThanOrEqualTo(30 * 0.84 * 0.25 + 0.01), reason: 'a quarter of the chip at most');
      // A panel's cut is the token; a sheet's top corners are both cut.
      expect(Corners.cut(Radii.l), Corners.cutToken);
      final sheet = Corners.shape(Radii.l, top: true) as BeveledRectangleBorder;
      expect((sheet.borderRadius as BorderRadius).topRight.x, Corners.cutToken);
      expect(Neon.theme().chipTheme.shape, isA<BeveledRectangleBorder>());
    });

    testWidgets('Soft: a slight rounding on every corner', (tester) async {
      Corners.style = CornerStyle.soft;
      await tester.pumpWidget(chip());
      final shape = (chipDecoration(tester) as ShapeDecoration).shape as RoundedRectangleBorder;
      expect((shape.borderRadius as BorderRadius).topRight.x, 4);
      expect(Neon.theme().chipTheme.shape, isA<RoundedRectangleBorder>());
    });

    testWidgets('Rounded: the earlier rounded box and Material\'s own shapes', (tester) async {
      Corners.style = CornerStyle.rounded;
      await tester.pumpWidget(chip());
      final d = chipDecoration(tester) as BoxDecoration;
      expect(d.borderRadius, BorderRadius.circular(8));
      expect(Neon.theme().chipTheme.shape, isNull);
      expect(Neon.theme().filledButtonTheme.style?.shape, isNull);
    });

    testWidgets('a glass panel takes the corners too', (tester) async {
      for (final style in CornerStyle.values) {
        Corners.style = style;
        await tester.pumpWidget(MaterialApp(home: Center(child: SizedBox(width: 100, height: 60,
            child: GlassPanel(key: ValueKey(style), child: const SizedBox.expand())))));
        final d = tester.widget<DecoratedBox>(find.descendant(of: find.byType(GlassPanel), matching: find.byType(DecoratedBox)).first)
            .decoration;
        expect(d, style == CornerStyle.rounded ? isA<BoxDecoration>() : isA<ShapeDecoration>(), reason: style.name);
        if (style != CornerStyle.rounded) expect(find.byType(ClipPath), findsOneWidget);
      }
    });

    test('the choice is saved in the settings and in a theme\'s profile', () {
      final s = Settings()..corners = CornerStyle.soft;
      expect(s.toJson()['corners'], 'soft');
      final back = Settings()..fromJson(s.toJson());
      expect(back.corners, CornerStyle.soft);
      final other = Settings()..applyProfile({'look.corners': 'rounded'});
      expect(other.corners, CornerStyle.rounded);
    });
  });

  group('motion', () {
    testWidgets('the shared slide: solid after a slight fade with Full, a fade with Reduced, nothing with Off',
        (tester) async {
      final c = AnimationController(vsync: const TestVSync(), duration: const Duration(milliseconds: 100));
      addTearDown(c.dispose);
      Future<void> show(MotionLevel level) => tester.pumpWidget(Directionality(textDirection: TextDirection.ltr,
          child: SurfaceSlide(animation: c, level: level, child: const SizedBox(key: ValueKey('s'), width: 10, height: 10))));
      c.value = 0.5;
      await show(MotionLevel.full);
      expect(find.byType(SlideTransition), findsOneWidget);
      final fade = tester.widget<FadeTransition>(find.byType(FadeTransition));
      expect(fade.opacity.value, 1, reason: 'past the first 30%: solid');
      await show(MotionLevel.reduced);
      expect(find.byType(SlideTransition), findsNothing);
      expect(find.byType(FadeTransition), findsOneWidget);
      await show(MotionLevel.off);
      expect(find.byType(SlideTransition), findsNothing);
      expect(find.byType(FadeTransition), findsNothing);
    });

    testWidgets("a device card's grow plays only when it opens or folds, not when it is first built", (tester) async {
      Widget host(bool open) => Directionality(textDirection: TextDirection.ltr,
          child: DeviceGrow(shown: open, child: SizedBox(key: const ValueKey('c'), height: open ? 100 : 40)));
      await tester.pumpWidget(host(true));
      expect(tester.hasRunningAnimations, isFalse, reason: 'scrolled into view or a panel opening: no slide');
      await tester.pumpWidget(host(false));
      expect(tester.hasRunningAnimations, isTrue, reason: 'folding slides the row in');
      await tester.pumpAndSettle();
    });

    testWidgets('Motion Off: a panel comes and goes at once', (tester) async {
      Motion.setting = MotionLevel.off;
      Widget host(bool on) => Directionality(textDirection: TextDirection.ltr,
          child: Presence(child: on ? const SizedBox(key: ValueKey('panel'), width: 10, height: 10) : null));
      await tester.pumpWidget(host(true));
      expect(find.byKey(const ValueKey('panel')), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
      await tester.pumpWidget(host(false));
      expect(find.byKey(const ValueKey('panel')), findsNothing, reason: 'gone in the same frame');
    });

    testWidgets('pages slide in solid from the right on every platform', (tester) async {
      final t = Neon.theme().pageTransitionsTheme;
      for (final p in TargetPlatform.values) {
        expect(t.builders[p].runtimeType.toString(), 'SurfacePageTransitions', reason: p.name);
      }
    });

    testWidgets('an edge fade shows only at an edge with more past it', (tester) async {
      final ctl = ScrollController();
      addTearDown(ctl.dispose);
      await tester.pumpWidget(Directionality(textDirection: TextDirection.ltr, child: SizedBox(height: 200,
          child: EdgeFade(child: ListView(controller: ctl, children: [for (var i = 0; i < 30; i++) SizedBox(height: 40, child: Text('$i'))])))));
      // The scroll view reports its size after its first frame, and the fade follows a frame later.
      await tester.pump();
      await tester.pump();
      EdgeFadeState fade() => tester.state<EdgeFadeState>(find.byType(EdgeFade));
      expect(fade().end, isTrue);
      expect(fade().start, isFalse);
      final position = tester.state<ScrollableState>(find.byType(Scrollable)).position;
      ctl.jumpTo(200);
      await tester.pump();
      await tester.pump();
      expect(fade().start && fade().end, isTrue);
      expect(tester.state<ScrollableState>(find.byType(Scrollable)).position, same(position),
          reason: 'the mask stays in the tree, so the scroll view is not moved');
      expect(find.text('5'), findsOneWidget, reason: 'the list keeps its place as the mask changes');
      ctl.jumpTo(ctl.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();
      expect(fade().start, isTrue);
      expect(fade().end, isFalse);
      expect(find.byType(ShaderMask), findsOneWidget);
    });

    testWidgets('an edge fade adds no mask while its list fits, nor with the Lightweight profile', (tester) async {
      Widget list(int n) => Directionality(textDirection: TextDirection.ltr, child: SizedBox(height: 200,
          child: EdgeFade(child: ListView(children: [for (var i = 0; i < n; i++) SizedBox(height: 40, child: Text('$i'))]))));
      await tester.pumpWidget(list(3));
      await tester.pump();
      await tester.pump();
      expect(find.byType(ShaderMask), findsNothing);
      final was = Neon.performanceMode;
      Neon.performanceMode = 2;
      addTearDown(() => Neon.performanceMode = was);
      await tester.pumpWidget(list(30));
      await tester.pump();
      await tester.pump();
      expect(find.byType(ShaderMask), findsNothing);
      expect(tester.state<EdgeFadeState>(find.byType(EdgeFade)).end, isFalse);
    });
  });

  group('goldens', () {
    late AppState s;
    late SectionController sections;
    setUp(() {
      s = AppState(settings: Settings());
      s.project = _project();
      sections = SectionController();
    });
    tearDown(() {
      s.dispose();
      sections.dispose();
    });

    for (final (name, size) in const [('phone', Size(360, 800)), ('desktop', Size(1280, 800))]) {
      testWidgets('golden: cut corners, folder buttons (open and small) and folder edges, $name', (tester) async {
        await pumpGolden(tester, SectionScope(controller: sections,
            child: Scaffold(body: ListenableBuilder(listenable: s, builder: (_, _) => ArrangerScreen(state: s)))), size);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('folder-button-f')), findsOneWidget);
        expect(find.byKey(const ValueKey('folder-button-g')), findsOneWidget);
        await expectLater(goldenScreen, matchesGoldenFile('goldens/corners_arrange_$name.png'));
        await tester.pump(const Duration(seconds: 2));
      });
    }
  });
}

// The project menu (owner, 2026-12-10) at 360x800 and 1280x800: the kit's sheet or popover in light groups, in order
// (Rename, Branches…, Save a copy, Save as template…, All projects…, New project…, App settings…, Export…, Live
// session and AI…), no recent projects and no Send feedback, 48 dp rows, each entry opening its own thing; goldens.
import 'package:caw/model/ai/ai_app.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/collab/rights.dart';
import 'package:caw/model/collab/session.dart';
import 'package:caw/model/default_project.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw/ui/ai/ai_helper_sheet.dart';
import 'package:caw/ui/branches_sheet.dart';
import 'package:caw/ui/collab/collab_scope.dart';
import 'package:caw/ui/collab/session_sheet.dart';
import 'package:caw/ui/export_page.dart';
import 'package:caw/ui/files/project_library_view.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_screens_fixture.dart';
import 'collab_session_ui_test.dart' show FakeLink;
import 'golden_util.dart';
import 'mcp_fake_workspace.dart';

const _sizes = {'phone': Size(360, 800), 'desktop': Size(1280, 800)};

const _order = ['Rename', 'Branches…', 'Save a copy', 'Save as template…', 'All projects…', 'New project…',
  'App settings…', 'Export…', 'Live session and AI…'];

Finder _item(String label) => find.byKey(ValueKey('menu-item-$label'));

/// A live session's song this device may not keep (a member the host gave no copy).
class _SessionOnly implements SessionCopyGate {
  @override
  String? get sessionProjectId => 'p';
  @override
  bool get mayKeepCopy => false;
}

/// A session with two chat messages not read yet.
class _Unread extends CollabSession {
  _Unread(super.link);
  @override
  int get chatUnread => 2;
}

void main() {
  setUpAll(loadDefaultProject);
  late AppState s;
  late CollabSession session;
  setUp(() {
    s = AppState(settings: Settings());
    s.project = ProjectDoc(id: 'p', name: 'My song', bpm: 120, layers: [LayerDoc(id: 'a', name: 'Drums', color: 0)]);
    session = CollabSession(FakeLink());
  });
  tearDown(() {
    s.dispose();
    AiApp.current.value = null;
  });

  /// The project name at the top left, which opens the menu; [collab] puts a live session over it (the flag on).
  Widget page({bool collab = true}) => CollabScope(
        session: collab ? session : null,
        child: Scaffold(backgroundColor: Colors.transparent, body: Align(alignment: Alignment.topLeft,
          child: Builder(builder: (context) => InkWell(key: const ValueKey('open'),
            onTap: () => showProjectMenu(context, s),
            child: const SizedBox(width: 160, height: 48, child: Center(child: Text('My song'))))))),
      );

  Future<void> open(WidgetTester tester, Size size, {bool collab = true}) async {
    await pumpGolden(tester, page(collab: collab), size);
    await tester.tap(find.byKey(const ValueKey('open')));
    await tester.pumpAndSettle();
  }

  /// The menu's entries top to bottom.
  List<String> labels(WidgetTester tester) {
    final items = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith('menu-item-')).evaluate().toList()
      ..sort((a, b) => tester.getTopLeft(find.byWidget(a.widget)).dy.compareTo(tester.getTopLeft(find.byWidget(b.widget)).dy));
    return [for (final e in items) (e.widget.key! as ValueKey<String>).value.substring('menu-item-'.length)];
  }

  for (final MapEntry(key: name, value: size) in _sizes.entries) {
    group(name, () {
      testWidgets('the entries in their groups, no recent projects or feedback, every row 48 dp', (tester) async {
        await open(tester, size);
        expect(find.byKey(ValueKey(name == 'phone' ? 'kit-menu-sheet' : 'kit-menu-popover')), findsOneWidget);
        expect(labels(tester), _order);
        expect(find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('recent-project:')), findsNothing);
        expect(find.text('Recent'), findsNothing);
        expect(find.textContaining('RECENT'), findsNothing);
        expect(find.text('Send feedback'), findsNothing);
        for (final l in _order) {
          expect(tester.getSize(_item(l)).height, greaterThanOrEqualTo(48), reason: l);
        }
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(goldenScreen, matchesGoldenFile('goldens/project_menu_$name.png'));
      });

      testWidgets('with the collaboration flag off, AI helper… stands alone', (tester) async {
        await open(tester, size, collab: false);
        expect(labels(tester), [..._order.take(_order.length - 1), 'AI helper…']);
      });

      testWidgets('on a session-only copy, what would keep the song is greyed with the reason', (tester) async {
        s.sessionCopy = _SessionOnly();
        expect(s.mayKeepProject, isFalse);
        await open(tester, size);
        for (final l in ['Branches…', 'Save a copy', 'Save as template…', 'Export…']) {
          expect(tester.widget<InkWell>(_item(l)).onTap, isNull, reason: l);
          expect(find.descendant(of: _item(l), matching: find.text('Session-only copy: not yours to keep')), findsOneWidget,
              reason: l);
        }
        for (final l in ['Rename', 'All projects…', 'New project…', 'App settings…', 'Live session and AI…']) {
          expect(tester.widget<InkWell>(_item(l)).onTap, isNotNull, reason: l);
        }
        await tester.tap(_item('Save a copy'), warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(s.project.id, 'p', reason: 'a greyed entry does nothing');
      });

      testWidgets('the chat\'s unread count shows on both levels', (tester) async {
        session = _Unread(FakeLink());
        await open(tester, size);
        expect(_item('Live session and AI… (2 unread)'), findsOneWidget);
        await tester.tap(_item('Live session and AI… (2 unread)'));
        await tester.pumpAndSettle();
        expect(labels(tester), ['Live session… (2 unread)', 'AI helper…']);
      });

      final opens = <String, Finder Function()>{
        'Rename': () => find.text('Rename project'),
        'Branches…': () => find.byType(BranchesSheet),
        'Save as template…': () => find.text('Save project as template'),
        'All projects…': () => find.byType(ProjectLibraryView),
        'New project…': () => find.byKey(const ValueKey('template-blank')),
        'App settings…': () => find.byType(SettingsPage),
        'Export…': () => find.byKey(const ValueKey('export-project-file')),
      };
      for (final MapEntry(key: label, value: target) in opens.entries) {
        testWidgets('$label opens its own page or sheet', (tester) async {
          await open(tester, size);
          await tester.tap(_item(label));
          await tester.pumpAndSettle();
          expect(_item(label), findsNothing, reason: 'the menu closed');
          expect(target(), findsWidgets);
          if (label == 'Export…') expect(find.byType(ExportPage), findsOneWidget);
          if (label == 'New project…') expect(find.byKey(const ValueKey('template-builtin:song-sketch')), findsOneWidget);
        });
      }

      testWidgets('Save a copy opens a copy of the song', (tester) async {
        await open(tester, size);
        await tester.runAsync(() async {
          await tester.tap(_item('Save a copy'));
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();
        expect(s.project.name, 'My song copy');
        expect(s.project.id, isNot('p'));
      });

      testWidgets('Live session and AI… offers both, and each opens its sheet', (tester) async {
        AiApp.current.value = await openTestConnector(tester, FakeWorkspace());
        await open(tester, size);
        await tester.tap(_item('Live session and AI…'));
        await tester.pumpAndSettle();
        expect(labels(tester), ['Live session…', 'AI helper…']);
        await tester.tap(_item('Live session…'));
        await tester.pumpAndSettle();
        expect(find.byType(SessionSheet), findsOneWidget);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('open')));
        await tester.pumpAndSettle();
        await tester.tap(_item('Live session and AI…'));
        await tester.pumpAndSettle();
        await tester.tap(_item('AI helper…'));
        await tester.pumpAndSettle();
        expect(find.byType(AiHelperSheet), findsOneWidget);
      });
    });
  }
}

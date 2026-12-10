// Tests App settings: twelve sections (owner, 2026-12-10) and every page opening, every setting from before the
// rework (#244) in exactly one group of one section, every searchable setting's row in its group (folded groups
// opened), search by title, description and old name opening, unfolding, scrolling to and flashing the row, groups
// folding and staying folded across a restart, old saved settings loading unchanged, the phone opening search first,
// the desktop's two panes, and a row's control changing it.
import 'dart:convert';
import 'dart:io';

import 'package:caw/model/settings.dart';
import 'package:caw/ui/kit/controls.dart';
import 'package:caw/ui/settings/settings_deps.dart';
import 'package:caw/ui/settings/settings_page.dart';
import 'package:caw/ui/settings/settings_registry.dart';
import 'package:caw/ui/settings/settings_widgets.dart';
import 'package:caw/ui/startup_screen.dart' show openAlphaNotice;
import 'package:caw/ui/theme.dart';
import 'package:caw/version.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every setting id the registry had before the rework (#244, 12 sections and 136 settings), less the ones removed
/// since (`performance.lightAuto`, 2026-12-01: nothing switches the profile by itself).
const _before = [
  'audio.status', 'audio.device', 'audio.rate', 'audio.buffer', 'audio.mode', 'audio.exclusive', 'audio.quality',
  'audio.background', 'audio.test', 'audio.input', 'audio.inputDevice', 'audio.inputChannels', 'audio.latency',
  'audio.latencyOffset', 'audio.outputLatency', 'audio.punch', 'audio.recordFormat', 'midi.devices',
  'midi.bluetooth', 'midi.mpe', 'midi.bendRange', 'midi.mappings', 'midi.device', 'midi.channel', 'midi.velocity',
  'midi.fixedVelocity', 'midi.thru', 'midi.keysVelocity', 'midi.keysFixedVelocity', 'midi.keysOctave',
  'recording.metronome', 'recording.clickSound', 'recording.clickVolume', 'recording.countIn', 'recording.preRoll',
  'recording.offset', 'recording.automation', 'editing.grid', 'editing.snap', 'editing.tool', 'editing.noteLength',
  'editing.follow', 'editing.followStyle', 'editing.followResume', 'editing.wheel', 'editing.confirmDelete',
  'editing.rowHeight', 'editing.velocityLane', 'editing.chanceLane', 'editing.gridLines', 'editing.grab',
  'editing.hold', 'editing.keyNames', 'editing.emptyDrag', 'editing.valueGrid', 'editing.hearNotes',
  'code.autoUpdate', 'code.delay', 'code.swap', 'code.fontSize', 'code.tabWidth', 'code.lineNumbers', 'code.wrap',
  'code.solo', 'code.scope', 'code.barOnTop', 'look.family', 'look.mode', 'look.theme', 'look.density',
  'look.layout', 'look.glass', 'look.blur', 'look.glow', 'look.meterFall', 'look.trackGap', 'look.headerWidth',
  'look.trackHeight', 'look.focusShare', 'feel.motion', 'feel.editStyle', 'feel.edit.notes', 'feel.edit.clips',
  'feel.edit.tracks', 'feel.edit.lengths', 'feel.edit.panels', 'feel.startupAnimation', 'feel.haptics',
  'feel.hapticStrength', 'feel.quickActions', 'feel.longPress', 'performance.profile',
  'performance.frameRate', 'performance.benchmark', 'performance.hardware', 'performance.plan', 'projects.autosave',
  'projects.restorePoints', 'projects.newStart', 'projects.newTempo', 'projects.newMeter', 'projects.storage',
  'projects.clearCaches', 'export.kind', 'export.rate', 'export.depth', 'export.seconds', 'export.naming',
  'keys.bindings', 'keys.vim', 'keys.hints', 'keys.vimKeys', 'keys.keyRow', 'about.beta', 'about.whatsNew',
  'about.updates', 'about.updates.check', 'about.updates.prompts', 'about.updates.install', 'about.updates.channel',
  'about.updates.versions', 'about.privacy', 'about.feedback', 'privacy.telemetry', 'privacy.whatsSent',
  'privacy.myData', 'privacy.feedback', 'privacy.policy', 'privacy.terms', 'privacy.dashboard', 'about.policy',
  'about.terms', 'about.report', 'about.diagnostics', 'about.licences',
];

/// Opens every folded group on the page shown.
Future<void> _unfold(WidgetTester tester, SettingsSection section) async {
  for (final card in section.cards) {
    if (find.byKey(ValueKey('fold-${card.name}'), skipOffstage: false).evaluate().isNotEmpty) continue;
    final heading = find.byKey(ValueKey('group-${card.name}'));
    if (heading.evaluate().isEmpty) continue;
    await tester.ensureVisible(heading.first);
    await tester.pumpAndSettle();
    await tester.tap(heading.first);
    await tester.pumpAndSettle();
  }
}

Future<void> _pump(WidgetTester tester, Settings s, {Size size = const Size(390, 844), SettingsSection? initial}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: Neon.theme(),
    home: SettingsPage(settings: s, initial: initial, onEditKeys: (_) async {}),
  ));
  await tester.pumpAndSettle();
}

Future<void> _openSection(WidgetTester tester, SettingsSection section) async {
  final tile = find.byKey(ValueKey('section-${section.name}'));
  await tester.scrollUntilVisible(tile, 100, scrollable: find.descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable)).first);
  await tester.tap(tile);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a list of choices is a kit choice field as wide as its row: a long choice never squeezes the title '
      '(owner, 2026-11-18; the kit, 2026-12-08)', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final scale in [1.0, 1.3]) {
      await tester.pumpWidget(MaterialApp(
          home: MediaQuery(
              data: MediaQueryData(size: const Size(360, 800), textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                  body: ListView(children: [
                settingDropdown<String>('audio.inputDevice', 'a', const [
                  ('a', 'Default Capture Device · 2 ch'),
                  ('b', 'USB Audio Interface With A Very Long Name · 8 ch'),
                ], (_) {}, icon: Icons.mic),
                settingDropdown<String>('audio.inputDevice', 'x', const [('x', 'Short'), ('y', 'Other')], (_) {}),
              ])))));
      await tester.pump();
      expect(tester.takeException(), isNull);
      // The field's caption is the setting's title, and the field takes the row's width (up to its cap).
      final title = find.text(settingEntry('audio.inputDevice')!.title);
      expect(title, findsNWidgets(2));
      final fields = find.byType(KitValueField);
      for (final e in fields.evaluate()) {
        expect(tester.getSize(find.byWidget(e.widget)).width, greaterThan(250), reason: 'scale $scale');
        expect(tester.getSize(find.byWidget(e.widget)).height, greaterThanOrEqualTo(48));
      }
      expect(find.text('Default Capture Device · 2 ch'), findsOneWidget);
    }
  });

  test('every setting from before the rework is in exactly one group of one section, once (#244; 2026-12-10)', () {
    expect(_before, hasLength(135));
    final ids = [for (final e in settingEntries) e.id];
    expect(ids.toSet().length, ids.length, reason: 'each id once');
    for (final id in _before) {
      final now = mergedSettings[id] ?? id;
      final found = settingEntries.where((e) => e.id == now).toList();
      expect(found, hasLength(1), reason: id);
      expect(SettingsSection.values.where((s) => s.cards.contains(found.single.card)), hasLength(1), reason: id);
    }
    // The merged ids were duplicates: their one place stays, and each has its old title for search.
    expect(mergedSettings.keys.where(ids.contains), isEmpty);
    expect(formerTitles.keys.toSet(), mergedSettings.keys.toSet());
    // Every setting knows where it was before the regrouping.
    for (final id in ids) {
      expect(formerPlaceOf[id], isNotNull, reason: id);
    }
    expect(SettingsSection.values.map((s) => s.title), [
      'Audio device', 'Recording', 'MIDI and controllers', 'Piano roll', 'Arrange', 'Code and keys', 'Look and feel',
      'Projects and export', 'Performance', 'AI', 'Collaboration', 'Privacy and updates', 'About and help',
    ]);
    // Twelve in this build: Collaboration is behind the collaboration flag (off in tests).
    expect(SettingsSection.values.where((s) => s.available), hasLength(12));
    expect(SettingsSection.collab.available, isFalse);
    expect(settingEntries.where((e) => e.section == SettingsSection.collab && settingAvailable(e)), isEmpty);
    expect(searchSettings('stun'), isEmpty);
    // A few groups per section, each with a setting on every platform; no section nearly empty, none a giant list.
    for (final section in SettingsSection.values) {
      expect(section.cards.length, inInclusiveRange(2, 6), reason: section.name);
      final rows = settingEntries.where((e) => e.section == section && e.searchable).length;
      expect(rows, inInclusiveRange(5, 25), reason: section.name);
    }
    for (final card in SettingsCard.values) {
      expect(card.entries.where((e) => !androidOnlySettings.contains(e.id)), isNotEmpty, reason: card.name);
    }
    // Recording offsets live together, distinctly named.
    expect(settingEntry('audio.latencyOffset')!.card, SettingsCard.timing);
    expect(settingEntry('recording.offset')!.card, SettingsCard.timing);
    expect(settingEntries.where((e) => e.title == 'Recording offset'), isEmpty);
    // Privacy Policy, Terms and Send feedback once each; Send feedback in About and help (owner, 2026-12-10).
    for (final title in ['Privacy Policy', 'Terms', 'Send feedback']) {
      expect(settingEntries.where((e) => e.title == title), hasLength(1), reason: title);
    }
    expect(settingEntry('about.feedback')!.section, SettingsSection.about);
  });

  testWidgets('the list shows the twelve sections with a summary; each page has every row in its group', (tester) async {
    final s = Settings();
    await _pump(tester, s);
    expect(find.byKey(const ValueKey('section-collab'), skipOffstage: false), findsNothing, reason: 'behind the flag');
    for (final section in SettingsSection.values.where((s) => s.available)) {
      final tile = find.byKey(ValueKey('section-${section.name}'));
      await tester.scrollUntilVisible(tile, 100, scrollable: find.descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable)).first);
      expect(find.descendant(of: tile, matching: find.text(section.title)), findsOneWidget);
      expect(find.descendant(of: tile, matching: find.text(section.summary(s))), findsOneWidget);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('section-page-${section.name}')), findsOneWidget);
      for (final card in section.cards) {
        expect(find.byKey(ValueKey('card-${card.name}'), skipOffstage: false), findsOneWidget, reason: card.name);
        expect(find.byKey(ValueKey('group-${card.name}'), skipOffstage: false), findsOneWidget, reason: card.name);
      }
      // A group that starts folded builds none of its rows until it opens.
      for (final e in settingEntries.where((e) => e.section == section && e.card.folded && settingAvailable(e))) {
        expect(find.byKey(ValueKey('setting-${e.id}'), skipOffstage: false), findsNothing, reason: e.id);
      }
      await _unfold(tester, section);
      // Every setting the search knows for this section has its row, once, inside its own group.
      for (final e in settingEntries.where((e) => e.section == section && e.searchable && settingAvailable(e))) {
        final row = find.byKey(ValueKey('setting-${e.id}'), skipOffstage: false);
        expect(row, findsOneWidget, reason: e.id);
        expect(
            find.descendant(of: find.byKey(ValueKey('fold-${e.card.name}'), skipOffstage: false), matching: row,
                skipOffstage: false),
            findsOneWidget,
            reason: '${e.id} in ${e.card.name}');
      }
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
  });

  test('search finds every searchable setting by its own title, and by its old names (#244; 2026-12-10)', () {
    for (final e in settingEntries.where((e) => e.searchable && settingAvailable(e))) {
      expect(searchSettings(e.title)[e.section]?.map((x) => x.id), contains(e.id), reason: e.id);
    }
    // A merged setting's old id and old title lead to its place.
    expect(searchSettings('terms')[SettingsSection.privacy]!.map((e) => e.id), contains('about.privacy'));
    expect(searchSettings('workload plan')[SettingsSection.performance]!.map((e) => e.id), ['performance.hardware']);
    expect(searchSettings('midi.keysFixedVelocity')[SettingsSection.midi]!.map((e) => e.id), ['midi.keysVelocity']);
    expect(searchSettings('MIDI keyboard')[SettingsSection.midi]!.map((e) => e.id), contains('midi.devices'));
    // Where a setting was before: its old section and group.
    expect(searchSettings('quality and buffer')[SettingsSection.audio]!.map((e) => e.id), contains('audio.quality'));
    expect(searchSettings('appearance and feel haptics')[SettingsSection.look]!.map((e) => e.id), contains('feel.haptics'));
  });

  for (final (how, query, id) in [
    ('title', 'Wheel zooms', 'editing.wheel'),
    ('purpose line', 'oscilloscope', 'code.scope'),
    ('old name', 'Workload plan', 'performance.hardware'),
    ('old place', 'Haptics and menus quick', 'feel.quickActions'),
  ]) {
    testWidgets('a search by its $how opens the section, unfolds the group, scrolls to the row and flashes it',
        (tester) async {
      final s = Settings();
      final e = settingEntry(id)!;
      // Its group folded, as the user left it.
      s.settingsFolds[e.card.name] = true;
      await _pump(tester, s, size: const Size(360, 800));
      await tester.enterText(find.byKey(const ValueKey('settings-search')), query);
      await tester.pumpAndSettle();
      final result = find.byKey(ValueKey('result-$id'));
      expect(result, findsOneWidget);
      await tester.tap(result);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(ValueKey('section-page-${e.section.name}')), findsOneWidget);
      final row = find.byKey(ValueKey('setting-$id'));
      expect(find.descendant(of: find.byKey(ValueKey('fold-${e.card.name}')), matching: row), findsOneWidget,
          reason: 'its group unfolded');
      await tester.pump(const Duration(milliseconds: 150));
      final box = tester.widget<DecoratedBox>(find.descendant(of: row, matching: find.byType(DecoratedBox)).first);
      expect((box.decoration as BoxDecoration).color!.a, greaterThan(0), reason: 'flashing');
      await tester.pumpAndSettle();
      final after = tester.widget<DecoratedBox>(find.descendant(of: row, matching: find.byType(DecoratedBox)).first);
      expect((after.decoration as BoxDecoration).color!.a, 0, reason: 'the flash fades');
      final rect = tester.getRect(row);
      expect(rect.top, greaterThan(56));
      expect(rect.top, lessThan(800), reason: 'scrolled into view');
      expect(s.settingsFolds[e.card.name], isTrue, reason: 'opening it for a search keeps the saved choice');
    });
  }

  testWidgets('the searched-for row flashes once: folding and reopening its group neither flashes nor jumps again',
      (tester) async {
    final s = Settings();
    const id = 'editing.gridLines';
    final e = settingEntry(id)!;
    await tester.pumpWidget(MaterialApp(
      theme: Neon.theme(),
      home: Scaffold(
          body: SettingsSectionBody(section: e.section, deps: SettingsDeps(settings: s), highlight: id)),
    ));
    final row = find.byKey(const ValueKey('setting-$id'));
    double alpha() => (tester.widget<DecoratedBox>(find.descendant(of: row, matching: find.byType(DecoratedBox)).first)
            .decoration as BoxDecoration)
        .color!
        .a;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(alpha(), greaterThan(0), reason: 'the first flash');
    await tester.pumpAndSettle();
    expect(alpha(), 0);
    // Scroll away, fold the group and open it again: the row is built anew but neither flashes nor pulls the page.
    final page = tester.state<ScrollableState>(find
        .descendant(of: find.byKey(ValueKey('section-page-${e.section.name}')), matching: find.byType(Scrollable))
        .first).position;
    page.jumpTo(0);
    await tester.pump();
    final heading = find.byKey(ValueKey('group-${e.card.name}'));
    await tester.ensureVisible(heading);
    await tester.pumpAndSettle();
    await tester.tap(heading);
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    final at = page.pixels;
    await tester.tap(heading);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(alpha(), 0, reason: 'no second flash');
    await tester.pumpAndSettle();
    expect(page.pixels, at, reason: 'no second jump');
  });

  testWidgets('every search hit in a folded group opens the group, scrolled to the row', (tester) async {
    for (final e in settingEntries.where((e) => e.card.folded && e.searchable && settingAvailable(e))) {
      await tester.pumpWidget(MaterialApp(
        theme: Neon.theme(),
        home: Scaffold(
            body: SettingsSectionBody(
                key: ValueKey(e.id), section: e.section, deps: SettingsDeps(settings: Settings()), highlight: e.id)),
      ));
      await tester.pumpAndSettle();
      final row = find.byKey(ValueKey('setting-${e.id}'));
      expect(find.descendant(of: find.byKey(ValueKey('fold-${e.card.name}')), matching: row), findsOneWidget,
          reason: e.id);
      final rect = tester.getRect(row);
      expect(rect.top, greaterThanOrEqualTo(0), reason: e.id);
      expect(rect.top, lessThan(600), reason: '${e.id} scrolled into view');
    }
  });

  testWidgets('a group folds and opens from its heading, animated, and stays folded across a restart', (tester) async {
    final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('caw_settings_folds')))!;
    addTearDown(() => dir.deleteSync(recursive: true));
    final s = (await tester.runAsync(() => Settings.open(base: dir)))!;
    await _pump(tester, s, initial: SettingsSection.roll);
    await _openSection(tester, SettingsSection.roll);
    expect(find.byKey(const ValueKey('fold-drawing')), findsOneWidget);
    expect(find.byKey(const ValueKey('fold-rollView')), findsNothing, reason: 'Sizes and labels starts folded');
    await tester.tap(find.byKey(const ValueKey('group-drawing')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    // Part way: the rows are going, not gone at once.
    final mid = tester.getSize(find.byKey(const ValueKey('card-drawing'))).height;
    await tester.pumpAndSettle();
    final shut = tester.getSize(find.byKey(const ValueKey('card-drawing'))).height;
    expect(mid, greaterThan(shut), reason: 'animated through the motion tokens');
    expect(find.byKey(const ValueKey('fold-drawing')), findsNothing);
    expect(find.byKey(const ValueKey('setting-editing.tool')), findsNothing);
    expect(find.descendant(of: find.byKey(const ValueKey('group-drawing')), matching: find.text('6 settings')),
        findsOneWidget, reason: 'a folded group says how much it holds');
    expect(shut, greaterThanOrEqualTo(48));
    await tester.ensureVisible(find.byKey(const ValueKey('group-rollView')));
    await tester.tap(find.byKey(const ValueKey('group-rollView')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('fold-rollView')), findsOneWidget);
    // The heading's own save writes the file; let its real I/O finish (the test's clock is fake).
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    // A restart: the settings read back from the file.
    final back = (await tester.runAsync(() => Settings.open(base: dir)))!;
    expect(back.settingsFolds, {'drawing': true, 'rollView': false});
    await tester.pumpWidget(const SizedBox());
    await _pump(tester, back, initial: SettingsSection.roll);
    await _openSection(tester, SettingsSection.roll);
    expect(find.byKey(const ValueKey('fold-drawing')), findsNothing, reason: 'still folded');
    expect(find.byKey(const ValueKey('fold-rollView'), skipOffstage: false), findsOneWidget, reason: 'still open');
  });

  test('settings saved before the regrouping load unchanged: no key moved, folds at their defaults', () async {
    final dir = await Directory.systemTemp.createTemp('caw_settings_old');
    addTearDown(() => dir.deleteSync(recursive: true));
    final first = await Settings.open(base: dir);
    // settings.json exactly as origin/Main (9ac43f2, before the regrouping) wrote it, frozen here: Settings() with
    // follow off, grid 8, click 0.5, the Fixed curve at 0.6, glow 0.7, haptics 0.3, tab width 2 and MIDI export.
    final written =
    r'{"theme":"Raven","theme_families":2,"theme_mode":"dark","density":"compact","live_update":true,"live_delay_ms":400,'
    r'"swap_timing":"now","performance_mode":"balanced","light_mode":false,"buffer_tuning":true,"buffer_tuning_on":true,'
    r'"tuned_buffer_frames":{},"frame_rate":0,"vim_code":false,"vim_keys":false,"motion":"full","edit_motion_style":"subtle",'
    r'"motion_feel":"normal,smooth,standard,standard","haptic_feel":"","clip_corner":"rounded","corners":"cut",'
    r'"clip_fill":"standard","edit_motion_kinds":["notes","clips","tracks","lengths","panels"],"ui_font":"system",'
    r'"text_scale":1.0,"roundness":1.0,"glow_strength":1.0,"haptics":true,"knob_sideways":true,"full_startup_animation":true,'
    r'"haptic_strength":0.3,"layout_mode":"auto","focus_panel_share":0.6666666666666666,"glass":true,"quick_actions":false,'
    r'"background_hint_off":false,"track_gap":6.0,"meter_fall":96.0,"long_press_menu":"list","glass_blur":true,'
    r'"dock_layouts":{},"reactive_glow":0.7,"export_profiles":[],"export_history":[],"roll":{"row_height":16.0,'
    r'"velocity_lane":56.0,"chance_lane":40.0,"grid_strength":1.0,"key_labels":"octaves","grab":12.0,"empty_drag":"scroll",'
    r'"hold_ms":500,"value_grid":"eighth","hear_notes":true},"editor":{"key_row":["t",">>","<<","&","|","^",'
    r'"%","(",")","?",":","~","*","+","-","/","=","255","let ","param "],"solo_button":true,"scope":true,"bar_on_top":false},'
    r'"metronome":"recording","count_in_bars":1,"automation_mode":"touch","sound_quality":"normal","audio_buffer":"auto",'
    r'"settings_version":2,"audio_device":"","audio_device_id":"","sample_rate":48000,"buffer_frames":0,"exclusive_audio":false,'
    r'"midi_device":"","midi_channel":0,"velocity_curve":"fixed","midi_fixed_velocity":0.6,"midi_thru":true,'
    r'"midi_closed":[],"midi_mpe":false,"midi_bend_range":2,"keys_velocity":0.0,"keys_octave":3,"click_sound":"classic",'
    r'"click_volume":0.5,"pre_roll_bars":0,"record_offset_ms":0.0,"midi_record_mode":"takes","roll_grid":8,'
    r'"roll_snap":true,"roll_tool":"draw","roll_note_steps":0.0,"follow_playhead":false,"follow_resume":2.5,'
    r'"follow_smooth":false,"wheel_zooms":false,"confirm_delete":false,"code_font_size":15.0,"code_tab_width":2,'
    r'"code_line_numbers":true,"code_wrap":false,"autosave_ms":500,"restore_points_kept":20,"new_project_bpm":140.0,'
    r'"new_project_beats_per_bar":4,"new_project_template":"","generated_project_names":true,"export_kind":"midi",'
    r'"export_sample_rate":48000,"export_float32":false,"export_seconds":8.0,"export_naming":"detailed","pause_on_unplug":true,'
    r'"silence_notifications":false,"safety_limiter":true,"play_ahead":true,"auto_gain_new_devices":false,'
    r'"keep_awake":"playing","new_track_monitor":"auto","new_track_instrument":"org.caw.synth.flagship","track_colors":"cycle",'
    r'"track_naming":"numbered","remember_zoom":true,"left_handed":false}';
    final json = jsonDecode(written) as Map<String, dynamic>;
    expect(json.containsKey('settings_folds'), isFalse);
    await File('${first.dir!.path}${Platform.pathSeparator}settings.json').writeAsString(written);
    final back = await Settings.open(base: dir);
    // Every key and value comes back as it was, and nothing new is written until a group is folded.
    expect(back.toJson(), json);
    expect(back.followPlayhead, isFalse);
    expect(back.rollGrid, 8);
    expect(back.clickVolume, 0.5);
    expect(back.velocityCurve, VelocityCurve.fixed);
    expect(back.midiFixedVelocity, 0.6);
    expect(back.codeTabWidth, 2);
    expect(back.exportKind, 'midi');
    expect(back.settingsFolds, isEmpty);
    expect(back.settingsGroupFolded('drawing'), isFalse);
    expect(back.settingsGroupFolded('rollView', byDefault: SettingsCard.rollView.folded), isTrue);
    // A damaged fold entry is skipped, not fatal.
    back.fromJson({'settings_folds': {'drawing': true, 'x': 'no', 'y' * 80: true}});
    expect(back.settingsFolds, {'drawing': true});
  });

  testWidgets('a phone opens search first: the search box on top, then the sections, nothing else open',
      (tester) async {
    await _pump(tester, Settings(), size: const Size(360, 800));
    final search = find.byKey(const ValueKey('settings-search'));
    expect(search, findsOneWidget);
    expect(tester.getSize(search).height, greaterThanOrEqualTo(48));
    expect(find.text('Search settings'), findsOneWidget);
    final first = find.byKey(ValueKey('section-${SettingsSection.values.first.name}'));
    expect(tester.getRect(search).bottom, lessThanOrEqualTo(tester.getRect(first).top));
    expect(tester.getRect(search).top, lessThan(56 + 24), reason: 'right under the app bar');
    expect(find.byType(SettingsSectionBody), findsNothing, reason: 'no section opens by itself');
  });

  testWidgets('About shows the version with the owner\'s open-alpha line, as the startup screen does', (tester) async {
    await _pump(tester, Settings());
    await _openSection(tester, SettingsSection.about);
    expect(find.textContaining('v$appVersion · $openAlphaNotice'), findsOneWidget);
  });

  test('search finds settings by title, description and keyword, grouped by section', () {
    final latency = searchSettings('latency');
    expect(latency[SettingsSection.audio]!.map((e) => e.id), containsAll(['audio.buffer', 'audio.exclusive']));
    expect(latency[SettingsSection.recording]!.map((e) => e.id), containsAll(['recording.offset', 'audio.latencyOffset']));
    expect(searchSettings('autoscroll')[SettingsSection.arrange]!.single.id, 'editing.follow');
    expect(searchSettings('vibration').keys, [SettingsSection.look]);
    expect(searchSettings('click volume')[SettingsSection.recording]!.single.id, 'recording.clickVolume');
    expect(searchSettings('headphones unplug')[SettingsSection.audio]!.single.id, 'audio.pauseOnUnplug');
    expect(searchSettings('nothing like this'), isEmpty);
  });

  testWidgets('desktop: the list with search at its top and a page side by side; a result switches the page',
      (tester) async {
    final s = Settings();
    await _pump(tester, s, size: const Size(1280, 800));
    expect(find.byKey(const ValueKey('section-audio')), findsOneWidget);
    expect(find.byKey(const ValueKey('section-page-audio')), findsOneWidget);
    final search = find.byKey(const ValueKey('settings-search'));
    expect(tester.getRect(search).right, lessThan(400), reason: 'at the top of the list on the left');
    expect(tester.getRect(search).bottom, lessThanOrEqualTo(tester.getRect(find.byKey(const ValueKey('section-audio'))).top));
    await tester.ensureVisible(find.byKey(const ValueKey('section-projects')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('section-projects')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('section-page-projects')), findsOneWidget);
    expect(find.byKey(const ValueKey('section-projects')), findsOneWidget, reason: 'the list stays');
    await tester.enterText(search, 'tab width');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('result-code.tabWidth')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('section-page-code')), findsOneWidget);
    expect(find.byKey(const ValueKey('setting-code.tabWidth')), findsOneWidget);
  });

  testWidgets('a row\'s control changes its setting and the list summary follows', (tester) async {
    final s = Settings();
    await _pump(tester, s);
    await _openSection(tester, SettingsSection.arrange);
    expect(s.followPlayhead, isTrue);
    await tester.tap(find.byKey(const ValueKey('switch-editing.follow')));
    await tester.pumpAndSettle();
    expect(s.followPlayhead, isFalse);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text(SettingsSection.arrange.summary(s)), findsOneWidget);
    expect(SettingsSection.arrange.summary(s), contains('Stays put'));
  });

  test('SettingRow keys match the registry ids', () {
    expect(SettingRow(id: 'x', child: const SizedBox()).key, const ValueKey('setting-x'));
  });
}

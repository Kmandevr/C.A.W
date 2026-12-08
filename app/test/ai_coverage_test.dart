// What the AI connector can do of what the user can (owner, 2026-12-08: "pretty much anything that a user can do"):
// every action in lib/actions/catalogue.dart mapped to the AI tool that covers it, or to why it is not for the AI. A
// new catalogue action without an entry fails, so each one is decided when it is added.
import 'package:caw/actions/catalogue.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/project.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

// Why an action is not for the AI. Each starts "not for the AI".
const _screen = 'not for the AI: it moves focus, the cursor, a view or a menu on the user\'s screen';
const _transport = 'not for the AI: playing, recording and the playhead are the user\'s (caw_context reads them)';
const _app = 'not for the AI: the app\'s projects, file library and settings, outside the open project';
const _selection = 'not for the AI: the user\'s selection and clipboard (the AI names notes and clips itself)';
const _editor = 'not for the AI: the code editor\'s keys (caw_read_code and caw_write_pattern read and write the code)';
const _live = 'not for the AI: hearing or playing on the device itself (caw_analyse listens)';
const _undo = 'not for the AI: the user\'s own undo (the AI undoes its own edits with caw_undo_edit)';
const _video = 'not for the AI yet: no tool edits the music video (asked for: notes, clips, tempo, mix and automation)';
const _engine = 'not for the AI: the engine\'s overload guard on this device';
const _export = 'not for the AI: the Export page is the user\'s (caw_render renders for the AI)';

/// Every catalogue action: the tool that does it (a tool name, then optionally ": how"), or why it is not for the AI.
const Map<String, String> aiCoverage = {
  // Global.
  'transport.playstop': _transport, 'transport.stop': _transport, 'transport.record': _transport,
  'transport.automate': _transport, 'transport.toStart': _transport, 'transport.toProjectStart': _transport,
  'transport.tap': _live,
  'transport.tempoUp': 'caw_set_tempo', 'transport.tempoDown': 'caw_set_tempo', 'transport.tempoUpFine': 'caw_set_tempo',
  'transport.tempoDownFine': 'caw_set_tempo', 'transport.bpm': 'caw_set_tempo',
  'view.liveKeys': _screen, 'view.actions': _screen, 'view.keys': _screen, 'view.builder': _screen, 'view.files': _screen,
  'view.arranger': _screen, 'view.exporter': _screen, 'view.fullscreen': _screen,
  'edit.undo': _undo, 'edit.redo': _undo,
  'project.save': _app, 'project.new': _app, 'project.open': _app, 'project.duplicate': _app, 'project.rename': _app,
  'project.delete': _app,
  'mixer.masterUp': 'caw_apply_edit: a set of the project node\'s master field',
  'mixer.masterDown': 'caw_apply_edit: a set of the project node\'s master field',
  'engine.unmuteAll': _engine,
  'focus.next': _screen, 'focus.prev': _screen, 'focus.in': _screen, 'focus.out': _screen,
  'build.focus.explorer': _screen, 'build.focus.tabs': _screen, 'build.focus.editor': _screen, 'menu.open': _screen,
  'vim.commandLine': _editor, 'vim.repeat': _editor, 'vim.record': _editor, 'vim.replay': _editor,
  'vim.mode.normal': _editor, 'vim.mode.insert': _editor, 'vim.mode.visual': _editor,
  // Build.
  'builder.run': 'caw_write_pattern: what it writes plays at once',
  'builder.live.toggle': _app, 'builder.live.delay': _app, 'builder.swapTiming': _app,
  'builder.library': _editor, 'builder.complete': _editor, 'builder.jumpError': _editor,
  'builder.solo': _live,
  'builder.module.new': 'caw_write_pattern', 'builder.module.rename': 'caw_write_pattern',
  'builder.module.delete': 'caw_apply_edit: a delete of the pattern node',
  'builder.module.next': _screen, 'builder.module.prev': _screen, 'builder.pattern.text': _screen,
  // The piano roll.
  'roll.notes.later': 'caw_edit_notes', 'roll.notes.earlier': 'caw_edit_notes', 'roll.notes.up': 'caw_edit_notes',
  'roll.notes.down': 'caw_edit_notes', 'roll.notes.insert': 'caw_edit_notes', 'roll.select.copyafter': 'caw_edit_notes',
  'roll.notes.shorter': 'caw_edit_notes', 'roll.notes.longer': 'caw_edit_notes', 'roll.notes.invertUp': 'caw_edit_notes',
  'roll.notes.invertDown': 'caw_edit_notes', 'roll.notes.delete': 'caw_edit_notes', 'roll.edit.duplicate': 'caw_edit_notes',
  'roll.notes.quantize': 'caw_edit_notes', 'roll.notes.quantizeSheet': 'caw_edit_notes', 'roll.step.toggle': 'caw_edit_notes',
  'roll.step.rest': 'caw_edit_notes: notes start where it names', 'roll.vel.up': 'caw_edit_notes',
  'roll.vel.down': 'caw_edit_notes', 'roll.vel.upFine': 'caw_edit_notes', 'roll.vel.downFine': 'caw_edit_notes',
  'roll.vel.set': 'caw_edit_notes', 'roll.gen.humanize': 'caw_edit_notes', 'roll.gen.legato': 'caw_edit_notes',
  'roll.gen.reverse': 'caw_edit_notes',
  'roll.notes.split': 'caw_write_pattern: the notes as code', 'roll.notes.join': 'caw_write_pattern: the notes as code',
  'roll.prob.cycle': 'caw_write_pattern: a note\'s extras in its code', 'roll.ratchet.cycle': 'caw_write_pattern: a note\'s extras in its code',
  'roll.slide.toggle': 'caw_write_pattern: a note\'s extras in its code', 'roll.notes.extras': 'caw_write_pattern: a note\'s extras in its code',
  'roll.len.set': 'caw_write_pattern: the length line of its header',
  'roll.gen.euclid': 'caw_write_pattern', 'roll.gen.random': 'caw_write_pattern', 'roll.gen.arpeggiate': 'caw_write_pattern',
  'roll.gen.chordStamp': 'caw_write_pattern', 'roll.gen.connect': 'caw_write_pattern', 'roll.gen.tremolo': 'caw_write_pattern',
  'roll.gen.vibrato': 'caw_write_pattern', 'roll.gen.invertPitch': 'caw_write_pattern',
  'roll.key.set': 'caw_apply_edit: a set of the project node\'s key field',
  'roll.notes.audition': _live,
  'roll.cursor.up': _screen, 'roll.cursor.down': _screen, 'roll.cursor.left': _screen, 'roll.cursor.right': _screen,
  'roll.cursor.jumpUp': _screen, 'roll.cursor.jumpDown': _screen, 'roll.cursor.jumpLeft': _screen,
  'roll.cursor.jumpRight': _screen,
  'roll.select.all': _selection, 'roll.select.none': _selection, 'roll.select.next': _selection,
  'roll.select.prev': _selection, 'roll.select.addAtCursor': _selection, 'roll.edit.copy': _selection,
  'roll.edit.cut': _selection, 'roll.edit.paste': _selection,
  'roll.grid.div1': _screen, 'roll.grid.div2': _screen, 'roll.grid.div4': _screen, 'roll.grid.div8': _screen,
  'roll.grid.div16': _screen, 'roll.grid.div32': _screen, 'roll.grid.div64': _screen, 'roll.grid.div128': _screen,
  'roll.grid.set': _screen, 'roll.grid.menu': _screen, 'roll.grid.triplets': _screen, 'roll.grid.snap': _screen,
  'roll.grid.adaptive': _screen,
  'roll.tool.draw': _screen, 'roll.tool.select': _screen, 'roll.tool.curve': _screen, 'roll.tool.erase': _screen,
  'roll.tool.ratchet': _screen,
  'roll.view.switch': _screen, 'roll.view.zoomIn': _screen, 'roll.view.zoomOut': _screen, 'roll.view.fit': _screen,
  'roll.view.velocityLane': _screen, 'roll.view.extrasLanes': _screen,
  // Arrange.
  'arranger.layer.prev': _screen, 'arranger.layer.next': _screen, 'arranger.layer.menu': _screen,
  'arranger.pan.left': 'caw_set_track', 'arranger.pan.right': 'caw_set_track', 'arranger.vol.up': 'caw_set_track',
  'arranger.vol.down': 'caw_set_track', 'arranger.layer.mute': 'caw_set_track', 'arranger.layer.solo': 'caw_set_track',
  'arranger.layer.color': 'caw_set_track',
  'arranger.layer.shorter': 'caw_apply_edit: a set of the track\'s length_steps',
  'arranger.layer.longer': 'caw_apply_edit: a set of the track\'s length_steps',
  'arranger.layer.add': 'caw_add_track', 'arranger.layer.delete': 'caw_apply_edit: a delete of the track node',
  'arranger.layer.moveUp': 'caw_apply_edit: a move of the track node', 'arranger.layer.moveDown': 'caw_apply_edit: a move of the track node',
  'arranger.clip.split': 'caw_set_clip: trim it, then caw_place the rest',
  'arranger.clip.glue': 'caw_apply_edit: the clips deleted and one inserted (caw_write_pattern for the joined notes)',
  'arranger.clip.duplicate': 'caw_place: a clip of the same pattern',
  'arranger.clip.delete': 'caw_apply_edit: a delete of the clip node', 'arranger.clip.properties': 'caw_set_clip',
  'arranger.clip.copy': _selection, 'arranger.clip.cut': _selection, 'arranger.clip.paste': _selection,
  'arranger.clip.selectAll': _selection, 'arranger.clip.selectNone': _selection, 'arranger.clip.selectMode': _selection,
  'arranger.loop.toggle': 'caw_apply_edit: a set of the project node\'s loop range fields',
  'arranger.marker.add': 'caw_apply_edit: a set of the project node\'s markers',
  'arranger.region.add': 'caw_apply_edit: a set of the project node\'s sections (regions)',
  'arranger.take.next': 'caw_apply_edit: a set of the clip\'s pattern to one of its takes',
  'arranger.take.prev': 'caw_apply_edit: a set of the clip\'s pattern to one of its takes',
  'arranger.zoom.fit': _screen, 'arranger.zoom.selection': _screen, 'arranger.view.start': _screen,
  'arranger.marker.next': _transport, 'arranger.marker.prev': _transport, 'arranger.marker.go1': _transport,
  'arranger.marker.go2': _transport, 'arranger.marker.go3': _transport, 'arranger.marker.go4': _transport,
  'arranger.marker.go5': _transport, 'arranger.marker.go6': _transport, 'arranger.marker.go7': _transport,
  'arranger.marker.go8': _transport, 'arranger.marker.go9': _transport, 'arranger.marker.go10': _transport,
  'arranger.marker.list': _screen,
  // Export.
  'export.now': 'caw_render', 'export.kind.next': _export, 'export.cancel': _export,
  // The code editor.
  'code.vim.left': _editor, 'code.vim.right': _editor, 'code.vim.up': _editor, 'code.vim.down': _editor,
  'code.vim.wordBack': _editor, 'code.vim.wordForward': _editor, 'code.vim.lineStart': _editor, 'code.vim.lineEnd': _editor,
  'code.vim.halfPageUp': _editor, 'code.vim.halfPageDown': _editor, 'code.vim.insert': _editor, 'code.vim.append': _editor,
  'code.vim.openLine': _editor, 'code.vim.deleteLine': _editor, 'code.vim.yankLine': _editor, 'code.vim.paste': _editor,
  'code.vim.changeWord': _editor, 'code.vim.changeInnerWord': _editor, 'code.vim.undo': _editor, 'code.vim.search': _editor,
  'code.vim.searchNext': _editor, 'code.vim.visual': _editor,
  'sections.prev': _screen, 'sections.next': _screen, 'sections.open': _screen,
  // Effects and devices.
  'fx.up': _screen, 'fx.down': _screen, 'fx.open': _screen,
  'fx.bypass': 'caw_apply_edit: a set of the device\'s bypass field', 'fx.duplicate': 'caw_add_device',
  'fx.delete': 'caw_apply_edit: a delete of the device node', 'fx.moveUp': 'caw_apply_edit: a move of the device node',
  'fx.moveDown': 'caw_apply_edit: a move of the device node', 'fx.add': 'caw_add_device',
  'video.add': _video, 'video.split': _video, 'video.duplicate': _video, 'video.delete': _video, 'video.undo': _video,
  'video.redo': _video, 'video.nudgeLeft': _video, 'video.nudgeRight': _video, 'video.previous': _video,
  'video.following': _video, 'video.autocut': _video, 'video.fullScreen': _video,
  'device.prev': _screen, 'device.next': _screen, 'device.inc': 'caw_set_parameter', 'device.dec': 'caw_set_parameter',
  'device.incFine': 'caw_set_parameter', 'device.decFine': 'caw_set_parameter', 'device.reset': 'caw_set_parameter',
  'device.type': 'caw_set_parameter',
  // The mixer.
  'mixer.left': _screen, 'mixer.right': _screen, 'mixer.up': _screen, 'mixer.down': _screen,
  'mixer.inc': 'caw_set_track: volume, pan and sends', 'mixer.dec': 'caw_set_track: volume, pan and sends',
  'mixer.reset': 'caw_set_track: volume, pan and sends', 'mixer.mute': 'caw_set_track', 'mixer.solo': 'caw_set_track',
  // Files, tabs, settings, pages and menus.
  'files.left': _screen, 'files.right': _screen, 'files.up': _screen, 'files.down': _screen, 'files.open': _app,
  'files.rename': _app, 'files.delete': _app,
  'tabs.prev': _screen, 'tabs.next': _screen, 'tabs.open': _screen, 'tabs.close': _screen,
  'settings.up': _app, 'settings.down': _app, 'settings.left': _app, 'settings.right': _app, 'settings.toggle': _app,
  'page.up': _screen, 'page.down': _screen, 'page.left': _screen, 'page.right': _screen, 'page.activate': _screen,
  'menu.item.up': _screen, 'menu.item.down': _screen, 'menu.item.choose': _screen, 'menu.item.close': _screen,
};

void main() {
  test('every catalogue action has an AI tool or a reason it is not for the AI, and no entry is stale', () {
    final ids = [for (final a in standardActions) a.id];
    final missing = [for (final id in ids) if (!aiCoverage.containsKey(id)) id];
    expect(missing, isEmpty, reason: 'Add each new action to aiCoverage in test/ai_coverage_test.dart: the AI tool that '
        'does it, or why it is not for the AI');
    expect([for (final id in aiCoverage.keys) if (!ids.contains(id)) id], isEmpty, reason: 'entries for no action');
  });

  test('each tool named exists, and each other entry says why it is not for the AI', () {
    final ws = AppAgentWorkspace(FakeAgentHost(ProjectDoc(id: 'p', name: 'P', layers: [])));
    final settings = ConnectorSettings();
    final tools = {
      for (final t in CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings),
          settings: () => settings).tools)
        t.name,
    };
    for (final MapEntry(:key, :value) in aiCoverage.entries) {
      if (value.startsWith('caw_')) {
        final tool = RegExp(r'^caw_[a-z_]+').stringMatch(value)!;
        expect(tools, contains(tool), reason: key);
      } else {
        expect(value, startsWith('not for the AI'), reason: key);
      }
    }
    // The plain edits the owner asked for are all reachable from the catalogue.
    expect(aiCoverage.values.where((v) => v.startsWith('caw_')).map((v) => RegExp(r'^caw_[a-z_]+').stringMatch(v)).toSet(),
        containsAll(['caw_edit_notes', 'caw_set_clip', 'caw_set_tempo', 'caw_set_track', 'caw_set_parameter']));
  });
}

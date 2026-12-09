// The control kit's one edit menu (owner, 2026-12-08): Cut, Copy, Paste, Duplicate, Delete, then the selection's tools.
import 'package:flutter/material.dart';

import '../../actions/actions.dart';
import '../../actions/keymap.dart';
import '../../actions/macro.dart';
import '../arrange/long_press_menu.dart';
import '../files/selection_bar.dart' show showUndoSnack;

/// The five commands every edit menu starts with, in their order.
enum EditCommand { cut, copy, paste, duplicate, delete }

/// One of the selection's own tools, under the five. A [danger] tool also offers Undo once it has run.
@immutable
class EditTool {
  const EditTool(this.label, this.icon, this.onSelected,
      {this.enabled = true, this.danger = false, this.checked = false, this.shortcut, this.hint});
  final String label;
  final IconData icon;
  final VoidCallback onSelected;
  final bool enabled, danger, checked;
  final String? shortcut;

  /// Why a disabled tool is disabled.
  final String? hint;
}

/// The one edit menu for notes, clips, tracks and devices: the same five commands in the same order everywhere
/// (a command with no callback is shown dimmed, e.g. Paste with an empty clipboard), a separator, then [tools].
/// Opened with [show]: a glass bottom sheet on a phone, a popover at the pointer on a wider screen
/// ([MenuLayout.sheetOrPopover]). Cut, Delete and a danger tool run, then show a toast with Undo when [onUndo] is
/// given.
@immutable
class EditMenu {
  const EditMenu({required this.selection, this.onCut, this.onCopy, this.onPaste, this.onDuplicate, this.onDelete,
    this.tools = const [], this.onUndo, this.shortcuts = defaultShortcuts});

  /// What is selected, as the menu's dim subtitle: "3 notes", "Clip 'Bass 2'".
  final String selection;
  final VoidCallback? onCut, onCopy, onPaste, onDuplicate, onDelete;
  final List<EditTool> tools;

  /// Undoes the last change; the toast after a destructive command offers it.
  final VoidCallback? onUndo;

  /// The keys shown beside the commands (a command left out shows none); [shortcutsFrom] reads a keymap's.
  final Map<EditCommand, String> shortcuts;

  /// The default keys of the edit actions in the catalogue (lib/actions/catalogue.dart).
  static const defaultShortcuts = {
    EditCommand.cut: 'Ctrl+X',
    EditCommand.copy: 'Ctrl+C',
    EditCommand.paste: 'Ctrl+V',
    EditCommand.duplicate: 'Ctrl+D',
    EditCommand.delete: 'Delete',
  };

  static const labels = {
    EditCommand.cut: 'Cut',
    EditCommand.copy: 'Copy',
    EditCommand.paste: 'Paste',
    EditCommand.duplicate: 'Duplicate',
    EditCommand.delete: 'Delete',
  };

  static const icons = {
    EditCommand.cut: Icons.content_cut,
    EditCommand.copy: Icons.content_copy,
    EditCommand.paste: Icons.content_paste,
    EditCommand.duplicate: Icons.copy_all_outlined,
    EditCommand.delete: Icons.delete_outline,
  };

  /// The keys [keymap] gives each command's action in [area] (action ids as in the catalogue, e.g.
  /// `arranger.clip.copy`): the first binding of each, so a rebound key shows as rebound.
  static Map<EditCommand, String> shortcutsFrom(Keymap keymap, Area area, Map<EditCommand, String> actionIds) => {
        for (final e in actionIds.entries)
          if (keymap.keysFor(area, ActionRef.action(e.value)) case [final first, ...]) e.key: first.format(),
      };

  VoidCallback? _callback(EditCommand c) => switch (c) {
        EditCommand.cut => onCut,
        EditCommand.copy => onCopy,
        EditCommand.paste => onPaste,
        EditCommand.duplicate => onDuplicate,
        EditCommand.delete => onDelete,
      };

  /// The menu's entries: the five commands, then the tools under a line. Each entry's value is its index.
  List<MenuAction<int>> get actions => [
        for (final c in EditCommand.values)
          MenuAction(c.index, labels[c]!, icons[c]!,
              enabled: _callback(c) != null, danger: c == EditCommand.delete, shortcut: shortcuts[c]),
        for (final (i, t) in tools.indexed)
          MenuAction(EditCommand.values.length + i, t.label, t.icon,
              enabled: t.enabled, danger: t.danger, checked: t.checked, shortcut: t.shortcut, hint: t.hint,
              divided: i == 0),
      ];

  /// Opens the menu at [at] (where the pointer or finger is) and runs the chosen entry once. [touch]: a finger
  /// opened it (by default whether a hold did).
  Future<void> show(BuildContext context, {required Offset at, bool? touch}) async {
    final v = await showLongPressMenu<int>(context, at: at, title: selection, actions: actions,
        layout: MenuLayout.sheetOrPopover, touch: touch);
    if (v == null) return;
    final commands = EditCommand.values.length;
    if (v < commands) {
      final c = EditCommand.values[v];
      final run = _callback(c);
      if (run == null) return;
      run();
      if (!context.mounted) return;
      if (c == EditCommand.cut) _undoToast(context, 'Cut $selection');
      if (c == EditCommand.delete) _undoToast(context, 'Deleted $selection');
    } else if (v - commands < tools.length) {
      final t = tools[v - commands];
      if (!t.enabled) return;
      t.onSelected();
      if (t.danger && context.mounted) _undoToast(context, '${t.label}: $selection');
    }
  }

  void _undoToast(BuildContext context, String message) {
    final undo = onUndo;
    if (undo == null) return;
    showUndoSnack(context, message, onUndo: undo, onGone: () {});
  }
}

/// Opens the one edit menu at [at]; see [EditMenu].
Future<void> showEditMenu(BuildContext context,
        {required Offset at, required String selection, VoidCallback? onCut, VoidCallback? onCopy,
        VoidCallback? onPaste, VoidCallback? onDuplicate, VoidCallback? onDelete, List<EditTool> tools = const [],
        VoidCallback? onUndo, Map<EditCommand, String> shortcuts = EditMenu.defaultShortcuts, bool? touch}) =>
    EditMenu(selection: selection, onCut: onCut, onCopy: onCopy, onPaste: onPaste, onDuplicate: onDuplicate,
            onDelete: onDelete, tools: tools, onUndo: onUndo, shortcuts: shortcuts)
        .show(context, at: at, touch: touch);

// The project menu's "Branches…" sheet (owner, 2026-12-09): the project's local branches with the open one marked,
// and New, Switch, Merge into main and Discard (with a confirm) for the one picked (project_branches.dart).
import 'package:flutter/material.dart';

import '../model/app_state.dart';
import '../model/project_branches.dart';
import 'glass.dart';
import 'kit/kit_button.dart';
import 'motion.dart';
import 'theme.dart';
import 'widgets.dart' show Heading;

Future<void> showBranchesSheet(BuildContext context, AppState state) => showGlassSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(c).height * 0.8),
        child: BranchesSheet(state: state),
      ),
    );

/// The open branch in one line ("Branches…").
String branchesSummary(AppState s) => s.currentBranch == mainBranch
    ? 'Try ideas on a copy, then merge or drop them'
    : 'On branch ${s.currentBranch}: merge it into main or drop it';

class BranchesSheet extends StatefulWidget {
  const BranchesSheet({super.key, required this.state});
  final AppState state;

  @override
  State<BranchesSheet> createState() => _BranchesSheetState();
}

class _BranchesSheetState extends State<BranchesSheet> {
  List<BranchInfo> _branches = const [];
  String? _picked, _message;
  bool _busy = false;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final all = await s.listBranches();
    if (!mounted) return;
    setState(() {
      _branches = all;
      if (_picked == null || all.every((b) => b.id != _picked)) _picked = all.firstWhere((b) => b.current).id;
    });
  }

  BranchInfo? get _pick => _branches.where((b) => b.id == _picked).firstOrNull;

  Future<void> _run(Future<String?> Function() action, String done) async {
    setState(() => _busy = true);
    final failure = await action();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _message = failure ?? done;
    });
    await _load();
  }

  Future<bool> _confirm(String title, String body, String yes) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(yes)),
          ],
        ),
      ) ??
      false;

  Future<void> _new() async {
    final c = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('New branch'),
        content: TextField(
          key: const ValueKey('branch-name'),
          controller: c,
          autofocus: true,
          maxLength: 32,
          decoration: const InputDecoration(hintText: 'e.g. darker chorus'),
          onSubmitted: (v) => Navigator.pop(d, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(d, c.text), child: const Text('Create')),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    await _run(() => s.createBranch(name), 'On branch ${name.trim()}: main is unchanged.');
  }

  Future<void> _merge(BranchInfo b) async {
    if (!await _confirm('Merge ${b.name} into main?', 'Main is kept as a restore point first. Where only one side '
        'changed a track, that side\'s version is kept; where both did, the branch\'s wins. One undo step.',
        'Merge') || !mounted) {
      return;
    }
    setState(() => _busy = true);
    final (merge, failure) = await s.mergeBranchIntoMain(b.name);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _message = failure ?? [
        'Merged into main${merge!.replaced ? '' : ' by track'}.',
        if (merge.conflicts.isNotEmpty) 'Changed on both sides, the branch\'s kept: ${merge.conflicts.join(', ')}.',
      ].join(' ');
    });
    await _load();
  }

  Future<void> _discard(BranchInfo b) async {
    if (!await _confirm('Discard ${b.name}?', 'Its changes are deleted${b.current ? ' and main opens' : ''}. This '
        'can\'t be undone.', 'Discard') || !mounted) {
      return;
    }
    await _run(() => s.discardBranch(b.name), 'Discarded ${b.name}.');
  }

  @override
  Widget build(BuildContext context) {
    final level = Motion.of(context);
    final pick = _pick;
    final blocked = s.branchBlocked;
    final can = !_busy && blocked == null;
    return SafeArea(
      child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
        const Heading('Branches'),
        const Text('Copies of this song on this device: try something on a branch, then merge it into main or drop it.',
            style: TextStyle(color: Neon.dim)),
        const SizedBox(height: 8),
        for (final b in _branches)
          AnimatedContainer(
            key: ValueKey('branch-${b.id}'),
            duration: Motion.fade(Motion.standard, level),
            decoration: BoxDecoration(
              color: b.id == _picked ? Neon.blue.withValues(alpha: 0.12) : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Material(type: MaterialType.transparency, child: ListTile(
              dense: true,
              leading: Icon(b.current ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                  color: b.current ? Neon.green : Neon.dim),
              title: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                  [if (b.current) 'Open', if (b.isMain) 'the song itself' else if (b.from != null) 'from ${b.from}']
                      .join(' · '),
                  style: const TextStyle(color: Neon.dim)),
              onTap: () => setState(() => _picked = b.id),
            )),
          ),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          KitButton(key: const ValueKey('branch-new'), label: 'New', icon: Icons.add, tone: KitTone.primary,
              onPressed: can ? _new : null),
          KitButton(key: const ValueKey('branch-switch'), label: 'Switch', icon: Icons.swap_horiz,
              onPressed: can && pick != null && !pick.current
                  ? () => _run(() => s.switchBranch(pick.name), 'On ${pick.name}.') : null),
          KitButton(key: const ValueKey('branch-merge'), label: 'Merge into main', icon: Icons.merge,
              onPressed: can && pick != null && !pick.isMain ? () => _merge(pick) : null),
          KitButton(key: const ValueKey('branch-discard'), label: 'Discard', icon: Icons.delete_outline,
              tone: KitTone.danger, onPressed: can && pick != null && !pick.isMain ? () => _discard(pick) : null),
        ]),
        AnimatedSwitcher(
          duration: Motion.fade(Motion.standard, level),
          child: Padding(
            key: ValueKey(blocked ?? _message),
            padding: const EdgeInsets.only(top: 12),
            child: Text(blocked ?? _message ?? '', style: const TextStyle(color: Neon.dim)),
          ),
        ),
      ]),
    );
  }
}

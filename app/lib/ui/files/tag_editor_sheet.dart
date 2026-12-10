// The effect browser's "Edit tags…" sheet: a device's own tags (hide or show them) and the user's (add, remove).
import 'package:flutter/material.dart';

import '../../model/plugin_tags.dart';
import '../glass.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';

/// Opens the tag editor for the device kept under [tagKey] in [tags], called [name]; [own] are the tags it comes with
/// (a built-in's common name, a plug-in's format tags), which can be hidden but not removed.
Future<void> showTagEditor(BuildContext context,
        {required PluginTags tags, required String tagKey, required String name, required List<String> own}) =>
    showGlassSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (c) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(c).bottom),
        child: TagEditorSheet(tags: tags, tagKey: tagKey, name: name, own: own),
      ),
    );

class TagEditorSheet extends StatefulWidget {
  const TagEditorSheet({super.key, required this.tags, required this.tagKey, required this.name, required this.own});
  final PluginTags tags;
  final String tagKey, name;
  final List<String> own;

  @override
  State<TagEditorSheet> createState() => _TagEditorSheetState();
}

class _TagEditorSheetState extends State<TagEditorSheet> {
  final _field = TextEditingController();
  final _focus = FocusNode(debugLabel: 'tag field');
  String? _error;

  PluginTags get tags => widget.tags;

  @override
  void dispose() {
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _add() {
    final result = tags.add(widget.tagKey, _field.text);
    if (result == TagAdd.empty) return;
    setState(() {
      _error = switch (result) {
        TagAdd.added || TagAdd.empty => null,
        TagAdd.duplicate => 'It has that tag already.',
        TagAdd.full => 'At most ${PluginTags.maxTags} tags.',
        TagAdd.noRoom => 'No room for more tags. Remove some from other devices first.',
      };
      if (result == TagAdd.added) _field.clear();
    });
    _focus.requestFocus();
  }

  void _hide(String tag, bool hide) {
    final ok = tags.setHidden(widget.tagKey, tag, hide);
    setState(() => _error = ok ? null : 'No room to hide more tags.');
  }

  @override
  Widget build(BuildContext context) {
    final level = Motion.usabilityOf(context);
    final hidden = tags.hiddenOf(widget.tagKey).map((t) => t.toLowerCase()).toSet();
    final mine = tags.userOf(widget.tagKey);
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.l, 0, Space.xs, Space.l),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Tags', style: TextStyle(fontSize: TypeScale.title, fontWeight: FontWeight.w700)),
              Text(widget.name, style: const TextStyle(fontSize: TypeScale.label, color: Neon.dim)),
            ]),
          ),
          KitIconButton(icon: Icons.close, tooltip: 'Close', onPressed: () => Navigator.of(context).maybePop()),
        ]),
        Padding(
          padding: const EdgeInsets.only(right: Space.m),
          child: AnimatedSize(
            duration: Motion.move(Motion.standard, level),
            alignment: Alignment.topCenter,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              if (widget.own.isNotEmpty) ...[
                const SizedBox(height: Space.m),
                const KitHeading('It comes with'),
                const SizedBox(height: Space.s),
                Wrap(spacing: Space.s, runSpacing: Space.s, children: [
                  for (final t in widget.own)
                    _Chip(
                      key: ValueKey('tag-own-$t'),
                      text: t,
                      dim: hidden.contains(t.toLowerCase()),
                      action: KitIconButton(
                        key: ValueKey('tag-hide-$t'),
                        icon: hidden.contains(t.toLowerCase()) ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        tooltip: hidden.contains(t.toLowerCase()) ? 'Show "$t" again' : 'Hide "$t"',
                        color: Neon.dim,
                        onPressed: () => _hide(t, !hidden.contains(t.toLowerCase())),
                      ),
                    ),
                ]),
              ],
              const SizedBox(height: Space.m),
              const KitHeading('Your tags'),
              const SizedBox(height: Space.s),
              if (mine.isEmpty)
                const Text('None yet. Search finds a device by every tag it has.',
                    key: ValueKey('tag-none'), style: TextStyle(fontSize: TypeScale.label, color: Neon.dim))
              else
                Wrap(spacing: Space.s, runSpacing: Space.s, children: [
                  for (final t in mine)
                    _Chip(
                      key: ValueKey('tag-mine-$t'),
                      text: t,
                      action: KitIconButton(
                        key: ValueKey('tag-remove-$t'),
                        icon: Icons.close,
                        tooltip: 'Remove "$t"',
                        color: Neon.dim,
                        onPressed: () => setState(() => tags.remove(widget.tagKey, t)),
                      ),
                    ),
                ]),
            ]),
          ),
        ),
        const SizedBox(height: Space.m),
        Padding(
          padding: const EdgeInsets.only(right: Space.m),
          child: Row(children: [
            Expanded(
              child: SizedBox(
                height: kitTarget,
                child: TextField(
                  key: const ValueKey('tag-add-field'),
                  controller: _field,
                  focusNode: _focus,
                  maxLength: PluginTags.maxLength,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _add(),
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  style: const TextStyle(fontSize: TypeScale.body),
                  decoration: InputDecoration(
                    hintText: 'Add a tag',
                    hintStyle: const TextStyle(color: Neon.dim, fontSize: TypeScale.body),
                    counterText: '',
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: Space.m, vertical: Space.m),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(Radii.s), borderSide: BorderSide(color: Neon.line)),
                    focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(Radii.s),
                        borderSide: BorderSide(color: Roles.accent.withValues(alpha: 0.7))),
                  ),
                ),
              ),
            ),
            const SizedBox(width: Space.s),
            KitButton(key: const ValueKey('tag-add'), label: 'Add', icon: Icons.add, onPressed: _add),
          ]),
        ),
        AnimatedSwitcher(
          duration: Motion.fade(Motion.small, level),
          child: _error == null
              ? const SizedBox.shrink()
              : Padding(
                  key: ValueKey(_error),
                  padding: const EdgeInsets.only(top: Space.xs),
                  child: Text(_error!, style: const TextStyle(fontSize: TypeScale.label, color: Roles.warning)),
                ),
        ),
      ]),
    );
  }
}

/// One tag with its button (hide, show or remove).
class _Chip extends StatelessWidget {
  const _Chip({super.key, required this.text, required this.action, this.dim = false});
  final String text;
  final Widget action;
  final bool dim;

  @override
  Widget build(BuildContext context) => AnimatedOpacity(
        opacity: dim ? 0.5 : 1,
        duration: Motion.fade(Motion.small, Motion.usabilityOf(context)),
        child: Container(
          padding: const EdgeInsets.only(left: Space.m),
          decoration: ShapeDecoration(shape: Corners.shape(Radii.m, extent: kitTarget, side: BorderSide(color: Neon.line))),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(text,
                style: TextStyle(
                    fontSize: TypeScale.label, decoration: dim ? TextDecoration.lineThrough : null, color: Neon.text)),
            action,
          ]),
        ),
      );
}

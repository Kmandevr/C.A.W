// Settings › AI › AI context (owner, 2026-12-08, minimal): About me, Persona, Your AI notes and the context files in one
// list, with new, import (.md or .txt through the system picker), rename and remove, and a plain full-screen editor
// with Save, Cancel and the size cap.
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/mcp.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../model/ai/ai_context_store.dart';
import '../kit/controls.dart';
import '../motion.dart';
import '../panel_motion.dart';
import '../theme.dart';
import '../tokens.dart';

/// The system picker the import uses, for tests to replace: a .md or .txt file's name and text, or null.
Future<(String, String)?> Function() pickContextFile = () async {
  final f = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: const ['md', 'txt']);
  if (f == null) return null;
  final path = f.xFile.path;
  final bytes = path.isNotEmpty && await File(path).exists() ? await File(path).readAsBytes() : await f.xFile.readAsBytes();
  return (f.name, utf8.decode(bytes, allowMalformed: true));
};

/// What the user sees each kind as.
String _subtitle(ContextEntry e) => switch (e.kind) {
      ContextKind.aboutMe => 'Who you are: the AI reads it, never writes it',
      ContextKind.persona => 'How the AI should behave with you: it reads it, never writes it',
      ContextKind.userNotes => 'What AIs learnt about how you make music: they write it, you can edit it',
      ContextKind.file => e.firstLine.isEmpty ? '${e.bytes} bytes' : e.firstLine,
    };

class AiContextPage extends StatefulWidget {
  const AiContextPage({super.key, required this.store});
  final AiContextStore store;

  @override
  State<AiContextPage> createState() => _AiContextPageState();
}

class _AiContextPageState extends State<AiContextPage> {
  late Future<List<ContextEntry>> _entries = widget.store.list();

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_reload);
  }

  @override
  void dispose() {
    widget.store.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (mounted) setState(() { _entries = widget.store.list(); });
  }

  void _say(String text) => ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  Future<String?> _askName(String title, String initial) async {
    var value = initial;
    final r = await showDialog<String>(
      context: context,
      animationStyle: dialogAnimation(context),
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          key: const ValueKey('ai-context-name'),
          initialValue: initial,
          autofocus: true,
          maxLength: 64,
          decoration: const InputDecoration(labelText: 'Name', helperText: 'Ends .md or .txt'),
          onChanged: (v) => value = v,
          onFieldSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          KitButton(label: 'Cancel', onPressed: () => Navigator.pop(context)),
          KitButton(key: const ValueKey('ai-context-name-ok'), label: 'OK', tone: KitTone.primary,
              onPressed: () => Navigator.pop(context, value.trim())),
        ],
      ),
    );
    if (r == null || r.isEmpty) return null;
    return r.endsWith('.md') || r.endsWith('.txt') ? r : '$r.md';
  }

  Future<void> _open(String name, ContextKind kind) async {
    final text = await widget.store.read(name) ?? '';
    if (!mounted) return;
    await Navigator.of(context).push(panelRoute<void>(context,
        (_) => AiContextEditor(store: widget.store, name: name, kind: kind, initial: text)));
  }

  Future<void> _new(List<ContextEntry> entries) async {
    final name = await _askName('New context file', '');
    if (name == null || !mounted) return;
    if (entries.any((e) => e.name == name)) return _say('$name already exists');
    try {
      await widget.store.write(name, '');
    } on ArgumentError catch (e) {
      return _say('${e.message}');
    }
    await _open(name, ContextKind.file);
  }

  Future<void> _import(List<ContextEntry> entries) async {
    final picked = await pickContextFile();
    if (picked == null || !mounted) return;
    final (name, text) = picked;
    if (entries.any((e) => e.name == name)) return _say('$name already exists: rename or remove it first');
    try {
      await widget.store.write(name, text);
      _say('Imported $name');
    } on ArgumentError catch (e) {
      _say('${e.message}');
    }
  }

  Future<void> _rename(ContextEntry e) async {
    final to = await _askName('Rename', e.name);
    if (to == null || to == e.name) return;
    try {
      await widget.store.rename(e.name, to);
    } on ArgumentError catch (x) {
      _say('${x.message}');
    }
  }

  Future<void> _remove(ContextEntry e) async {
    final ok = await showDialog<bool>(
      context: context,
      animationStyle: dialogAnimation(context),
      builder: (context) => AlertDialog(
        title: Text('Remove ${e.name}?'),
        content: const Text('AIs will no longer see it.'),
        actions: [
          KitButton(label: 'Cancel', onPressed: () => Navigator.pop(context, false)),
          KitButton(key: const ValueKey('ai-context-remove-ok'), label: 'Remove', tone: KitTone.danger,
              onPressed: () => Navigator.pop(context, true)),
        ],
      ),
    );
    if (ok == true) await widget.store.remove(e.name);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('AI context'), backgroundColor: Neon.panel),
        body: SafeArea(
          top: false,
          child: FutureBuilder<List<ContextEntry>>(
            future: _entries,
            builder: (context, snap) {
              final entries = snap.data ?? const <ContextEntry>[];
              final files = entries.where((e) => e.kind == ContextKind.file).length;
              return AnimatedSwitcher(
                duration: Motion.fade(Motion.standard, Motion.of(context)),
                child: ListView(
                  key: ValueKey(snap.hasData),
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 32),
                  children: [
                    const KitNote('Kept on this device only and never sent with telemetry or feedback. Any AI you let '
                        'in reads all of it.', color: Neon.dim),
                    KitCard(
                      children: [
                        for (final e in entries)
                          KitRow(
                            key: ValueKey('ai-context-${e.name}'),
                            icon: switch (e.kind) {
                              ContextKind.aboutMe => Icons.person_outline,
                              ContextKind.persona => Icons.theater_comedy_outlined,
                              ContextKind.userNotes => Icons.auto_stories_outlined,
                              ContextKind.file => Icons.description_outlined,
                            },
                            title: e.kind == ContextKind.file ? e.name : e.kind.title,
                            subtitle: _subtitle(e),
                            onTap: () => _open(e.name, e.kind),
                            trailing: e.kind != ContextKind.file
                                ? null
                                : Row(mainAxisSize: MainAxisSize.min, children: [
                                    KitIconButton(key: ValueKey('ai-context-rename-${e.name}'), icon: Icons.edit_outlined,
                                        tooltip: 'Rename', onPressed: () => _rename(e)),
                                    KitIconButton(key: ValueKey('ai-context-remove-${e.name}'), icon: Icons.close,
                                        tooltip: 'Remove', color: Neon.pink, onPressed: () => _remove(e)),
                                  ]),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      KitButton(key: const ValueKey('ai-context-new'), label: 'New file', icon: Icons.add,
                          onPressed: files >= ContextLimits.files ? null : () => _new(entries)),
                      KitButton(key: const ValueKey('ai-context-import'), label: 'Import', icon: Icons.file_open_outlined,
                          onPressed: files >= ContextLimits.files ? null : () => _import(entries)),
                    ]),
                    const SizedBox(height: 4),
                    Text('$files of ${ContextLimits.files} files, .md or .txt, up to ${ContextLimits.fileBytes ~/ 1024} KB each',
                        style: const TextStyle(fontSize: 12, color: Neon.dim)),
                  ],
                ),
              );
            },
          ),
        ),
      );
}

/// A plain full-screen editor for one context file, with its size against the cap.
class AiContextEditor extends StatefulWidget {
  const AiContextEditor({super.key, required this.store, required this.name, required this.kind, required this.initial});
  final AiContextStore store;
  final String name;
  final ContextKind kind;
  final String initial;

  @override
  State<AiContextEditor> createState() => _AiContextEditorState();
}

class _AiContextEditorState extends State<AiContextEditor> {
  late final _text = TextEditingController(text: widget.initial);
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    try {
      await widget.store.write(widget.name, _text.text);
      if (mounted) Navigator.of(context).pop();
    } on ArgumentError catch (e) {
      setState(() => _error = '${e.message}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = utf8.encode(_text.text).length, cap = widget.kind.maxBytes;
    final over = bytes > cap;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.kind == ContextKind.file ? widget.name : widget.kind.title),
        backgroundColor: Neon.panel,
      ),
      body: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(
              child: TextField(
                key: const ValueKey('ai-context-text'),
                controller: _text,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                keyboardType: TextInputType.multiline,
                style: const TextStyle(fontSize: 14),
                decoration: const InputDecoration(border: OutlineInputBorder()),
                onChanged: (_) => setState(() => _error = null),
              ),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: Text(
                  _error ?? '$bytes of $cap bytes',
                  key: const ValueKey('ai-context-size'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: over || _error != null ? Roles.danger : Neon.dim),
                ),
              ),
              KitButton(key: const ValueKey('ai-context-cancel'), label: 'Cancel', onPressed: () => Navigator.of(context).pop()),
              const SizedBox(width: 8),
              KitButton(key: const ValueKey('ai-context-save'), label: 'Save', tone: KitTone.primary,
                  onPressed: over ? null : _save),
            ]),
          ]),
        ),
      ),
    );
  }
}

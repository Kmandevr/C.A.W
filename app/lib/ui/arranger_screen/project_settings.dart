// Arrange's project settings sheet: Tempo and timing (a row opening its panel), length, key, seed, master level, loop
// crossfades and the AI note.
import 'package:flutter/material.dart';

import '../../model/app_state.dart';
import '../../model/project.dart' show ProjectDoc;
import '../theme.dart';
import '../frame/tempo_panel.dart' show TempoSettingsRow;
import '../widgets.dart';
import '../volume_fader.dart';

class ProjectSettingsSheet extends StatefulWidget {
  const ProjectSettingsSheet({super.key, required this.state});
  final AppState state;

  @override
  State<ProjectSettingsSheet> createState() => _ProjectSettingsState();
}

class _ProjectSettingsState extends State<ProjectSettingsSheet> {
  late final TextEditingController _seed;
  late int _syncedSeed;

  static const keys = [
    'C major', 'C minor', 'C# minor', 'D major', 'D minor', 'Eb major', 'E minor', 'F major', 'F minor', //
    'F# minor', 'G major', 'G minor', 'A major', 'A minor', 'Bb major', 'B minor', 'None',
  ];

  @override
  void initState() {
    super.initState();
    _syncedSeed = widget.state.project.seed;
    _seed = TextEditingController(text: _syncedSeed.toRadixString(16));
  }

  @override
  void didUpdateWidget(covariant ProjectSettingsSheet old) {
    super.didUpdateWidget(old);
    // Re-sync only when the project's seed changed (Enter, undo, another project). Comparing against the
    // typed text instead would put the old seed back on every rebuild while it is being edited (#20).
    final seed = widget.state.project.seed;
    if (seed == _syncedSeed) return;
    _syncedSeed = seed;
    _seed.text = seed.toRadixString(16);
  }

  @override
  void dispose() {
    _seed.dispose();
    super.dispose();
  }

  /// The AI note, as text the user can read and change (an undoable project edit).
  Future<void> _editAiNote(BuildContext context) async {
    final s = widget.state;
    final saved = await showDialog<String>(context: context, builder: (c) => _AiNoteDialog(s.project.aiNote ?? ''));
    if (saved == null || saved == (s.project.aiNote ?? '')) return;
    s.editProject((p) => p.aiNote = saved.trim().isEmpty ? null : saved);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final p = s.project;
    return NeonPanel(
      color: Neon.blue,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // The tempo, signature and swing are set in one place: Tempo and timing (frame/tempo_panel.dart).
        TempoSettingsRow(state: s),
        const SizedBox(height: 10),
        Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
          _Labeled(
            'Length',
            BarsField(value: p.loopBars, max: p.maxLoopBars, title: 'Shortest song length',
              onChanged: (v) => s.editProject((p) => p.loopBars = v)),
          ),
          _Labeled(
            'Key',
            DropdownButton<String>(
              value: keys.contains(p.key) ? p.key : 'None',
              items: [for (final k in keys) DropdownMenuItem(value: k, child: Text(k))],
              onChanged: (v) => s.editProject((p) => p.key = v!),
            ),
          ),
          _Labeled(
            'Seed',
            SizedBox(
              width: 92,
              child: TextField(
                controller: _seed,
                style: Neon.code(size: 14),
                decoration: const InputDecoration(prefixText: '0x'),
                onSubmitted: (v) {
                  final n = int.tryParse(v, radix: 16);
                  if (n != null && n >= 0 && n <= 0xFFFFFFFF) s.editProject((p) => p.seed = n);
                },
              ),
            ),
          ),
          Text('${p.songSeconds.toStringAsFixed(2)} s song', style: const TextStyle(color: Neon.dim)),
        ]),
        Row(children: [
          const SizedBox(width: 56, child: Text('Master', style: TextStyle(color: Neon.dim))),
          Expanded(
            child: ValueListenableBuilder<int>(
              valueListenable: s.masterValueTick,
              builder: (context, _, _) => Row(children: [
                Expanded(child: SizedBox(height: 36, child: VolumeFader(value: s.project.master, vertical: false,
                  color: Neon.blue, label: 'Master level', onChanged: s.setMaster))),
                SizedBox(width: 56, child: Text(VolumeTaper.label(s.project.master), textAlign: TextAlign.right,
                  style: Neon.code(size: 10, color: Neon.dim))),
              ]),
            ),
          ),
          SizedBox(width: 120, child: PeakMeter(state: s, read: () => s.audibleMeters.peakL, readRight: () => s.audibleMeters.peakR, color: Neon.blue)),
        ]),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          activeThumbColor: Neon.blue,
          title: const Text('Crossfade loop seams'),
          subtitle: const Text('3 ms blend where a layer restarts', style: TextStyle(color: Neon.dim)),
          value: p.seamCrossfade,
          onChanged: (v) => s.editProject((p) => p.seamCrossfade = v),
        ),
        ListTile(
          key: const ValueKey('project-ai-note'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('AI note'),
          subtitle: Text(p.aiNote ?? 'What a connected AI learns about this song and your style',
              maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Neon.dim)),
          trailing: const Icon(Icons.edit_note, color: Neon.dim),
          onTap: () => _editAiNote(context),
        ),
      ]),
    );
  }
}

class _Labeled extends StatelessWidget {
  const _Labeled(this.label, this.child);
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        Text('$label ', style: const TextStyle(color: Neon.dim)),
        child,
      ]);
}

class _AiNoteDialog extends StatefulWidget {
  const _AiNoteDialog(this.note);
  final String note;

  @override
  State<_AiNoteDialog> createState() => _AiNoteDialogState();
}

class _AiNoteDialogState extends State<_AiNoteDialog> {
  late final _text = TextEditingController(text: widget.note);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('AI note'),
        content: TextField(
          key: const ValueKey('project-ai-note-field'),
          controller: _text,
          autofocus: true,
          minLines: 4,
          maxLines: 12,
          maxLength: ProjectDoc.maxAiNoteChars,
          decoration: const InputDecoration(hintText: 'Every AI you connect reads this first'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, _text.text), child: const Text('Save')),
        ],
      );
}

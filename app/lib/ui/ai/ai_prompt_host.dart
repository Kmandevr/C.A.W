// Puts the AI's permission prompt over the whole app (owner, 2026-12-08): whenever a request waits, its bottom sheet
// rises over whatever screen is in front, one at a time, oldest first, while the music keeps playing. A sheet swiped
// away puts that request off: it stays waiting in the AI helper sheet, and the next one shows.
import 'package:caw_collab/mcp.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../../model/ai/ai_connector.dart';
import 'ai_permission_sheet.dart';

class AiPromptHost extends StatefulWidget {
  const AiPromptHost({super.key, required this.connector, required this.child});

  /// The app's connector, once it has loaded ([AiApp.current]).
  final ValueListenable<AiConnector?> connector;
  final Widget child;

  @override
  State<AiPromptHost> createState() => _AiPromptHostState();
}

class _AiPromptHostState extends State<AiPromptHost> {
  AiConnector? _c;
  String? _showing;

  /// Requests the user swiped away: not shown again by themselves.
  final _putOff = <String>{};

  @override
  void initState() {
    super.initState();
    widget.connector.addListener(_attach);
    _attach();
  }

  @override
  void didUpdateWidget(AiPromptHost old) {
    super.didUpdateWidget(old);
    if (old.connector != widget.connector) {
      old.connector.removeListener(_attach);
      widget.connector.addListener(_attach);
      _attach();
    }
  }

  @override
  void dispose() {
    widget.connector.removeListener(_attach);
    _c?.removeListener(_check);
    super.dispose();
  }

  void _attach() {
    final c = widget.connector.value;
    if (c == _c) return;
    _c?.removeListener(_check);
    _c = c?..addListener(_check);
    _check();
  }

  void _check() {
    if (_showing != null || !mounted) return;
    final c = _c;
    if (c == null) return;
    final pending = c.pending;
    _putOff.removeWhere((id) => !pending.any((r) => r.id == id));
    final next = pending.where((r) => !_putOff.contains(r.id)).firstOrNull;
    if (next == null) return;
    _showing = next.id;
    // After a frame (asked for here: a request over the network comes while nothing else draws), as the change may
    // come while the tree is building.
    WidgetsBinding.instance
      ..addPostFrameCallback((_) => _show(c, next))
      ..ensureVisualUpdate();
  }

  Future<void> _show(AiConnector c, AgentRequest r) async {
    if (!mounted || r.status != RequestStatus.pending) {
      _showing = null;
      _check();
      return;
    }
    await showAiPermissionSheet(context, c, r);
    if (r.status == RequestStatus.pending) _putOff.add(r.id);
    _showing = null;
    if (mounted) _check();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

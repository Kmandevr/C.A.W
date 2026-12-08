// What the AI activity panel shows (owner, 2026-12-08: "an in-session help tool"): the AI's notes (its plan, its
// reply, its questions; `caw_note`) and a chip for every request it made, built from the connector's edit history
// with no tokens; whether the panel has anything to show, whether it is open, the AI button's badge, and the
// notification while the app is in the background and the AI needs the user.
import 'dart:async';

import 'package:caw_collab/mcp.dart';
import 'package:flutter/foundation.dart';

import '../../platform/ai_attention.dart';
import 'ai_connector.dart';

/// Where a chip's request stands, in the panel's four words.
enum AiChipState { waiting, applied, undone, refused }

/// One request as a chip: what changed (the edit's summary, else the AI's label) and where it stands.
class AiChip {
  AiChip(this.request);
  final AgentRequest request;

  String get id => request.id;
  DateTime get at => request.at;

  /// The edit's own summary (made by the app), else the AI's label.
  String get text {
    final s = request.isEdit ? request.preview!.summary.trim() : '';
    return s.isEmpty ? request.label : s;
  }

  AiChipState get state => switch (request.status) {
    RequestStatus.pending => AiChipState.waiting,
    RequestStatus.applied || RequestStatus.allowed || RequestStatus.done => AiChipState.applied,
    RequestStatus.undone => AiChipState.undone,
    RequestStatus.denied || RequestStatus.expired || RequestStatus.failed => AiChipState.refused,
  };

  /// An applied edit the user can take back from the panel (not an AI's own undo).
  bool get canUndo => request.isEdit && request.status == RequestStatus.applied && request.undoOf == null;
}

/// One line of the panel's timeline: a note or a chip, oldest first.
sealed class AiItem {
  DateTime get at;
}

class AiMessageItem extends AiItem {
  AiMessageItem(this.message);
  final AgentMessage message;
  @override
  DateTime get at => message.at;
}

class AiChipItem extends AiItem {
  AiChipItem(this.chip);
  final AiChip chip;
  @override
  DateTime get at => chip.at;
}

class AiActivity extends ChangeNotifier {
  AiActivity(this.connector, {this.attention = const NoAiAttention(), DateTime Function()? clock,
      this.recent = const Duration(minutes: 30)})
      : _clock = clock ?? DateTime.now {
    connector.addListener(_changed);
    _notes = connector.tools.messages.added.listen(_noted);
    _seenPending.addAll(connector.pending.map((r) => r.id));
    _wasAvailable = available;
    _schedule();
  }

  final AiConnector connector;
  /// Where the notification goes while the app is in the background.
  final AiAttention attention;
  final DateTime Function() _clock;

  /// How long after the AI's last request or note the panel keeps showing.
  final Duration recent;

  late final StreamSubscription<AgentMessage> _notes;
  Timer? _expiry;
  bool _wasAvailable = false;
  bool _asked = false;
  bool _notified = false;

  /// Requests already told about (a badge or notification once each).
  final _seenPending = <String>{};

  /// Questions the user hasn't seen with the panel open.
  final _unseenQuestions = <String>{};

  /// Whether the app is in front (the app's lifecycle sets it; tests set it directly).
  bool get foreground => _foreground;
  bool _foreground = true;
  set foreground(bool v) {
    if (v == _foreground) return;
    _foreground = v;
    if (v) _clearNotification();
  }

  /// Whether the panel is open: it opens by itself when an AI starts working, and the user hides and shows it.
  bool get open => _open;
  bool _open = false;

  /// Opened by the user (the AI button, the helper's Show activity): it then stays while nothing is going on.
  bool _byUser = false;

  /// Whether the panel is on screen: open, and an AI is working (or the user opened it).
  bool get showing => _open && (_byUser || available);

  void show() {
    if (showing && _byUser) return;
    _open = true;
    _byUser = true;
    _unseenQuestions.clear();
    notifyListeners();
  }

  void hide() {
    if (!_open) return;
    _open = false;
    _byUser = false;
    notifyListeners();
  }

  void toggle() => showing ? hide() : show();

  /// The name the AI client gave for itself on its newest request or note, or null.
  String? get lastClient {
    (DateTime, String)? last;
    for (final (at, client) in [
      for (final r in connector.book.all) (r.at, r.client),
      for (final n in messages) (n.at, n.client),
    ]) {
      if (client.trim().isNotEmpty && (last == null || !at.isBefore(last.$1))) last = (at, client.trim());
    }
    return last?.$2;
  }

  List<AgentMessage> get messages => connector.tools.messages.all;

  /// A chip per request, oldest first.
  List<AiChip> get chips => [for (final r in connector.book.all) AiChip(r)];

  /// Notes and chips by time, oldest first (a note and a chip at the same moment keep the note first).
  List<AiItem> get items {
    final out = <AiItem>[for (final n in messages) AiMessageItem(n), for (final c in chips) AiChipItem(c)];
    mergeSort(out, compare: (a, b) => a.at.compareTo(b.at));
    return out;
  }

  /// When the AI last did anything the panel shows (a request, a note or a logged call), or null.
  DateTime? get lastActivity {
    DateTime? last;
    void see(DateTime t) {
      if (last == null || t.isAfter(last!)) last = t;
    }

    for (final r in connector.book.all) {
      see(r.at);
    }
    for (final n in messages) {
      see(n.at);
    }
    final log = connector.log.entries;
    if (log.isNotEmpty) see(log.last.at);
    return last;
  }

  /// Whether the panel and its button show: while something waits for the user, or the AI did something within
  /// [recent].
  bool get available {
    if (connector.pending.isNotEmpty) return true;
    final last = lastActivity;
    return last != null && _clock().difference(last) < recent;
  }

  /// The AI button's badge: requests waiting for the user, and questions not yet seen with the panel open.
  int get badge => connector.pending.length + (showing ? 0 : _unseenQuestions.length);

  void _noted(AgentMessage n) {
    if (n.kind == AgentMessageKind.question) {
      if (!showing) _unseenQuestions.add(n.id);
      _tell('${_who(n.client)} asks', _firstLine(n.text));
    }
    _changed();
  }

  void _changed() {
    final pending = connector.pending;
    final fresh = [for (final r in pending) if (_seenPending.add(r.id)) r];
    _seenPending.removeWhere((id) => !pending.any((r) => r.id == id));
    if (fresh.isNotEmpty) {
      final r = fresh.last;
      _tell('${_who(r.client)} is waiting for you', '“${r.label}”: allow or deny it in C.A.W');
    }
    if (pending.isEmpty && _unseenQuestions.isEmpty) _clearNotification();
    final now = available;
    if (now && !_wasAvailable) {
      // An AI started working: the panel opens, and (in front, where Android allows asking) the notification
      // permission is asked once, for when the app is in the background.
      _open = true;
      if (_foreground && !_asked) {
        _asked = true;
        unawaited(attention.requestPermission());
      }
    }
    _wasAvailable = now;
    _schedule();
    notifyListeners();
  }

  void _tell(String title, String text) {
    if (_foreground) return;
    _notified = true;
    unawaited(attention.show(title: title, text: text));
  }

  void _clearNotification() {
    if (!_notified) return;
    _notified = false;
    unawaited(attention.hide());
  }

  /// Rechecks [available] when the recent window ends.
  void _schedule() {
    _expiry?.cancel();
    final last = lastActivity;
    if (last == null || !_wasAvailable) return;
    final left = recent - _clock().difference(last);
    if (left <= Duration.zero) return;
    _expiry = Timer(left + const Duration(seconds: 1), _changed);
  }

  static String _who(String client) => client.trim().isEmpty ? 'Your AI' : client.trim();

  static String _firstLine(String text) {
    final line = text.split('\n').firstWhere((l) => l.trim().isNotEmpty, orElse: () => text).trim();
    return line.length <= 120 ? line : '${line.substring(0, 120)}…';
  }

  /// The user's Undo from a chip (no approval; apart from the user's own undo). Throws [EditRefused] with the reason.
  void undo(AiChip chip) => connector.undo(chip.id);

  @override
  void dispose() {
    connector.removeListener(_changed);
    unawaited(_notes.cancel());
    _expiry?.cancel();
    super.dispose();
  }
}

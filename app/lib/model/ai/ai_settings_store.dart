// Keeps the AI connector's settings (ConnectorSettings, token included) in app-private ai-connector.json next to
// settings.json, written atomically. The token never leaves this file except into the prompt the user copies.
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/mcp.dart';

import '../atomic_file.dart';

class AiSettingsStore {
  AiSettingsStore(this.file);

  /// Null: nothing is kept (tests, or no app-private directory).
  final File? file;

  static const fileName = 'ai-connector.json';

  /// The store in [dir] (the app settings' directory), or one that keeps nothing when [dir] is null.
  factory AiSettingsStore.inDirectory(Directory? dir) =>
      AiSettingsStore(dir == null ? null : File('${dir.path}${Platform.pathSeparator}$fileName'));

  /// The saved settings, or the defaults (with a new token) when there are none or the file is damaged. A new
  /// token made while reading is saved at once, so the token the user copies stays the one in force.
  Future<ConnectorSettings> load() async {
    final f = file;
    ConnectorSettings? s;
    try {
      if (f != null && await f.exists()) {
        final text = await f.readAsString();
        if (text.length <= 64 * 1024) s = ConnectorSettings.fromJson(jsonDecode(text));
      }
    } on FormatException {
      // Damaged: the defaults, saved below.
    } on FileSystemException {
      // Unreadable: as damaged.
    }
    final fresh = s == null || s.tokenReplaced;
    s ??= ConnectorSettings();
    if (f != null && fresh) await save(s);
    return s;
  }

  Future<void> save(ConnectorSettings s) async {
    final f = file;
    if (f == null) return;
    await writeFileAtomically(f, const JsonEncoder.withIndent('  ').convert(s.toJson()));
  }
}

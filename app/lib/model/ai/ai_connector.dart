// The AI connector in the app: its settings (saved), the MCP server on this device while it is on, the AI's edits
// waiting for approval or applied, the activity log and the prompt to copy. No widgets: the screens come later.
import 'dart:async';
import 'dart:io';

import 'package:caw_collab/mcp.dart';
import 'package:flutter/foundation.dart';

import '../app_state.dart';
import 'ai_settings_store.dart';
import 'ai_workspace.dart';

class AiConnector extends ChangeNotifier {
  AiConnector._(this.store, this._settings, this.workspace, {required String appVersion}) {
    log.enabled = _settings.activityLog;
    book = AgentEditBook(workspace: workspace, settings: () => _settings);
    tools = CawAgentTools(workspace: workspace, book: book, settings: () => _settings);
    core = McpServer(
      tools: tools,
      serverName: 'C.A.W',
      serverVersion: appVersion,
      instructions: cawAgentInstructions,
      allowLegacy: () => _settings.legacyClients,
      log: log,
    );
    http = McpHttpServer(core: core, settings: () => _settings);
    _bookChanges = book.changes.listen((_) => notifyListeners());
  }

  /// Loads the settings from [store] and starts the server when they say it is on.
  static Future<AiConnector> open({
    required AiSettingsStore store,
    required AgentWorkspace workspace,
    required String appVersion,
  }) async {
    final c = AiConnector._(store, await store.load(), workspace, appVersion: appVersion);
    if (c._settings.enabled) await c._start();
    return c;
  }

  /// The connector for the running app: settings next to settings.json, the open project as its workspace.
  static Future<AiConnector> forApp(AppState state, {required String appVersion}) => open(
        store: AiSettingsStore.inDirectory(state.settings.dir),
        workspace: AppAgentWorkspace(AppStateAgentHost(state)),
        appVersion: appVersion,
      );

  final AiSettingsStore store;
  final AgentWorkspace workspace;
  final ConnectorSettings _settings;
  final log = ActivityLog();
  late final AgentEditBook book;
  late final CawAgentTools tools;
  late final McpServer core;
  late final McpHttpServer http;
  late final StreamSubscription<AgentEdit> _bookChanges;

  /// Why the server isn't running although it is on (the port is taken), or null.
  String? get problem => _problem;
  String? _problem;

  ConnectorSettings get settings => _settings;
  bool get running => http.running;

  /// The edits waiting for the user's approval.
  List<AgentEdit> get pending => book.pending;

  /// Changes the settings, saves them, and restarts the server when what it binds changed.
  Future<void> update(void Function(ConnectorSettings s) change) async {
    final before = (_settings.enabled, _settings.port, _settings.bind);
    change(_settings);
    log.enabled = _settings.activityLog;
    if (!_settings.activityLog) log.clear();
    await store.save(_settings);
    final after = (_settings.enabled, _settings.port, _settings.bind);
    if (before != after) {
      await _stop();
      if (_settings.enabled) await _start();
    }
    notifyListeners();
  }

  /// A new token: clients using the old one are refused from their next request.
  Future<void> regenerateToken() => update((s) => s.regenerateToken());

  /// The user approved or declined an edit in the approval prompt.
  AgentEdit? approve(String id) => book.approve(id);
  AgentEdit? reject(String id) => book.reject(id);

  /// The user undid an AI edit from the app (no approval: it is the user's own choice).
  AgentEdit undo(String id) => book.undo(id, byUser: true);

  Future<void> _start() async {
    try {
      await http.start();
      _problem = null;
    } on SocketException catch (e) {
      _problem = 'Port ${_settings.port} is not available: ${e.osError?.message ?? e.message}';
    }
  }

  Future<void> _stop() async {
    book.rejectAll('The connector was stopped');
    await http.stop();
  }

  /// The endpoint as this device names it, then, bound to the local network, as each of its IPv4 addresses does.
  Future<List<String>> urls() async {
    final port = http.port ?? _settings.port;
    final out = ['http://127.0.0.1:$port$mcpPath'];
    if (_settings.bind == ConnectorBind.lan) {
      try {
        for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
          for (final a in i.addresses) {
            if (!a.isLoopback) out.add('http://${a.address}:$port$mcpPath');
          }
        }
      } on SocketException {
        // No interfaces to list: this device's own address only.
      }
    }
    return out;
  }

  /// The text the user copies into an AI client ([withToken] false: the token is left out, for a shared screen).
  Future<String> prompt({bool withToken = true}) async =>
      connectionPrompt(settings: _settings, urls: await urls(), tools: tools.tools, withToken: withToken);

  @override
  void dispose() {
    unawaited(_bookChanges.cancel());
    unawaited(_stop());
    super.dispose();
  }
}

// The AI connector in the app: its settings (saved), the MCP server on this device while it is on, the AI's requests
// waiting for the user or settled, the allow rules, the activity log and history (kept across restarts while the log
// setting is on) and the prompt to copy. The app makes one at start (ai_app.dart); the screens are in lib/ui/ai/.
import 'dart:async';
import 'dart:io';

import 'package:caw_collab/mcp.dart';
import 'package:caw_collab/net/certificate.dart';
import 'package:flutter/foundation.dart';

import '../app_state.dart';
import 'ai_history_store.dart';
import 'ai_settings_store.dart';
import 'ai_workspace.dart';

class AiConnector extends ChangeNotifier {
  AiConnector._(this.store, this.history, this._settings, this.workspace,
      {required String appVersion, DateTime Function()? clock}) {
    log.enabled = _settings.activityLog;
    book = AgentEditBook(workspace: workspace, settings: () => _settings, clock: clock);
    tools = CawAgentTools(workspace: workspace, book: book, settings: () => _settings, agent: agent);
    core = McpServer(
      tools: tools,
      serverName: 'C.A.W',
      serverVersion: appVersion,
      instructions: cawAgentInstructions,
      allowLegacy: () => _settings.legacyClients,
      log: log,
    );
    http = McpHttpServer(core: core, settings: () => _settings);
    _bookChanges = book.changes.listen((_) {
      _saveHistorySoon();
      notifyListeners();
    });
    _logAdded = log.added.listen((_) => _saveHistorySoon());
  }

  /// Loads the settings and, while the log setting is on, the kept history; starts the server when it is on.
  static Future<AiConnector> open({
    required AiSettingsStore store,
    required AgentWorkspace workspace,
    required String appVersion,
    AiHistoryStore? history,
    Duration historyDelay = const Duration(seconds: 2),
    DateTime Function()? clock,
  }) async {
    final c = AiConnector._(store, history ?? AiHistoryStore(null), await store.load(), workspace,
        appVersion: appVersion, clock: clock)
      .._historyDelay = historyDelay;
    if (c._settings.activityLog) {
      final kept = await c.history.load();
      c.log.restore(kept.activity);
      c.book.restore(kept.requests);
    } else {
      await c.history.clear();
    }
    if (c._settings.enabled) await c._start();
    return c;
  }

  /// The connector for the running app: settings and history next to settings.json, the open project as its workspace.
  static Future<AiConnector> forApp(AppState state, {required String appVersion}) => open(
        store: AiSettingsStore.inDirectory(state.settings.dir),
        history: AiHistoryStore.inDirectory(state.settings.dir),
        workspace: AppAgentWorkspace(AppStateAgentHost(state)),
        appVersion: appVersion,
      );

  final AiSettingsStore store;
  final AiHistoryStore history;
  final AgentWorkspace workspace;

  /// Who this connector's clients are, on every edit they make (one identity until AIs join as session members).
  final AgentIdentity agent = AgentIdentity.local;
  final ConnectorSettings _settings;
  final log = ActivityLog();
  late final AgentEditBook book;
  late final CawAgentTools tools;
  late final McpServer core;
  late final McpHttpServer http;
  late final StreamSubscription<AgentRequest> _bookChanges;
  late final StreamSubscription<ActivityEntry> _logAdded;
  Duration _historyDelay = const Duration(seconds: 2);
  Timer? _historyTimer;
  Future<void>? _historyWrite;

  /// Why the server isn't running although it is on (the port is taken), or null.
  String? get problem => _problem;
  String? _problem;

  ConnectorSettings get settings => _settings;
  bool get running => http.running;

  /// The requests waiting for the user (Allow once / Allow always / Deny).
  List<AgentRequest> get pending => book.pending;

  /// The rules the user made with Allow always, to view and revoke.
  List<AllowRule> get rules => List.unmodifiable(_settings.rules);

  /// While bound to the local network: the TLS certificate's SHA-256 fingerprint, which the prompt gives the AI client
  /// to pin (the certificate names no host, so a client must pin or trust it explicitly).
  String? get certificateFingerprint => http.certificateFingerprint;
  String? get certificatePem => http.certificatePem;

  /// Changes the settings, saves them, and restarts the server when what it binds changed. Leaving the local network
  /// makes a new token, so one that crossed it stops working.
  Future<void> update(void Function(ConnectorSettings s) change) async {
    final before = (_settings.enabled, _settings.port, _settings.bind);
    final logBefore = _settings.activityLog;
    change(_settings);
    if (before.$3 == ConnectorBind.lan && _settings.bind == ConnectorBind.localhost) _settings.regenerateToken();
    log.enabled = _settings.activityLog;
    if (logBefore && !_settings.activityLog) {
      log.clear();
      _historyTimer?.cancel();
      await _historyWrite;
      await history.clear();
    } else if (!logBefore && _settings.activityLog) {
      _saveHistorySoon();
    }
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

  /// The user's answer in the approval prompt. Allow always saves a rule (for that tool, or with [wholeCategory] or a
  /// general tool, for the whole category) before running the request.
  AgentRequest? allowOnce(String id) => book.allowOnce(id);
  Future<AgentRequest?> allowAlways(String id, {bool wholeCategory = false}) async {
    final r = book.allowAlways(id, wholeCategory: wholeCategory);
    await store.save(_settings);
    notifyListeners();
    return r;
  }

  AgentRequest? deny(String id) => book.deny(id);

  /// Removes an Allow-always rule: that category or tool asks again from the next request.
  Future<bool> revokeRule(String id) async {
    final gone = _settings.revokeRule(id);
    if (gone) {
      await store.save(_settings);
      notifyListeners();
    }
    return gone;
  }

  /// The user undid an AI edit from the app (no approval: it is the user's own choice). Kept apart from the user's own
  /// undo history.
  AgentRequest undo(String id) => book.undo(id, byUser: true, agent: agent, client: 'C.A.W');

  Future<void> _start() async {
    try {
      if (_settings.bind == ConnectorBind.lan && !_hasIdentity()) {
        _settings.tlsIdentity = HostCertificate.generate().toJson();
        await store.save(_settings);
      }
      await http.start();
      _problem = null;
    } on SocketException catch (e) {
      _problem = 'Port ${_settings.port} is not available: ${e.osError?.message ?? e.message}';
    }
  }

  bool _hasIdentity() {
    try {
      HostCertificate.fromJson(_settings.tlsIdentity);
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _stop() async {
    book.denyAll('The connector was stopped');
    await http.stop();
  }

  void _saveHistorySoon() {
    if (!_settings.activityLog) return;
    _historyTimer?.cancel();
    _historyTimer = Timer(_historyDelay, () => unawaited(saveHistory()));
  }

  /// Writes the log and the settled requests now (only while the log setting is on).
  Future<void> saveHistory() async {
    _historyTimer?.cancel();
    if (!_settings.activityLog) return;
    await _historyWrite;
    final w = history.save(log.toStorage(), book.toStorage());
    _historyWrite = w;
    await w;
  }

  /// The endpoint as this device names it, then, bound to the local network, as each of its IPv4 addresses does
  /// (over TLS).
  Future<List<String>> urls() async {
    final port = http.port ?? _settings.port;
    final out = <String>[];
    if (_settings.bind == ConnectorBind.lan) {
      final scheme = http.scheme;
      try {
        for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
          for (final a in i.addresses) {
            if (!a.isLoopback) out.add('$scheme://${a.address}:$port$mcpPath');
          }
        }
      } on SocketException {
        // No interfaces to list.
      }
      if (out.isEmpty) out.add('$scheme://127.0.0.1:$port$mcpPath');
    } else {
      out.add('http://127.0.0.1:$port$mcpPath');
    }
    return out;
  }

  /// The text the user copies into an AI client ([withToken] false: the token is left out, for a shared screen).
  Future<String> prompt({bool withToken = true}) async => connectionPrompt(
        settings: _settings,
        urls: await urls(),
        tools: tools.tools,
        fingerprint: certificateFingerprint,
        agent: agent,
        withToken: withToken,
      );

  /// Stops cleanly (the app is closing): stops the server (waiting requests are denied), writes the kept history and
  /// disposes this connector.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _stop();
    await saveHistory();
    dispose();
  }

  bool _closed = false;

  @override
  void dispose() {
    _closed = true;
    unawaited(_bookChanges.cancel());
    unawaited(_logAdded.cancel());
    if (_historyTimer?.isActive ?? false) unawaited(saveHistory());
    unawaited(_stop());
    super.dispose();
  }
}

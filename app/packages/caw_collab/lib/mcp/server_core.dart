// The MCP protocol without a transport: one JSON-RPC message and its HTTP request metadata in, one reply out. Serves
// MCP 2026-07-28 (per-request `_meta`, `server/discover`, header checks) and, when allowed, clients of the earlier
// revisions that open with `initialize` (2025-03-26 to 2025-11-25), statelessly.
import 'dart:async';
import 'dart:convert';

import '../codec.dart' show parseJsonLimited;
import '../limits.dart' show CollabDecodeError;
import 'permissions.dart' show plainAiText;
import 'rpc.dart';
import 'tools.dart';

/// The protocol revisions served: the current one ([Fact] modelcontextprotocol.io, 2026-12-08: revision 2026-07-28)
/// and the earlier ones whose clients open with `initialize`.
abstract final class McpVersions {
  static const modern = ['2026-07-28'];
  static const legacy = ['2025-11-25', '2025-06-18', '2025-03-26'];

  /// What an earlier client is assumed to speak when it sends no `MCP-Protocol-Version` header (the spec allows it).
  static const legacyDefault = '2025-03-26';
}

const _metaVersion = 'io.modelcontextprotocol/protocolVersion';
const _metaClientInfo = 'io.modelcontextprotocol/clientInfo';
const _metaClientCaps = 'io.modelcontextprotocol/clientCapabilities';
const _metaServerInfo = 'io.modelcontextprotocol/serverInfo';

/// The HTTP request metadata the protocol reads (header names lowercase).
class McpRequestMeta {
  const McpRequestMeta({this.protocolVersion, this.method, this.name});
  final String? protocolVersion, method, name;

  /// Reads the three headers from [headerValue] (a lookup by lowercase name).
  factory McpRequestMeta.fromHeaders(String? Function(String name) headerValue) => McpRequestMeta(
        protocolVersion: headerValue('mcp-protocol-version'),
        method: headerValue('mcp-method'),
        name: headerValue('mcp-name'),
      );
}

/// One line of the activity log: when, which client, what it asked and how it ended. Never arguments or the token.
class ActivityEntry {
  ActivityEntry({required this.at, required this.client, required this.method, this.tool, required this.outcome});
  final DateTime at;
  final String client, method;
  final String? tool;
  final String outcome;

  Map<String, Object?> toJson() =>
      {'at': at.toUtc().toIso8601String(), 'client': client, 'method': method, if (tool != null) 'tool': tool, 'outcome': outcome};

  /// Reads a stored entry (untrusted: null when malformed; text is cleaned and cut).
  static ActivityEntry? fromJson(Object? j) {
    if (j is! Map) return null;
    final at = j['at'] is String ? DateTime.tryParse(j['at'] as String) : null;
    final client = j['client'], method = j['method'], tool = j['tool'], outcome = j['outcome'];
    if (at == null || client is! String || method is! String || outcome is! String || (tool != null && tool is! String)) return null;
    return ActivityEntry(
        at: at, client: plainAiText(client, 64), method: plainAiText(method, 64),
        tool: tool == null ? null : plainAiText(tool as String, 64), outcome: plainAiText(outcome, 200));
  }
}

/// The last [capacity] activity entries, in memory only.
class ActivityLog {
  ActivityLog({this.capacity = 200});
  final int capacity;
  final _entries = <ActivityEntry>[];
  final _changes = StreamController<ActivityEntry>.broadcast(sync: true);

  /// Whether entries are kept (the user's setting); off, [add] does nothing.
  bool enabled = true;

  List<ActivityEntry> get entries => List.unmodifiable(_entries);

  /// Each entry as it is added.
  Stream<ActivityEntry> get added => _changes.stream;

  void add(ActivityEntry e) {
    if (!enabled) return;
    _entries.add(e);
    if (_entries.length > capacity) _entries.removeRange(0, _entries.length - capacity);
    _changes.add(e);
  }

  void clear() => _entries.clear();

  /// The entries as stored data, oldest first.
  List<Map<String, Object?>> toStorage() => [for (final e in _entries) e.toJson()];

  /// Puts back stored entries before the ones already here (malformed ones are skipped).
  void restore(Object? stored) {
    if (stored is! List) return;
    final back = [for (final j in stored.take(capacity)) ?ActivityEntry.fromJson(j)];
    _entries.insertAll(0, back);
    if (_entries.length > capacity) _entries.removeRange(0, _entries.length - capacity);
  }
}

/// The protocol core. [allowLegacy] is read per request, so a settings change applies at once.
class McpServer {
  McpServer({
    required this.tools,
    required this.serverName,
    required this.serverVersion,
    required this.instructions,
    bool Function()? allowLegacy,
    ActivityLog? log,
    this.callTimeout = const Duration(minutes: 6),
  })  : _allowLegacy = allowLegacy ?? (() => true),
        log = log ?? ActivityLog();

  final McpToolHost tools;
  final String serverName, serverVersion, instructions;
  final bool Function() _allowLegacy;
  final ActivityLog log;

  /// The longest a tool call may run (an approval wait included) before it is answered with an error.
  final Duration callTimeout;

  /// The deepest JSON nesting a message may have.
  static const maxDepth = 64;

  Map<String, Object?> get _serverInfo => {'name': serverName, 'version': serverVersion};

  List<String> get supportedVersions => [...McpVersions.modern, if (_allowLegacy()) ...McpVersions.legacy];

  /// Handles one POSTed message [body] (already size-checked text) with its request metadata [meta].
  Future<McpReply> handle(String body, McpRequestMeta meta) async {
    final Object? msg;
    try {
      msg = parseJsonLimited(body, maxChars: body.length, maxDepth: maxDepth);
    } on CollabDecodeError catch (e) {
      return McpReply.error(400, null, RpcError(RpcCodes.parseError, 'Parse error: ${e.message}'));
    }
    if (msg is List) {
      return McpReply.error(400, null, const RpcError(RpcCodes.invalidRequest, 'Batches are not supported: send one message per POST'));
    }
    if (msg is! Map || msg['jsonrpc'] != '2.0' || msg['method'] is! String) {
      final id = msg is Map ? _validId(msg['id']) : null;
      return McpReply.error(400, id, const RpcError(RpcCodes.invalidRequest, 'Not a JSON-RPC 2.0 request or notification'));
    }
    final method = msg['method'] as String;
    final params = msg['params'];
    if (!msg.containsKey('id')) {
      // A notification: nothing to answer. This revision defines none over HTTP; earlier ones send
      // notifications/initialized and notifications/cancelled, which need no action here.
      return const McpReply(202);
    }
    final id = _validId(msg['id']);
    if (id == null) return McpReply.error(400, null, const RpcError(RpcCodes.invalidRequest, 'The id must be a string or an integer'));
    if (params != null && params is! Map) {
      return McpReply.error(400, id, const RpcError(RpcCodes.invalidParams, 'params must be an object'));
    }
    final p = params == null ? const <String, Object?>{} : Map<String, Object?>.from(params as Map);
    final metaObj = p['_meta'];
    final modernVersion = metaObj is Map ? metaObj[_metaVersion] : null;
    try {
      if (modernVersion != null) return await _modern(id, method, p, metaObj as Map, modernVersion, meta);
      if (method == 'initialize') return _initialize(id, p);
      return await _legacy(id, method, p, meta);
    } on RpcError catch (e) {
      return McpReply.error(e.httpStatus, id, e);
    }
  }

  static Object? _validId(Object? id) => id is String || (id is int) ? id : null;

  // ---------------------------------------------------------------------------------------------------------------
  // 2026-07-28: every request carries its version and capabilities in _meta, mirrored into headers.

  Future<McpReply> _modern(Object id, String method, Map<String, Object?> p, Map meta, Object? version, McpRequestMeta h) async {
    if (version is! String) throw const RpcError(RpcCodes.invalidParams, '_meta protocolVersion must be a string');
    if (h.protocolVersion == null) throw const RpcError(RpcCodes.headerMismatch, 'Missing MCP-Protocol-Version header');
    if (h.protocolVersion != version) {
      throw RpcError(RpcCodes.headerMismatch,
          'Header mismatch: MCP-Protocol-Version header value \'${h.protocolVersion}\' does not match body value \'$version\'');
    }
    if (!McpVersions.modern.contains(version)) {
      throw RpcError(RpcCodes.unsupportedProtocolVersion, 'Unsupported protocol version',
          data: {'supported': supportedVersions, 'requested': version});
    }
    if (h.method == null) throw const RpcError(RpcCodes.headerMismatch, 'Missing Mcp-Method header');
    if (h.method != method) {
      throw RpcError(RpcCodes.headerMismatch, 'Header mismatch: Mcp-Method header value \'${h.method}\' does not match body value \'$method\'');
    }
    if (method == 'tools/call' || method == 'prompts/get' || method == 'resources/read') {
      final bodyName = method == 'resources/read' ? p['uri'] : p['name'];
      if (h.name == null) throw const RpcError(RpcCodes.headerMismatch, 'Missing Mcp-Name header');
      final headerName = decodeHeaderValue(h.name!);
      if (headerName == null) throw const RpcError(RpcCodes.headerMismatch, 'Mcp-Name header is malformed');
      if (headerName != bodyName) throw const RpcError(RpcCodes.headerMismatch, 'Header mismatch: Mcp-Name does not match the body');
    }
    final caps = meta[_metaClientCaps];
    if (caps is! Map) throw const RpcError(RpcCodes.invalidParams, '_meta is missing io.modelcontextprotocol/clientCapabilities');
    final info = meta[_metaClientInfo];
    final caller = McpCaller(
      clientName: _clientText(info, 'name'),
      clientVersion: _clientText(info, 'version'),
      protocolVersion: version,
    );
    Map<String, Object?> done(Map<String, Object?> r) => {
          'resultType': 'complete',
          ...r,
          '_meta': {_metaServerInfo: _serverInfo},
        };
    switch (method) {
      case 'server/discover':
        _note(caller, method, null, 'ok');
        return McpReply.result(id, done({
          'supportedVersions': supportedVersions,
          'capabilities': _capabilities,
          'instructions': instructions,
          'ttlMs': 300000,
          'cacheScope': 'private',
        }));
      case 'tools/list':
        _note(caller, method, null, 'ok');
        return McpReply.result(id, done({..._toolList(), 'ttlMs': 300000, 'cacheScope': 'private'}));
      case 'tools/call':
        return McpReply.result(id, done(await _call(p, caller)));
      default:
        _note(caller, method, null, 'unknown method');
        throw RpcError(RpcCodes.methodNotFound, 'Method not found: $method', httpStatus: 404);
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // 2025-03-26 to 2025-11-25: an initialize handshake, then requests that carry the version only in a header. Served
  // statelessly: no session id is minted (those revisions make it optional).

  Map<String, Object?> get _capabilities => {'tools': {'listChanged': false}};

  McpReply _initialize(Object id, Map<String, Object?> p) {
    final requested = p['protocolVersion'];
    if (!_allowLegacy()) {
      // Earlier clients can't move forward on their own: name the versions served, as the spec advises.
      throw RpcError(RpcCodes.unsupportedProtocolVersion,
          'This C.A.W connector serves MCP ${McpVersions.modern.join(', ')} only (earlier clients are switched off in its settings)',
          data: {'supported': supportedVersions, if (requested is String) 'requested': _short(requested)});
    }
    final version = requested is String && McpVersions.legacy.contains(requested) ? requested : McpVersions.legacy.first;
    final info = p['clientInfo'];
    final caller = McpCaller(clientName: _clientText(info, 'name'), clientVersion: _clientText(info, 'version'),
        protocolVersion: version);
    // The later requests of these revisions carry no clientInfo and, served statelessly, no session: they go by the
    // name the last initialize gave. [Assumption] one AI client at a time; a second one's initialize renames both.
    _legacyClient = caller;
    _note(caller, 'initialize', null, 'ok');
    return McpReply.result(id, {
      'protocolVersion': version,
      'capabilities': _capabilities,
      'serverInfo': _serverInfo,
      'instructions': instructions,
    });
  }

  Future<McpReply> _legacy(Object id, String method, Map<String, Object?> p, McpRequestMeta h) async {
    final version = h.protocolVersion ?? McpVersions.legacyDefault;
    if (McpVersions.modern.contains(version)) {
      throw const RpcError(RpcCodes.invalidParams, '_meta is missing io.modelcontextprotocol/protocolVersion');
    }
    if (!_allowLegacy() || !McpVersions.legacy.contains(version)) {
      throw RpcError(RpcCodes.unsupportedProtocolVersion, 'Unsupported protocol version',
          data: {'supported': supportedVersions, 'requested': _short(version)});
    }
    final known = _legacyClient;
    final caller = McpCaller(clientName: known?.clientName, clientVersion: known?.clientVersion, protocolVersion: version);
    switch (method) {
      case 'ping':
        return McpReply.result(id, const {});
      case 'tools/list':
        _note(caller, method, null, 'ok');
        return McpReply.result(id, _toolList());
      case 'tools/call':
        try {
          return McpReply.result(id, await _call(p, caller));
        } on RpcError catch (e) {
          return McpReply.error(200, id, e);
        }
      default:
        // Earlier revisions answer JSON-RPC errors with HTTP 200.
        return McpReply.error(200, id, RpcError(RpcCodes.methodNotFound, 'Method not found: $method'));
    }
  }

  // ---------------------------------------------------------------------------------------------------------------

  Map<String, Object?> _toolList() => {'tools': [for (final t in tools.tools) t.toJson()]};

  Future<Map<String, Object?>> _call(Map<String, Object?> p, McpCaller caller) async {
    final name = p['name'];
    if (name is! String) throw const RpcError(RpcCodes.invalidParams, 'tools/call needs a tool name');
    if (!tools.tools.any((t) => t.name == name)) {
      _note(caller, 'tools/call', _short(name), 'unknown tool');
      throw RpcError(RpcCodes.invalidParams, 'Unknown tool: ${_short(name)}');
    }
    final args = p['arguments'];
    if (args != null && args is! Map) throw const RpcError(RpcCodes.invalidParams, 'arguments must be an object');
    final ToolResult result;
    try {
      result = await tools
          .call(name, args == null ? const {} : Map<String, Object?>.from(args as Map), caller)
          .timeout(callTimeout);
    } on ArgumentError catch (e) {
      _note(caller, 'tools/call', name, 'invalid arguments');
      throw RpcError(RpcCodes.invalidParams, 'Invalid arguments for $name: ${e.message}');
    } on TimeoutException {
      _note(caller, 'tools/call', name, 'timed out');
      return ToolResult.error('$name took too long and was stopped').toJson();
    } on Object {
      // A tool's own fault: the client learns only that it failed, never the details.
      _note(caller, 'tools/call', name, 'internal error');
      return ToolResult.error('$name failed inside C.A.W').toJson();
    }
    _note(caller, 'tools/call', name, result.isError ? 'error: ${_short(result.text, 120)}' : 'ok');
    return result.toJson();
  }

  void _note(McpCaller caller, String method, String? tool, String outcome) =>
      log.add(ActivityEntry(at: DateTime.now(), client: caller.label, method: method, tool: tool, outcome: outcome));

  static String _short(String s, [int max = 64]) => s.length <= max ? s : '${s.substring(0, max)}…';

  /// The client's own [key] from its clientInfo, cleaned of control and invisible characters and cut to 40.
  static String? _clientText(Object? info, String key) {
    final v = info is Map ? info[key] : null;
    if (v is! String) return null;
    final clean = plainAiText(v, 40).trim();
    return clean.isEmpty ? null : clean;
  }

  McpCaller? _legacyClient;
}

/// An `Mcp-Name` or `Mcp-Param-*` header value as text: the value itself, or the UTF-8 inside the
/// `=?base64?…?=` sentinel; null when the sentinel's content isn't base64 of UTF-8.
String? decodeHeaderValue(String value) {
  if (!(value.startsWith('=?base64?') && value.endsWith('?=') && value.length >= 11)) return value;
  try {
    return utf8.decode(base64.decode(value.substring(9, value.length - 2)));
  } on FormatException {
    return null;
  }
}

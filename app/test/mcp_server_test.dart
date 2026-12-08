// The AI connector's MCP server over real HTTP (packages/caw_collab/lib/mcp/): MCP 2026-07-28 requests with their
// headers, earlier clients' initialize, tools/list and tools/call, the protocol's errors, and the listener's guards
// (token, Origin, Host, size, malformed JSON, methods, rate limit).
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mcp_fake_workspace.dart';

const _v = '2026-07-28';

Map<String, Object?> _meta() => {
      'io.modelcontextprotocol/protocolVersion': _v,
      'io.modelcontextprotocol/clientInfo': {'name': 'TestClient', 'version': '1.0'},
      'io.modelcontextprotocol/clientCapabilities': <String, Object?>{},
    };

void main() {
  late FakeWorkspace ws;
  late ConnectorSettings settings;
  late McpHttpServer http;
  late HttpClient client;
  late int port;

  setUp(() async {
    ws = FakeWorkspace();
    settings = ConnectorSettings(enabled: true, port: 0, autoAllow: AutoAllow.allButNative);
    final book = AgentEditBook(workspace: ws, settings: () => settings);
    final tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
    final core = McpServer(
        tools: tools, serverName: 'C.A.W', serverVersion: 'test', instructions: cawAgentInstructions,
        allowLegacy: () => settings.legacyClients);
    http = McpHttpServer(core: core, settings: () => settings);
    port = await http.start();
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await http.stop();
  });

  /// Sends [body] (encoded as JSON unless a String) and returns the status, headers and decoded body.
  Future<(int, HttpHeaders, Object?)> post(Object? body,
      {Map<String, String>? headers, String? token, String path = '/mcp', String method = 'POST'}) async {
    final req = await client.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
    req.headers
      ..set('Authorization', 'Bearer ${token ?? settings.token}')
      ..set('Accept', 'application/json, text/event-stream')
      ..contentType = ContentType.json;
    headers?.forEach(req.headers.set);
    if (body != null) req.add(utf8.encode(body is String ? body : jsonEncode(body)));
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    return (res.statusCode, res.headers, text.isEmpty ? null : jsonDecode(text));
  }

  /// A modern request with the mirrored headers.
  Future<(int, HttpHeaders, Object?)> modern(String method, [Map<String, Object?> params = const {}, Object id = 1]) {
    final name = params['name'];
    return post({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': {...params, '_meta': _meta()},
    }, headers: {
      'MCP-Protocol-Version': _v,
      'Mcp-Method': method,
      if (name is String) 'Mcp-Name': name,
    });
  }

  Map<String, Object?> result(Object? body) => (body as Map)['result'] as Map<String, Object?>;
  Map<String, Object?> error(Object? body) => (body as Map)['error'] as Map<String, Object?>;

  group('MCP 2026-07-28', () {
    test('server/discover names the versions, the tools capability, the guide and caching hints', () async {
      final (status, headers, body) = await modern('server/discover');
      expect(status, 200);
      expect(headers.contentType?.mimeType, 'application/json');
      final r = result(body);
      expect(r['resultType'], 'complete');
      expect(r['supportedVersions'], containsAll([_v, '2025-11-25']));
      expect(r['capabilities'], containsPair('tools', isA<Map>()));
      expect(r['instructions'], contains('caw_apply_edit'));
      expect(r['ttlMs'], isA<int>());
      expect(r['cacheScope'], 'private');
      expect((r['_meta'] as Map)['io.modelcontextprotocol/serverInfo'], {'name': 'C.A.W', 'version': 'test'});
      expect((body as Map)['id'], 1);
    });

    test('tools/list lists every tool with a schema and annotations', () async {
      final (status, _, body) = await modern('tools/list', const {}, 'list-1');
      expect(status, 200);
      final tools = result(body)['tools'] as List;
      final names = [for (final t in tools) (t as Map)['name']];
      expect(names, containsAll(['caw_status', 'caw_project_summary', 'caw_propose_edit', 'caw_apply_edit', 'caw_undo_edit', 'caw_render']));
      for (final t in tools.cast<Map>()) {
        expect((t['inputSchema'] as Map)['type'], 'object');
        expect(t['annotations'], isA<Map>());
      }
      expect(result(body)['ttlMs'], isA<int>());
      expect((body as Map)['id'], 'list-1');
    });

    test('tools/call runs a tool and returns text and structured content', () async {
      final (status, _, body) = await modern('tools/call', {'name': 'caw_project_summary', 'arguments': <String, Object?>{}});
      expect(status, 200);
      final r = result(body);
      expect(r['isError'], false);
      final data = r['structuredContent'] as Map;
      expect((data['project'] as Map)['name'], 'Song');
      expect([for (final t in data['tracks'] as List) (t as Map)['name']], ['Drums', 'Bass']);
      expect(((r['content'] as List).single as Map)['type'], 'text');
    });

    test('a tool that fails reports isError in its result', () async {
      final (status, _, body) = await modern('tools/call', {'name': 'caw_render', 'arguments': <String, Object?>{}});
      expect(status, 200);
      expect(result(body)['isError'], true);
      expect((result(body)['structuredContent'] as Map)['available'], false);
    });

    test('an unknown tool and bad arguments are invalid params', () async {
      var (status, _, body) = await modern('tools/call', {'name': 'nope', 'arguments': <String, Object?>{}});
      expect(status, 400);
      expect(error(body)['code'], RpcCodes.invalidParams);
      (status, _, body) = await modern('tools/call', {'name': 'caw_read_node', 'arguments': {'id': 5}});
      expect(error(body)['code'], RpcCodes.invalidParams);
    });

    test('an unknown method is 404 with -32601', () async {
      final (status, _, body) = await modern('resources/list');
      expect(status, 404);
      expect(error(body)['code'], RpcCodes.methodNotFound);
    });

    test('ping is not a 2026-07-28 method', () async {
      final (status, _, _) = await modern('ping');
      expect(status, 404);
    });

    test('headers must be there and match the body', () async {
      final base = {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list', 'params': {'_meta': _meta()}};
      var (status, _, body) = await post(base, headers: {'Mcp-Method': 'tools/list'});
      expect(status, 400);
      expect(error(body)['code'], RpcCodes.headerMismatch);
      (status, _, body) = await post(base, headers: {'MCP-Protocol-Version': '2025-11-25', 'Mcp-Method': 'tools/list'});
      expect(error(body)['code'], RpcCodes.headerMismatch);
      (status, _, body) = await post(base, headers: {'MCP-Protocol-Version': _v, 'Mcp-Method': 'tools/call'});
      expect(error(body)['code'], RpcCodes.headerMismatch);
      final call = {
        'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call',
        'params': {'name': 'caw_status', 'arguments': <String, Object?>{}, '_meta': _meta()},
      };
      (status, _, body) = await post(call, headers: {'MCP-Protocol-Version': _v, 'Mcp-Method': 'tools/call', 'Mcp-Name': 'caw_schema'});
      expect(status, 400);
      expect(error(body)['code'], RpcCodes.headerMismatch);
      // The base64 sentinel form of the same name is accepted.
      (status, _, body) = await post(call, headers: {
        'MCP-Protocol-Version': _v, 'Mcp-Method': 'tools/call', 'Mcp-Name': '=?base64?${base64.encode(utf8.encode('caw_status'))}?=',
      });
      expect(status, 200);
    });

    test('an unsupported version names the supported ones', () async {
      final meta = {..._meta(), 'io.modelcontextprotocol/protocolVersion': '1900-01-01'};
      final (status, _, body) = await post({'jsonrpc': '2.0', 'id': 4, 'method': 'tools/list', 'params': {'_meta': meta}},
          headers: {'MCP-Protocol-Version': '1900-01-01', 'Mcp-Method': 'tools/list'});
      expect(status, 400);
      expect(error(body)['code'], RpcCodes.unsupportedProtocolVersion);
      expect((error(body)['data'] as Map)['supported'], contains(_v));
      expect((error(body)['data'] as Map)['requested'], '1900-01-01');
    });

    test('missing client capabilities is invalid params', () async {
      final meta = {'io.modelcontextprotocol/protocolVersion': _v};
      final (status, _, body) = await post({'jsonrpc': '2.0', 'id': 5, 'method': 'tools/list', 'params': {'_meta': meta}},
          headers: {'MCP-Protocol-Version': _v, 'Mcp-Method': 'tools/list'});
      expect(status, 400);
      expect(error(body)['code'], RpcCodes.invalidParams);
    });
  });

  group('earlier clients', () {
    test('initialize negotiates a supported version and tools work after it', () async {
      var (status, headers, body) = await post({
        'jsonrpc': '2.0', 'id': 1, 'method': 'initialize',
        'params': {'protocolVersion': '2025-06-18', 'capabilities': <String, Object?>{}, 'clientInfo': {'name': 'Old', 'version': '1'}},
      });
      expect(status, 200);
      expect(result(body)['protocolVersion'], '2025-06-18');
      expect(result(body)['serverInfo'], {'name': 'C.A.W', 'version': 'test'});
      expect(headers.value('mcp-session-id'), isNull);
      (status, _, body) = await post({'jsonrpc': '2.0', 'method': 'notifications/initialized'},
          headers: {'MCP-Protocol-Version': '2025-06-18'});
      expect(status, 202);
      expect(body, isNull);
      (status, _, body) = await post({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'}, headers: {'MCP-Protocol-Version': '2025-06-18'});
      expect(status, 200);
      expect(result(body)['tools'], isNotEmpty);
      (status, _, body) = await post({'jsonrpc': '2.0', 'id': 3, 'method': 'ping'});
      expect(status, 200);
      expect(result(body), isEmpty);
    });

    test('an unknown version in initialize gets the newest earlier one', () async {
      final (_, _, body) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2024-01-01'}});
      expect(result(body)['protocolVersion'], McpVersions.legacy.first);
    });

    test('switched off, initialize is refused with the supported versions', () async {
      settings.legacyClients = false;
      final (status, _, body) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}});
      expect(status, 400);
      expect(error(body)['code'], RpcCodes.unsupportedProtocolVersion);
      expect((error(body)['data'] as Map)['supported'], [_v]);
    });
  });

  group('the listener', () {
    test('a missing or wrong token is 401', () async {
      var (status, headers, _) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, token: 'caw_mcp_wrong');
      expect(status, 401);
      expect(headers.value('www-authenticate'), startsWith('Bearer'));
      final old = settings.token;
      settings.regenerateToken();
      (status, _, _) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, token: old);
      expect(status, 401);
    });

    test('a foreign Origin is 403; an allowed one passes', () async {
      var (status, _, body) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, headers: {'Origin': 'http://evil.example'});
      expect(status, 403);
      expect((body as Map).containsKey('id'), false);
      settings = ConnectorSettings.fromJson({...settings.toJson(), 'port': 1024, 'allowedOrigins': ['http://localhost:3000']});
      (status, _, _) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, headers: {'Origin': 'http://localhost:3000'});
      expect(status, 200);
    });

    test('a Host that is not this machine is 403 (DNS rebinding)', () async {
      final (status, _, _) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, headers: {'Host': 'evil.example'});
      expect(status, 403);
    });

    test('an oversize body is 413', () async {
      settings.maxRequestBytes = 16 * 1024;
      final big = jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'ping', 'params': {'pad': 'x' * 20000}});
      final (status, _, _) = await post(big);
      expect(status, 413);
    });

    test('malformed JSON is a parse error; a batch and a non-request are invalid', () async {
      var (status, _, body) = await post('{"jsonrpc": "2.0", "id": 1, ');
      expect(status, 400);
      expect(error(body)['code'], RpcCodes.parseError);
      (status, _, body) = await post('[' * 100 + ']' * 100);
      expect(error(body)['code'], RpcCodes.parseError);
      (status, _, body) = await post([{'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}]);
      expect(error(body)['code'], RpcCodes.invalidRequest);
      (status, _, body) = await post({'jsonrpc': '1.0', 'id': 1, 'method': 'ping'});
      expect(error(body)['code'], RpcCodes.invalidRequest);
      (status, _, body) = await post({'jsonrpc': '2.0', 'id': null, 'method': 'ping'});
      expect(error(body)['code'], RpcCodes.invalidRequest);
    });

    test('GET and DELETE are 405, another path 404, another content type 415', () async {
      var (status, headers, _) = await post(null, method: 'GET');
      expect(status, 405);
      expect(headers.value('allow'), 'POST');
      (status, _, _) = await post(null, method: 'DELETE');
      expect(status, 405);
      (status, _, _) = await post({'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, path: '/other');
      expect(status, 404);
      (status, _, _) = await post('x', headers: {'Content-Type': 'text/plain'});
      expect(status, 415);
    });

    test('past the rate limit it is 429 with Retry-After', () async {
      settings.requestsPerMinute = 10;
      var last = 0;
      HttpHeaders? h;
      for (var i = 0; i < 11; i++) {
        final (status, headers, _) = await post({'jsonrpc': '2.0', 'id': i, 'method': 'ping'});
        last = status;
        h = headers;
      }
      expect(last, 429);
      expect(h!.value('retry-after'), isNotNull);
    });
  });
}

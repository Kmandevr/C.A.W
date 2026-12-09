// The AI connector's MCP server over real HTTP (packages/caw_collab/lib/mcp/): MCP 2026-07-28 requests with their
// headers, earlier clients' initialize (2025-06-18 and 2025-11-25 as ChatGPT's docs cite them), tools/list and
// tools/call, the tools' annotations and the guide's first 512 characters, the protocol's errors, the listener's guards
// (token, Origin, Host, size, malformed JSON, methods, rate limit) and the opt-in secret link.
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
  late bool reachable;
  late CawAgentTools tools;

  setUp(() async {
    ws = FakeWorkspace();
    settings = ConnectorSettings(enabled: true, port: 0, autoAllow: AutoAllow.allButNative);
    final book = AgentEditBook(workspace: ws, settings: () => settings);
    tools = CawAgentTools(workspace: ws, book: book, settings: () => settings);
    final core = McpServer(
        tools: tools, serverName: 'C.A.W', serverVersion: 'test', instructions: cawAgentInstructions,
        allowLegacy: () => settings.legacyClients);
    reachable = true;
    http = McpHttpServer(core: core, settings: () => settings, linkReachable: () => reachable);
    port = await http.start();
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await http.stop();
  });

  /// Sends [body] (encoded as JSON unless a String) and returns the status, headers and decoded body.
  Future<(int, HttpHeaders, Object?)> post(Object? body,
      {Map<String, String>? headers, String? token, String path = '/mcp', String method = 'POST', bool auth = true}) async {
    final req = await client.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
    if (auth) req.headers.set('Authorization', 'Bearer ${token ?? settings.token}');
    req.headers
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

  group('earlier clients ChatGPT may be (2025-06-18, 2025-11-25)', () {
    for (final v in ['2025-06-18', '2025-11-25']) {
      test('initialize with $v, then tools/list and a call with that version header', () async {
        var (status, _, body) = await post({
          'jsonrpc': '2.0', 'id': 1, 'method': 'initialize',
          'params': {'protocolVersion': v, 'capabilities': <String, Object?>{}, 'clientInfo': {'name': 'openai-mcp', 'version': '1.0.0'}},
        });
        expect(status, 200);
        expect(result(body)['protocolVersion'], v);
        expect(result(body)['instructions'], cawAgentInstructions);
        expect(result(body)['capabilities'], {'tools': {'listChanged': false}});
        (status, _, _) = await post({'jsonrpc': '2.0', 'method': 'notifications/initialized'}, headers: {'MCP-Protocol-Version': v});
        expect(status, 202);
        (status, _, body) = await post({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list', 'params': {'_meta': {'progressToken': 1}}},
            headers: {'MCP-Protocol-Version': v});
        expect(status, 200);
        expect(result(body)['tools'], isNotEmpty);
        (status, _, body) = await post({'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {'name': 'caw_status', 'arguments': {}}},
            headers: {'MCP-Protocol-Version': v});
        expect(status, 200);
        expect(result(body)['isError'], false);
      });
    }
  });

  test('an earlier client keeps the name its initialize declared, cleaned and cut', () async {
    final log = ActivityLog();
    final ws2 = FakeWorkspace();
    final core = McpServer(
        tools: CawAgentTools(workspace: ws2, book: AgentEditBook(workspace: ws2, settings: () => settings), settings: () => settings),
        serverName: 'C.A.W', serverVersion: 'test', instructions: cawAgentInstructions, log: log);
    const v = McpRequestMeta(protocolVersion: '2025-06-18');
    await core.handle(jsonEncode({
      'jsonrpc': '2.0', 'id': 1, 'method': 'initialize',
      'params': {'protocolVersion': '2025-06-18', 'clientInfo': {'name': 'Claude\u202e${'x' * 80}', 'version': '1'}},
    }), const McpRequestMeta());
    await core.handle(jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {'name': 'caw_status', 'arguments': {}}}), v);
    final client = log.entries.last.client;
    expect(client, startsWith('Claude'));
    expect(client, isNot(contains('AI client')));
    expect(client.contains('\u202e'), false);
    expect(client.length, lessThanOrEqualTo(41 + 2), reason: 'name cut to 40 and an ellipsis, then the version');
  });

  group('tool annotations and the guide', () {
    test('every tool that only reads says readOnlyHint; tools that delete or overwrite say destructiveHint', () async {
      final (_, _, body) = await modern('tools/list');
      final tools = {for (final t in result(body)['tools'] as List) (t as Map)['name']: t['annotations'] as Map};
      const reads = ['caw_status', 'caw_project_summary', 'caw_list_tracks', 'caw_read_node', 'caw_read_code', 'caw_schema',
        'caw_list_templates', 'caw_list_components', 'caw_propose_edit', 'caw_edit_status', 'caw_list_edits', 'caw_analyse',
        'caw_context', 'caw_read_notes', 'caw_harmony', 'caw_help', 'caw_list_presets', 'caw_component_params', 'caw_device_params',
        'caw_mix_check', 'caw_note', 'caw_music_guide', 'caw_context_files', 'caw_list_projects', 'caw_audition',
        'caw_compare', 'caw_chat_read'];
      const destructive = ['caw_apply_edit', 'caw_write_pattern', 'caw_undo_edit', 'caw_edit_notes',
        'caw_set_automation', 'caw_set_track', 'caw_set_song', 'caw_delete', 'caw_level', 'caw_master', 'caw_batch',
        'caw_arrange', 'caw_modulate', 'caw_branch'];
      for (final MapEntry(:key, :value) in tools.entries) {
        expect(value['readOnlyHint'], reads.contains(key), reason: '$key readOnlyHint');
        if (!reads.contains(key)) expect(value['destructiveHint'], destructive.contains(key), reason: '$key destructiveHint');
      }
      expect(tools.keys, containsAll([...reads, ...destructive]));
    });

    test('the guide names every tool: one line each in instructions, an example in caw_help, no stale entries', () async {
      final names = CawAgentTools.toolNames.toList();
      expect(cawToolHelp.keys.toSet(), names.toSet());
      final help = await tools.call('caw_help', const {}, const McpCaller(clientName: 'Test', protocolVersion: '2026-07-28'));
      for (final n in names) {
        expect(cawAgentInstructions, contains('- $n: '), reason: n);
        expect(help.text, contains('- $n: '), reason: n);
        expect(cawToolHelp[n]!.example, isNotEmpty, reason: n);
      }
      for (final fact in ['pattern text', 'bend', 'loop_bars', 'loop length', 'ask', '100 s', 'must stay', 'Workflow']) {
        expect(cawAgentInstructions, contains(fact));
      }
      // Each example's arguments are JSON the tool's schema names.
      final schemas = {for (final t in tools.tools) t.name: t.inputSchema};
      for (final n in names) {
        final args = jsonDecode(cawToolHelp[n]!.example) as Map;
        final props = (schemas[n]!['properties'] as Map?) ?? const {};
        expect(props.keys, containsAll(args.keys), reason: n);
      }
    });

    test('the guide\'s first paragraph stands alone within 512 characters, on the server too', () {
      for (final guide in [cawAgentInstructions, '$cawServerInstructionsLead $cawAgentInstructions']) {
        final first = guide.split('\n\n').first;
        expect(first.length, lessThanOrEqualTo(512), reason: first);
        expect(first, endsWith('.'));
        for (final must in ['C.A.W', 'caw_status', 'pending', 'caw_edit_status', 'caw_undo_edit']) {
          expect(first, contains(must));
        }
      }
    });
  });

  group('the secret link', () {
    Map<String, Object?> init([Object id = 1]) => {
          'jsonrpc': '2.0', 'id': id, 'method': 'initialize',
          'params': {'protocolVersion': '2025-06-18', 'capabilities': <String, Object?>{}, 'clientInfo': {'name': 'openai-mcp'}},
        };
    String link() => mcpLinkPath(settings.linkSecret);

    test('is off by default and its secret is apart from the token', () async {
      final fresh = ConnectorSettings();
      expect(fresh.linkAccess, false);
      expect(isLinkSecret(fresh.linkSecret), true);
      expect(isAgentToken(fresh.linkSecret), false);
      expect(fresh.linkSecret.contains(fresh.token.substring(agentTokenPrefix.length)), false);
      expect(ConnectorSettings.fromJson(const {}).linkAccess, false);
      final (status, _, body) = await post(init(), path: link(), auth: false);
      expect(status, 404);
      expect(body, isNull);
      expect(http.linkActive, false);
    });

    test('on, it answers with no Authorization header, and the bearer path still works', () async {
      settings.linkAccess = true;
      expect(http.linkActive, true);
      var (status, _, body) = await post(init(), path: link(), auth: false);
      expect(status, 200);
      expect(result(body)['protocolVersion'], '2025-06-18');
      (status, _, body) = await post({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
          path: link(), auth: false, headers: {'MCP-Protocol-Version': '2025-06-18'});
      expect(status, 200);
      expect(result(body)['tools'], isNotEmpty);
      (status, _, _) = await post(null, path: link(), auth: false, method: 'GET');
      expect(status, 405);
      (status, _, _) = await post(init(), auth: false);
      expect(status, 401, reason: '/mcp itself still wants the token');
      (status, _, _) = await post(init());
      expect(status, 200);
    });

    test('a wrong secret is 404 and counts toward the lockout; the right link still passes it', () async {
      settings.linkAccess = true;
      final wrong = mcpLinkPath(newLinkSecret());
      for (var i = 0; i < HttpLimits.failedAuthPerMinute; i++) {
        final (status, _, body) = await post(init(), path: i.isEven ? wrong : '/mcp/x', auth: false);
        expect(status, 404);
        expect(body, isNull);
      }
      var (status, headers, _) = await post(init(), path: wrong, auth: false);
      expect(status, 429);
      expect(headers.value('retry-after'), '60');
      (status, _, _) = await post(init(), token: 'caw_mcp_wrong');
      expect(status, 429, reason: 'one lockout for tokens and paths');
      (status, _, _) = await post(init(), path: link(), auth: false);
      expect(status, 200);
      (status, _, _) = await post(init());
      expect(status, 200);
    });

    test('wrong paths count toward the lockout with the link off too', () async {
      for (var i = 0; i < HttpLimits.failedAuthPerMinute; i++) {
        expect((await post(init(), path: '/other', auth: false)).$1, 404);
      }
      expect((await post(init(), path: '/other', auth: false)).$1, 429);
    });

    test('is refused on the local network and while the host says it is not reachable', () async {
      settings
        ..linkAccess = true
        ..bind = ConnectorBind.lan;
      expect(http.linkActive, false);
      expect((await post(init(), path: link(), auth: false)).$1, 404);
      settings.bind = ConnectorBind.localhost;
      reachable = false;
      expect(http.linkActive, false);
      expect((await post(init(), path: link(), auth: false)).$1, 404);
      reachable = true;
      expect((await post(init(), path: link(), auth: false)).$1, 200);
    });

    test('a new secret, or turning it off, kills the old link', () async {
      settings.linkAccess = true;
      final old = link();
      settings.regenerateLinkSecret();
      expect((await post(init(), path: old, auth: false)).$1, 404);
      expect((await post(init(), path: link(), auth: false)).$1, 200);
      final before = settings.linkSecret;
      settings.linkAccess = false;
      expect(settings.linkSecret, isNot(before));
      settings.linkAccess = true;
      expect((await post(init(), path: mcpLinkPath(before), auth: false)).$1, 404);
      final token = settings.token;
      settings.linkAccess = false;
      expect(settings.token, token, reason: 'the bearer token is not touched');
    });

    test('the secret never reaches the activity log or a reply', () async {
      final log = ActivityLog();
      final ws2 = FakeWorkspace();
      final book = AgentEditBook(workspace: ws2, settings: () => settings);
      final core = McpServer(
          tools: CawAgentTools(workspace: ws2, book: book, settings: () => settings),
          serverName: 'C.A.W', serverVersion: 'test', instructions: cawAgentInstructions, log: log);
      final logged = McpHttpServer(core: core, settings: () => settings, linkReachable: () => true);
      final p = await logged.start();
      settings.linkAccess = true;
      final replies = StringBuffer();
      try {
        for (final (path, body) in [
          (link(), init()),
          (link(), {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {'name': 'caw_status', 'arguments': {}}}),
          (link(), {'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {'name': 'nope'}}),
          (link(), {'jsonrpc': '2.0', 'id': 4, 'method': 'nope'}),
          ('${link()}x', init()),
        ]) {
          final req = await client.post('127.0.0.1', p, path);
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(body));
          final res = await req.close();
          replies
            ..write(res.headers)
            ..write(await utf8.decodeStream(res));
        }
      } finally {
        await logged.stop();
      }
      final secret = settings.linkSecret;
      expect(log.entries, isNotEmpty);
      expect(jsonEncode(log.toStorage()).contains(secret), false);
      expect(replies.toString().contains(secret), false);
      expect(jsonEncode(log.toStorage()).contains('/mcp/'), false);
    });

    test('round-trips through the settings file; a malformed secret is replaced', () {
      settings.linkAccess = true;
      final back = ConnectorSettings.fromJson(settings.toJson());
      expect(back.linkAccess, true);
      expect(back.linkSecret, settings.linkSecret);
      expect(back.tokenReplaced, false);
      final bad = ConnectorSettings.fromJson({...settings.toJson(), 'linkSecret': settings.token});
      expect(bad.linkSecret, isNot(settings.token));
      expect(isLinkSecret(bad.linkSecret), true);
      expect(bad.tokenReplaced, true);
      expect(bad.token, settings.token);
    });
  });

  group('a cloud AI\'s Origin', () {
    const foreign = {'Origin': 'https://chatgpt.com'};
    final ping = {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'};

    test('with a valid secret link it passes, with no CORS headers', () async {
      settings.linkAccess = true;
      final (status, headers, _) = await post(ping, path: mcpLinkPath(settings.linkSecret), auth: false, headers: foreign);
      expect(status, 200);
      expect(headers.value('access-control-allow-origin'), isNull);
    });

    test('with a valid bearer token while the public tunnel is up it passes, with no CORS headers', () async {
      settings.publicTunnel = true;
      var (status, headers, _) = await post(ping, headers: foreign);
      expect(status, 200);
      expect(headers.value('access-control-allow-origin'), isNull);
      (status, _, _) = await post(null, method: 'OPTIONS', headers: foreign, auth: false);
      expect(status, 403, reason: 'a preflight carries no token');
      reachable = false;
      (status, _, _) = await post(ping, headers: foreign);
      expect(status, 403, reason: 'tunnel not up');
    });

    test('with a valid bearer token on the local network, or with no tunnel, it is 403 as before', () async {
      settings
        ..publicTunnel = true
        ..bind = ConnectorBind.lan;
      expect((await post(ping, headers: foreign)).$1, 403);
      settings
        ..bind = ConnectorBind.localhost
        ..publicTunnel = false;
      expect((await post(ping, headers: foreign)).$1, 403);
      settings.linkAccess = true;
      expect((await post(ping, headers: foreign)).$1, 403, reason: 'the link alone does not excuse a bearer request');
    });

    test('with no or wrong credentials it is 403 as before, and a wrong link still counts', () async {
      settings
        ..publicTunnel = true
        ..linkAccess = true;
      expect((await post(ping, headers: foreign, auth: false)).$1, 403);
      expect((await post(ping, headers: foreign, token: 'caw_mcp_wrong')).$1, 403);
      for (var i = 0; i < HttpLimits.failedAuthPerMinute; i++) {
        expect((await post(ping, path: mcpLinkPath(newLinkSecret()), auth: false, headers: foreign)).$1, 403);
      }
      expect((await post(ping, path: '/mcp/x', auth: false)).$1, 429, reason: 'wrong links with an Origin were counted');
      settings
        ..publicTunnel = false
        ..linkAccess = false;
      expect((await post(ping, headers: foreign)).$1, 403);
    });
  });
}

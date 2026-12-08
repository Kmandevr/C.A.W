// caw-mcp, the stdio bridge to C.A.W's AI connector, against a fake endpoint: each stdin line becomes one POST
// with the bearer token and MCP's headers, answers come back one per line (an error without an id gets the
// request's), notifications are not answered, an https endpoint is pinned to its certificate's fingerprint, and a
// bad command line is refused.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:caw_collab/caw_collab.dart';
import 'package:caw_collab/mcp.dart' show newAgentToken;
import 'package:flutter_test/flutter_test.dart';

import '../packages/caw_collab/bin/caw_mcp.dart' as caw_mcp;

/// A fake connector that records each request and answers with [answer].
class FakeEndpoint {
  FakeEndpoint(this.server, this.answer) {
    server.listen((req) async {
      final body = await utf8.decodeStream(req);
      seen.add((headers: req.headers, body: body));
      final (status, type, text) = answer(jsonDecode(body) as Map);
      req.response.statusCode = status;
      if (type != null) req.response.headers.contentType = ContentType.parse(type);
      req.response.write(text);
      await req.response.close();
    });
  }
  final HttpServer server;
  final (int, String?, String) Function(Map request) answer;
  final seen = <({HttpHeaders headers, String body})>[];

  String get url => '${_secure ? 'https' : 'http'}://127.0.0.1:${server.port}/mcp';
  bool _secure = false;

  static (int, String?, String) echo(Map r) {
    if (r['id'] == null) return (202, null, '');
    if (r['method'] == 'initialize') {
      return (200, 'application/json', jsonEncode({'jsonrpc': '2.0', 'id': r['id'], 'result': {'protocolVersion': '2025-06-18'}}));
    }
    if (r['method'] == 'fail') return (400, 'application/json', jsonEncode({'jsonrpc': '2.0', 'id': null, 'error': {'code': -32600, 'message': 'no'}}));
    if (r['method'] == 'stream') {
      return (200, 'text/event-stream', 'event: message\ndata: ${jsonEncode({'jsonrpc': '2.0', 'id': r['id'], 'result': {'s': 1}})}\n\n');
    }
    if (r['method'] == 'html') return (500, 'text/html', '<html>oops</html>');
    return (200, 'application/json', jsonEncode({'jsonrpc': '2.0', 'id': r['id'], 'result': {'echo': r['method']}}));
  }
}

/// Runs the bridge over [lines] and returns its exit code, its stdout lines and its stderr.
Future<(int, List<Map<String, Object?>>, String)> bridge(List<String> args, List<Object> lines, {Map<String, String> env = const {}}) async {
  final out = StringBuffer(), err = StringBuffer();
  final input = Stream<List<int>>.fromIterable([
    for (final l in lines) utf8.encode('${l is String ? l : jsonEncode(l)}\n'),
  ]);
  final code = await caw_mcp.run(args, input: input, output: out, err: err, environment: env);
  final answers = [
    for (final l in const LineSplitter().convert(out.toString()))
      if (l.trim().isNotEmpty) (jsonDecode(l) as Map).cast<String, Object?>()
  ];
  return (code, answers, err.toString());
}

void main() {
  final token = newAgentToken();
  late FakeEndpoint plain;
  late Directory tmp;
  late String tokenFile;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('caw_mcp_bridge_');
    tokenFile = '${tmp.path}/token';
    File(tokenFile).writeAsStringSync('$token\n');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  setUp(() async => plain = FakeEndpoint(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), FakeEndpoint.echo));
  tearDown(() => plain.server.close(force: true));

  test('forwards each line with the token and MCP headers, and passes the answers back', () async {
    final meta = {'io.modelcontextprotocol/protocolVersion': '2026-07-28'};
    final (code, answers, err) = await bridge(['--url', plain.url, '--token-file', tokenFile], [
      {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call', 'params': {'name': 'read_project', '_meta': meta}},
      {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
      {'jsonrpc': '2.0', 'id': 'r', 'method': 'resources/read', 'params': {'uri': 'caw://project/ünï', '_meta': meta}},
      {'jsonrpc': '2.0', 'id': 3, 'method': 'stream'},
    ]);
    expect(code, caw_mcp.exitOk, reason: err);
    expect(answers.map((a) => a['id']), unorderedEquals([1, 'r', 3]), reason: 'nothing for the notification');
    expect(answers.firstWhere((a) => a['id'] == 3)['result'], {'s': 1}, reason: 'an event stream answer');
    final call = plain.seen.firstWhere((s) => s.body.contains('tools/call'));
    expect(call.headers.value(HttpHeaders.authorizationHeader), 'Bearer $token');
    expect(call.headers.value('MCP-Protocol-Version'), '2026-07-28');
    expect(call.headers.value('Mcp-Method'), 'tools/call');
    expect(call.headers.value('Mcp-Name'), 'read_project');
    expect(call.headers.value(HttpHeaders.acceptHeader), contains('text/event-stream'));
    final read = plain.seen.firstWhere((s) => s.body.contains('resources/read'));
    expect(read.headers.value('Mcp-Name'), startsWith('=?base64?'), reason: 'a header value that is not plain ASCII');
  });

  test('an earlier client\'s negotiated version goes on later requests, and errors get the request\'s id', () async {
    final (code, answers, err) = await bridge([], [
      {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}},
    ], env: {'CAW_MCP_URL': plain.url, 'CAW_MCP_TOKEN': token});
    expect(code, 0, reason: err);
    expect(plain.seen.single.headers.value('MCP-Protocol-Version'), isNull, reason: 'initialize negotiates it');
    expect(answers.single['result'], {'protocolVersion': '2025-06-18'});

    // In one run: initialize, then a request after it carries the version.
    final input = StreamController<List<int>>();
    final out = StringBuffer();
    final run = caw_mcp.run(['--url', plain.url, '--token-file', tokenFile], input: input.stream, output: out, err: StringBuffer(), environment: const {});
    input.add(utf8.encode('${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}})}\n'));
    while (!out.toString().contains('"id":1')) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    input.add(utf8.encode('${jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'fail'})}\n'));
    input.add(utf8.encode('${jsonEncode({'jsonrpc': '2.0', 'id': 4, 'method': 'html'})}\nnot json\n'));
    await input.close();
    expect(await run, 0);
    expect(plain.seen.last.headers.value('MCP-Protocol-Version'), anyOf('2025-06-18', isNull));
    final fail = plain.seen.firstWhere((s) => s.body.contains('"fail"'));
    expect(fail.headers.value('MCP-Protocol-Version'), '2025-06-18');
    final lines = [for (final l in const LineSplitter().convert(out.toString())) jsonDecode(l) as Map];
    expect(lines.firstWhere((l) => l['id'] == 2)['error'], containsPair('code', -32600));
    expect((lines.firstWhere((l) => l['id'] == 4)['error'] as Map)['message'], contains('HTTP 500'));
    expect(lines.firstWhere((l) => l['id'] == null)['error'], containsPair('code', -32700));
  });

  test('an unreachable connector is an error answer, not a crash', () async {
    final port = plain.server.port;
    await plain.server.close(force: true);
    final (code, answers, _) = await bridge(['--url', 'http://127.0.0.1:$port/mcp', '--token-file', tokenFile], [
      {'jsonrpc': '2.0', 'id': 9, 'method': 'tools/list'},
    ]);
    expect(code, 0);
    expect(answers.single['id'], 9);
    expect((answers.single['error'] as Map)['code'], -32000);
  });

  test('https is pinned to the given fingerprint', () async {
    final cert = HostCertificate.generate();
    final secure = FakeEndpoint(await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, cert.serverContext()), FakeEndpoint.echo)
      .._secure = true;
    addTearDown(() => secure.server.close(force: true));
    final ping = {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'};
    var (code, answers, err) = await bridge(['--url', secure.url, '--token-file', tokenFile, '--fingerprint', cert.fingerprint], [ping]);
    expect(code, 0, reason: err);
    expect(answers.single['result'], {'echo': 'ping'});
    final other = HostCertificate.generate();
    (code, answers, err) = await bridge(['--url', secure.url, '--token-file', tokenFile, '--fingerprint', other.fingerprint], [ping]);
    expect(answers.single['error'], isNotNull);
    expect(secure.seen, hasLength(1), reason: 'nothing sent to a certificate that is not the pinned one');
  });

  test('a bad command line is refused', () async {
    Future<String> refused(List<String> args, [Map<String, String> env = const {}]) async {
      final (code, _, err) = await bridge(args, const [], env: env);
      expect(code, caw_mcp.exitBadArgs, reason: '$args');
      return err;
    }

    await refused([]);
    final notAToken = '${tmp.path}/not-a-token';
    File(notAToken).writeAsStringSync('not-a-token');
    await refused(['--url', plain.url, '--token-file', notAToken]);
    final argv = await refused(['--url', plain.url, '--token', token]);
    expect(argv, contains('--token-file'), reason: 'a token on the command line is refused');
    expect(argv, isNot(contains(token)), reason: 'and never echoed');
    expect(await refused(['--url', 'http://192.0.2.5:47615/mcp', '--token-file', tokenFile]), contains('http'));
    await refused(['--url', 'https://127.0.0.1:1/mcp', '--token-file', tokenFile, '--fingerprint', 'abc']);
    await refused(['--url', plain.url, '--token-file', tokenFile, '--what']);
    final version = StringBuffer();
    expect(await caw_mcp.run(['--version'], input: const Stream.empty(), output: version, err: StringBuffer(), environment: const {}), 0);
    expect(version.toString(), startsWith('caw-mcp '));
  });
}

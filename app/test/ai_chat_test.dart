// The connector's session chat tools (caw_collab mcp/chat_tools.dart): caw_chat_read is a read; caw_chat_send is
// checked as a plain edit (it lands at the default level and waits under "reads only"), as the AI itself, and the
// request it waits under never holds the message's text (requests are kept across restarts).
import 'dart:convert';

import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/project.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

class FakeChat implements AgentChat {
  bool inSession = true;
  final lines = <AgentChatLine>[];
  final sent = <(String, String)>[];

  @override
  List<AgentChatLine>? recent(AgentIdentity agent) => inSession ? List.of(lines) : null;

  @override
  void send(String text, AgentIdentity agent) {
    if (!inSession) throw StateError('No live session is open to chat in');
    sent.add((text, agent.id));
  }
}

void main() {
  late FakeChat chat;
  late ConnectorSettings settings;
  late AgentEditBook book;
  late CawAgentTools tools;
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');

  setUp(() {
    final ws = AppAgentWorkspace(FakeAgentHost(ProjectDoc(id: 'song', name: 'Song')));
    chat = FakeChat()
      ..lines.addAll(const [
        AgentChatLine(id: 'a-1', from: 'kim', label: 'Kim @fedc-ba98', text: 'Hi', at: 0),
        AgentChatLine(id: 'a-2', from: 'agent', label: 'Claude (Me\'s AI)', text: 'Hello', at: 1000, mine: true),
        AgentChatLine(id: 'a-3', from: 'kim', label: 'Kim @fedc-ba98', text: 'Bass on 9?', at: 2000),
      ]);
    settings = ConnectorSettings(approvalWaitSeconds: 0);
    book = AgentEditBook(workspace: ws, settings: () => settings);
    tools = CawAgentTools(workspace: ws, book: book, settings: () => settings, chat: chat);
  });

  test('the tools are a read and a plain edit', () {
    expect(CawAgentTools.categoryOf('caw_chat_read'), AgentCategory.read);
    expect(CawAgentTools.categoryOf('caw_chat_send'), AgentCategory.edit);
  });

  test('caw_chat_read gives the newest messages, after an id, with the AI\'s own marked', () async {
    final r = await tools.call('caw_chat_read', const {'limit': 2}, caller);
    expect(r.isError, isFalse);
    final m = r.structured!['messages'] as List;
    expect(m.map((x) => (x as Map)['text']), ['Hello', 'Bass on 9?']);
    expect((m.first as Map)['mine'], isTrue);
    expect(r.structured!['more'], 1);
    final after = await tools.call('caw_chat_read', const {'after': 'a-2'}, caller);
    expect((after.structured!['messages'] as List).single, containsPair('id', 'a-3'));
    chat.inSession = false;
    expect((await tools.call('caw_chat_read', const {}, caller)).isError, isTrue);
  });

  test('caw_chat_send goes at once at the default level, as the AI', () async {
    final r = await tools.call('caw_chat_send', const {'text': 'Done: listen from bar 9'}, caller);
    expect(r.isError, isFalse);
    expect(chat.sent, [('Done: listen from bar 9', AgentIdentity.local.id)]);
  });

  test('under "reads only" it waits for the user, and the kept request never holds the text', () async {
    settings = ConnectorSettings(approvalWaitSeconds: 0, autoAllow: AutoAllow.reads);
    final r = await tools.call('caw_chat_send', const {'text': 'my secret lyric'}, caller);
    expect(chat.sent, isEmpty);
    expect(r.structured!['status'], 'pending');
    final kept = jsonEncode([for (final q in book.all) q.toStorage()]);
    expect(kept.contains('secret lyric'), isFalse);
    expect(book.pending.single.label, chatSendLabel);
  });

  test('a send outside a session or with bad text fails plainly', () async {
    chat.inSession = false;
    final r = await tools.call('caw_chat_send', const {'text': 'hi'}, caller);
    expect(r.isError, isTrue);
    expect(r.text, contains('No live session'));
    expect(() => tools.call('caw_chat_send', const {'text': '  '}, caller), throwsArgumentError);
  });
}

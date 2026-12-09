// caw_batch with several caw_set_parameter steps on one device (tester, 1.1.4-alpha.7): each step sees the earlier
// steps' values, every value lands, the summary counts values, a step that sets a value it already has is an
// unchanged no-op inside a batch, a second batch answers with its status too, and a sidechain key given as a device's
// key reads back ({layer, tap}) is taken as {track, tap}.
import 'package:caw/engine/component_info.dart';
import 'package:caw/model/ai/ai_actions.dart';
import 'package:caw/model/ai/ai_workspace.dart';
import 'package:caw/model/app_state.dart';
import 'package:caw/model/instance_ids.dart';
import 'package:caw/model/project.dart';
import 'package:caw/model/settings.dart';
import 'package:caw_collab/mcp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_fake_host.dart';

void main() {
  const caller = McpCaller(clientName: 'Test', protocolVersion: '2026-07-28');
  late FakeAgentHost host;
  late CawAgentTools tools;

  setUp(() {
    host = FakeAgentHost(ProjectDoc(id: 'song', name: 'Song', bpm: 120, layers: [
      LayerDoc(id: 'keys', name: 'Keys', color: 0, components: [ComponentUseDoc('caw.eq'), ComponentUseDoc('caw.eq')]),
    ]))
      ..components = const [
        NativeComponentInfo(id: 'caw.eq', name: 'EQ', role: 'effect', parameters: [
          ComponentParameterInfo(id: 'freq', name: 'Freq', defaultValue: 1000, min: 20, max: 20000),
          ComponentParameterInfo(id: 'gain', name: 'Gain', defaultValue: 0, min: -24, max: 24),
          ComponentParameterInfo(id: 'q', name: 'Q', defaultValue: 1, min: 0.1, max: 10),
        ]),
      ];
    final ws = AppAgentWorkspace(host);
    final settings = ConnectorSettings(approvalWaitSeconds: 0)..autoAllow = AutoAllow.everything;
    tools = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
  });

  List<ComponentUseDoc> eqs() => host.project.layers.single.components;
  Map<String, Object?> step(String device, String param, num value) =>
      {'tool': 'caw_set_parameter', 'args': {'device': device, 'param': param, 'value': value}};

  test('several parameters of one device in one batch all land, and the summary counts values', () async {
    final a = eqs()[0].uid, b = eqs()[1].uid;
    final r = await tools.call('caw_batch', {'steps': [
      step(a, 'freq', 450), step(a, 'gain', -6), step(a, 'q', 4),
      step(b, 'freq', 3000), step(b, 'gain', 2),
    ]}, caller);
    expect(r.isError, isFalse, reason: r.text);
    expect(r.structured!['status'], 'applied');
    expect(eqs()[0].params, {'freq': 450.0, 'gain': -6.0, 'q': 4.0});
    expect(eqs()[1].params, {'freq': 3000.0, 'gain': 2.0});
    final node = nodeOfProjectId(AppAgentWorkspace(host).readTree()!, 'device', a) ?? a;
    final read = await tools.call('caw_read_node', {'id': node}, caller);
    expect(read.text, allOf(contains('450'), contains('-6'), contains('4')));
    expect('${r.structured!['summary']}', contains('5 values'));

    // A second batch answers with its status as the first did.
    final again = await tools.call('caw_batch', {'steps': [step(a, 'gain', -3), step(a, 'q', 2)]}, caller);
    expect(again.isError, isFalse, reason: again.text);
    expect(again.structured!['status'], 'applied', reason: again.text);
    expect(eqs()[0].params, {'freq': 450.0, 'gain': -3.0, 'q': 2.0});
  });

  test('a step that sets the value a device already has is unchanged inside a batch; alone it still says so', () async {
    final a = eqs()[0].uid;
    await tools.call('caw_set_parameter', {'device': a, 'param': 'gain', 'value': -6}, caller);
    final r = await tools.call('caw_batch', {'steps': [step(a, 'gain', -6), step(a, 'q', 3)]}, caller);
    expect(r.isError, isFalse, reason: r.text);
    expect(eqs()[0].params, {'gain': -6.0, 'q': 3.0});
    expect(r.structured!['unchanged'], ['step 1 (caw_set_parameter)']);
    final alone = await tools.call('caw_set_parameter', {'device': a, 'param': 'gain', 'value': -6}, caller);
    expect(alone.isError, isTrue);
    expect(alone.text, contains('changes nothing'));
    final all = await tools.call('caw_batch', {'steps': [step(a, 'gain', -6), step(a, 'q', 3)]}, caller);
    expect(all.isError, isFalse, reason: 'a resent batch is no failure');
    expect(all.structured!['status'], 'unchanged');
    expect(all.structured!['unchanged'], hasLength(2));
    // A step that sets what an earlier step of the same batch set is unchanged too.
    final twice = await tools.call('caw_batch', {'steps': [step(a, 'q', 5), step(a, 'q', 5)]}, caller);
    expect(twice.structured!['status'], 'applied');
    expect(twice.structured!['unchanged'], ['step 2 (caw_set_parameter)']);
  });

  test('on the app state too: every value of a batch lands, a second batch included', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final s = AppState(settings: Settings())..starting = false;
    addTearDown(s.dispose);
    s.project = ProjectDoc(id: 'song', name: 'Song', bpm: 120, layers: [
      LayerDoc(id: 'keys', name: 'Keys', color: 0, components: [ComponentUseDoc('caw.eq'), ComponentUseDoc('caw.eq')]),
    ])..settleIds();
    final ws = AppAgentWorkspace(AppStateAgentHost(s));
    final settings = ConnectorSettings(approvalWaitSeconds: 0)..autoAllow = AutoAllow.everything;
    final t = CawAgentTools(workspace: ws, book: AgentEditBook(workspace: ws, settings: () => settings), settings: () => settings);
    List<ComponentUseDoc> eq() => s.project.layers.single.components;
    final a = eq()[0].uid, b = eq()[1].uid;
    final r = await t.call('caw_batch', {'steps': [step(a, 'freq', 450), step(a, 'gain', -6), step(b, 'freq', 3000), step(b, 'q', 2)]}, caller);
    expect(r.structured?['status'], 'applied', reason: r.text);
    expect(eq()[0].params, {'freq': 450.0, 'gain': -6.0});
    expect(eq()[1].params, {'freq': 3000.0, 'q': 2.0});
    final again = await t.call('caw_batch', {'steps': [step(a, 'q', 4), step(a, 'gain', -3), step(b, 'gain', 1)]}, caller);
    expect(again.structured?['status'], 'applied', reason: again.text);
    expect(eq()[0].params, {'freq': 450.0, 'gain': -3.0, 'q': 4.0});
    expect(eq()[1].params, {'freq': 3000.0, 'q': 2.0, 'gain': 1.0});
  });

  test('caw_add_device and caw_set_device take a key as {layer, tap}, as a device\'s key reads back', () async {
    host.project.layers.add(LayerDoc(id: 'kick', name: 'Kick', color: 1, instrument: ComponentUseDoc('caw.eq')));
    host.components = [...host.components, const NativeComponentInfo(id: 'org.caw.ducker', name: 'Ducker', role: 'effect')];
    final tree = AppAgentWorkspace(host).readTree()!;
    final keys = nodeOfProjectId(tree, 'track', 'keys')!;
    final r = await tools.call('caw_add_device', {'track': keys, 'component': 'org.caw.ducker', 'key': {'layer': 'kick', 'tap': 'post'}}, caller);
    expect(r.isError, isFalse, reason: r.text);
    final ducker = host.project.layers.first.components.last;
    expect(ducker.key?.toJson(), {'layer': 'kick', 'tap': 'post'});
    final back = await tools.call('caw_set_device', {'device': ducker.uid, 'key': {'layer': 'kick', 'tap': 'pre'}}, caller);
    expect(back.isError, isFalse, reason: back.text);
    expect(host.project.layers.first.components.last.key?.pre, isTrue);
    await expectLater(tools.call('caw_set_device', {'device': ducker.uid, 'key': {'layer': 'kick', 'track': keys}}, caller),
        throwsArgumentError);
  });
  test('the tester\'s duck: a key, then threshold, amount and attack in one batch, all read back, defaults included',
      () async {
    host.project.layers.add(LayerDoc(id: 'kick', name: 'Kick', color: 1, instrument: ComponentUseDoc('caw.eq')));
    host.project.layers.first.components.add(ComponentUseDoc('caw.duck', null, false, null, 1, 'Hard'));
    host.components = [
      ...host.components,
      const NativeComponentInfo(id: 'caw.duck', name: 'Duck', role: 'effect', parameters: [
        ComponentParameterInfo(id: 'threshold', name: 'Threshold', defaultValue: -20, min: -60, max: 0),
        ComponentParameterInfo(id: 'amount', name: 'Amount', defaultValue: 0.5, min: 0, max: 1),
        ComponentParameterInfo(id: 'attack', name: 'Attack', defaultValue: 10, min: 0, max: 100),
      ], presets: [ComponentPresetInfo(name: 'Hard', params: {'threshold': -30, 'amount': 0.9})]),
    ];
    final duck = host.project.layers.first.components.last.uid;
    final r = await tools.call('caw_batch', {'steps': [
      {'tool': 'caw_set_device', 'args': {'device': duck, 'key': {'layer': 'kick', 'tap': 'post'}}},
      step(duck, 'threshold', -20), // the default, over the preset's -30
      step(duck, 'amount', 0.8),
      step(duck, 'attack', 10), // the default, the preset leaves it
    ]}, caller);
    expect(r.structured?['status'], 'applied', reason: r.text);
    final node = nodeOfProjectId(AppAgentWorkspace(host).readTree()!, 'device', duck) ?? duck;
    final read = await tools.call('caw_read_node', {'id': node}, caller);
    final params = ((read.structured!['fields'] as Map)['params'] as Map);
    expect(params, {'threshold': -20.0, 'amount': 0.8, 'attack': 10.0}, reason: read.text);
  });
  test('a parameter after a preset load in the same batch is checked against the preset, not the old value', () async {
    host.components = [
      ...host.components,
      const NativeComponentInfo(id: 'caw.duck', name: 'Duck', role: 'effect', parameters: [
        ComponentParameterInfo(id: 'threshold', name: 'Threshold', defaultValue: -20, min: -60, max: 0),
        ComponentParameterInfo(id: 'amount', name: 'Amount', defaultValue: 0.5, min: 0, max: 1),
      ], presets: [ComponentPresetInfo(name: 'Hard', params: {'threshold': -30, 'amount': 0.9})]),
    ];
    host.project.layers.first.components.add(ComponentUseDoc('caw.duck', {'threshold': -10, 'amount': 0.5}));
    final duck = host.project.layers.first.components.last.uid;
    final r = await tools.call('caw_batch', {'steps': [
      {'tool': 'caw_set_device', 'args': {'device': duck, 'preset': 'Hard'}},
      step(duck, 'threshold', -10), // what it had before the batch, not after the preset
    ]}, caller);
    expect(r.structured?['status'], 'applied', reason: r.text);
    expect(r.structured?['unchanged'], isNull, reason: r.text);
    expect(host.project.layers.first.components.last.params, {'threshold': -10.0, 'amount': 0.9});
    // A batch whose steps change nothing between them, found only when applied, lists every step.
    final none = await tools.call('caw_batch', {'steps': [
      {'tool': 'caw_set_device', 'args': {'device': duck, 'preset': 'Hard'}},
      step(duck, 'threshold', -10),
      step(duck, 'amount', 0.9),
    ]}, caller);
    expect(none.structured?['status'], 'unchanged', reason: none.text);
    expect(none.structured?['unchanged'], hasLength(3));
  });

  test('caw_batch ignores extra top-level keys such as _meta', () async {
    final a = eqs()[0].uid;
    final r = await tools.call('caw_batch', {'_meta': {'progressToken': 1}, 'steps': [step(a, 'gain', -2)]}, caller);
    expect(r.structured?['status'], 'applied', reason: r.text);
  });
}

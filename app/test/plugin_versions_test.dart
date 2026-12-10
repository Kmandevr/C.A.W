// One plug-in in several formats is one entry: grouping, the default version, a saved or chosen one, and fallback.
import 'package:caw/engine/engine.dart' show PluginFormat;
import 'package:caw/model/plugin_versions.dart';
import 'package:flutter_test/flutter_test.dart';

PluginVersion v(String id, PluginFormat f, {String name = 'Surge XT', String vendor = 'Surge Synth Team', bool instrument = true}) =>
    PluginVersion(id: id, name: name, vendor: vendor, format: f, instrument: instrument);

void main() {
  test('format tags and punctuation do not split a plug-in', () {
    expect(pluginIdentity('Surge XT (VST3)'), pluginIdentity('surge-xt'));
    expect(pluginIdentity('OTT CLAP x64'), 'ott');
    expect(pluginIdentity('VST'), '');
  });

  test('one plug-in in three formats is one group, CLAP first', () {
    final g = groupPluginVersions([
      v('lv2.https://surge/xt', PluginFormat.lv2),
      v('vst3.ABCD', PluginFormat.vst3, name: 'Surge XT (VST3)'),
      v('org.surge-synth-team.surge-xt', PluginFormat.clap),
    ]);
    expect(g, hasLength(1));
    expect(g.single.map((x) => x.format), [PluginFormat.clap, PluginFormat.vst3, PluginFormat.lv2]);
  });

  test('different vendors, an unknown vendor, effect vs instrument, or a second copy of one format stay apart', () {
    final g = groupPluginVersions([
      v('a', PluginFormat.clap, name: 'Reverb', vendor: 'One', instrument: false),
      v('b', PluginFormat.vst3, name: 'Reverb', vendor: 'Two', instrument: false),
      v('c', PluginFormat.vst3, name: 'Reverb', vendor: '', instrument: false),
      v('d', PluginFormat.lv2, name: 'Reverb', vendor: '', instrument: false),
      v('e', PluginFormat.vst3, name: 'Reverb', vendor: 'One', instrument: true),
      v('f', PluginFormat.clap, name: 'Reverb', vendor: 'One', instrument: false),
    ]);
    expect(g.map((x) => x.map((y) => y.id).toList()), [
      ['a'], ['b'], ['c'], ['d'], ['e'], ['f'],
    ]);
  });

  test('the default is the preferred stable format; saved and chosen versions win', () {
    final g = groupPluginVersions([v('vst3.X', PluginFormat.vst3), v('clap.x', PluginFormat.clap)]).single;
    expect(pickPluginVersion(g)!.id, 'clap.x');
    expect(pickPluginVersion(g, unstable: {'clap.x'})!.id, 'vst3.X');
    expect(pickPluginVersion(g, unstable: {'clap.x', 'vst3.X'})!.id, 'clap.x');
    expect(pickPluginVersion(g, chosen: 'vst3.X')!.id, 'vst3.X');
    expect(pickPluginVersion(g, chosen: 'vst3.X', unstable: {'vst3.X'})!.id, 'clap.x');
    expect(pickPluginVersion(g, saved: 'vst3.X', chosen: 'clap.x')!.id, 'vst3.X');
    expect(pickPluginVersion(g, saved: 'gone')!.id, 'clap.x');
    expect(pickPluginVersion(const []), isNull);
  });

  test('fallback moves to the next stable version, then gives up', () {
    final g = groupPluginVersions([
      v('l', PluginFormat.lv2), v('c', PluginFormat.clap), v('v', PluginFormat.vst3),
    ]).single;
    expect(fallbackPluginVersion(g, 'c')!.id, 'v');
    expect(fallbackPluginVersion(g, 'v', unstable: {'c'})!.id, 'l');
    expect(fallbackPluginVersion(g, 'l', unstable: {'c', 'v'}), isNull);
  });
}

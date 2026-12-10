// The effect browser's recents and sort on disk: kept across a restart, and a pick or sort made before the file is read is merged, not overwritten.
import 'dart:io';

import 'package:caw/model/effect_recents.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late File file;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('caw-recents');
    file = File('${dir.path}/fx-recents.json');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('picks and the sort are kept across a restart', () async {
    final a = EffectRecents(file);
    await a.load();
    a.use('org.caw.reverb');
    a.use('org.caw.delay');
    a.setSort('name');
    await a.saved;
    final b = EffectRecents(file);
    await b.load();
    expect(b.ids, ['org.caw.delay', 'org.caw.reverb']);
    expect(b.sort, 'name');
  });

  test('a sort or pick made before the file is read wins over it and keeps its picks', () async {
    file.writeAsStringSync('{"recent": ["org.caw.eq", "org.caw.delay"], "sort": "kind"}');
    final r = EffectRecents(file);
    r.setSort('name');
    r.use('org.caw.delay');
    await r.load();
    expect(r.sort, 'name');
    expect(r.ids, ['org.caw.delay', 'org.caw.eq']);
    await r.saved;
    final again = EffectRecents(file);
    await again.load();
    expect(again.sort, 'name');
    expect(again.ids, ['org.caw.delay', 'org.caw.eq']);
  });
}

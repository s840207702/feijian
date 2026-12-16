import 'dart:convert';
import 'dart:io';

import 'package:feijian/src/services/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Windows 上真用 DPAPI 加解密（只在 Windows 上跑）。
void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('secret_store_win'));
  tearDown(() => tmp.delete(recursive: true));

  test('存进去是加密的，读出来一样；中文和特殊字符也不乱；删掉后读不到', () async {
    final file = File(p.join(tmp.path, 'secrets.json'));
    final store = DpapiSecretStore(file);
    const key = 'sk-测试Key_123/+=\$"\'`';
    await store.write('deepseek', key);
    expect(file.readAsStringSync(), isNot(contains('sk-')), reason: '文件里不能有明文');
    expect((jsonDecode(file.readAsStringSync()) as Map)['deepseek'], isA<Map>());
    expect(await store.read('deepseek'), key);
    expect(await DpapiSecretStore(file).read('deepseek'), key, reason: '新开一个也能读');
    await store.delete('deepseek');
    expect(await store.read('deepseek'), isNull);
  }, skip: Platform.isWindows ? null : '只在 Windows 上跑');

  test('旧版存的明文：读到后顺手加密', () async {
    final file = File(p.join(tmp.path, 'secrets.json'))..writeAsStringSync(jsonEncode({'doubao': 'ak-plain'}));
    final store = DpapiSecretStore(file);
    expect(await store.read('doubao'), 'ak-plain');
    expect(file.readAsStringSync(), isNot(contains('ak-plain')));
    expect(await store.read('doubao'), 'ak-plain');
  }, skip: Platform.isWindows ? null : '只在 Windows 上跑');
}

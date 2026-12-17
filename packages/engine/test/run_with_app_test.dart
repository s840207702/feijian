import 'dart:io';

import 'package:feijian_engine/feijian_engine.dart';
import 'package:test/test.dart';

void main() {
  test('runWithApp：和 Process.run 一样拿到输出和退出码', () async {
    final ok = await runWithApp(Platform.resolvedExecutable, ['--version']);
    expect(ok.exitCode, 0);
    expect('${ok.stdout}${ok.stderr}', contains('Dart'));
    final bad = await runWithApp(Platform.resolvedExecutable, ['没有这个文件.dart']);
    expect(bad.exitCode, isNot(0));
    expect('${bad.stderr}', isNotEmpty);
  });
}

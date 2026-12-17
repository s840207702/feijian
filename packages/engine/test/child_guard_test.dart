@TestOn('windows')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 非剪没了，它启动的程序也要没。另起一个 Dart 程序扮成非剪，看它启动的 ping 还在不在。
void main() {
  Future<bool> alive(int pid) async {
    final r = await Process.run('tasklist', ['/FI', 'PID eq $pid', '/FO', 'CSV', '/NH']);
    return '${r.stdout}'.contains('"$pid"');
  }

  Future<(Process, int)> app(List<String> args) async {
    final lib = await Isolate.resolvePackageUri(Uri.parse('package:feijian_engine/feijian_engine.dart'));
    final engine = p.dirname(p.dirname(lib!.toFilePath()));
    final config = (await Isolate.packageConfig)!.toFilePath();
    final proc = await Process.start(Platform.resolvedExecutable, [
      '--packages=$config',
      p.join(engine, 'test', 'fixtures', 'child_guard_app.dart'),
      ...args,
    ]);
    final line = await proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).first;
    return (proc, int.parse(line.trim()));
  }

  Future<bool> gone(int pid) async {
    for (var i = 0; i < 20; i++) {
      if (!await alive(pid)) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  test('正常退出时一起结束', () async {
    final (proc, child) = await app(['guard', 'exit']);
    await proc.exitCode;
    expect(await gone(child), isTrue);
  });

  test('被强行结束（闪退、任务管理器）时一起结束；还开着时不受影响', () async {
    final (proc, child) = await app(['guard']);
    expect(await alive(child), isTrue);
    proc.kill(ProcessSignal.sigkill);
    await proc.exitCode;
    expect(await gone(child), isTrue);
  });

  test('对照：没有绑上的会留在后台', () async {
    final (proc, child) = await app(['exit']);
    addTearDown(() => Process.killPid(child));
    await proc.exitCode;
    expect(await gone(child), isFalse);
  });
}

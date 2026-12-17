import 'dart:async';
import 'dart:io';

import 'package:feijian_engine/feijian_engine.dart';

/// 给 child_guard_test.dart 用：扮成非剪，启动一个要跑一分钟的程序，报出它的进程号，然后等着被结束（或自己退出）。
Future<void> main(List<String> args) async {
  final child = await Process.start('ping', ['-n', '60', '127.0.0.1']);
  if (args.contains('guard')) endWithApp(child);
  unawaited(child.stdout.drain<void>());
  stdout.writeln(child.pid);
  await stdout.flush();
  if (args.contains('exit')) exit(0);
  await Future<void>.delayed(const Duration(minutes: 1));
}

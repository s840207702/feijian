import 'dart:io';

import 'package:path/path.dart' as p;

import '../services/app_settings.dart';

/// 后台给 AI 用的那几份非剪在哪、闲着还是在干活，记在设置旁边的 `agents` 文件夹里（一份一个文件，名字是进程号）。
///
/// 一键更新要等所有的非剪都退出才换得了，而 AI 工具会让后台那份一直开着：更新前把闲着的先请走，
/// 正在干活的不动（这次先不换，下次退出时再换）。
class AgentPresence {
  AgentPresence({String? folder, int? process}) : _file = File(p.join(folder ?? defaultFolder(), '${process ?? pid}'));

  final File _file;

  static String defaultFolder() => p.join(p.dirname(AppSettings.instance.file.path), 'agents');

  static const _idle = 'idle', _busy = 'busy';

  /// 记不下来不影响干活，最多是更新时要等它退出。
  void mark({required bool busy}) {
    try {
      _file.parent.createSync(recursive: true);
      _file.writeAsStringSync(busy ? _busy : _idle);
    } on FileSystemException {
      // 见上。
    }
  }

  void leave() {
    try {
      _file.deleteSync();
    } on FileSystemException {
      // 没有就算了。
    }
  }

  /// 把闲着的都关掉。[isOurs]、[kill] 测试里换掉。
  static Future<void> dismissIdle({
    String? folder,
    Future<bool> Function(int process)? isOurs,
    bool Function(int process)? kill,
  }) async {
    final dir = Directory(folder ?? defaultFolder());
    if (!dir.existsSync()) return;
    try {
      for (final f in dir.listSync().whereType<File>()) {
        final id = int.tryParse(p.basename(f.path));
        if (id == null) continue;
        // 没正常退出留下的文件，进程号可能已经是别的程序的了：先看是不是非剪。
        final ours = await (isOurs ?? _isFeijian)(id);
        if (ours && f.readAsStringSync() == _busy) continue;
        if (ours) (kill ?? Process.killPid)(id);
        f.deleteSync();
      }
    } on FileSystemException {
      // 读不了就不管，更新那边会等。
    }
  }

  static Future<bool> _isFeijian(int id) async {
    try {
      if (Platform.isWindows) {
        final r = await Process.run('tasklist', ['/FI', 'PID eq $id', '/FO', 'CSV', '/NH']);
        return '${r.stdout}'.toLowerCase().contains('"feijian.exe"');
      }
      final r = await Process.run('ps', ['-o', 'args=', '-p', '$id']);
      final line = '${r.stdout}';
      return line.contains('/MacOS/feijian') && line.contains('--');
    } on ProcessException {
      return false;
    }
  }
}

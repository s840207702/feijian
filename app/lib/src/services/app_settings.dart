import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 应用设置，存成一个 JSON 文件（取代 4.0 的 config.ini）。
///
/// macOS：~/Library/Application Support/com.feige177.feijian/settings.json
/// Windows：%APPDATA%\feijian\settings.json
class AppSettings {
  AppSettings(this.file);

  final File file;
  Map<String, Object?>? _cache;

  static AppSettings? _instance;

  static AppSettings get instance => _instance ??= AppSettings(File(p.join(defaultDirectory(), 'settings.json')));

  /// 测试时替换成临时文件。
  static set instance(AppSettings value) => _instance = value;

  static String defaultDirectory() {
    final env = Platform.environment;
    if (Platform.isWindows) return p.join(env['APPDATA'] ?? env['USERPROFILE'] ?? '.', 'feijian');
    if (Platform.isMacOS) return p.join(env['HOME'] ?? '.', 'Library', 'Application Support', 'com.feige177.feijian');
    return p.join(env['HOME'] ?? '.', '.feijian');
  }

  Map<String, Object?> _load() {
    final cached = _cache;
    if (cached != null) return cached;
    try {
      return _cache = (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return _cache = {};
    }
  }

  String? getString(String key) => _load()[key] as String?;

  /// 先写文件，写成功了再改内存里的值：写不进去时抛出异常，本次运行和重启后看到的都还是旧值。
  ///
  /// 写之前重新读一遍文件，只改这一项（同时开着两个窗口时，不会用自己的旧缓存把另一个窗口刚存的设置盖掉）；
  /// 先写临时文件再改名，写到一半断电不会留下坏文件。
  Future<void> setString(String key, String value) {
    // 一个接一个地写：两处同时保存时，后一个要读到前一个写完的文件，也不会抢同一个临时文件。
    final done = _writing.then((_) => _write(key, value));
    _writing = done.catchError((_) {});
    return done;
  }

  Future<void> _writing = Future.value();

  Future<void> _write(String key, String value) async {
    Map<String, Object?> latest;
    try {
      latest = file.existsSync() ? (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>() : {};
    } catch (_) {
      latest = {...?_cache};
    }
    final data = {...latest, key: value};
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(data), flush: true);
    await tmp.rename(file.path);
    _cache = data;
  }
}

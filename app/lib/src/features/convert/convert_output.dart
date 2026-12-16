import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../services/app_settings.dart';
import '../../services/desktop_paths.dart';

/// 转换页的成品存到哪（5.31.0）：默认桌面；面板底下点“更改”选一个文件夹，以后转换的各种文件都存那里，重启也记得。
/// 选的文件夹不在了（移动硬盘拔了、被删了）就存回桌面，面板底下会写出来。
/// 最近用过的三个文件夹记着，底下的小菜单里一点就换回去（5.32.0）。
/// 觅音（5.33.0）、过滤（5.34.0）也存到这里：几页的面板底下是同一个胶囊，哪边改了别的跟着变。
/// 5.44.0 起全软件只用这一个存放位置：去水印、加壳、运镜、字幕也是这个胶囊，分割、混剪的“导出文件夹”拖放区改的也是它。
class ConvertOutput {
  ConvertOutput._();

  static const settingsKey = 'convert.outputDir';
  static const recentKey = 'convert.recentDirs';

  /// 用户选过的文件夹；没选过或改回了桌面时为 null。
  static String? get chosen {
    final v = AppSettings.instance.getString(settingsKey);
    return v == null || v.isEmpty ? null : v;
  }

  /// 选过的文件夹找不到了。
  static bool get missing => chosen != null && !Directory(chosen!).existsSync();

  /// 这次存到哪。
  static String base() => switch (chosen) {
    final dir? when Directory(dir).existsSync() => dir,
    _ => DesktopPaths.desktop(),
  };

  /// 写给人看的名字：桌面写“桌面”，别的写最后两层，例如“剪辑素材 › 导出”。
  static String get name => nameOf(base());

  /// 做好的文件实际在哪（给人看的名字）：按文件自己的位置说，不按此刻的设置猜（中途换过位置也对，审查 R15）。
  static String placeOf(String file) => nameOf(p.dirname(file));

  static String nameOf(String dir) {
    if (p.equals(dir, DesktopPaths.desktop())) return '桌面';
    final parts = p.split(dir).where((s) => s.isNotEmpty && s != p.separator).toList();
    return parts.length <= 1 ? dir : parts.sublist(parts.length - 2).join(' › ');
  }

  /// 最近选过的文件夹（最新的在前，最多三个，不含已经不在的）。
  static List<String> get recent => [
    for (final d in (AppSettings.instance.getString(recentKey) ?? '').split('\n'))
      if (d.isNotEmpty && Directory(d).existsSync()) d,
  ];

  /// 换了存放位置时加一：几页同时开着的胶囊、拖放区借此刷新。
  static final changes = ValueNotifier<int>(0);

  /// 选桌面等于改回默认。
  static Future<void> choose(String dir) async {
    if (p.equals(dir, DesktopPaths.desktop())) return reset();
    await AppSettings.instance.setString(settingsKey, dir);
    final list = [dir, ...recent.where((d) => !p.equals(d, dir))].take(3);
    await AppSettings.instance.setString(recentKey, list.join('\n'));
    changes.value++;
  }

  static Future<void> reset() async {
    await AppSettings.instance.setString(settingsKey, '');
    changes.value++;
  }
}

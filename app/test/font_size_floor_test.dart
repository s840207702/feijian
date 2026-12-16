import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 界面上的字不能太小：窗口整体按 0.8 缩放显示，写 12 的字在屏幕上只有 9.6 像素，看着费劲
/// （5.14 水印页的文件列表就是这样被发现的）。这里把所有写死的字号扫一遍，谁写小了测试直接不过。
///
/// 下限：对话框里的说明文字 13.5（`FjType.caption`），主窗口里的文字 14；
/// 只有圆圈里的序号这种“装在 20 像素小圆里的一个数字”允许 13。
void main() {
  test('全应用没有小于 13 的字号；13 只出现在登记过的地方', () {
    final size = RegExp(r'fontSize:\s*(pt\(([0-9.]+)\)|([0-9.]+))');
    // 文件 → 允许出现几处 13（圆圈里的序号）。
    const circled = {'widgets/model_settings_dialog.dart': 1};
    final tooSmall = <String>[];
    final thirteen = <String, int>{};
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final name = file.path.replaceAll('\\', '/').replaceFirst('lib/src/', '');
      final lines = file.readAsLinesSync();
      for (final (i, line) in lines.indexed) {
        for (final m in size.allMatches(line)) {
          // pt(n) 是 4.0 的磅值，1pt = 2 个设计像素。
          final value = m.group(2) != null ? double.parse(m.group(2)!) * 2 : double.parse(m.group(3)!);
          // 0 是“隐藏文字”的写法，不算。
          if (value == 0) continue;
          if (value < 13) tooSmall.add('$name:${i + 1} 字号 $value');
          if (value >= 13 && value < 13.5) thirteen[name] = (thirteen[name] ?? 0) + 1;
        }
      }
    }
    expect(tooSmall, isEmpty, reason: '字太小，屏幕上不到 10.4 像素');
    expect(thirteen, circled, reason: '13 号字只给圆圈里的序号用；别处最小 13.5（对话框）/ 14（主窗口）');
  });
}

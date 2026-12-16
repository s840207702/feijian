import 'dart:io';

import 'package:feijian/src/features/convert/convert_output.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 全软件共用的存放位置（5.44.0）：分割、混剪拖进导出文件夹也改它；拖桌面等于改回默认；换了会通知各页刷新。
void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('output_place');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    DesktopPaths.debugDesktopOverride = (Directory(p.join(tmp.path, 'Desktop'))..createSync()).path;
  });

  tearDown(() {
    DesktopPaths.debugDesktopOverride = null;
    tmp.deleteSync(recursive: true);
  });

  test('选别的文件夹记住；再选桌面等于改回默认；每次都通知', () async {
    final dir = (Directory(p.join(tmp.path, '成品'))..createSync()).path;
    final before = ConvertOutput.changes.value;
    await ConvertOutput.choose(dir);
    expect(ConvertOutput.chosen, dir);
    expect(ConvertOutput.base(), dir);
    expect(ConvertOutput.changes.value, before + 1);

    await ConvertOutput.choose(DesktopPaths.desktop());
    expect(ConvertOutput.chosen, isNull);
    expect(ConvertOutput.base(), DesktopPaths.desktop());
    expect(ConvertOutput.recent, [dir], reason: '桌面不进“最近用过”');
    expect(ConvertOutput.changes.value, before + 2);
  });
}

import 'dart:io';

import 'package:feijian/src/modules.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/app_shell.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 功能按钮的排法（5.38.2）：剪、包装、文件三排，修文、抠像已下线；默认打开第一格分割。
/// 5.41.1 剪辑、封面下线：前两排各 3 个，第 4 格空着，不把下一排的往前挤。
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('module_grid_test');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
  });

  tearDown(() async => tmp.delete(recursive: true));

  test('顺序：剪、包装、文件；没有修文、剪辑、封面；机位在剪排第 4 格，运镜在包装排第 4 格', () {
    expect(modules.map((m) => m.name), ['分割', '混剪', '过滤', '机位', '字幕', '水印', '加壳', '运镜', '整理', '转换', '觅音', '审片']);
    expect(moduleRows.map((r) => r.length), [4, 4, 4]);
    for (final (i, _) in modules.indexed) {
      final (row, col) = moduleCell(i);
      expect(moduleAt(row, col), i);
    }
    expect(modules[moduleAt(0, 3)!].name, '机位');
    expect(modules[moduleAt(1, 3)!].name, '运镜');
  });

  testWidgets('按钮按三行四列排，每个都点得开，默认停在分割；三排等距、上下对齐', (tester) async {
    tester.view
      ..physicalSize = const Size(520, 590)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: AppShell(engine: EngineService.withExecutor(ProcessMediaExecutor(FfmpegBinaries.locate()))),
      ),
    );
    await tester.pumpAndSettle();
    expect(AppShell.activeModule.value, 'split');

    Offset at(String name) => tester.getTopLeft(find.text(name));
    for (final row in [
      ['分割', '混剪', '过滤', '机位'],
      ['字幕', '水印', '加壳', '运镜'],
      ['整理', '转换', '觅音', '审片'],
    ]) {
      for (final name in row) {
        expect(at(name).dy, at(row.first).dy, reason: '$name 和 ${row.first} 在同一排');
      }
      for (var i = 1; i < row.length; i++) {
        expect(at(row[i]).dx, greaterThan(at(row[i - 1]).dx));
      }
    }
    // 三排等距，上下对齐。
    expect(at('整理').dy - at('字幕').dy, at('字幕').dy - at('分割').dy);
    expect(at('整理').dx, at('分割').dx);
    expect(at('转换').dx, at('混剪').dx);
    expect(at('觅音').dx, at('过滤').dx);
    expect(at('觅音').dx, at('加壳').dx);
    expect(at('审片').dx, greaterThan(at('觅音').dx));
    expect(at('运镜').dx, at('审片').dx);
    expect(at('机位').dx, at('运镜').dx);
    for (final gone in ['修文', '剪辑', '封面']) {
      expect(find.text(gone), findsNothing);
    }
    expect(find.text('抠像'), findsNothing);

    for (final m in modules) {
      await tester.tap(find.text(m.name));
      await tester.pumpAndSettle();
      expect(AppShell.activeModule.value, m.id);
      expect(tester.takeException(), isNull);
    }
  });
}

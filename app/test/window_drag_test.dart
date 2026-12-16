import 'dart:io';

import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/app_shell.dart';
import 'package:feijian/src/shell/welcome_screen.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian/src/widgets/poster_drop_zone.dart';
import 'package:feijian/src/widgets/window_drag_area.dart';
import 'package:feijian/src/shell/welcome_waves.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 全局拖动窗口：欢迎页、功能按钮之间的空白都能拖；点按钮、拖滑块不受影响。
void main() {
  // 欢迎页的浪停住不动，不然 pumpAndSettle 会一直等。
  WelcomeWaves.still = true;
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('window_drag_test');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    DesktopWindow.debugDragRequests = 0;
  });

  tearDown(() async => tmp.delete(recursive: true));

  Future<void> pump(WidgetTester tester, Widget home) async {
    tester.view
      ..physicalSize = const Size(520, 590)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(), home: home));
    await tester.pumpAndSettle();
  }

  testWidgets('欢迎页空白处拖动移动窗口', (tester) async {
    await pump(tester, WelcomeScreen(onStart: () {}));
    await tester.dragFrom(const Offset(40, 300), const Offset(60, 40));
    expect(DesktopWindow.debugDragRequests, 1);
  });

  testWidgets('与 4.0 相同：按钮上拖不动窗口，其余地方（空隙、进度条、拖放方块）都能拖', (tester) async {
    await pump(tester, AppShell(engine: EngineService.withExecutor(ProcessMediaExecutor(FfmpegBinaries.locate()))));
    // 第一行和第二行功能按钮之间的空隙
    final gap = tester.getBottomLeft(find.text('分割')) + const Offset(0, 22);
    await tester.dragFrom(Offset(200, gap.dy), const Offset(40, 30));
    expect(DesktopWindow.debugDragRequests, 1);
    // 进度条（4.0 的 QProgressBar 不接收鼠标，可以拖）
    await tester.dragFrom(tester.getCenter(find.text('0%')), const Offset(30, 0));
    expect(DesktopWindow.debugDragRequests, 2);
    // 分割页的拖放方块
    await tester.dragFrom(tester.getCenter(find.text('拖入视频/文件夹')), const Offset(30, 20));
    expect(DesktopWindow.debugDragRequests, 3);

    // 功能按钮、页面里的按钮：按住拖动不移动窗口
    await tester.dragFrom(tester.getCenter(find.text('混剪')), const Offset(40, 30));
    await tester.dragFrom(tester.getCenter(find.text('按时长分割')), const Offset(40, 0));
    expect(DesktopWindow.debugDragRequests, 3, reason: '按钮上拖不动窗口');

    // 点击照常
    await tester.tap(find.text('觅音'));
    await tester.pumpAndSettle();
    expect(AppShell.activeModule.value, 'miyin');
    expect(DesktopWindow.debugDragRequests, 3);
  });

  testWidgets('欢迎页的“开始使用”和平台图标上拖不动窗口', (tester) async {
    await pump(tester, WelcomeScreen(onStart: () {}));
    await tester.dragFrom(tester.getCenter(find.text('开始使用')), const Offset(40, 0));
    await tester.dragFrom(tester.getCenter(find.text('🎁 一键领取更多黑科技')), const Offset(40, 0));
    expect(DesktopWindow.debugDragRequests, 0);
  });

  testWidgets('海报上叠着自己要拖的控件（例如一根可拖的对比线）时，拖它不移动窗口，拖海报别处照样移动', (tester) async {
    var moved = 0;
    await pump(
      tester,
      Scaffold(
        body: PosterDropZone(
          poster: 'assets/posters/filter_1.webp',
          onPaths: (_) {},
          overlay: [
            Positioned(
              left: 100,
              top: 100,
              width: 200,
              height: 120,
              child: NoWindowDrag(
                child: GestureDetector(
                  onPanUpdate: (_) => moved++,
                  child: const ColoredBox(key: Key('slider'), color: Colors.black),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.dragFrom(tester.getCenter(find.byKey(const Key('slider'))), const Offset(60, 0));
    await tester.dragFrom(tester.getCenter(find.byKey(const Key('slider'))), const Offset(30, 40));
    expect(DesktopWindow.debugDragRequests, 0);
    expect(moved, greaterThan(0));
    // 海报上对比线外面的地方照样拖窗口
    await tester.dragFrom(
      tester.getTopLeft(find.byKey(const Key('slider'))) - const Offset(50, 50),
      const Offset(60, 30),
    );
    expect(DesktopWindow.debugDragRequests, 1);
  });
}

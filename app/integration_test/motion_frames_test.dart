import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/services/app_progress.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian/src/widgets/poster_drop_zone.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 把 5.37.0 的几处动效一帧一帧截下来，拼成视频看动起来的样子（按钮滑动、海报倾斜和浮起、涟漪、进度条流光）：
///
/// flutter test integration_test/motion_frames_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('动效：逐帧截图', (tester) async {
    expect(_out, isNotEmpty);
    final dir = Directory(_out);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    AppSettings.instance = AppSettings(File(p.join(dir.path, 'settings.json')));
    debugUnderTest = false;
    var n = 0;

    Future<void> frame() async {
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(dir.path, 'f_${(n++).toString().padLeft(4, '0')}.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    /// 录 [ms] 毫秒（每 1/30 秒一帧）。
    Future<void> record(int ms) async {
      final end = DateTime.now().add(Duration(milliseconds: ms));
      while (DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 33));
        await frame();
      }
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.pump(const Duration(milliseconds: 500));
    await record(300);

    // 0. 分割页的拖放方块：鼠标移上去亮起来、图标浮起。
    await tester.tap(find.text('分割').first);
    await record(300);
    final square = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await square.addPointer(location: Offset.zero);
    await square.moveTo(tester.getCenter(find.text('拖入视频/文件夹')));
    await record(700);
    await square.moveTo(tester.getCenter(find.text('拖入导出文件夹')));
    await record(700);
    await square.removePointer();
    await record(300);

    // 1. 按钮：紫色底块滑过去（同一排、跨排、斜着跨两排）。
    for (final name in ['过滤', '加壳', '审片', '分割', '觅音']) {
      await tester.tap(find.text(name).first);
      await record(650);
    }

    // 2. 海报：鼠标划过时倾斜、光泽跟着走。
    final zone = find.byType(PosterDropZone);
    final rect = tester.getRect(zone);
    final poster = tester.state<PosterDropZoneState>(zone);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: rect.centerLeft + const Offset(-20, 0));
    for (var i = 0; i <= 24; i++) {
      final t = i / 24;
      await mouse.moveTo(Offset(rect.left + rect.width * (0.1 + 0.8 * t), rect.top + rect.height * (0.3 + 0.4 * t)));
      await tester.pump(const Duration(milliseconds: 33));
      await frame();
    }
    await mouse.moveTo(rect.bottomRight + const Offset(40, 40));
    await record(400);
    await mouse.removePointer();

    // 3. 拖着文件进来：浮起、紫色阴影；松手：涟漪。
    final size = rect.size;
    for (var i = 0; i <= 15; i++) {
      poster.debugDragOver(Offset(size.width * (0.3 + 0.02 * i), size.height * 0.45));
      await tester.pump(const Duration(milliseconds: 33));
      await frame();
    }
    await record(300);
    poster.debugDragOver(null);
    poster.debugRipple(Offset(size.width * 0.6, size.height * 0.45));
    await record(1200);

    // 4. 进度条流光：走到 100% 再扫一遍就停。
    for (var i = 0; i <= 60; i++) {
      AppProgress.set(5 + i, '正在处理 ${5 + i}%');
      await tester.pump(const Duration(milliseconds: 33));
      await frame();
    }
    AppProgress.set(100, '处理完成');
    await record(2200);
    AppProgress.reset();

    // 5. 处理中的海报：边框上绕圈的紫光、扫过的柔光（和过滤页处理时一样的样子）。
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          backgroundColor: FjColors.window,
          body: Padding(
            padding: const EdgeInsets.fromLTRB(20, 200, 20, 20),
            child: PosterDropZone(
              poster: 'assets/posters/filter_1.webp',
              busy: true,
              busyText: '正在剪…',
              onPaths: (_) {},
              overlay: [
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 24,
                  child: Center(
                    child: GlassPill(
                      child: TextButton(
                        onPressed: () {},
                        child: const Text('停止', style: TextStyle(color: FjColors.purple, fontSize: 14)),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await record(3000);
    debugUnderTest = null;
  }, timeout: const Timeout(Duration(minutes: 10)));
}

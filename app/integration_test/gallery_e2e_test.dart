import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/modules.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/welcome_waves.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 界面总览：欢迎页 + 12 个功能页各截一张，用来和 4.0 对照外观。
///
/// flutter test integration_test/gallery_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  // 欢迎页的浪停住不动，不然 pumpAndSettle 会一直等。
  WelcomeWaves.still = true;
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('界面总览截图', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));

    Future<void> shot(String name, {bool moving = false}) async {
      if (moving) {
        // 运镜页的示例一直在动，等不到静止：给它几秒把示例准备好就拍。
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      } else {
        await tester.pumpAndSettle(
          const Duration(milliseconds: 100),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 20),
        );
      }
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    await tester.pumpWidget(FeijianApp(engine: engine));
    await tester.pump(const Duration(milliseconds: 500));
    await shot('00_welcome');
    await tester.tap(find.text('开始使用'));
    await tester.pumpAndSettle();
    for (final (i, m) in modules.indexed) {
      await tester.tap(find.text(m.name).first);
      await tester.pump(const Duration(milliseconds: 400));
      await shot('${(i + 1).toString().padLeft(2, '0')}_${m.id}', moving: m.id == 'yunjing');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/montage/montage_page.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑混剪：横屏有声素材 + 竖屏无声素材（放在一级子目录），顺序合成 8 秒成片。
///
/// flutter test integration_test/montage_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_E2E_VIDEO=/path/to/video.mp4 \
///   --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
/// 一个放着真实素材的文件夹（第一层和一级子目录里的视频都会用上；不会改动它）。
const _dir = String.fromEnvironment('FEIJIAN_E2E_DIR');

/// 单条时长（秒），默认 15。
const _target = String.fromEnvironment('FEIJIAN_E2E_TARGET', defaultValue: '15');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('混剪：穿插（真实素材）', (tester) async {
    expect(_dir, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_DIR');
    expect(_out, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_OUT');
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    final exportDir = Directory(p.join(outDir.path, 'export'))..createSync();
    DesktopPaths.debugDesktopOverride = exportDir.path;
    DesktopPaths.suppressAutoReveal = true;

    Future<void> shot(String name) async {
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 20),
      );
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    // ignore: unused_element
    Future<void> waitFor(String text, {int seconds = 180}) async {
      for (var i = 0; i < seconds * 10 && find.text(text).evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(text), findsWidgets, reason: '等待“$text”超时');
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    expect(engine.isAvailable, isTrue, reason: engine.unavailableReason);
    final executor = engine.executor!;

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('混剪'));
    await tester.pumpAndSettle();
    final page = tester.state<MontagePageState>(find.byType(MontagePage));
    final c = page.debugController;
    expect(await c.setSource(_dir), isNull);
    expect(c.setExport(exportDir.path), isNull);
    await tester.enterText(find.byType(TextField), _target);
    await tester.pumpAndSettle();
    await shot('smart_1_filled');

    await tester.tap(find.text('合成参数'));
    await tester.pumpAndSettle();
    await shot('smart_2_params');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    final sw = Stopwatch()..start();
    await tester.tap(find.text('开始混剪'));
    for (var i = 0; i < 100 && !c.analyzing; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    if (c.analyzing) {
      await tester.pump(const Duration(milliseconds: 600));
      await shot('smart_3_analyzing');
    }
    for (var i = 0; i < 6000 && (c.analyzing || c.starting); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    // ignore: avoid_print
    print('分析镜头用了 ${sw.elapsed.inSeconds} 秒');
    await tester.pump(const Duration(milliseconds: 300));
    await shot('smart_4_started');
    for (var i = 0; i < 18000 && find.textContaining('完成').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    // ignore: avoid_print
    print('全部用了 ${sw.elapsed.inSeconds} 秒');
    await tester.pump(const Duration(milliseconds: 500));
    await shot('smart_5_done');

    final folder = exportDir.listSync().whereType<Directory>().single;
    final outputs = folder.listSync().whereType<File>().toList()..sort((a, b) => a.path.compareTo(b.path));
    expect(outputs, isNotEmpty);
    for (final f in outputs) {
      final probe = await executor.probe(f.path);
      // ignore: avoid_print
      print('${p.basename(f.path)}：${probe.duration!.inMilliseconds / 1000} 秒 ${probe.width}x${probe.height}');
      expect(probe.duration!.inMilliseconds, closeTo(double.parse(_target) * 1000, 150), reason: f.path);
    }
  }, timeout: const Timeout(Duration(minutes: 40)));
}

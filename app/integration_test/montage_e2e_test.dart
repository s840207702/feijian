import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/montage/montage_page.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑混剪：横屏有声素材 + 竖屏无声素材（放在一级子目录），顺序合成 8 秒成片。
///
/// flutter test integration_test/montage_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_E2E_VIDEO=/path/to/video.mp4 \
///   --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _video = String.fromEnvironment('FEIJIAN_E2E_VIDEO');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('混剪：横竖屏混合素材、顺序合成', (tester) async {
    expect(_video, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_VIDEO');
    expect(_out, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_OUT');
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    final source = Directory(p.join(outDir.path, '素材'))..createSync();
    final exportDir = Directory(p.join(outDir.path, 'export'))..createSync();
    DesktopPaths.debugDesktopOverride = exportDir.path;
    DesktopPaths.suppressAutoReveal = true;

    Future<void> shot(String name, {bool busy = false}) async {
      if (busy) {
        // 正在出片时进度条一直在动，等不到静止，只往前推几帧。
        for (var i = 0; i < 5; i++) {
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

    // 素材：根目录放样例视频（横屏有声），子目录放 6 秒竖屏无声视频。
    final sample = await executor.probe(_video);
    final total = sample.duration!.inMilliseconds / 1000;
    await File(_video).copy(p.join(source.path, p.basename(_video)));
    final portrait = p.join(source.path, '竖屏', '竖屏静音.mov');
    await Directory(p.dirname(portrait)).create();
    final made = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'smptebars=duration=6:size=360x640:rate=30',
      '-c:v',
      'mpeg4',
      portrait,
    ]);
    expect(made.ok, isTrue, reason: made.log);
    final expectedCount = ((total + 6) / 8).floor();

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('混剪'));
    await tester.pumpAndSettle();
    expect(find.text('拖入素材目录'), findsOneWidget);
    await shot('montage_1_idle');

    final page = tester.state<MontagePageState>(find.byType(MontagePage));
    final c = page.debugController;
    expect(await c.setSource(source.path), isNull);
    expect(c.setExport(exportDir.path), isNull);
    await tester.enterText(find.byType(TextField), '8');
    await tester.pumpAndSettle();
    expect(find.text('可合成数量：约 $expectedCount'), findsOneWidget, reason: '默认是穿插，条数是估计的');
    await shot('montage_2_filled');

    await tester.tap(find.text('合成参数'));
    await tester.pumpAndSettle();
    await shot('montage_3_params_smart');
    await tester.tap(find.text('首尾相接'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('顺序'));
    await tester.pumpAndSettle();
    await shot('montage_3_params');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(
      tester.state<MontagePageState>(find.byType(MontagePage)).debugController.order.label,
      '顺序',
      reason: '参数已改为顺序',
    );

    await tester.tap(find.text('开始混剪'));
    // 出片时“开始混剪”换成“停止混剪”（审查 R12）。
    for (var i = 0; i < 100 && find.byKey(const ValueKey('montage-stop')).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    if (find.text('混剪完成').evaluate().isEmpty) {
      expect(find.text('停止混剪'), findsOneWidget);
      await shot('montage_3b_stop', busy: true);
    }
    await waitFor('混剪完成');
    await shot('montage_4_done');

    final folder = exportDir.listSync().whereType<Directory>().single;
    expect(p.basename(folder.path), startsWith('合成结果_'));
    int no(String name) => int.parse(RegExp(r'(\d+)\.mp4$').firstMatch(name)!.group(1)!);
    // 按序号排（按字排 montage_10 会排到 montage_2 前面）。
    final outputs = folder.listSync().whereType<File>().map((f) => p.basename(f.path)).toList()
      ..sort((a, b) => no(a).compareTo(no(b)));
    expect(outputs, [for (var i = 1; i <= expectedCount; i++) 'montage_$i.mp4']);
    (int?, int?)? size;
    for (final name in outputs) {
      final probe = await executor.probe(p.join(folder.path, name));
      expect(probe.duration!.inMilliseconds, closeTo(8000, 150), reason: name);
      expect(probe.hasAudio, isTrue, reason: '$name：无声素材应补静音，成片仍带音轨');
      size ??= (probe.width, probe.height);
      expect((probe.width, probe.height), size, reason: '$name：所有成片尺寸一致');
      expect(size, (sample.displayWidth, sample.displayHeight), reason: '横屏素材时长占多数，成片应为样例视频的尺寸');
    }

    await tester.tap(find.text('好的'));
    await tester.pumpAndSettle();
    expect(find.text('拖入素材目录'), findsOneWidget, reason: '完成后清空拖放区');
  }, timeout: const Timeout(Duration(minutes: 5)));
}

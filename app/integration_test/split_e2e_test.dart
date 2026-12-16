import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/convert/convert_output.dart';
import 'package:feijian/src/features/split/split_controller.dart';
import 'package:feijian/src/features/split/split_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑分割：按时长分割；按镜头分割 + 随机变速。每一步截图。
///
/// flutter test integration_test/split_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_E2E_VIDEO=/path/to/video.mp4 \
///   --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _video = String.fromEnvironment('FEIJIAN_E2E_VIDEO');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('分割：按时长，按镜头 + 随机变速', (tester) async {
    expect(_video, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_VIDEO');
    expect(_out, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_OUT');
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    final exportDir = Directory(p.join(outDir.path, 'export'))..createSync();
    DesktopPaths.debugDesktopOverride = exportDir.path;
    DesktopPaths.suppressAutoReveal = true;
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));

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

    Future<void> waitFor(String text, {int seconds = 120}) async {
      for (var i = 0; i < seconds * 10 && find.text(text).evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(text), findsWidgets, reason: '等待“$text”超时');
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    expect(engine.isAvailable, isTrue, reason: engine.unavailableReason);
    final executor = engine.executor!;

    // 1. 默认打开分割页（与 4.0 相同）
    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    expect(find.byType(SplitPage), findsOneWidget);
    expect(find.text('拖入视频/文件夹'), findsOneWidget);
    await shot('split_1_idle');

    // 导出文件夹就是全软件共用的存放位置（5.44.0）：别的页改了，这里跟着变；改回桌面又空着。
    expect(find.text('不拖就存桌面'), findsOneWidget);
    final shared = Directory(p.join(outDir.path, '共用成品'))..createSync();
    await tester.runAsync(() => ConvertOutput.choose(shared.path));
    await tester.pumpAndSettle();
    expect(find.text('共用成品'), findsOneWidget);
    expect(find.text('导出文件夹，会记住'), findsOneWidget);
    await shot('split_1b_shared');
    await tester.runAsync(ConvertOutput.reset);
    await tester.pumpAndSettle();
    expect(find.text('不拖就存桌面'), findsOneWidget);

    final page = tester.state<SplitPageState>(find.byType(SplitPage));
    final c = page.debugController;
    expect(c.setInput(_video), isNull);
    expect(c.setExport(exportDir.path), isNull);
    await shot('split_2_filled');

    // 2. 按时长分割 3~6 秒
    await tester.tap(find.text('按时长分割'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '3');
    await tester.enterText(find.byType(TextField).at(1), '6');
    await shot('split_3_duration_dialog');
    await tester.tap(find.text('开始分割'));
    // 出片时两个按钮换成“停止分割”（审查 R12）。
    for (var i = 0; i < 100 && find.byKey(const ValueKey('split-stop')).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    if (find.text('处理完成').evaluate().isEmpty) {
      expect(find.text('停止分割'), findsOneWidget);
      await shot('split_3b_stop', busy: true);
    }
    await waitFor('处理完成');
    await shot('split_4_done');

    final durationFolder = exportDir.listSync().whereType<Directory>().singleWhere(
      (d) => p.basename(d.path).startsWith('非丨按时长分割_'),
    );
    final parts = durationFolder.listSync().whereType<File>().where((f) => f.path.endsWith('.mp4')).toList();
    final total = (await executor.probe(_video)).duration!.inMilliseconds / 1000;
    expect(parts.length, greaterThanOrEqualTo((total / 6).floor()));
    var sum = 0.0;
    for (final f in parts) {
      final d = (await executor.probe(f.path)).duration!.inMilliseconds / 1000;
      sum += d;
      expect(d, greaterThan(2.9), reason: p.basename(f.path));
    }
    expect(sum, closeTo(total, 0.5 * parts.length));

    await tester.tap(find.text('好的'));
    await tester.pumpAndSettle();
    // 4.0：完成后清空两个拖放区。
    expect(find.text('拖入视频/文件夹'), findsOneWidget);

    // 3. 按镜头分割：合成 3 个镜头（各 3 秒），开随机变速
    final threeShots = p.join(outDir.path, '三个镜头.mp4');
    final made = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc=duration=3:size=640x360:rate=25',
      '-f',
      'lavfi',
      '-i',
      'color=c=blue:size=640x360:duration=3:rate=25',
      '-f',
      'lavfi',
      '-i',
      'smptebars=duration=3:size=640x360:rate=25',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=9',
      '-filter_complex',
      '[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]',
      '-map',
      '[v]',
      '-map',
      '3:a',
      '-c:v',
      'mpeg4',
      '-q:v',
      '3',
      '-c:a',
      'aac',
      threeShots,
    ]);
    expect(made.ok, isTrue, reason: made.log);
    c.setInput(threeShots);
    c.setExport(exportDir.path);
    // 按镜头分割的设置框：灵敏度（5.0 新增）
    await tester.tap(find.text('按镜头分割'));
    await tester.pumpAndSettle();
    expect(find.text('灵敏度'), findsOneWidget);
    await shot('split_5_shot_dialog');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await page.debugStart(const SplitOptions.shot(randomSpeed: true));
    await waitFor('处理完成');
    await shot('split_6_shot_done');

    final shotFolder = exportDir.listSync().whereType<Directory>().singleWhere(
      (d) => p.basename(d.path).startsWith('非丨按镜头分割_'),
    );
    final shots = shotFolder.listSync().whereType<File>().map((f) => p.basename(f.path)).toList()..sort();
    expect(shots, ['三个镜头_shot1.mp4', '三个镜头_shot2.mp4', '三个镜头_shot3.mp4']);
    for (final name in shots) {
      final probe = await executor.probe(p.join(shotFolder.path, name));
      final seconds = probe.duration!.inMilliseconds / 1000;
      // 3 秒 ÷ 0.95~1.05
      expect(seconds, inInclusiveRange(2.75, 3.25), reason: name);
      expect(probe.hasAudio, isTrue);
    }
    await tester.tap(find.text('好的'));
    await tester.pumpAndSettle();
  }, timeout: const Timeout(Duration(minutes: 5)));
}

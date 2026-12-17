import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/filter/filter_controller.dart';
import 'package:feijian/src/features/filter/filter_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/asr/asr_models.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/rendering.dart';
import 'package:feijian/src/widgets/fj_widgets.dart' show FjToggle;
import 'package:flutter/widgets.dart' show Navigator, ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑过滤（5.34.0 的样子）：海报 → 找停顿 → 面板（三个模式写剪完多长）→ 剪好；
/// 批量里夹一个分不出停顿的文件，面板上写出来、没补录就跳过。每一步截图。
///
/// flutter test integration_test/filter_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
///
/// 再给一条有说错重来的真口播（--dart-define=FEIJIAN_E2E_VOICE=/path/to/口播.mp4
/// --dart-define=FEIJIAN_E2E_ASR=识别模型目录），就接着验去口误。
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');
const _voice = String.fromEnvironment('FEIJIAN_E2E_VOICE');
const _models = String.fromEnvironment('FEIJIAN_E2E_ASR');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('过滤：单个与批量', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    DesktopPaths.suppressAutoReveal = true;
    // 存放位置和转换、觅音共用：设置写到输出目录里的新文件，“桌面”指向输出目录。
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    final desktop = Directory(p.join(outDir.path, '桌面'))..createSync();
    DesktopPaths.debugDesktopOverride = desktop.path;

    Future<void> capture(String name) async {
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    Future<void> shot(String name) async {
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 20),
      );
      await capture(name);
    }

    /// 正在处理时截图：转圈的动画不会停，不能等画面静止。
    Future<void> shotNow(String name) async {
      await tester.pump(const Duration(milliseconds: 100));
      await capture(name);
    }

    Future<void> until(bool Function() ok, {int seconds = 120}) async {
      for (var i = 0; i < seconds * 20 && !ok(); i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue);
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    final executor = engine.executor!;

    Future<String> media(String name, {double seconds = 8, String mute = 'between(t,2,3.5)+between(t,5,6.2)'}) async {
      final out = p.join(outDir.path, 'in', name);
      await Directory(p.dirname(out)).create(recursive: true);
      final r = await executor.run([
        '-y', '-loglevel', 'error', //
        '-f', 'lavfi', '-i', 'testsrc2=s=1280x720:r=30:d=$seconds',
        '-f', 'lavfi', '-i', "sine=f=330:d=$seconds,volume=enable='$mute':volume=0",
        '-pix_fmt', 'yuv420p', '-shortest', out,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      return out;
    }

    final single = await media('口播素材.mp4', seconds: 40, mute: 'lt(mod(t,8),1.2)');
    final batch = [
      for (var i = 1; i <= 2; i++) await media('批量/片段$i.mp4', seconds: 12),
      await media('批量/探店vlog.mp4', mute: '0'),
    ];

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('过滤'));
    await tester.pumpAndSettle();
    expect(find.text('拖入视频或音频，去掉说话之间的停顿'), findsOneWidget);
    await shot('filter_1_idle');

    final page = tester.state<FilterPageState>(find.byType(FilterPage));
    final c = page.debugController;
    final refined = find.byKey(const ValueKey('filter-refined'));

    // 单个：先找停顿，面板上三个模式写剪完多长。
    var done = false;
    page.debugHandlePaths([single]).whenComplete(() => done = true);
    await until(() => c.scanning || refined.evaluate().isNotEmpty);
    if (c.scanning) await shotNow('filter_2_scanning');
    await until(() => refined.evaluate().isNotEmpty);
    expect(find.text('上次用的'), findsNothing, reason: '没用过时不标');
    expect(find.textContaining('少 '), findsNWidgets(3));
    await shot('filter_3_sheet');
    await tester.tap(refined);
    await until(() => done);
    await tester.pump(const Duration(milliseconds: 300));
    await capture('filter_4_single_done');
    final out = File(p.join(desktop.path, '口播素材_精炼.mp4'));
    expect(out.existsSync(), isTrue);
    final probe = await executor.probe(out.path);
    expect(probe.duration!.inMilliseconds, lessThan(36000));
    expect(FilterController.lastMode, FilterMode.refined);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    // 批量：夹一个分不出停顿的，面板上写出来、跳过。
    done = false;
    page.debugHandlePaths(batch).whenComplete(() => done = true);
    await until(() => refined.evaluate().isNotEmpty);
    expect(find.text('上次用的'), findsOneWidget);
    expect(find.byKey(const ValueKey('filter-warning')), findsOneWidget);
    expect(find.textContaining('探店vlog.mp4'), findsWidgets);
    await shot('filter_5_batch_sheet');
    await tester.tap(find.byKey(const ValueKey('filter-compact')));
    await until(() => c.running || done);
    // 等面板淡出完再截。
    await tester.pump(const Duration(milliseconds: 400));
    if (c.running) await shotNow('filter_6_batch_running');
    await until(() => done);
    await tester.pump(const Duration(milliseconds: 300));
    await capture('filter_7_batch_done');
    final folder = desktop.listSync().whereType<Directory>().single;
    expect(p.basename(folder.path), startsWith('非丨过滤导出_'));
    expect(
      folder.listSync().whereType<File>().map((f) => p.basename(f.path)),
      unorderedEquals(['片段1_紧凑.mp4', '片段2_紧凑.mp4']),
    );
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    if (_voice.isEmpty) return;
    AsrModels.instance = AsrModels(root: _models);
    expect(AsrModels.instance.ready, isTrue, reason: '模型目录不完整：$_models');

    // 去口误：打开开关就听，听完写找到几处、时长跟着变；点“看看”能留下一处；剪完再拖进来，开关还开着。
    done = false;
    page.debugHandlePaths([_voice]).whenComplete(() => done = true);
    await until(() => refined.evaluate().isNotEmpty);
    await shot('filter_8_retakes_off');
    final toggle = find.descendant(of: find.byKey(const ValueKey('filter-retakes')), matching: find.byType(FjToggle));
    await tester.tap(toggle);
    await until(() => c.listening && c.listenProgress > 0.1);
    await shotNow('filter_9_listening');
    await until(() => !c.listening);
    await shot('filter_10_retakes_found');
    await tester.tap(find.byKey(const ValueKey('filter-retakes-list')));
    await shot('filter_11_list');
    await tester.tap(find.byType(FjToggle).at(1));
    await shot('filter_12_spared');
    await tester.tap(find.byType(FjToggle).at(1));
    await tester.tap(find.text('好了'));
    await tester.pumpAndSettle();
    await tester.tap(refined);
    await until(() => done);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    done = false;
    page.debugHandlePaths([_voice]).whenComplete(() => done = true);
    await until(() => refined.evaluate().isNotEmpty);
    await until(() => c.listening);
    await until(() => !c.listening);
    expect(find.byKey(const ValueKey('filter-retakes-list')), findsOneWidget, reason: '记住了开着');
    Navigator.of(tester.element(refined)).pop();
    await until(() => done);
    await tester.pump(const Duration(seconds: 1));
  }, timeout: const Timeout(Duration(minutes: 5)));
}

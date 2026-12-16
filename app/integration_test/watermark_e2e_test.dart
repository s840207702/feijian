import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/watermark/watermark_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/side_panel.dart';
import 'package:feijian/src/theme.dart' show kUiScale, kWindowSize;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart' show CircularProgressIndicator, Image, Slider, TextField;
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑水印：横屏样例 + 竖屏视频一起处理，用真实字体画水印、真实 ffmpeg 叠加，并截图预览。
///
/// flutter test integration_test/watermark_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_E2E_VIDEO=/path/to/video.mp4 \
///   --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _video = String.fromEnvironment('FEIJIAN_E2E_VIDEO');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('水印：预览、批量处理、显示/隐藏节奏', (tester) async {
    expect(_video, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_VIDEO');
    expect(_out, isNotEmpty, reason: '需要 --dart-define=FEIJIAN_E2E_OUT');
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    final exportDir = Directory(p.join(outDir.path, 'Desktop'))..createSync();
    DesktopPaths.debugDesktopOverride = exportDir.path;
    DesktopPaths.suppressAutoReveal = true;
    // 样式存到临时文件，不动真实的设置。
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));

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

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    expect(engine.isAvailable, isTrue, reason: engine.unavailableReason);
    final executor = engine.executor!;

    // 竖屏素材：白底，方便看清水印。
    final portrait = p.join(outDir.path, '竖屏白底.mp4');
    final made = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=white:s=720x1280:r=30:d=8',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=330:duration=8',
      '-c:v',
      'libx264',
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      '-shortest',
      portrait,
    ]);
    expect(made.ok, isTrue, reason: made.log);

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('水印'));
    await tester.pumpAndSettle();
    expect(find.text('拖入视频文件或文件夹'), findsOneWidget);
    await shot('watermark_1_idle');

    final page = tester.state<WatermarkPageState>(find.byType(WatermarkPage));
    final c = page.debugController;
    expect(await c.handlePaths([_video, portrait]), isNull);
    await tester.enterText(find.byType(TextField), '非哥出品');
    await tester.pumpAndSettle();
    expect(find.textContaining('已选择 2 个文件'), findsOneWidget);
    await shot('watermark_2_list');

    // 样式与预览：每一页截图，看预览跟着变。
    Future<void> settle() async {
      // 等防抖和出图：预览图换成新的、角上的转圈消失。
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      for (var i = 0; i < 100 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(milliseconds: 200));
    }

    await tester.tap(find.text('样式与预览'));
    for (var i = 0; i < 100 && find.byType(Image).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(Image), findsOneWidget);
    await settle();
    await shot('watermark_3_look_default');
    // 窗口向右展开了，面板整个在窗口里：最下面的“换一帧”没有被挤出去。
    final window = tester.view.physicalSize / tester.view.devicePixelRatio / kUiScale;
    expect(window.width, closeTo(kWindowSize.width + SidePanel.width, 2));
    expect(tester.getRect(find.text('换一帧')).bottom, lessThan(window.height));
    expect(tester.getRect(find.text('换一帧')).right, lessThan(window.width));
    // 看原大小：出一张按成片像素裁出来的图，再切回全图。
    await tester.tap(find.text('看原大小'));
    await settle();
    expect(find.text('看全图'), findsOneWidget);
    await shot('watermark_3a_actual_size');
    await tester.tap(find.text('看全图'));
    await settle();
    await tester.tap(find.bySemanticsLabel('颜色 ffd60a'));
    await tester.tap(find.text('描边'));
    await settle();
    await shot('watermark_3b_look_yellow_outline');
    await tester.tap(find.text('调节'));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(Slider).at(1), const Offset(60, 0));
    await settle();
    await shot('watermark_3c_adjust');
    await tester.tap(find.text('位置'));
    await tester.pumpAndSettle();
    await shot('watermark_3d_place_roam');
    await tester.tap(find.text('固定'));
    await settle();
    await tester.tap(find.bySemanticsLabel('右下角'));
    await settle();
    await shot('watermark_3e_place_fixed');
    await tester.tap(find.text('平铺'));
    await settle();
    await shot('watermark_3f_place_tile');
    await tester.tap(find.text('节奏'));
    await tester.pumpAndSettle();
    await shot('watermark_3g_pace');
    await tester.tap(find.text('一直显示'));
    await tester.pumpAndSettle();
    await shot('watermark_3h_pace_always');
    // 竖屏白底那个（按文件名排在后面）
    await tester.tap(find.byTooltip('下一个视频'));
    for (var i = 0; i < 100 && find.textContaining('2/2').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await settle();
    await shot('watermark_4_preview_portrait');
    // 恢复默认，再改成黑字：下面按“白底上有没有深色像素”检查显示 / 隐藏的节奏。
    await tester.tap(find.text('恢复默认'));
    await settle();
    expect(c.style, const WatermarkStyle());
    await tester.tap(find.text('外观'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('颜色 000000'));
    await settle();
    await shot('watermark_4b_black');
    // 面板开着也能改左边的水印文字，预览跟着变。
    await tester.enterText(find.byType(TextField), '非哥出品 2026');
    await settle();
    await shot('watermark_4c_text_changed');
    await tester.enterText(find.byType(TextField), '非哥出品');
    await settle();
    await tester.tap(find.byTooltip('收起'));
    await tester.pumpAndSettle();
    expect(find.text('换一帧'), findsNothing);
    // 收起面板时样式已经存下来。
    for (var i = 0; i < 20 && !File(p.join(outDir.path, 'settings.json')).existsSync(); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(File(p.join(outDir.path, 'settings.json')).readAsStringSync(), contains('watermark.style'));

    // 批量处理
    await tester.tap(find.text('开始执行'));
    await tester.pump(const Duration(milliseconds: 300));
    for (var i = 0; i < 1800 && c.processing; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(c.processing, isFalse, reason: '处理超时');
    await shot('watermark_5_done');

    final folder = exportDir.listSync().whereType<Directory>().single;
    expect(p.basename(folder.path), startsWith('水印视频_'));
    final outputs = folder.listSync().whereType<File>().map((f) => p.basename(f.path)).toList()..sort();
    expect(
      outputs,
      ['竖屏白底_水印.mp4', '${p.basenameWithoutExtension(_video)}_水印${watermarkOutputExtension(_video)}']..sort(),
    );

    // 竖屏白底：第 1 秒有水印、第 3.5 秒没有、第 6 秒又出现；时长和音频不变。
    final out = p.join(folder.path, '竖屏白底_水印.mp4');
    final probe = await executor.probe(out);
    expect(probe.duration!.inMilliseconds, closeTo(8000, 150));
    expect(probe.hasAudio, isTrue);
    expect((probe.width, probe.height), (720, 1280));

    Future<int> darkPixels(double seconds, [String? file]) async {
      final gray = p.join(outDir.path, 'f$seconds.gray');
      final r = await executor.run([
        '-y',
        '-loglevel',
        'error',
        '-ss',
        '$seconds',
        '-i',
        file ?? out,
        '-frames:v',
        '1',
        '-vf',
        'scale=72:128',
        '-f',
        'rawvideo',
        '-pix_fmt',
        'gray',
        gray,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      final Uint8List bytes = File(gray).readAsBytesSync();
      // 50% 黑字压在白底上约为 128，缩小后笔画与白底混合，取“明显比白色暗”的像素。
      return bytes.where((v) => v < 230).length;
    }

    expect(await darkPixels(1.0), greaterThan(5), reason: '第 1 秒应有水印');
    expect(await darkPixels(3.5), 0, reason: '第 3.5 秒应没有水印');
    expect(await darkPixels(6.0), greaterThan(5), reason: '第 6 秒应有水印');

    // 第二批：平铺 + 一直显示，每一秒都有水印，而且比单个水印盖得多。
    final single = await darkPixels(1.0);
    c.setStyle(c.style.copyWith(placement: WatermarkPlacement.tile, always: true));
    await c.handlePaths([portrait]);
    await tester.tap(find.text('开始执行'));
    await tester.pump(const Duration(milliseconds: 300));
    for (var i = 0; i < 1800 && c.processing; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final tiled = exportDir.listSync().whereType<File>().single.path;
    for (final t in [1.0, 3.5, 6.0]) {
      expect(await darkPixels(t, tiled), greaterThan(single * 3), reason: '平铺第 $t 秒');
    }
    expect((await executor.probe(tiled)).videoCodec, 'h264');

    // 第四批：用图片当水印（logo）。左边那一格换成缩略图和文件名，面板里“外观”置灰，成片里是图片不是文字。
    final logo = p.join(outDir.path, 'logo.png');
    final logoMade = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=0x1A1AFF:s=300x150,format=rgba,drawbox=x=20:y=20:w=260:h=110:color=white:t=12', //
      '-frames:v', '1', logo,
    ]);
    expect(logoMade.ok, isTrue, reason: logoMade.log);
    await c.handlePaths([portrait, _video]);
    c.setStyle(const WatermarkStyle(always: true, placement: WatermarkPlacement.fixed, angle: 0));
    expect(await c.setImage(logo), isNull);
    await tester.pumpAndSettle();
    expect(find.text('水印图片:'), findsOneWidget);
    expect(find.text('logo.png'), findsOneWidget);
    await tester.tap(find.text('样式与预览'));
    await settle();
    // 图片水印直接从“调节”开始；“外观”那一页只有一段说明。
    await shot('watermark_7b_image_adjust');
    await tester.tap(find.text('外观'));
    await settle();
    expect(find.textContaining('只对文字水印有用'), findsOneWidget);
    await shot('watermark_7_image_look');
    await tester.tap(find.text('位置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('平铺'));
    await settle();
    await shot('watermark_7c_image_tile');
    // 样式预设：把现在这套（平铺）存下来，改成别的再点预设换回来；存在设置里。
    await tester.tap(find.text('预设'));
    await tester.pumpAndSettle();
    expect(find.text('还没有预设'), findsOneWidget);
    await shot('watermark_9_preset_empty');
    await tester.tap(find.text('把现在的样式存成预设…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '起个名字，比如“右下角白字”'), '平铺 logo');
    await tester.pumpAndSettle();
    await shot('watermark_9b_preset_name');
    await tester.tap(find.text('存下来'));
    await tester.pumpAndSettle();
    expect(c.presets.single.name, '平铺 logo');
    final tiledStyle = c.style;
    await tester.tap(find.text('固定'));
    await settle();
    expect(c.style, isNot(tiledStyle));
    await tester.tap(find.text('预设'));
    await tester.pumpAndSettle();
    await shot('watermark_9c_preset_menu');
    await tester.tap(find.text('平铺 logo'));
    await settle();
    expect(c.style, tiledStyle);
    // 换上预设后预览要跟着重出（截图里应是平铺的 logo）。
    await shot('watermark_9d_preset_applied');
    expect(File(p.join(outDir.path, 'settings.json')).readAsStringSync(), contains('watermark.presets'));
    await tester.tap(find.text('固定'));
    await settle();
    await tester.tap(find.byTooltip('收起'));
    await tester.pumpAndSettle();
    await c.handlePaths([portrait]);
    final before = exportDir.listSync().whereType<File>().map((f) => f.path).toSet();
    await tester.tap(find.text('开始执行'));
    await tester.pump(const Duration(milliseconds: 300));
    for (var i = 0; i < 1800 && c.processing; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final withLogo = exportDir.listSync().whereType<File>().map((f) => f.path).where((f) => !before.contains(f)).single;
    // 白底的右下角有一块蓝色的 logo：深色像素比一行字多得多，而且每一秒都在。
    for (final t in [1.0, 3.5]) {
      expect(await darkPixels(t, withLogo), greaterThan(single * 2), reason: '图片水印第 $t 秒');
    }
    await shot('watermark_8_image_done');
    // 点叉改回文字。
    await tester.tap(find.byTooltip('不用图片，改回文字'));
    await tester.pumpAndSettle();
    expect(c.image, isNull);
    expect(find.text('水印文字:'), findsOneWidget);
  }, timeout: const Timeout(Duration(minutes: 5)));
}

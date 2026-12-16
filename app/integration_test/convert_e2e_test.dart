import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/convert/convert_output.dart';
import 'package:feijian/src/features/convert/convert_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/file_clipboard.dart';
import 'package:feijian/src/widgets/drop_sheet.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑转换（面板都是点一下就开始）：视频（改成竖屏、GIF）、图片（转 JPG、压小一点、做成图标、合成 PDF，点一下就开始）、音频（转格式）、
/// PDF（转图片、拆成单页、合并）、混着拖、不支持的文件；截图选择框和提示。
///
/// flutter test integration_test/convert_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_E2E_VIDEO=/path/to/video.mp4 --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _video = String.fromEnvironment('FEIJIAN_E2E_VIDEO');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('转换：视频、图片、音频、PDF', (tester) async {
    expect(_video, isNotEmpty);
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    final desktop = Directory(p.join(outDir.path, 'Desktop'))..createSync();
    DesktopPaths.debugDesktopOverride = desktop.path;
    DesktopPaths.suppressAutoReveal = true;
    FileClipboard.enabled = false;
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));

    Future<void> shot(String name, {bool settle = true}) async {
      if (settle) {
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

    Future<void> waitFor(bool Function() done, {int seconds = 240}) async {
      for (var i = 0; i < seconds * 10 && !done(); i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(done(), isTrue, reason: '超时');
    }

    Future<void> waitDialog(String title) => waitFor(() => find.text(title).evaluate().isNotEmpty, seconds: 30);

    Finder card(String title) => find
        .descendant(
          of: find.byWidgetPredicate((w) => w is SheetTile || w is SheetChip || w is SheetBigTile),
          matching: find.text(title),
        )
        .hitTestable();

    /// 处理面板：点一下就开始。
    Future<void> click(String title) async {
      await tester.tap(card(title));
      await tester.pumpAndSettle();
    }

    /// 第一步的大按钮：进第二步。
    Future<void> step(String title) async {
      await tester.tap(card(title));
      await tester.pumpAndSettle();
    }

    Future<void> waitSheet() => waitFor(() => find.byType(DropSheet).evaluate().isNotEmpty, seconds: 30);

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    expect(engine.isAvailable, isTrue, reason: engine.unavailableReason);
    final executor = engine.executor!;
    final prober = executor as ImageProber;
    Future<void> ff(List<String> args) async {
      final r = await executor.run(['-y', '-loglevel', 'error', ...args]);
      expect(r.ok, isTrue, reason: r.log);
    }

    Future<void> idle() => waitFor(() => engine.queue!.jobs.isNotEmpty && !engine.queue!.isBusy);

    // 素材：样例视频前 6 秒、从里面截的三张图、一段 WAV。
    final src = Directory(p.join(outDir.path, '素材'))..createSync();
    final clip = p.join(src.path, '样例片段.mp4');
    await ff(['-i', _video, '-t', '6', '-c', 'copy', clip]);
    final photos = Directory(p.join(src.path, '照片'))..createSync();
    for (final (i, at) in ['1', '3', '5'].indexed) {
      await ff(['-ss', at, '-i', clip, '-frames:v', '1', p.join(photos.path, '截图${i + 1}.png')]);
    }
    final png = p.join(photos.path, '截图1.png');
    // macOS 上再造一张 iPhone 那样的 HEIC（切块存、Display P3）。
    var heic = '';
    if (Platform.isMacOS) {
      heic = p.join(src.path, '手机照片.heic');
      final r = await Process.run('sips', [
        '-m', '/System/Library/ColorSync/Profiles/Display P3.icc', '-s', 'format', 'heic', png, '--out', heic, //
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }
    final wav = p.join(src.path, '声音.wav');
    await ff(['-i', clip, '-vn', wav]);

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('转换'));
    await tester.pumpAndSettle();
    await shot('convert_1_page');

    final page = tester.state<ConvertPageState>(find.byType(ConvertPage));

    // 1. 视频 → 改尺寸 → 9:16 竖屏（一个视频直接放桌面，名字带比例）
    var handling = page.debugHandlePaths([clip]);
    await waitSheet();
    await shot('convert_2_video_steps');
    await tester.tap(find.text('改尺寸'));
    await tester.pumpAndSettle();
    await shot('convert_3_video_size');
    await click('9:16 竖屏');
    await handling;
    await idle();
    expect(desktop.listSync().whereType<Directory>(), isEmpty, reason: '一个视频改尺寸直接放桌面');
    final probe = await executor.probe(p.join(desktop.path, '样例片段_9x16.mp4'));
    expect((probe.width, probe.height), (1080, 1920));
    await tester.pump(const Duration(seconds: 3)); // 等提示消失

    // 2. 视频 → 转格式 → GIF
    handling = page.debugHandlePaths([clip]);
    await waitSheet();
    await tester.tap(find.text('转格式'));
    await tester.pumpAndSettle();
    await shot('convert_3b_video_format');
    await click('GIF');
    await tester.pump();
    await handling;
    await tester.pump(const Duration(seconds: 1));
    await shot('convert_4_gif_progress', settle: false);
    final gif = File(p.join(desktop.path, '样例片段.gif'));
    await waitFor(() => !page.debugVideo.gifBusy && gif.existsSync());
    expect(gif.lengthSync(), lessThan(10000000));
    await tester.pump(const Duration(milliseconds: 300));
    await shot('convert_5_gif_done');
    await tester.pump(const Duration(seconds: 3));

    // 3. 一张图片 → 转 JPG，直接放桌面
    final one = heic.isEmpty ? png : heic;
    handling = page.debugHandlePaths([one]);
    await waitDialog('压小一点');
    expect(find.text('开始转换'), findsNothing);
    await waitFor(() => find.text('正在估算…').evaluate().isEmpty);
    await shot('convert_6_image_steps');
    await step('转格式');
    await shot('convert_6b_image_format');
    await click('JPG');
    await tester.pumpAndSettle();
    await handling;
    final jpg = File(p.join(desktop.path, '${p.basenameWithoutExtension(one)}.jpg'));
    await waitFor(() => jpg.existsSync() && !engine.queue!.isBusy);
    final before = await prober.probeImage(png), after = await prober.probeImage(jpg.path);
    expect((after.width, after.height), (before.width, before.height));
    await tester.pump(const Duration(milliseconds: 400));
    await shot('convert_7_image_done');
    await tester.pump(const Duration(seconds: 3));

    // 4. 一个文件夹的图片 → 压小一点（按钮上先写估出来的前后大小）
    handling = page.debugHandlePaths([photos.path]);
    await waitDialog('压小一点');
    expect(find.text('3 张图片'), findsOneWidget);
    await waitFor(() => find.textContaining('→ 约').evaluate().isNotEmpty);
    await shot('convert_8_image_compress');
    await click('压小一点');
    await tester.pumpAndSettle();
    await handling;
    Directory imageFolder() =>
        desktop.listSync().whereType<Directory>().firstWhere((d) => p.basename(d.path).startsWith('非丨图片_'));
    await waitFor(() {
      if (engine.queue!.isBusy) return false;
      final dirs = desktop.listSync().whereType<Directory>().where((d) => p.basename(d.path).startsWith('非丨图片_'));
      return dirs.isNotEmpty && dirs.first.listSync().length == 3;
    });
    for (final f in imageFolder().listSync().whereType<File>()) {
      expect(p.basename(f.path), matches(r'^截图\d_压缩\.jpg$'));
      final original = File(p.join(photos.path, '${p.basename(f.path).substring(0, 3)}.png'));
      expect(f.lengthSync(), lessThan(original.lengthSync()));
    }
    await tester.pump(const Duration(milliseconds: 400));
    await shot('convert_9_compress_done');
    await tester.pump(const Duration(seconds: 3));

    // 5. 图片 → 做成图标
    handling = page.debugHandlePaths([png]);
    await waitDialog('转格式');
    await step('转格式');
    await shot('convert_10_image_icon');
    await click('ICO');
    await handling;
    final icon = File(p.join(desktop.path, '截图1.ico'));
    await waitFor(() => icon.existsSync() && !engine.queue!.isBusy);
    expect(icon.readAsBytesSync().sublist(0, 4), [0, 0, 1, 0]);
    await tester.pump(const Duration(seconds: 3));

    // 6. 音频 → MP3，存到自己选的文件夹（底下“更改”选过之后记住；用完改回桌面）
    final workDir = Directory(p.join(outDir.path, '剪辑素材', '导出'))..createSync(recursive: true);
    await ConvertOutput.choose(workDir.path);
    handling = page.debugHandlePaths([wav]);
    await waitSheet();
    expect(find.text('剪辑素材 › 导出'), findsOneWidget);
    await shot('convert_11_audio_format');
    await tester.tap(find.text('剪辑素材 › 导出'));
    await tester.pumpAndSettle();
    await shot('convert_11b_place_menu');
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    await click('MP3');
    await tester.pumpAndSettle();
    await handling;
    final mp3 = File(p.join(workDir.path, '声音 (原格式_wav).mp3'));
    await waitFor(() => mp3.existsSync() && !engine.queue!.isBusy);
    expect((await executor.probe(mp3.path)).hasAudio, isTrue);
    expect(File(p.join(desktop.path, '声音 (原格式_wav).mp3')).existsSync(), isFalse);
    await ConvertOutput.reset();
    await tester.pump(const Duration(seconds: 3));

    // 7. 一个文件夹的图片 → 合成 PDF
    handling = page.debugHandlePaths([photos.path]);
    await waitDialog('转格式');
    await step('转格式');
    await shot('convert_12_image_to_pdf');
    await click('PDF');
    await tester.pumpAndSettle();
    await handling;
    await tester.pump(const Duration(milliseconds: 400));
    await shot('convert_13_pdf_made');
    final album = File(p.join(desktop.path, '截图1_等3张.pdf'));
    expect(album.existsSync(), isTrue);
    expect(await PdfFile.countPages(album.path), 3);
    await tester.pump(const Duration(seconds: 3));

    // 8. PDF → 每页转成 JPG
    handling = page.debugHandlePaths([album.path]);
    await waitSheet();
    expect(find.text('截图1_等3张.pdf'), findsOneWidget);
    expect(find.text('3 页'), findsOneWidget);
    await shot('convert_14_pdf_dialog');
    await step('转成图片');
    await shot('convert_14b_pdf_image');
    await click('转成 JPG');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    await shot('convert_15_pdf_busy', settle: false);
    await handling;
    Directory pdfFolder() => desktop
        .listSync()
        .whereType<Directory>()
        .where((d) => p.basename(d.path).startsWith('非丨PDF_'))
        .reduce((a, b) => a.path.compareTo(b.path) > 0 ? a : b);
    expect(pdfFolder().listSync().map((f) => p.basename(f.path)).toList()..sort(), [
      '截图1_等3张_第01页.jpg',
      '截图1_等3张_第02页.jpg',
      '截图1_等3张_第03页.jpg',
    ]);
    final pageImage = await prober.probeImage(p.join(pdfFolder().path, '截图1_等3张_第01页.jpg'));
    expect(pageImage.width, greaterThan(pageImage.height), reason: '横图的页面是横的');
    await tester.pump(const Duration(milliseconds: 400));
    await shot('convert_16_pdf_images_done');
    await tester.pump(const Duration(seconds: 3));

    // 9. PDF → 拆成单页，再把拆出来的合并回去
    handling = page.debugHandlePaths([album.path]);
    await waitSheet();
    await click('拆成单页');
    await tester.pumpAndSettle();
    await handling;
    await tester.pump(const Duration(milliseconds: 1100)); // 文件夹名精确到秒，和上一批错开
    final pieces = pdfFolder();
    expect(pieces.listSync().length, 3);
    await tester.pump(const Duration(seconds: 3));
    handling = page.debugHandlePaths([pieces.path]);
    await waitSheet();
    expect(find.text('3 个 PDF'), findsOneWidget);
    expect(find.text('共 3 页'), findsOneWidget);
    await shot('convert_17_pdf_many');
    await click('合并');
    await tester.pumpAndSettle();
    await handling;
    final merged = File(p.join(desktop.path, '截图1_等3张_第01页_合并.pdf'));
    expect(await PdfFile.countPages(merged.path), 3);
    await tester.pump(const Duration(milliseconds: 400));
    await shot('convert_18_pdf_merged');
    await tester.pump(const Duration(seconds: 3));

    // 10. 视频、图片、音频、PDF 混着拖 → 同一个面板里切换
    final mixed = Directory(p.join(outDir.path, '混着'))..createSync();
    File(clip).copySync(p.join(mixed.path, 'a.mp4'));
    File(png).copySync(p.join(mixed.path, 'b.png'));
    File(wav).copySync(p.join(mixed.path, 'c.wav'));
    album.copySync(p.join(mixed.path, 'd.pdf'));
    handling = page.debugHandlePaths([mixed.path]);
    await waitSheet();
    for (final t in ['视频 1', '音频 1', '图片 1', 'PDF 1']) {
      expect(find.text(t), findsOneWidget, reason: t);
    }
    await tester.tap(find.text('图片 1'));
    await tester.pumpAndSettle();
    await shot('convert_19a_kinds_image');
    await tester.tap(find.text('PDF 1'));
    await tester.pumpAndSettle();
    await shot('convert_19_kinds');
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await handling;

    // 11. 不支持的文件
    final txt = p.join(src.path, '说明.txt');
    File(txt).writeAsStringSync('不是媒体文件');
    handling = page.debugHandlePaths([txt]);
    await waitDialog('格式不支持');
    await shot('convert_20_unsupported');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    await handling;
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(minutes: 8)));
}

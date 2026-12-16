import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/tidy/tidy_controller.dart';
import 'package:feijian/src/features/tidy/tidy_page.dart';
import 'package:feijian/src/features/tidy/tidy_scanner.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_online/feijian_online.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show Scrollable, ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

import 'speech.dart';

/// 在真实桌面 App 里跑整理（5.38.0），用临时的“下载”“桌面”：
/// 海报下面的刚到一批 → 方案（AI 复核用假的）→ 挑很像的留哪个 → 整理 → 理好了 → 撤销 →
/// 还没理的所有批 → 全部整理 → 撤销。每一步截图，文件挪没挪对逐个查。
///
/// flutter test integration_test/tidy_e2e_test.dart -d macos --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

class _FakeAi implements LlmClient {
  @override
  String get label => '假的';

  @override
  bool get isLocalCli => false;

  @override
  Future<String> chat(List<LlmMessage> messages, {bool jsonOutput = false, LlmCancelToken? cancel}) async {
    await Future<void>.delayed(const Duration(milliseconds: 600));
    return '{"folder": "提词器口播 · 配图", "notes": ["两张 IMG_4001 是同一张照片存了两次，留一张就够。"], '
        '"pairs": [{"a": "magic_video_1.mp4", "b": "magic_video_2.mp4", "keep": "magic_video_2.mp4", '
        '"why": "同一个提示词出的两条，第二条画面更完整"}], "kinds": []}';
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('整理：一批、全部、撤销', (tester) async {
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    DesktopPaths.suppressAutoReveal = true;
    AppSettings.instance = AppSettings(File(p.join(outDir.path, 'settings.json')));
    final downloads = Directory(p.join(outDir.path, 'Downloads'))..createSync();
    final desktop = Directory(p.join(outDir.path, 'Desktop'))..createSync();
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

    Future<void> until(bool Function() ok, {int seconds = 300}) async {
      for (var i = 0; i < seconds * 20 && !ok(); i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue);
    }

    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    final executor = engine.executor!;

    late List<String> made;
    await tester.runAsync(() async {
      Future<void> media(String path, List<String> args) async {
        final r = await executor.run(['-y', '-loglevel', 'error', ...args, path]);
        expect(r.ok, isTrue, reason: r.log);
      }

      String d(String n) => p.join(downloads.path, n);
      final speech = await synthesizeSpeech(
        '大家好，今天给你们看一个我自己做的提词器。拍口播最累的就是对着镜头背词，拍完还要剪。'
        '有了它，拍完就能发，一个人也能每天更新。',
        outDir,
      );
      const h264 = ['-c:v', 'libx264', '-crf', '20', '-pix_fmt', 'yuv420p'];
      // 桌面上另一批（早一点到的）：一段录音。
      await media(p.join(desktop.path, '新录音 12.m4a'), ['-i', speech, '-c:a', 'aac']);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // 口播：竖屏，有人说话。
      await media(d('这个提词器拍完就能发，一个人也能日更.mov'), [
        '-f', 'lavfi', '-i', 'testsrc2=s=720x1280:r=30', '-i', speech, //
        ...h264, '-c:a', 'aac', '-shortest',
      ]);
      // 录屏：手机屏幕的尺寸，没声音。
      await media(d('ScreenRecording_12-12-2026 21-40-00_1.MP4'), [
        '-f', 'lavfi', '-i', 'mandelbrot=s=886x1920:r=30', '-t', '5', ...h264, //
      ]);
      // 截图。
      await media(d('截屏 2026-12-12 21.30.01.png'), [
        '-f', 'lavfi', '-i', 'testsrc=s=1290x2796', '-frames:v', '1', //
      ]);
      // 同一张照片存了两次（一模一样 → 待删）。
      await media(d('IMG_4001.JPG'), ['-f', 'lavfi', '-i', 'smptehdbars=s=1600x1200', '-frames:v', '1']);
      File(d('IMG_4001.JPG')).copySync(d('IMG_4001 2.JPG'));
      // 同一个提示词出的两条 AI 视频（很像 → 你挑）。
      await media(d('magic_video_1.mp4'), ['-f', 'lavfi', '-i', 'testsrc2=s=720x1280:r=30:d=6', ...h264]);
      await media(d('magic_video_2.mp4'), [
        '-f', 'lavfi', '-i', 'testsrc2=s=720x1280:r=30:d=6', //
        '-vf', 'crop=iw*0.9:ih*0.9,scale=720:1280,noise=alls=10:allf=t', ...h264, '-crf', '30',
      ]);
      // 你自己建的文件夹：不动。
      Directory(d('豆包素材')).createSync();
      await media(p.join(d('豆包素材'), '参考图.png'), ['-f', 'lavfi', '-i', 'rgbtestsrc=s=640x640', '-frames:v', '1']);
      made = [for (final e in downloads.listSync(recursive: true)) e.path, p.join(desktop.path, '新录音 12.m4a')]
        ..removeWhere((x) => FileSystemEntity.isDirectorySync(x));
    });

    TidyPage.debugController = (exec) => TidyController(
      TidyScanner(
        exec,
        roots: [downloads.path, desktop.path],
        cacheFile: p.join(outDir.path, 'tidy_cache.json'),
        workDir: Directory(p.join(outDir.path, 'tmp')),
      ),
      client: () async => _FakeAi(),
    );

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('整理'));
    await tester.pump();
    final page = tester.state<TidyPageState>(find.byType(TidyPage));
    final c = page.controller!;
    await until(() => c.scannedOnce && !c.scanning);
    // 等卡片上的缩略图做好。
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await shot('tidy_1_card');
    expect(c.batches.length, 2, reason: '下载一批、桌面一批');
    final batch = c.batches.firstWhere((b) => b.root == downloads.path);
    expect(batch.files.length, 7);
    final kinds = {for (final f in batch.files) f.name: f.kind};
    expect(
      kinds['这个提词器拍完就能发，一个人也能日更.mov'],
      TidyKind.talk,
      reason: '${[for (final f in batch.files) '${f.name} ${f.speech} ${f.duration}']}',
    );
    expect(kinds['ScreenRecording_12-12-2026 21-40-00_1.MP4'], TidyKind.screenRec);
    expect(kinds['截屏 2026-12-12 21.30.01.png'], TidyKind.screenshot);
    expect(find.text('还有 1 批没理'), findsOneWidget);

    // 点卡片上的“整理”：先给方案，AI 复核完换上它起的名。
    if (c.batches.first.root != downloads.path) {
      // 桌面那批更新时卡片是桌面的；这里要下载那批，从列表点进去。
      fail('下载那批应该是最新的');
    }
    await tester.tap(find.byKey(const ValueKey('tidy-open')));
    await tester.pump(const Duration(milliseconds: 300));
    await capture('tidy_2_plan_reviewing');
    await until(() => find.text('AI 起的名').evaluate().isNotEmpty);
    await shot('tidy_3_plan');
    expect(find.text('很像 · 点一下留哪个'), findsOneWidget);
    expect(find.textContaining('同一个提示词出的两条'), findsOneWidget);

    // 改成留第一条；往下翻看一模一样的、AI 的话。
    await tester.tap(find.text('magic_video_1.mp4'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('一模一样 · 进待删'), 200, scrollable: find.byType(Scrollable).last);
    await tester.scrollUntilVisible(find.textContaining('同一张照片存了两次'), 200, scrollable: find.byType(Scrollable).last);
    await shot('tidy_3b_plan_bottom');
    await tester.tap(find.byKey(const ValueKey('tidy-run')));
    await until(() => find.byKey(const ValueKey('tidy-undo')).evaluate().isNotEmpty);
    await shot('tidy_4_done');
    final folder = Directory(p.join(downloads.path, '整理', '提词器口播 · 配图'));
    final trash = Directory(p.join(downloads.path, '整理', '待删'));
    final inFolder = folder.listSync().map((e) => p.basename(e.path)).toList()..sort();
    final inTrash = trash.listSync().map((e) => p.basename(e.path)).toList()..sort();
    expect(inFolder, hasLength(5));
    expect(inFolder, contains('口播 01 这个提词器拍完就能发，一个人也能日更.mov'));
    expect(inFolder.where((n) => n.startsWith('录屏 01')), hasLength(1));
    expect(inFolder.where((n) => n.startsWith('截图 01')), hasLength(1));
    expect(inTrash, unorderedEquals(['IMG_4001 2.JPG', 'magic_video_2.mp4']));
    expect(File(p.join(downloads.path, '豆包素材', '参考图.png')).existsSync(), isTrue);
    expect(File(p.join(desktop.path, '新录音 12.m4a')).existsSync(), isTrue, reason: '桌面那批没理');

    // 撤销前原位置又有了同名文件：不覆盖它，如实说；挪开后再撤一次全回去。
    final shotPath = p.join(downloads.path, '截屏 2026-12-12 21.30.01.png');
    File(shotPath).writeAsStringSync('新的同名文件');
    await tester.tap(find.byKey(const ValueKey('tidy-undo')));
    await until(() => find.byKey(const ValueKey('tidy-undo-note')).evaluate().isNotEmpty);
    await shot('tidy_5a_undo_conflict');
    expect(find.text('撤销了，6 个回到了原处'), findsOneWidget);
    expect(find.textContaining('1 个原位置已经有同名文件'), findsOneWidget);
    expect(File(shotPath).readAsStringSync(), '新的同名文件');
    File(shotPath).deleteSync();
    await tester.tap(find.byKey(const ValueKey('tidy-undo')));
    await until(() => find.text('撤销了，文件都回到了原处').evaluate().isNotEmpty);
    await shot('tidy_5_undone');
    for (final f in made) {
      expect(File(f).existsSync(), isTrue, reason: f);
    }
    expect(Directory(p.join(downloads.path, '整理')).existsSync(), isFalse);
    await tester.tap(find.byTooltip('关闭（Esc）').first);
    await tester.pumpAndSettle();
    await until(() => !c.scanning && c.batches.length == 2);

    // 还有几批没理：列表，全部整理。
    await tester.tap(find.byKey(const ValueKey('tidy-more')));
    await shot('tidy_6_list');
    expect(find.text('还没理的 2 批'), findsOneWidget);
    expect(find.text('你建好的文件夹 1 个，不动'), findsOneWidget);
    // 桌面那段录音正被占着：别的照样理好，写清楚哪个没挪成；放开后再试一次。
    final busy = File(p.join(desktop.path, '新录音 12.m4a'));
    RandomAccessFile? hold;
    if (Platform.isWindows) {
      hold = busy.openSync(mode: FileMode.append);
    } else {
      Process.runSync('chflags', ['uchg', busy.path]);
    }
    await tester.tap(find.byKey(const ValueKey('tidy-all')));
    await until(() => find.byKey(const ValueKey('tidy-retry')).evaluate().isNotEmpty);
    await shot('tidy_6b_failed');
    expect(find.textContaining('1 个没挪成'), findsOneWidget);
    expect(find.text('新录音 12.m4a'), findsOneWidget);
    expect(busy.existsSync(), isTrue);
    if (hold != null) {
      hold.closeSync();
    } else {
      Process.runSync('chflags', ['nouchg', busy.path]);
    }
    await until(() => !c.scanning);
    await tester.tap(find.byKey(const ValueKey('tidy-retry')));
    await until(() => find.byKey(const ValueKey('tidy-reveal')).evaluate().isNotEmpty);
    await shot('tidy_7_all_done');
    expect(File(p.join(desktop.path, '新录音 12.m4a')).existsSync(), isFalse);
    expect(Directory(p.join(downloads.path, '整理')).listSync().map((e) => p.basename(e.path)), containsAll(['待删']));
    await tester.tap(find.byKey(const ValueKey('tidy-undo')));
    await until(() => find.text('撤销了，文件都回到了原处').evaluate().isNotEmpty);
    for (final f in made) {
      expect(File(f).existsSync(), isTrue, reason: f);
    }
    await tester.tap(find.byTooltip('关闭（Esc）').first);
    await tester.pumpAndSettle();
    TidyPage.debugController = null;
  }, timeout: const Timeout(Duration(minutes: 10)));
}

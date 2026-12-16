import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/convert/convert_output.dart';
import 'package:feijian/src/features/miyin/sound_controller.dart';
import 'package:feijian/src/features/miyin/sound_dialog.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/model_fetch.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian/src/widgets/asr_model_dialog.dart';
import 'package:feijian/src/widgets/drop_sheet.dart';
import 'package:feijian/src/widgets/fj_widgets.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 觅音的处理面板和模型下载框：能点什么、不能点什么、下载的三种状态切换时高度不跳。
void main() {
  Future<Future<T?> Function()> host<T>(WidgetTester tester, Future<T?> Function(BuildContext) open) async {
    tester.view
      ..physicalSize = const Size(520, 590)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Builder(
          builder: (c) {
            ctx = c;
            return const Scaffold();
          },
        ),
      ),
    );
    return () => open(ctx);
  }

  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('sound_sheet');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    DesktopPaths.debugDesktopOverride = p.join(tmp.path, 'Desktop');
  });
  tearDown(() {
    DesktopPaths.debugDesktopOverride = null;
    tmp.deleteSync(recursive: true);
  });

  const probe = ProbeResult(duration: Duration(seconds: 30), hasAudio: true, hasVideo: false);
  String? off(WidgetTester tester, String title) => tester
      .widget<SheetBigTile>(find.ancestor(of: find.text(title).hitTestable(), matching: find.byType(SheetBigTile)))
      .disabled;
  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).hitTestable(), warnIfMissed: false);
    await tester.pumpAndSettle();
  }

  Future<void> back(WidgetTester tester) async {
    await tester.tap(find.byTooltip('返回（Esc）'));
    await tester.pumpAndSettle();
  }

  double height(WidgetTester tester) => tester.getSize(find.byType(FjDialog)).height;

  testWidgets('拖进视频：四个大按钮；音量统一、降噪直接开始，提取音频、人声分离有第二步', (tester) async {
    final open = await host(
      tester,
      (c) => showSoundDialog(c, const [SoundItem('/a/采访.mp4', probe)], separateReady: true),
    );
    var result = open();
    await tester.pumpAndSettle();
    expect(find.text('采访.mp4'), findsOneWidget);
    expect(find.text('视频 · 0:30'), findsOneWidget);
    expect(find.text('开始'), findsNothing);
    expect(find.text('桌面'), findsOneWidget, reason: '底下是存放位置胶囊');
    for (final a in SoundAction.values) {
      expect(off(tester, a.label), isNull, reason: a.label);
    }
    final bigs = tester.widgetList<SheetBigTile>(find.byType(SheetBigTile)).toList();
    expect([for (final b in bigs) b.next], [true, false, false, true]);
    expect([for (final b in bigs) b.direct], [false, true, true, false]);
    expect(find.text('不到 1 分钟'), findsOneWidget, reason: '人声分离写大约多久');
    // 两行两列，四格一样大。
    final sizes = bigs.map((b) => tester.getSize(find.byWidget(b))).toSet();
    expect(sizes.length, 1);
    final h = height(tester);

    // 提取音频 → 选格式；高度不跳，Esc 回第一步。
    await tap(tester, '提取音频');
    expect(find.text('无损，剪辑、配音用'), findsOneWidget);
    expect(find.text('最通用 · 约 1.2MB'), findsOneWidget);
    expect(height(tester), h);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(SheetBigTile), findsNWidgets(4), reason: 'Esc 先回第一步，不关面板');
    await tap(tester, '提取音频');
    await tap(tester, 'MP3');
    expect(await result, const SoundPick(SoundAction.extract, format: AudioFormat.mp3));

    // 人声分离 → 留哪份。
    result = open();
    await tester.pumpAndSettle();
    await tap(tester, '人声分离');
    expect(height(tester), h);
    for (final k in SeparateKeep.values) {
      expect(find.text(k.label), findsOneWidget);
    }
    expect(find.textContaining('先下载模型'), findsNothing, reason: '模型下好了不提');
    await back(tester);
    await tap(tester, '人声分离');
    await tap(tester, '只要配乐');
    expect(await result, const SoundPick(SoundAction.separate, keep: SeparateKeep.music));

    result = open();
    await tester.pumpAndSettle();
    await tap(tester, '降噪');
    expect(await result, const SoundPick(SoundAction.denoise));
    expect(tester.takeException(), isNull);
  });

  testWidgets('键盘也能用：Tab 走到按钮，空格进第二步再开始；点外面关掉', (tester) async {
    final open = await host(tester, (c) => showSoundDialog(c, const [SoundItem('/a/1.mp4', probe)]));
    var result = open();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.text('无损，剪辑、配音用'), findsOneWidget, reason: '第一个是提取音频，进第二步');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    final picked = await result;
    expect(picked?.action, SoundAction.extract);
    expect(picked?.format, isNotNull);

    result = open();
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  testWidgets('只有音频：提取音频点不了；一批写清楚几个视频几个音频；模型没下要提', (tester) async {
    var open = await host(tester, (c) => showSoundDialog(c, const [SoundItem('/a/旁白.wav', probe)]));
    var result = open();
    await tester.pumpAndSettle();
    expect(off(tester, '提取音频'), '要拖进视频');
    expect(find.text('WAV · 0:30'), findsOneWidget);
    await tap(tester, '提取音频');
    expect(find.text('旁白.wav'), findsOneWidget, reason: '点不了的格子不开始');
    expect(find.byType(SheetChip), findsNothing, reason: '也不进第二步');
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(await result, isNull);

    open = await host(
      tester,
      (c) => showSoundDialog(c, const [
        SoundItem('/a/1.mp4', probe),
        SoundItem('/a/2.mov', probe),
        SoundItem('/a/3.mp3', probe),
      ], separateReady: false),
    );
    result = open();
    await tester.pumpAndSettle();
    expect(find.text('2 个视频 · 1 个音频'), findsOneWidget);
    expect(find.text('共 1:30'), findsOneWidget);
    expect(find.text('新建文件夹装'), findsOneWidget);
    await tap(tester, '提取音频');
    expect(find.text('只取 2 个视频的声音'), findsOneWidget);
    await back(tester);
    await tap(tester, '人声分离');
    expect(find.textContaining('第一次用先下载模型'), findsOneWidget);
    await back(tester);
    await tap(tester, '音量统一');
    expect(await result, const SoundPick(SoundAction.loudness));
  });

  testWidgets('存放位置和转换页共用：选过的文件夹这里也显示', (tester) async {
    final dir = Directory(p.join(tmp.path, '剪辑素材', '导出'))..createSync(recursive: true);
    await tester.runAsync(() => ConvertOutput.choose(dir.path));
    final open = await host(tester, (c) => showSoundDialog(c, const [SoundItem('/a/1.mp4', probe)]));
    unawaited(open());
    await tester.pumpAndSettle();
    expect(find.text('剪辑素材 › 导出'), findsOneWidget);
  });

  testWidgets('模型下载框：说明 → 进度 → 失败重试 → 下好；几种状态高度一样', (tester) async {
    var attempt = 0;
    final gate = Completer<void>();
    Future<void> download({void Function(int, int)? onProgress, bool Function()? cancel}) async {
      attempt++;
      onProgress?.call(3 * 1024 * 1024, 10 * 1024 * 1024);
      if (attempt == 1) {
        await gate.future;
        throw const AsrDownloadException('降噪模型下载失败\nhf-mirror.com：连不上');
      }
    }

    final open = await host(
      tester,
      (c) => showModelDownloadDialog(
        c,
        title: '下载降噪模型',
        body: '降噪在这台电脑上做，声音不会上传。',
        note: '大小约 10MB。',
        totalBytes: 10 * 1024 * 1024,
        download: download,
      ),
    );
    final result = open();
    await tester.pumpAndSettle();
    expect(find.text('下载降噪模型'), findsOneWidget);
    expect(find.text('大小约 10MB。'), findsOneWidget);
    final height = tester.getSize(find.byType(FjDialog)).height;

    await tester.tap(find.text('开始下载'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在下载 3MB / 10MB'), findsOneWidget);
    expect(find.text('取消下载'), findsOneWidget);
    expect(tester.getSize(find.byType(FjDialog)).height, height);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('hf-mirror.com：连不上'), findsOneWidget);
    expect(tester.getSize(find.byType(FjDialog)).height, height);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(attempt, 2);
  });

  testWidgets('模型下载框：点取消不下载', (tester) async {
    var called = false;
    final open = await host(
      tester,
      (c) => showModelDownloadDialog(
        c,
        title: '下载降噪模型',
        body: '说明',
        note: '大小',
        totalBytes: 1,
        download: ({onProgress, cancel}) async => called = true,
      ),
    );
    final result = open();
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(called, isFalse);
  });
}

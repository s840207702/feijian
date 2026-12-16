import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/montage/montage_page.dart';
import 'package:feijian/src/features/split/split_controller.dart';
import 'package:feijian/src/features/split/split_dialogs.dart';
import 'package:feijian/src/features/split/split_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/batch_watch.dart';
import 'package:feijian/src/services/app_progress.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/shell/batch_progress_bar.dart';
import 'package:feijian/src/theme.dart';
import 'package:feijian/src/widgets/toast.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// 停止和失败的提示（复审 B07、B11、B12）。

/// 先做好 [done] 个、再失败 [bad] 个，后面的都卡住，等停止。
class _Gate extends ProcessMediaExecutor {
  _Gate(super.binaries, {this.done = 0, this.bad = 0});

  int done;
  final int bad;

  /// 做过哪几个（失败了换参数重来的算同一个）。
  final _files = <String>[];
  int get started => _files.length;

  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double)? onProgress,
    void Function(String)? onLog,
    CancelToken? cancel,
  }) async {
    // 只拦往导出文件夹里写的。
    if (!args.last.contains('非剪写入中')) {
      return super.run(args, totalDuration: totalDuration, onProgress: onProgress, onLog: onLog, cancel: cancel);
    }
    if (!_files.contains(args.last)) _files.add(args.last);
    final n = _files.indexOf(args.last);
    if (n < done) {
      await File(args.last).writeAsString('ok');
      return const RunResult(exitCode: 0, cancelled: false, log: '');
    }
    if (n < done + bad) return const RunResult(exitCode: 1, cancelled: false, log: 'No space left on device');
    while (!(cancel?.isCancelled ?? false)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return const RunResult(exitCode: 1, cancelled: true, log: '');
  }
}

void main() {
  late Directory tmp;
  late ProcessMediaExecutor real;
  String? skip;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('stop_feedback_test');
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    real = ProcessMediaExecutor(FfmpegBinaries.locate());
    if (await real.version() == null) return skip = '找不到 ffmpeg';
    Directory(p.join(tmp.path, '素材')).createSync();
    final r = await real.run([
      ...['-y', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:r=15:d=12', '-pix_fmt', 'yuv420p'],
      p.join(tmp.path, '素材', 'a.mp4'),
    ]);
    expect(r.ok, isTrue);
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  FfmpegJob job(String title) {
    final out = p.join(tmp.path, 'out', '$title.mp4');
    return FfmpegJob(title: title, args: [out], outputPath: out);
  }

  /// 让真实的异步（读视频、出片）往前走，界面跟着刷新，直到 [until]。
  Future<void> settle(WidgetTester tester, bool Function() until) async {
    for (var n = 0; n < 400 && !until(); n++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(until(), isTrue);
    await tester.pump(const Duration(milliseconds: 300));
  }

  double bar(WidgetTester tester) => tester
      .widget<FractionallySizedBox>(
        find.descendant(of: find.byType(BatchProgressBar), matching: find.byType(FractionallySizedBox)),
      )
      .widthFactor!;

  Future<EngineService> host(WidgetTester tester, EngineService e, Widget page) async {
    tester.view
      ..physicalSize = const Size(900, 700)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: Column(
            children: [
              BatchProgressBar(engine: e),
              Expanded(child: page),
            ],
          ),
        ),
      ),
    );
    return e;
  }

  Future<(SplitPageState, EngineService)> startSplit(WidgetTester tester, _Gate gate) async {
    final key = GlobalKey<SplitPageState>();
    final e = EngineService.withExecutor(gate, concurrency: 1);
    await host(tester, e, SplitPage(key: key, engine: e));
    final c = key.currentState!.debugController;
    expect(c.setInput(p.join(tmp.path, '素材', 'a.mp4')), isNull);
    expect(c.setExport(tmp.path), isNull);
    await tester.runAsync(
      () => key.currentState!.debugStart(const SplitOptions.duration(minSeconds: 3, maxSeconds: 3)),
    );
    return (key.currentState!, e);
  }

  testWidgets('分割全停了：进度条写“已停止”、不走满，不再另外弹提示，拖进来的视频还在', (tester) async {
    if (skip != null) return markTestSkipped(skip!);
    final gate = _Gate(real.binaries);
    final (page, e) = await startSplit(tester, gate);
    await settle(tester, () => gate.started == 1);
    await tester.tap(find.byKey(const ValueKey('split-stop')));
    await settle(tester, () => !page.debugController.encoding && find.text('已停止').evaluate().isNotEmpty);
    expect(e.queue!.jobs.map((j) => j.status).toSet(), {JobStatus.cancelled});
    expect(find.textContaining('已停止'), findsOneWidget);
    expect(find.text('100%'), findsNothing);
    expect(bar(tester), 0);
    expect(page.debugController.input, p.join(tmp.path, '素材', 'a.mp4'));
    expect(page.debugController.export, tmp.path);
    expect(gate.started, 1, reason: '停了以后不再开始别的');
  });

  testWidgets('分割做好一个、失败一个再停：三种数目都写，拖进来的视频还在', (tester) async {
    if (skip != null) return markTestSkipped(skip!);
    final gate = _Gate(real.binaries, done: 1, bad: 1);
    final (page, e) = await startSplit(tester, gate);
    await settle(tester, () => gate.started == 3);
    await tester.tap(find.byKey(const ValueKey('split-stop')));
    await settle(tester, () => find.text('部分完成').evaluate().isNotEmpty);
    final n = e.queue!.jobs.length;
    expect(find.text('共 1 个片段'), findsOneWidget);
    expect(find.text('1 个片段'), findsOneWidget, reason: '失败');
    expect(find.text('No space left on device'), findsOneWidget);
    expect(find.text('${n - 2} 个片段'), findsOneWidget, reason: '已取消');
    expect(find.text('已停止 · 做好 1 个 · 1 个失败'), findsOneWidget);
    expect(bar(tester), closeTo(2 / n, 0.001));
    expect(page.debugController.input, isNotNull);
    await tester.tap(find.text('好的'));
    await tester.pumpAndSettle();
  });

  testWidgets('混剪开始、全停都不弹提示：开始看进度条和“停止混剪”，停了进度条写“已停止”，素材和时长都留着', (tester) async {
    if (skip != null) return markTestSkipped(skip!);
    final gate = _Gate(real.binaries);
    final e = EngineService.withExecutor(gate, concurrency: 1);
    final key = GlobalKey<MontagePageState>();
    await host(tester, e, MontagePage(key: key, engine: e));
    final c = key.currentState!.debugController;
    await tester.runAsync(() => c.setSource(p.join(tmp.path, '素材')));
    c.setOptions(mode: MontageMode.classic);
    await tester.pump();
    await tester.enterText(find.byType(EditableText).first, '4');
    await tester.pump();
    await tester.tap(find.text('开始混剪'));
    await settle(tester, () => gate.started > 0);
    expect(find.textContaining('已开始合成'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('montage-stop')));
    await settle(tester, () => !c.encoding && find.text('已停止').evaluate().isNotEmpty);
    expect(c.source, p.join(tmp.path, '素材'));
    expect(c.targetText, '4');
    expect(find.text('4'), findsOneWidget);
    expect(find.textContaining('已停止'), findsOneWidget);
    expect(bar(tester), 0);
  });

  testWidgets('停的只是其中一页：别的页接着做，进度条走它的、最后 100%', (tester) async {
    final gate = _Gate(real.binaries);
    final e = EngineService.withExecutor(gate, concurrency: 2);
    await host(tester, e, const SizedBox());
    final a = [for (var i = 0; i < 5; i++) job('a$i')];
    final pageA = PageJobs()..add(a);
    final q = e.queue!;
    q.addAll(a);
    await settle(tester, () => gate.started == 2);
    q.addAll([job('b')]);
    gate.done = 3; // 第三个开始的是 b；前两个已经卡住了
    pageA.stop(q);
    await settle(tester, () => !q.isBusy);
    expect(q.jobs.where((j) => j.status == JobStatus.succeeded), hasLength(1));
    expect(find.text('100%'), findsOneWidget);
    expect(bar(tester), 1);
  });

  testWidgets('进度走得快时，数字和紫色始终对得上；开始新的一批直接回去，不倒着数', (tester) async {
    final e = EngineService.withExecutor(_Gate(real.binaries));
    addTearDown(() => AppProgress.current.value = null);
    await host(tester, e, const SizedBox());
    int shown() => int.parse(
      RegExp(r'^(\d+)%').firstMatch(
        tester
            .widget<Text>(find.descendant(of: find.byType(BatchProgressBar), matching: find.byType(Text)).first)
            .data!,
      )![1]!,
    );
    // 一下子跳 30%：以前数字先到、紫色还在后面。
    AppProgress.set(30, '');
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(shown(), (bar(tester) * 100).round());
    }
    expect(shown(), 30);
    AppProgress.set(100, '已完成');
    await tester.pumpAndSettle();
    expect(find.text('100% - 已完成'), findsOneWidget);
    AppProgress.set(5, '正在审片');
    await tester.pump();
    expect(find.text('5% - 正在审片'), findsOneWidget);
    expect(bar(tester), closeTo(0.05, 0.001));
  });

  testWidgets('不走队列的（运镜、觅音、过滤…）停了也写在进度条里，停在哪就是哪', (tester) async {
    final e = EngineService.withExecutor(_Gate(real.binaries));
    addTearDown(() => AppProgress.current.value = null);
    await host(tester, e, const SizedBox());
    AppProgress.set(40, '正在降噪 2/5');
    await tester.pumpAndSettle();
    AppProgress.stopped(made: 1);
    await tester.pumpAndSettle();
    expect(find.text('已停止 · 做好 1 个'), findsOneWidget);
    expect(bar(tester), closeTo(0.4, 0.001));
    // 上一次已经走满的，不能接着显示满格的“已停止”。
    AppProgress.set(100, '已完成');
    AppProgress.stopped();
    await tester.pumpAndSettle();
    expect(find.text('已停止'), findsOneWidget);
    expect(bar(tester), 0);
  });

  testWidgets('提示条刚被下一条换掉、还没刷新时倒计时到了：不报错，新的照常显示、到点收走', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(MaterialApp(home: Scaffold(key: key)));
    final context = key.currentContext!;
    showToast(context, '前一条', duration: const Duration(milliseconds: 100));
    await tester.pump();
    showToast(context, '后一条', duration: const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 100)); // 前一条的倒计时先到，然后才刷新
    expect(tester.takeException(), isNull);
    expect(find.text('前一条'), findsNothing);
    expect(find.text('后一条'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text('后一条'), findsNothing);
  });

  group('失败的列表', () {
    const long = '客厅机位_访谈完整版_第三次录制_已加字幕_仅供内部预览_20261215_下午第二场_最终修订版_长视频完整备份_第';
    List<BatchError> errors(int n) => [
      for (var i = 1; i <= n; i++) (name: '$long $i 段', reason: 'No space left on device'),
    ];

    Future<void> open(WidgetTester tester, Size size, int n) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: Scaffold(key: key),
        ),
      );
      unawaited(
        showSplitDoneDialog(
          key.currentContext!,
          clips: 0,
          failed: n,
          folder: tmp.path,
          encoder: H264Encoder.x264,
          errors: errors(n),
        ),
      );
      await tester.pumpAndSettle();
    }

    for (final size in [const Size(900, 700), const Size(340, 480)]) {
      testWidgets('名字再长也看得到原因、分得清是第几段（窗口 ${size.width.toInt()} 宽）', (tester) async {
        await open(tester, size, 3);
        expect(tester.takeException(), isNull);
        expect(find.text('3 个片段'), findsOneWidget);
        expect(find.text('No space left on device'), findsNWidgets(2));
        for (final i in [1, 2]) {
          final name = find.textContaining(RegExp('^客厅.*… ?.*$i 段\$'));
          expect(name, findsOneWidget);
          expect(tester.renderObject<RenderParagraph>(name).didExceedMaxLines, isFalse);
        }
        await tester.ensureVisible(find.byKey(const ValueKey('failures-all')));
        await tester.tap(find.byKey(const ValueKey('failures-all')));
        await tester.pumpAndSettle();
        expect(find.text('$long 1 段'), findsOneWidget, reason: '展开后名字写全');
        await tester.dragUntilVisible(
          find.text('$long 3 段'),
          find.byKey(const ValueKey('failures-list')),
          const Offset(0, -60),
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('失败很多时列表自己滚，按钮还在窗口里；能一次复制全部', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      await open(tester, const Size(700, 560), 300);
      await tester.tap(find.text('看全部 300 个'));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.text('好的')).bottom, lessThan(560));
      await tester.tap(find.byKey(const ValueKey('failures-copy')));
      await tester.pump();
      expect(find.text('已复制'), findsOneWidget);
      expect('No space left on device'.allMatches(copied!), hasLength(300));
      expect(copied, contains('$long 300 段'));
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('复制'), findsOneWidget);
      await tester.tap(find.text('收起'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('failures-list')), findsNothing);
    });

    test('短名字原样；长的省中间，表情不切成两半', () {
      expect(shortName('采访.mp4'), '采访.mp4');
      final s = shortName('$long 12 段', width: 30);
      expect(s, allOf(startsWith('客厅机位'), endsWith('12 段'), contains('…')));
      expect(shortName('😀' * 40, width: 12).runes.where((r) => r >= 0xD800 && r < 0xE000), isEmpty);
    });
  });
}

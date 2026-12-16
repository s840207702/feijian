import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:feijian/src/features/watermark/watermark_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 不跑 ffmpeg：每个视频 12 秒、1920×1080；文件名含 slow 的任务要等 [release] 才结束，用来测停止。
class FakeExecutor implements MediaExecutor {
  final runs = <List<String>>[];
  String? failWith;
  Completer<void>? release;

  @override
  String get description => 'fake';

  @override
  Future<String?> version() async => 'fake';

  @override
  Future<ProbeResult> probe(String path) async {
    final name = p.basename(path);
    if (name.contains('broken')) throw const ProcessException('ffprobe', [], 'Invalid data', 1);
    return ProbeResult(
      duration: const Duration(seconds: 12),
      hasAudio: true,
      hasVideo: !name.contains('audioonly'),
      width: 1920,
      height: 1080,
      // 手机竖拍：横屏编码 + 旋转 90°。
      rotation: name.contains('portrait') ? 90 : 0,
      audioCodec: name.endsWith('.rmvb') ? 'cook' : 'aac',
      videoDuration: 10,
    );
  }

  @override
  Future<RunResult> run(
    List<String> args, {
    Duration? totalDuration,
    void Function(double)? onProgress,
    void Function(String)? onLog,
    CancelToken? cancel,
  }) async {
    runs.add(args);
    if (args.join(' ').contains('slow') && release != null) {
      var cancelled = false;
      cancel?.onCancel(() {
        cancelled = true;
        if (!release!.isCompleted) release!.complete();
      });
      await release!.future;
      if (cancelled) return const RunResult(exitCode: -1, cancelled: true, log: '');
    }
    if (failWith != null && args.contains(failWith)) {
      return const RunResult(exitCode: 1, cancelled: false, log: 'Could not write header');
    }
    // 编码器探测等命令输出到 '-'（空设备），不写文件。
    if (p.isAbsolute(args.last)) {
      // 预览底图要是一张读得出尺寸的 PNG（这里只写文件头：1280×720）。
      p.basename(args.last).startsWith('frame_')
          ? await File(args.last).writeAsBytes(_pngHead)
          : await File(args.last).writeAsString('out');
    }
    return const RunResult(exitCode: 0, cancelled: false, log: '');
  }
}

const _pngHead = [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0,
  0,
  0,
  13,
  73,
  72,
  68,
  82,
  0,
  0,
  5,
  0,
  0,
  0,
  2,
  0xD0,
];

void main() {
  late Directory tmp;
  late String input;
  late String desktop;
  late FakeExecutor executor;
  late WatermarkController controller;
  final overlays = <(String, int, int)>[];
  final images = <String?>[];
  final styles = <WatermarkStyle>[];
  final sources = <(int?, int?)>[];
  final finished = <WatermarkBatchResult>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('watermark_controller_test');
    input = p.join(tmp.path, '素材');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create(recursive: true);
    for (final name in ['b10.mp4', 'b2.MOV', '子目录/a.rmvb', '说明.txt']) {
      final f = File(p.join(input, name));
      await f.create(recursive: true);
      await f.writeAsString('x' * 2048);
    }
    executor = FakeExecutor();
    overlays.clear();
    images.clear();
    styles.clear();
    finished.clear();
    controller = WatermarkController(
      EngineService.withExecutor(executor),
      overlay: (text, w, h, style, {sourceWidth, sourceHeight, image}) async {
        overlays.add((text, w, h));
        images.add(image);
        styles.add(style);
        sources.add((sourceWidth, sourceHeight));
        return p.join(tmp.path, 'wm.png');
      },
      outputBase: () => desktop,
      now: () => DateTime(2026, 11, 29, 21, 0, 9),
      random: Random(2),
      previewDir: Directory(p.join(tmp.path, 'preview')),
    )..onBatchFinished = finished.add;
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  Future<WatermarkBatchResult> waitFinished() async {
    for (var i = 0; i < 2000 && finished.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(finished, isNotEmpty, reason: '没有收到完成回调');
    return finished.single;
  }

  test('拖入文件夹：递归查找视频，按文件名自然排序', () async {
    expect(await controller.handlePaths([input]), isNull);
    expect(controller.files.map((f) => f.name), ['a.rmvb', 'b2.MOV', 'b10.mp4']);
    expect(controller.totalSize, 3 * 2048);
    expect(controller.files.first.duration, 12);
  });

  test('没有视频时提示', () async {
    expect(await controller.handlePaths([p.join(input, '说明.txt')]), '未找到支持的视频文件');
  });

  test('开始前的校验文案与 4.0 相同', () async {
    expect(await controller.start(), '请先拖入视频文件');
    await controller.handlePaths([input]);
    expect(await controller.start(), '请输入水印文字，或选一张水印图片');
    controller.setText('   ');
    expect(await controller.start(), '请输入水印文字，或选一张水印图片');
  });

  test('图片水印：不填文字也能开始，图片交给画图的；图片没了有提示；能改回文字', () async {
    final logo = File(p.join(tmp.path, 'logo.PNG'))..writeAsBytesSync([1, 2, 3]);
    expect(await controller.setImage(p.join(input, '说明.txt')), contains('不能当水印'));
    expect(await controller.setImage(p.join(tmp.path, '没有.png')), '找不到这张图片');
    expect(controller.image, isNull);
    expect(controller.hasWatermark, isFalse);
    expect(await controller.setImage(logo.path), isNull);
    expect(controller.hasWatermark, isTrue);
    // 同一个路径再选一次也算换图：缩略图和预览要重出。
    final version = controller.imageVersion;
    expect(await controller.setImage(logo.path), isNull);
    expect(controller.imageVersion, version + 1);

    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    await controller.preview(controller.newPreviewSpot(0));
    expect(images.single, logo.path);
    expect(await controller.start(), isNull);
    await waitFinished();
    expect(images, [logo.path, logo.path]);

    logo.deleteSync();
    expect(await controller.start(), '水印图片找不到了，请重新选一张');
    expect(await controller.setImage(null), isNull);
    expect(await controller.start(), '请输入水印文字，或选一张水印图片');
  });

  test('单个视频输出到桌面，名字带时间戳', () async {
    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    controller.setText('非哥出品');
    expect(await controller.start(), isNull);
    final r = await waitFinished();
    expect(r.single, isTrue);
    expect(r.outputs, [p.join(desktop, 'b10_水印_20261129_210009.mp4')]);
    expect(overlays.single, ('非哥出品', 1920, 1080));
  });

  test('多个视频输出到“水印视频_时间”，rmvb 改为 mp4', () async {
    await controller.handlePaths([input]);
    controller.setText('非哥出品');
    await controller.start();
    final r = await waitFinished();
    final folder = p.join(desktop, '水印视频_20261129_210009');
    expect(r.outputFolder, folder);
    expect(r.outputs.map(p.basename).toSet(), {'a_水印.mp4', 'b2_水印.mov', 'b10_水印.mp4'});
    final args = executor.runs.where((a) => a.contains('-filter_complex')).toList();
    expect(args, hasLength(3));
    // mp4/mov 装得下的音频原样拷贝；rmvb 的 Cook 音频直接转 AAC（拷贝必然失败）。
    for (final a in args) {
      final rmvb = a.contains(p.join(input, '子目录', 'a.rmvb'));
      expect(a, containsAllInOrder(rmvb ? ['-c:a', 'aac'] : ['-c:a', 'copy']));
    }
  });

  test('首次失败用 CPU + AAC 重试', () async {
    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    controller.setText('水印');
    executor.failWith = 'copy';
    await controller.start();
    final r = await waitFinished();
    expect(r.failed, 0);
    expect(r.outputs, hasLength(1));
    expect(executor.runs.last, containsAllInOrder(['-c:v', 'libx264']));
    expect(executor.runs.last, containsAllInOrder(['-c:a', 'aac']));
  });

  test('停止处理：取消未完成的任务', () async {
    final slow = File(p.join(input, 'slow1.mp4'));
    await slow.writeAsString('x');
    await controller.handlePaths([slow.path]);
    controller.setText('水印');
    executor.release = Completer<void>();
    await controller.start();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.processing, isTrue);
    controller.stop();
    final r = await waitFinished();
    expect(r.cancelled, 1);
    expect(r.outputs, isEmpty);
    expect(controller.processing, isFalse);
  });

  test('预览返回截图路径', () async {
    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    controller.setText('水印');
    final spot = controller.newPreviewSpot(0);
    final path = await controller.preview(spot);
    expect(File(path).existsSync(), isTrue);
    expect(executor.runs.last, containsAllInOrder(['-frames:v', '1']));
    // 水印图按底图实际的尺寸画，并告诉画图的成片有多大（好按比例缩小）。
    expect((spot.width, spot.height), (1280, 720));
    expect(overlays.last, ('水印', 1280, 720));
    expect(sources.last, (1920, 1080));
  });

  test('调样式时不再读视频：同一帧只截一次，之后只重新叠水印', () async {
    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    controller.setText('水印');
    final spot = controller.newPreviewSpot(0);
    await controller.preview(spot);
    final frame = spot.frame;
    final before = executor.runs.length;
    controller.setStyle(
      controller.style.copyWith(placement: WatermarkPlacement.fixed, anchor: WatermarkAnchor.topLeft),
    );
    final path = await controller.preview(spot);
    expect(spot.frame, frame);
    expect(executor.runs.length, before + 1);
    expect(executor.runs.last, isNot(contains('-ss')));
    expect(executor.runs.last[executor.runs.last.indexOf('-filter_complex') + 1], contains('min(W,H)*0.04'));
    expect(styles.last.placement, WatermarkPlacement.fixed);
    // 一张底图 + 最近两张预览图（界面上可能还显示着前一张）；再出一张，最早那张删掉。
    Set<String> left() => Directory(p.join(tmp.path, 'preview')).listSync().map((e) => e.path).toSet();
    expect(left(), containsAll([frame, path]));
    expect(left(), hasLength(3));
    final third = await controller.preview(spot);
    expect(left(), hasLength(3));
    expect(left(), containsAll([frame, path, third]));
    // 关掉预览框：底图和预览图都清掉。
    await controller.releaseSpot(spot);
    await controller.clearPreviews();
    expect(left(), isEmpty);
  });

  test('看原大小：另截一张不缩小的整幅画面，叠完水印裁出预览框那么大的一块；收起时一起删掉', () async {
    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    controller.setText('水印');
    final spot = controller.newPreviewSpot(0);
    await controller.preview(spot);
    final path = await controller.preview(spot, actualView: (800, 440));
    expect(File(path).existsSync(), isTrue);
    final grab = executor.runs.lastWhere((r) => r.contains('-ss'));
    expect(grab[grab.indexOf('-filter_complex') + 1], endsWith('[base]null[v]'));
    expect(executor.runs.last[executor.runs.last.indexOf('-filter_complex') + 1], contains(',crop=800:440:'));
    expect(spot.fullFrame, isNot(spot.frame));
    // 原大小的那张不再按比例缩：成片尺寸就是它自己。
    expect(sources.last, (spot.fullWidth, spot.fullHeight));
    // 再看一次不重新截。
    final before = executor.runs.where((r) => r.contains('-ss')).length;
    await controller.preview(spot, actualView: (800, 440));
    expect(executor.runs.where((r) => r.contains('-ss')).length, before);
    await controller.releaseSpot(spot);
    await controller.clearPreviews();
    expect(Directory(p.join(tmp.path, 'preview')).listSync(), isEmpty);
  });

  test('预览：旧请求被取消时只删自己的图；截帧失败下次重截；上次运行留下的图开头清掉', () async {
    final dir = Directory(p.join(tmp.path, 'preview'))..createSync(recursive: true);
    File(p.join(dir.path, 'preview_旧的.png')).writeAsStringSync('x');
    File(p.join(dir.path, 'frame_旧的.png')).writeAsStringSync('x');
    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    controller.setText('水印');
    final spot = controller.newPreviewSpot(0);
    final first = await controller.preview(spot);
    expect(dir.listSync().map((e) => p.basename(e.path)).where((n) => n.contains('旧的')), isEmpty);

    // 这一次已经被取消：抛“已取消”，不留半成品，之前那张还在。
    final cancel = CancelToken()..cancel();
    await expectLater(controller.preview(spot, cancel: cancel), throwsStateError);
    expect(File(first).existsSync(), isTrue);
    expect(dir.listSync(), hasLength(2));

    // 截帧失败：这次报错，换个能读的时候再截。
    final other = controller.newPreviewSpot(0);
    executor.failWith = '-ss';
    await expectLater(controller.preview(other), throwsStateError);
    expect(other.frame, isNull);
    executor.failWith = null;
    await controller.preview(other);
    expect(other.frame, isNotNull);
  });

  test('样式：这一批用开始时的样式，写进命令；存下来下次还在', () async {
    final settings = AppSettings(File(p.join(tmp.path, 'settings.json')));
    WatermarkController make() => WatermarkController(
      EngineService.withExecutor(executor),
      overlay: (text, w, h, style, {sourceWidth, sourceHeight, image}) async {
        styles.add(style);
        return p.join(tmp.path, 'wm.png');
      },
      outputBase: () => desktop,
      settings: settings,
    );
    final a = make();
    expect(a.style, const WatermarkStyle());
    final mine = a.style.copyWith(color: 0xFF3B30, always: true, placement: WatermarkPlacement.tile);
    a.setStyle(mine);
    await a.saveStyle();
    a.dispose();

    final b = make()..onBatchFinished = finished.add;
    expect(b.style, mine);
    await b.handlePaths([p.join(input, 'b10.mp4')]);
    b.setText('水印');
    expect(await b.start(), isNull);
    await waitFinished();
    expect(styles.last, mine);
    final job = executor.runs.lastWhere((r) => r.contains('-filter_complex'));
    expect(job[job.indexOf('-filter_complex') + 1], contains("overlay=x='0':y='0',format"));
    b.dispose();

    // 设置文件坏了也能打开，用默认样式。
    await settings.file.writeAsString('{"watermark.style": "不是 JSON"}');
    final c = WatermarkController(
      EngineService.withExecutor(executor),
      overlay: (_, _, _, _, {sourceWidth, sourceHeight, image}) async => '',
      settings: AppSettings(settings.file),
    );
    expect(c.style, const WatermarkStyle());
    c.dispose();
  });

  test('样式预设：存、换上、同名换掉、删除', () {
    expect(controller.savePreset('   '), '给这套样式起个名字');
    controller.setStyle(const WatermarkStyle().copyWith(color: 0xFFD60A, bold: true));
    expect(controller.savePreset(' 黄字 '), isNull);
    controller.setStyle(const WatermarkStyle().copyWith(placement: WatermarkPlacement.tile));
    expect(controller.savePreset('平铺'), isNull);
    expect(controller.presets.map((x) => x.name), ['黄字', '平铺']);

    controller.applyPreset(controller.presets.first);
    expect(controller.style.color, 0xFFD60A);
    expect(controller.style.bold, isTrue);
    // 同名再存：换成现在的样式。
    controller.setStyle(controller.style.copyWith(bold: false));
    expect(controller.savePreset('黄字'), isNull);
    expect(controller.presets, hasLength(2));
    expect(controller.presets.first.style.bold, isFalse);

    controller.deletePreset('黄字');
    expect(controller.presets.map((x) => x.name), ['平铺']);
    for (var i = 0; i < kWatermarkPresetLimit - 1; i++) {
      expect(controller.savePreset('第$i套'), isNull);
    }
    expect(controller.savePreset('再来一套'), contains('最多存'));
  });

  test('清空列表', () async {
    await controller.handlePaths([input]);
    controller.clear();
    expect(controller.files, isEmpty);
  });

  test('水印图按显示尺寸画：手机竖拍按竖屏', () async {
    final f = File(p.join(input, 'portrait.mov'));
    await f.writeAsString('x');
    await controller.handlePaths([f.path]);
    controller.setText('水印');
    await controller.start();
    await waitFinished();
    expect(overlays.single, ('水印', 1080, 1920));
  });

  test('读不了或没有画面的文件跳过并提示；误拖入非视频时保留原列表', () async {
    await File(p.join(input, 'broken.mp4')).writeAsString('x');
    await File(p.join(input, 'audioonly.mp4')).writeAsString('x');
    final message = await controller.handlePaths([input]);
    expect(message, contains('无法读取或没有画面'));
    expect(controller.files.map((f) => f.name), ['a.rmvb', 'b2.MOV', 'b10.mp4']);
    expect(await controller.handlePaths([p.join(input, '说明.txt')]), '未找到支持的视频文件');
    expect(controller.files, hasLength(3));
  });

  test('前一次还没读完又拖入时，以后一次为准', () async {
    final first = controller.handlePaths([input]);
    final second = controller.handlePaths([p.join(input, 'b10.mp4')]);
    await Future.wait([first, second]);
    expect(controller.files.map((f) => f.name), ['b10.mp4']);
    expect(controller.loading, isFalse);
  });

  test('准备阶段点停止：不入队，不留空文件夹', () async {
    await controller.handlePaths([input]);
    controller.setText('水印');
    final pending = controller.start();
    controller.stop();
    expect(await pending, '已停止处理');
    expect(controller.engine.queue!.jobs, isEmpty);
    expect(Directory(desktop).listSync(), isEmpty);
  });

  test('同一秒开始两批，导出到不同文件夹；清除已完成不影响收尾', () async {
    await controller.handlePaths([input]);
    controller.setText('水印');
    await controller.start();
    final r1 = await waitFinished();
    controller.engine.queue!.clearFinished();
    finished.clear();
    await controller.start();
    final r2 = await waitFinished();
    expect(r1.outputFolder, p.join(desktop, '水印视频_20261129_210009'));
    expect(r2.outputFolder, p.join(desktop, '水印视频_20261129_210009_2'));
    expect(r2.outputs, hasLength(3));
  });

  test('预览截帧不超过画面时长', () async {
    await controller.handlePaths([p.join(input, 'b10.mp4')]);
    controller.setText('水印');
    for (var i = 0; i < 20; i++) {
      final spot = controller.newPreviewSpot(0);
      await controller.preview(spot);
      final args = executor.runs.lastWhere((r) => r.contains('-ss'));
      expect(double.parse(args[args.indexOf('-ss') + 1]), lessThanOrEqualTo(9.5));
      await controller.releaseSpot(spot);
    }
    // 换过的帧都删了，只留最近两张预览图。
    expect(Directory(p.join(tmp.path, 'preview')).listSync(), hasLength(2));
  });
}

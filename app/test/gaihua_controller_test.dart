import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/gaihua/gaihua_controller.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/file_clipboard.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg 跑改画：拖入检查、改尺寸（含 WebM）、各格式转换、GIF（正常、截短、失败）、批量命名。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late String desktop;
  late GaihuaController controller;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
    FileClipboard.enabled = false;
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('gaihua_controller_test');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create();
    controller = GaihuaController(
      EngineService.withExecutor(executor, concurrency: 3),
      outputBase: () => desktop,
      now: () => DateTime(2026, 11, 29, 23, 30, 5),
      workDir: Directory(p.join(tmp.path, 'work')),
    );
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  Future<String> video(
    String rel, {
    String size = '640x360',
    double seconds = 1,
    bool audio = true,
    String? src,
  }) async {
    final out = p.join(tmp.path, 'in', rel);
    await Directory(p.dirname(out)).create(recursive: true);
    final webm = out.endsWith('.webm');
    final r = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      src ?? 'testsrc=s=$size:r=25:d=$seconds',
      if (audio) ...['-f', 'lavfi', '-i', 'sine=d=$seconds', '-shortest'],
      if (webm) ...[
        '-c:v',
        'libvpx-vp9',
        '-deadline',
        'realtime',
        if (audio) ...['-c:a', 'libopus'],
      ],
      if (!webm) ...['-pix_fmt', 'yuv420p'],
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  Future<GaihuaResult> run(Future<String?> Function(void Function(GaihuaResult)) start) async {
    final done = Completer<GaihuaResult>();
    expect(await start(done.complete), isNull);
    return done.future.timeout(const Duration(minutes: 3));
  }

  group('拖入检查', () {
    test('没有支持的视频时提示格式不支持', () async {
      if (skip != null) return markTestSkipped(skip!);
      final txt = File(p.join(tmp.path, 'a.txt'))..writeAsStringSync('x');
      final d = await controller.inspect([txt.path]);
      expect(d.videos, isEmpty);
      expect(d.title, '格式不支持');
    });

    test('格式不一致也能一起转（选择框全部可选）；文件夹递归；尺寸按显示方向', () async {
      if (skip != null) return markTestSkipped(skip!);
      final a = await video('x/a.mp4', audio: false);
      await video('x/子目录/b.mov', audio: false, size: '320x240');
      final all = await controller.inspect([p.join(tmp.path, 'in', 'x')]);
      expect(all.videos.map(p.basename), unorderedEquals(['a.mp4', 'b.mov']));
      expect(all.currentFormat, isNull);
      expect(all.currentSize, isNull, reason: '尺寸不一致时不禁用任何尺寸');
      final single = await controller.inspect([a]);
      expect(single.videos, [a]);
      expect(single.currentFormat, '.mp4');
      expect(single.currentSize, (640, 360));
      // 手机竖拍：横屏编码 + 旋转 90°，按竖屏算。
      final rotated = p.join(tmp.path, 'in', '竖拍.mp4');
      final r = await executor.run([
        '-y',
        '-loglevel',
        'error',
        '-display_rotation',
        '90',
        '-i',
        a,
        '-c',
        'copy',
        rotated,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      expect((await controller.inspect([rotated])).currentSize, (360, 640));
    });

    test('读不了或没有画面的文件跳过并提示', () async {
      if (skip != null) return markTestSkipped(skip!);
      final a = await video('y/a.mp4', audio: false);
      final broken = File(p.join(tmp.path, 'in', 'y', '坏.mp4'))..writeAsStringSync('not a video');
      final d = await controller.inspect([a, broken.path]);
      expect(d.videos, [a]);
      expect(d.notes.single, contains('坏.mp4'));
    });
  });

  test('改尺寸：一个直接放桌面，名字带比例，加黑边到目标尺寸，保留音频', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video('横屏.mp4');
    final r = await run((done) => controller.resize([v], popularSizes[1], onDone: done));
    expect(r.errors, isEmpty);
    expect(r.folder, isNull);
    expect(r.outputs.single, p.join(desktop, '横屏_9x16.mp4'));
    final probe = await executor.probe(r.outputs.single);
    expect((probe.width, probe.height), (1080, 1920));
    expect(probe.hasAudio, isTrue);
    // 上下是黑边
    final px = p.join(tmp.path, 'px.rgb');
    await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-i',
      r.outputs.single,
      '-vf',
      'crop=1:1:540:40,format=rgb24',
      '-frames:v',
      '1',
      '-f',
      'rawvideo',
      px,
    ]);
    expect(File(px).readAsBytesSync().take(3).every((c) => c < 20), isTrue);
  });

  test('改尺寸：多个放进 非丨尺寸_时间；WebM 用 VP9（4.0 会失败），批量同名不覆盖', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await video('一/片段.webm');
    final b = await video('二/片段.webm', audio: false);
    final r = await run((done) => controller.resize([a, b], proSizes[0], onDone: done));
    expect(r.errors, isEmpty);
    expect(r.folder, p.join(desktop, '非丨尺寸_20261129_233005'));
    expect(r.outputs.map(p.basename), unorderedEquals(['片段_4x3.webm', '片段_4x3_1.webm']));
    for (final o in r.outputs) {
      final probe = await executor.probe(o);
      expect((probe.width, probe.height), (1440, 1080));
    }
  });

  test('转格式：单个直接放桌面；mov/avi/wmv/flv/mkv 都能生成', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video('源.mp4');
    for (final ext in ['.mov', '.avi', '.wmv', '.flv', '.mkv']) {
      final r = await run((done) => controller.convert([v], ext, onDone: done));
      expect(r.errors, isEmpty, reason: ext);
      expect(r.folder, isNull);
      expect(r.outputs.single, p.join(desktop, '源$ext'));
      final probe = await executor.probe(r.outputs.single);
      expect(probe.hasVideo && probe.hasAudio, isTrue, reason: ext);
    }
    // 再转一次 mov：重名加 _1
    final again = await run((done) => controller.convert([v], '.mov', onDone: done));
    expect(p.basename(again.outputs.single), '源_1.mov');
  });

  test('转格式：多个输出到 非丨格式_时间', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await video('a.mov', audio: false);
    final b = await video('b.mov');
    final r = await run((done) => controller.convert([a, b], '.mp4', onDone: done));
    expect(r.folder, p.join(desktop, '非丨格式_20261129_233005'));
    expect(r.outputs.map(p.basename), unorderedEquals(['a.mp4', 'b.mp4']));
  });

  group('GIF', () {
    test('单个：第一档就小于 10MB，放桌面', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await video('动图.mp4', size: '1280x720', seconds: 2);
      final r = await run((done) => controller.convert([v], '.gif', onDone: done));
      expect(r.errors, isEmpty);
      expect(r.outputs.single, p.join(desktop, '动图.gif'));
      final probe = await executor.probe(r.outputs.single);
      expect(probe.width, 540);
      expect(File(r.outputs.single).lengthSync(), lessThan(gifSizeLimitBytes));
      expect(controller.gifBusy, isFalse);
      expect(Directory(p.join(tmp.path, 'work')).listSync(), isEmpty, reason: '临时文件已清理');
    });

    test('体积限制很小时逐档缩小，必要时截短时长', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await video(
        '噪点.mp4',
        size: '640x360',
        seconds: 4,
        audio: false,
        src: 'nullsrc=s=640x360:r=25:d=4,geq=random(1)*255:random(2)*255:128',
      );
      final out = p.join(tmp.path, 'out.gif');
      final work = await Directory(p.join(tmp.path, 'w')).create();
      final progress = <int>[];
      // 先看第一档有多大，把上限设成它的 1/3，逼它往后降档。
      final probeOut = p.join(tmp.path, 'probe.gif');
      final palette = p.join(tmp.path, 'probe.png');
      final pass1 = await executor.run(
        gifPaletteArgs(input: v, palette: palette, width: 640, height: 360, profile: defaultGifProfiles[0]),
      );
      expect(pass1.ok, isTrue, reason: pass1.log);
      final first = await executor.run(
        gifArgs(input: v, palette: palette, output: probeOut, width: 640, height: 360, profile: defaultGifProfiles[0]),
      );
      expect(first.ok, isTrue, reason: first.log);
      final limit = File(probeOut).lengthSync() ~/ 3;
      final outcome = await convertVideoToGif(
        executor,
        v,
        out,
        tempDir: work.path,
        maxBytes: limit,
        onProgress: progress.add,
      );
      expect(outcome.profile.label, isNot('balanced'));
      expect(File(out).lengthSync(), lessThan(limit));
      expect(progress.first, 5);
      expect(progress.last, 100);
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i], greaterThan(progress[i - 1]));
      }
    });

    test('怎么都压不下去时报错，不留下成品', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await video('压不动.mp4', seconds: 1, audio: false);
      final out = p.join(tmp.path, 'never.gif');
      final work = await Directory(p.join(tmp.path, 'w2')).create();
      await expectLater(
        convertVideoToGif(executor, v, out, tempDir: work.path, maxBytes: 200),
        throwsA(isA<GifConversionException>().having((e) => e.message, 'message', contains('无法将 GIF 压缩到小于 0.00MB'))),
      );
      expect(File(out).existsSync(), isFalse);
    });

    test('4.0 手机壳画布（1530×3036）转 GIF 时壳外填白', () async {
      if (skip != null) return markTestSkipped(skip!);
      final v = await video(
        '壳.mp4',
        size: '1530x3036',
        seconds: 0.5,
        audio: false,
        src: 'color=c=red:s=1530x3036:r=25:d=0.5',
      );
      final out = p.join(tmp.path, 'shell.gif');
      final work = await Directory(p.join(tmp.path, 'w3')).create();
      await convertVideoToGif(executor, v, out, tempDir: work.path);
      final px = p.join(tmp.path, 'corner.rgb');
      await executor.run([
        '-y',
        '-loglevel',
        'error',
        '-i',
        out,
        '-vf',
        'crop=1:1:2:2,format=rgb24',
        '-frames:v',
        '1',
        '-f',
        'rawvideo',
        px,
      ]);
      expect(File(px).readAsBytesSync().take(3).every((c) => c > 230), isTrue, reason: '左上角在壳外，应为白色');
    });
  });
}

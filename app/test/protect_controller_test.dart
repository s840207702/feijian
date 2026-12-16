import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/protect/phone_frame_painter.dart';
import 'package:feijian/src/features/protect/protect_controller.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg（PATH 里的）跑加壳控制器：单张、批量、拼贴（压缩/不压缩/取消）、单个视频、视频拼贴。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late String desktop;
  late ProtectController controller;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('protect_controller_test');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create();
    controller = ProtectController(
      EngineService.withExecutor(executor),
      frameFor: (m) => phoneFrameFile(m, Directory(p.join(tmp.path, 'frames'))),
      outputBase: () => desktop,
      now: () => DateTime(2026, 11, 29, 23, 0, 1),
      workDir: Directory(p.join(tmp.path, 'work')),
    );
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  Future<String> image(String name, {String size = '1080x1920', String source = 'testsrc2'}) async {
    final out = p.join(tmp.path, 'in', name);
    await Directory(p.dirname(out)).create(recursive: true);
    final r = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      '$source=s=$size:d=1',
      '-frames:v',
      '1',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  Future<String> video(String name, {String size = '640x360', double seconds = 2, bool audio = true}) async {
    final out = p.join(tmp.path, 'in', name);
    await Directory(p.dirname(out)).create(recursive: true);
    final r = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc=s=$size:r=25:d=$seconds',
      if (audio) ...['-f', 'lavfi', '-i', 'sine=d=$seconds', '-c:a', 'aac', '-shortest'],
      '-pix_fmt',
      'yuv420p',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  test('单张图片：桌面 已加壳_名字_时间.png，壳图大小，小于 1.95MB，交给剪贴板', () async {
    if (skip != null) return markTestSkipped(skip!);
    final img = await image('封面.png');
    final r = await controller.handleImages([img], chooseCompress: () async => fail('单张不该问压缩'));
    expect(r!.outputs.single, p.join(desktop, '已加壳_封面_20261129230001.png'));
    expect(r.copiedToClipboard, r.outputs.single);
    final probe = await executor.probe(r.outputs.single);
    expect((probe.width, probe.height), (PhoneModel.standard().frameWidth, PhoneModel.standard().frameHeight));
    expect(File(r.outputs.single).lengthSync(), lessThan(kFramedImageTargetBytes));
  });

  test('很大的图片会缩小到 1.95MB 以内', () async {
    if (skip != null) return markTestSkipped(skip!);
    // 随机噪点 PNG 很难压缩，加壳后一定超过 1.95MB。
    final noisy = p.join(tmp.path, 'in', 'noise.png');
    await Directory(p.dirname(noisy)).create(recursive: true);
    final g = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'nullsrc=s=1173x2535:d=1',
      '-vf',
      'geq=random(1)*255:128:128',
      '-frames:v',
      '1',
      noisy,
    ]);
    expect(g.ok, isTrue, reason: g.log);
    final r = await controller.handleImages([noisy], chooseCompress: () async => true);
    final out = r!.outputs.single;
    expect(File(out).lengthSync(), lessThan(kFramedImageTargetBytes));
    final probe = await executor.probe(out);
    expect(probe.width!, lessThan(PhoneModel.standard().frameWidth), reason: '已等比缩小');
  });

  test('批量图片：文件夹递归、输出到 非丨已处理完毕_时间', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await image('a2.jpg');
    await image('子目录/a10.png');
    final r = await controller.handleImages([a, p.join(tmp.path, 'in', '子目录')], chooseCompress: () async => true);
    expect(r!.folder, p.join(desktop, '非丨已处理完毕_20261129230001'));
    expect(r.outputs.map(p.basename), ['已加壳_a2_20261129230001.png', '已加壳_a10_20261129230001.png']);
    expect(r.failed, 0);
  });

  group('图片拼贴', () {
    test('3 张横排，不压缩时保持原尺寸，复制到剪贴板', () async {
      if (skip != null) return markTestSkipped(skip!);
      controller.toggleImageCollage();
      final imgs = [for (var i = 1; i <= 3; i++) await image('p$i.png')];
      final r = await controller.handleImages(imgs, chooseCompress: () async => false);
      expect(p.basename(r!.outputs.single), '已加壳_组合_20261129230001.png');
      expect(r.copiedToClipboard, r.outputs.single);
      final probe = await executor.probe(r.outputs.single);
      expect(
        (probe.width, probe.height),
        (3 * PhoneModel.standard().frameWidth + 100, PhoneModel.standard().frameHeight),
      );
    });

    test('压缩：超过 1.9MB 时缩小', () async {
      if (skip != null) return markTestSkipped(skip!);
      controller.toggleImageCollage();
      final imgs = <String>[];
      for (var i = 1; i <= 4; i++) {
        final out = p.join(tmp.path, 'in', 'n$i.png');
        await Directory(p.dirname(out)).create(recursive: true);
        final g = await executor.run([
          '-y',
          '-loglevel',
          'error',
          '-f',
          'lavfi',
          '-i',
          'nullsrc=s=1173x2535:d=1',
          '-vf',
          'geq=random(1)*255:128:128',
          '-frames:v',
          '1',
          out,
        ]);
        expect(g.ok, isTrue, reason: g.log);
        imgs.add(out);
      }
      final r = await controller.handleImages(imgs, chooseCompress: () async => true);
      expect(File(r!.outputs.single).lengthSync(), lessThanOrEqualTo(kCollageTargetBytes));
    });

    test('取消压缩选择时不生成', () async {
      if (skip != null) return markTestSkipped(skip!);
      controller.toggleImageCollage();
      final imgs = [await image('a.png'), await image('b.png')];
      expect(await controller.handleImages(imgs, chooseCompress: () async => null), isNull);
      expect(Directory(desktop).listSync(), isEmpty);
    });

    test('拼贴模式只有 1 张时按单张处理', () async {
      if (skip != null) return markTestSkipped(skip!);
      controller.toggleImageCollage();
      final r = await controller.handleImages([await image('only.png')], chooseCompress: () async => fail('不该问'));
      expect(p.basename(r!.outputs.single), startsWith('已加壳_only_'));
    });
  });

  test('单个视频：透明 .mov（Mac 上是 HEVC 带透明、壳原尺寸），保留音频', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video('演示.mp4', size: '360x640');
    final done = Completer<ProtectResult>();
    expect(await controller.handleVideos([v], onDone: done.complete), isNull);
    final r = await done.future.timeout(const Duration(minutes: 1));
    expect(r.outputs.single, p.join(desktop, '已加壳_演示_20261129230001.mov'));
    expect(r.folder, isNull);
    final probe = await executor.probe(r.outputs.single);
    final encoding = await controller.engine.transparentEncoding();
    // ProRes 压到最长边 1280；HEVC 保持壳的原尺寸。
    expect(probe.height, encoding.hevc ? PhoneModel.standard().frameHeight : kTransparentMaxEdge);
    expect(probe.hasAudio, isTrue);
    // 壳外面（左上角）透明、屏幕中间不透明：解出第一帧的透明层来看。
    Future<int> alphaAt(int x, int y) async {
      final raw = p.join(tmp.path, 'alpha_${x}_$y.gray');
      final g = await executor.run([
        '-y',
        '-loglevel',
        'error',
        '-i',
        r.outputs.single,
        '-frames:v',
        '1',
        '-vf',
        'format=rgba,alphaextract,crop=1:1:$x:$y',
        '-f',
        'rawvideo',
        '-pix_fmt',
        'gray',
        raw,
      ]);
      expect(g.ok, isTrue, reason: g.log);
      return File(raw).readAsBytesSync().single;
    }

    expect(await alphaAt(0, 0), 0);
    expect(await alphaAt(probe.width! ~/ 2, probe.height! ~/ 2), greaterThan(240));
  });

  group('横屏素材用横放的手机', () {
    final portrait = PhoneModel.standard();
    final wide = portrait.orientedFor(2, 1);

    Future<(int?, int?)> size(String f) async {
      final probe = await executor.probe(f);
      return (probe.width, probe.height);
    }

    Future<ProtectResult> runVideos(List<String> files) async {
      final done = Completer<ProtectResult>();
      expect(await controller.handleVideos(files, onDone: done.complete), isNull);
      return done.future.timeout(const Duration(minutes: 1));
    }

    test('横图：横放的壳', () async {
      if (skip != null) return markTestSkipped(skip!);
      final r = await controller.handleImages([
        await image('横.png', size: '1920x1080'),
      ], chooseCompress: () async => null);
      expect(await size(r!.outputs.single), (wide.frameWidth, wide.frameHeight));
    });

    test('横屏视频：横放的壳；竖拍、存成横的加旋转标记的视频：竖着的壳', () async {
      if (skip != null) return markTestSkipped(skip!);
      final encoding = await controller.engine.transparentEncoding();
      final r = await runVideos([await video('横.mp4', size: '640x360')]);
      final (lw, lh) = await size(r.outputs.single);
      // HEVC 是壳的原尺寸；ProRes 压到最长边 1280（横放时是宽）。
      if (encoding.hevc) {
        expect((lw, lh), (wide.frameWidth, wide.frameHeight));
      } else {
        expect(lw, kTransparentMaxEdge);
      }
      // 手机竖拍：画面按 640×360 存、带“转 90°”标记，播放时是竖的。
      final stored = await video('存横.mp4', size: '640x360');
      final tagged = p.join(tmp.path, 'in', '竖拍.mp4');
      final t = await executor.run([
        '-y',
        '-loglevel',
        'error',
        '-display_rotation:v:0',
        '90',
        '-i',
        stored,
        '-c',
        'copy',
        tagged,
      ]);
      expect(t.ok, isTrue, reason: t.log);
      final r2 = await runVideos([tagged]);
      final (w, h) = await size(r2.outputs.single);
      expect(h! > w!, isTrue, reason: '竖着的壳');
    });

    test('拼贴：全是横图时横放的手机上下排；横竖混着时都用竖的横排', () async {
      if (skip != null) return markTestSkipped(skip!);
      controller.toggleImageCollage();
      final a = await image('横a.png', size: '1920x1080'), b = await image('横b.png', size: '1600x900');
      final r = await controller.handleImages([a, b], chooseCompress: () async => false);
      expect(await size(r!.outputs.single), (wide.frameWidth, 2 * wide.frameHeight + 50));
      File(r.outputs.single).deleteSync();
      final c = await image('竖c.png');
      final r2 = await controller.handleImages([a, c], chooseCompress: () async => false);
      expect(await size(r2!.outputs.single), (2 * portrait.frameWidth + 50, portrait.frameHeight));
    });
  });

  test('视频拼贴：数量不对时提示，2 个时生成无音频 .mov', () async {
    if (skip != null) return markTestSkipped(skip!);
    controller.toggleVideoCollage();
    final a = await video('a.mp4', seconds: 1);
    expect(await controller.handleVideos([a], onDone: (_) {}), '📝 视频拼贴功能支持2-4个视频\n\n当前选择了 1 个视频');
    final b = await video('b.mp4', size: '360x640', seconds: 2, audio: false);
    final done = Completer<ProtectResult>();
    expect(await controller.handleVideos([a, b], onDone: done.complete), isNull);
    final r = await done.future.timeout(const Duration(minutes: 1));
    expect(p.basename(r.outputs.single), '视频拼贴_20261129230001.mov');
    final probe = await executor.probe(r.outputs.single);
    expect(probe.hasAudio, isFalse);
    expect(probe.duration!.inMilliseconds, closeTo(2000, 150));
  });

  test('放错区域的判断', () async {
    if (skip != null) return markTestSkipped(skip!);
    final img = await image('x.png');
    final v = await video('y.mp4', seconds: 1);
    expect(classifyProtectFiles([img, v]), (images: 1, videos: 1));
    expect(classifyProtectFiles([img]), (images: 1, videos: 0));
  });

  test('批量视频：同名不同扩展名不互相覆盖；坏文件跳过、其余照常', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await video('同名/片头.mp4', seconds: 1);
    final b = await video('同名/片头.mov', seconds: 1);
    final bad = File(p.join(tmp.path, 'in', '同名', '坏.mp4'))..writeAsStringSync('x');
    final done = Completer<ProtectResult>();
    expect(await controller.handleVideos([a, b, bad.path], onDone: done.complete), isNull);
    final r = await done.future.timeout(const Duration(minutes: 2));
    expect(r.outputs, hasLength(2));
    expect(r.outputs.map((o) => o.toLowerCase()).toSet(), hasLength(2));
    expect(r.notes.single, contains('坏.mp4'));
  });

  test('处理中切换机型不影响已经拖入的这一批', () async {
    if (skip != null) return markTestSkipped(skip!);
    final img = await image('机型.png');
    final pending = controller.handleImages([img], chooseCompress: () async => false);
    controller.setModel(PhoneModel(phoneSpecById('xiaomi15')!));
    final r = await pending;
    final probe = await executor.probe(r!.outputs.single);
    expect((probe.width, probe.height), (PhoneModel.standard().frameWidth, PhoneModel.standard().frameHeight));
  });

  test('原本透明的地方加壳后仍然透明', () async {
    if (skip != null) return markTestSkipped(skip!);
    final rgba = p.join(tmp.path, 'in', 'rgba.png');
    await Directory(p.dirname(rgba)).create(recursive: true);
    final g = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=red@0.0:s=1080x1920,format=rgba', //
      '-frames:v', '1', rgba,
    ]);
    expect(g.ok, isTrue, reason: g.log);
    final r = await controller.handleImages([rgba], chooseCompress: () async => false);
    final m = PhoneModel.standard();
    final px = p.join(tmp.path, 'px.raw');
    await executor.run([
      '-y', '-loglevel', 'error', '-i', r!.outputs.single, //
      '-vf', 'crop=1:1:${m.screenX + m.screenWidth ~/ 2}:${m.screenY + m.screenHeight ~/ 2},format=rgba',
      '-f', 'rawvideo', px,
    ]);
    expect(File(px).readAsBytesSync()[3], 0, reason: '屏幕中间的透明度应为 0');
  });
}

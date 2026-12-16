import 'dart:async';
import 'dart:io';

import 'package:feijian/src/features/convert/image_controller.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/file_clipboard.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg 跑图片转换：读图片、转格式、压小一点、做成图标，以及跳过、命名、输出位置、体积估算。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late String desktop;
  late ImageConvertController controller;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
    FileClipboard.enabled = false;
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('image_controller_test');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create();
    controller = ImageConvertController(
      EngineService.withExecutor(executor, concurrency: 3),
      outputBase: () => desktop,
      now: () => DateTime(2026, 12, 11, 23, 30, 5),
    );
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  /// 造一张图片；[noise] 加噪点（更像照片，压缩前后体积差得明显）。
  Future<String> image(String rel, {String size = '1600x1200', bool noise = false, int? jpegQ, String? filter}) async {
    final out = p.join(tmp.path, 'in', rel);
    await Directory(p.dirname(out)).create(recursive: true);
    final r = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=$size', //
      '-vf', filter ?? (noise ? 'noise=alls=18:allf=t,format=rgb24' : 'format=rgb24'),
      '-frames:v', '1',
      if (jpegQ != null) ...['-q:v', '$jpegQ'],
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  Future<ImageResult> run(List<ImageItem> images, ImageChoice choice) async {
    final done = Completer<ImageResult>();
    final error = await controller.run(images, choice, onDone: done.complete);
    expect(error, isNull);
    return done.future.timeout(const Duration(seconds: 60));
  }

  Future<(int, int)> sizeOf(String path) async {
    final info = await executor.probeImage(path);
    return (info.width, info.height);
  }

  test('读图片：读得了的留下，读不了的跳过并提示', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await image('a.png');
    final bad = p.join(tmp.path, 'in', '坏的.jpg');
    File(bad).writeAsStringSync('不是图片');
    final drop = await controller.inspect([a, bad]);
    expect(drop.images.map((i) => i.path), [a]);
    expect((drop.images.single.info.width, drop.images.single.info.height), (1600, 1200));
    expect(drop.notes.single, contains('坏的.jpg'));
    expect(controller.inspecting, isFalse);
  });

  test('一张图转格式：直接放桌面，用原名', () async {
    if (skip != null) return markTestSkipped(skip!);
    final drop = await controller.inspect([await image('照片.png')]);
    final r = await run(drop.images, const ImageChoice.format(ImageFormat.jpg));
    expect(r.outputs, [p.join(desktop, '照片.jpg')]);
    expect(r.folder, isNull);
    expect(r.errors, isEmpty);
    expect(await sizeOf(r.outputs.single), (1600, 1200));
  });

  test('多张转格式：放进“非丨图片_时间”文件夹；已经是目标格式的跳过', () async {
    if (skip != null) return markTestSkipped(skip!);
    final drop = await controller.inspect([await image('a.png'), await image('b.png'), await image('c.jpg')]);
    final r = await run(drop.images, const ImageChoice.format(ImageFormat.jpg));
    final folder = p.join(desktop, '非丨图片_20261211_233005');
    expect(r.folder, folder);
    expect(r.outputs.map(p.basename), unorderedEquals(['a.jpg', 'b.jpg']));
    expect(r.skipped, 1);
    expect(Directory(folder).listSync().length, 2);
  });

  test('整批都不用处理时不开工，说明原因', () async {
    if (skip != null) return markTestSkipped(skip!);
    final drop = await controller.inspect([await image('c.jpg')]);
    expect(
      await controller.run(drop.images, const ImageChoice.format(ImageFormat.jpg), onDone: (_) {}),
      contains('已经是 JPG'),
    );
    expect(Directory(desktop).listSync(), isEmpty);
  });

  test('转成 JPG：带透明背景的存 PNG（已经是 PNG 的不动），实心的照转 JPG', () async {
    if (skip != null) return markTestSkipped(skip!);
    final drop = await controller.inspect([
      await image('实心.png'),
      await image('透明.png', filter: 'format=rgba,colorchannelmixer=aa=0.5'),
      await image('透明.webp', filter: 'format=rgba,colorchannelmixer=aa=0.5'),
    ]);
    expect([for (final i in drop.images) i.info.hasAlpha], [false, true, true]);
    final r = await run(drop.images, const ImageChoice.format(ImageFormat.jpg));
    expect(r.outputs.map(p.basename), unorderedEquals(['实心.jpg', '透明.png']));
    expect(r.skipped, 1);
  });

  test('做成图标：每张一个 ICO，名字不变', () async {
    if (skip != null) return markTestSkipped(skip!);
    final drop = await controller.inspect([await image('logo.png', size: '512x512')]);
    final r = await run(drop.images, const ImageChoice.ico());
    expect(r.outputs, [p.join(desktop, 'logo.ico')]);
    expect(File(r.outputs.single).readAsBytesSync().sublist(0, 6), [0, 0, 1, 0, 6, 0]);
  });

  test('压小一点：太大的先缩到 2560，再压；照片存 JPG，报出前后大小；成品名带“压缩”', () async {
    if (skip != null) return markTestSkipped(skip!);
    final big = await controller.inspect([await image('大.png', size: '4000x3000', noise: true)]);
    final rb = await run(big.images, const ImageChoice.compress());
    expect(await sizeOf(rb.outputs.single), (2560, 1920));
    final src = await image('图.png', noise: true);
    final drop = await controller.inspect([src]);
    final r = await run(drop.images, const ImageChoice.compress());
    expect(r.outputs, [p.join(desktop, '图_压缩.jpg')]);
    expect(r.bytesBefore, File(src).lengthSync());
    expect(r.bytesAfter, File(r.outputs.single).lengthSync());
    expect(r.bytesAfter, lessThan(r.bytesBefore));
    expect(await sizeOf(r.outputs.single), (1600, 1200));
  });

  test('压缩后没变小的不留成品', () async {
    if (skip != null) return markTestSkipped(skip!);
    // 一小块纯色的 PNG 只有一百来字节，存成 JPG 光文件头就比它大。
    final src = await image('小.png', size: '64x64', filter: 'drawbox=t=fill:c=red,format=rgb24');
    final drop = await controller.inspect([src]);
    final r = await run(drop.images, const ImageChoice.compress());
    expect(r.outputs, isEmpty);
    expect(r.notSmaller, 1);
    expect(Directory(desktop).listSync(), isEmpty);
  });

  test('同名文件不互相覆盖，也不盖掉桌面上已有的', () async {
    if (skip != null) return markTestSkipped(skip!);
    File(p.join(desktop, 'a.jpg')).writeAsStringSync('已有的文件');
    final one = await controller.inspect([await image('a.png')]);
    final r1 = await run(one.images, const ImageChoice.format(ImageFormat.jpg));
    expect(p.basename(r1.outputs.single), 'a_1.jpg');
    expect(File(p.join(desktop, 'a.jpg')).readAsStringSync(), '已有的文件');
    final two = await controller.inspect([await image('x/同名.png'), await image('y/同名.png')]);
    final r2 = await run(two.images, const ImageChoice.format(ImageFormat.webp));
    expect(r2.outputs.map(p.basename), unorderedEquals(['同名.webp', '同名_1.webp']));
  });

  test('原图就在桌面上：成品另起名字，不盖掉原图', () async {
    if (skip != null) return markTestSkipped(skip!);
    final src = await image('a.png');
    final onDesktop = p.join(desktop, 'a.png');
    File(src).copySync(onDesktop);
    final drop = await controller.inspect([onDesktop]);
    final r = await run(drop.images, const ImageChoice.ico());
    expect(r.outputs, [p.join(desktop, 'a.ico')]);
    expect(await sizeOf(onDesktop), (1600, 1200));
  });

  test('估算压小后多大：真压几张推算整批；不留下任何文件', () async {
    if (skip != null) return markTestSkipped(skip!);
    final drop = await controller.inspect([for (var i = 0; i < 5; i++) await image('估$i.png', noise: true)]);
    final total = drop.images.fold(0, (sum, i) => sum + i.bytes);
    final (before, after) = (await controller.estimateCompressed(drop.images))!;
    expect(before, total);
    expect(after, lessThan(before ~/ 2));
    final real = await run(drop.images, const ImageChoice.compress());
    // 估的和真压的差不多（这几张一样，误差很小）。
    expect((after - real.bytesAfter).abs(), lessThan(real.bytesAfter ~/ 5));
    expect(Directory(desktop).listSync().whereType<Directory>().length, 1);
  });
}

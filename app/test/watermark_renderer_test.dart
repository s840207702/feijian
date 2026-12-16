import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian_core/feijian_core.dart';

import 'package:feijian/src/features/watermark/watermark_renderer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('同一文字和尺寸并发请求只画一次，结果可复用；不会卡住', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    final r = WatermarkRenderer(cacheDir: tmp);
    final results = await Future.wait([
      r.overlayFor('非哥出品', 1920, 1080, const WatermarkStyle()),
      r.overlayFor('非哥出品', 1920, 1080, const WatermarkStyle()),
    ]).timeout(const Duration(seconds: 10));
    expect(results.toSet(), hasLength(1));
    expect(File(results.first).lengthSync(), greaterThan(0));
    expect(
      await r.overlayFor('非哥出品', 1920, 1080, const WatermarkStyle()).timeout(const Duration(seconds: 5)),
      results.first,
    );
    // 只留成品，没有临时文件。
    expect(tmp.listSync().map((e) => p.extension(e.path)).toSet(), {'.png'});
  });

  test('零宽文字、超长文字也能画', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    final r = WatermarkRenderer(cacheDir: tmp);
    expect(File(await r.overlayFor('​', 640, 360, const WatermarkStyle())).existsSync(), isTrue);
    expect(File(await r.overlayFor('很长' * 200, 640, 360, const WatermarkStyle())).existsSync(), isTrue);
  });

  test('样式不同画出不同的图；平铺的图和画面一样大', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    final r = WatermarkRenderer(cacheDir: tmp);
    const base = WatermarkStyle();
    final paths = <String>{};
    for (final style in [
      base,
      base.copyWith(color: 0),
      base.copyWith(edge: WatermarkEdge.outline),
      base.copyWith(edge: WatermarkEdge.none, bold: true),
      base.copyWith(angle: 0, scale: 2),
      base.copyWith(placement: WatermarkPlacement.tile),
      base.copyWith(placement: WatermarkPlacement.tile, density: WatermarkDensity.dense),
    ]) {
      paths.add(await r.overlayFor('非哥出品', 640, 360, style));
    }
    expect(paths, hasLength(7));
    // 位置、节奏不影响图，复用同一张。
    expect(await r.overlayFor('非哥出品', 640, 360, base.copyWith(always: true, anchor: WatermarkAnchor.top)), paths.first);

    Future<(int, int)> size(String path) async {
      final codec = await ui.instantiateImageCodec(await File(path).readAsBytes());
      final image = (await codec.getNextFrame()).image;
      return (image.width, image.height);
    }

    expect(await size(await r.overlayFor('非哥出品', 640, 360, base.copyWith(placement: WatermarkPlacement.tile))), (
      640,
      360,
    ));
    // 单个水印：不倾斜、不带边缘时就是一行字那么大，远小于画面；带阴影的要留出阴影的位置，更大一些。
    final plain = await size(await r.overlayFor('非哥出品', 640, 360, base.copyWith(angle: 0, edge: WatermarkEdge.none)));
    final shadow = await size(await r.overlayFor('非哥出品', 640, 360, base.copyWith(angle: 0)));
    expect(plain.$1, lessThan(320));
    expect(shadow.$1, greaterThan(plain.$1));
    expect(shadow.$2, greaterThan(plain.$2));
    // 放到最大、斜 45°：横屏画面里也不会比画面高。
    final big = await size(await r.overlayFor('非哥出品非哥出品', 640, 360, base.copyWith(scale: 2.5, angle: 45)));
    expect(big.$1, lessThanOrEqualTo(640 * 0.9 + 1));
    expect(big.$2, lessThanOrEqualTo(360 * 0.9 + 1));
    // 超长文字、最大字号、最密的平铺也画得出来。
    final heavy = base.copyWith(placement: WatermarkPlacement.tile, density: WatermarkDensity.dense, scale: 0.5);
    expect(File(await r.overlayFor('a', 3840, 2160, heavy)).existsSync(), isTrue);
  });

  test('预览缩小多少，水印就缩小多少：小字、平铺也成比例', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    final r = WatermarkRenderer(cacheDir: tmp);
    Future<(int, int)> size(String path) async {
      final codec = await ui.instantiateImageCodec(await File(path).readAsBytes());
      final image = (await codec.getNextFrame()).image;
      return (image.width, image.height);
    }

    // 100 个字、50%：4K 成片里字号约 10.5，缩到 1/3 的预览里约 3.5，比基础字号的下限 12 小得多。
    final style = const WatermarkStyle().copyWith(scale: 0.5, angle: 0, edge: WatermarkEdge.none);
    final text = '字' * 100;
    final full = await size(await r.overlayFor(text, 3840, 2160, style));
    final small = await size(await r.overlayFor(text, 1280, 720, style, sourceWidth: 3840, sourceHeight: 2160));
    expect(small.$1 / full.$1, closeTo(1 / 3, 0.02));
    // 不告诉它成片尺寸、让它按预览尺寸自己算，就会偏大（基础字号有 12 的下限）。
    final alone = await size(await r.overlayFor(text, 1280, 720, style));
    expect(alone.$1, greaterThan(small.$1 * 1.2));
  });

  test('图片水印：按画面定大小、保持宽高比；平铺和画面一样大；换了图重新画；坏图有提示', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    Future<String> logo(String name, int w, int h, ui.Color color) async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawRect(ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), ui.Paint()..color = color);
      final image = await recorder.endRecording().toImage(w, h);
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      final file = File(p.join(tmp.path, name))..writeAsBytesSync(bytes);
      return file.path;
    }

    Future<(int, int)> sizeOf(String path) async {
      final codec = await ui.instantiateImageCodec(File(path).readAsBytesSync());
      final image = (await codec.getNextFrame()).image;
      return (image.width, image.height);
    }

    final r = WatermarkRenderer(cacheDir: Directory(p.join(tmp.path, 'cache')));
    final path = await logo('logo.png', 400, 200, const ui.Color(0xFFFF0000));
    const flat = WatermarkStyle(angle: 0);
    // 1080×1920 的 1/60 是 34560 像素：2:1 的图约 263×131（四周各留 1 像素的边）。
    final (w, h) = watermarkImageSize(flat, 1080, 1920, 400, 200);
    expect((w.round(), h.round()), (263, 131));
    final one = await r.overlayFor('', 1080, 1920, flat, image: path);
    expect(await sizeOf(one), (265, 134));
    // 预览缩小一半，水印也缩小一半。
    final small = await r.overlayFor('', 540, 960, flat, sourceWidth: 1080, sourceHeight: 1920, image: path);
    expect((await sizeOf(small)).$1, closeTo(134, 2));
    // 放大、倾斜后放不下时缩进画面。
    final big = await r.overlayFor(
      '',
      200,
      200,
      flat.copyWith(scale: 2.5, angle: 45),
      sourceWidth: 4000,
      sourceHeight: 4000,
      image: path,
    );
    final (bw, bh) = await sizeOf(big);
    expect(bw <= 180 && bh <= 180, isTrue, reason: '$bw×$bh');
    final tile = await r.overlayFor('', 640, 360, flat.copyWith(placement: WatermarkPlacement.tile), image: path);
    expect(await sizeOf(tile), (640, 360));
    expect({one, small, big, tile}, hasLength(4));
    // 同一张图再要一次用缓存；同一个路径换了内容要重新画。
    expect(await r.overlayFor('', 1080, 1920, flat, image: path), one);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await logo('logo.png', 300, 300, const ui.Color(0xFF00FF00));
    expect(await r.overlayFor('', 1080, 1920, flat, image: path), isNot(one));

    final broken = File(p.join(tmp.path, 'broken.png'))..writeAsStringSync('不是图片');
    expect(await WatermarkRenderer.checkImage(broken.path), contains('打不开'));
    expect(await WatermarkRenderer.checkImage(path), isNull);
    await expectLater(r.overlayFor('', 1080, 1920, flat, image: broken.path), throwsA(isA<StateError>()));
    await expectLater(
      r.overlayFor('', 1080, 1920, flat, image: p.join(tmp.path, '没有.png')),
      throwsA(isA<StateError>()),
    );
  });

  test('上万字的水印：图不超过画面，不会一次占掉几个 G 内存', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    final r = WatermarkRenderer(cacheDir: tmp);
    final path = await r.overlayFor('字' * 10000, 1920, 1080, const WatermarkStyle().copyWith(angle: 45));
    final codec = await ui.instantiateImageCodec(await File(path).readAsBytes());
    final image = (await codec.getNextFrame()).image;
    expect(image.width, lessThanOrEqualTo(1728));
    expect(image.height, lessThanOrEqualTo(972));
  });

  test('用到的旧缓存图算新的：同一批里后面的图触发清理时不会把它删掉', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    const style = WatermarkStyle();
    final first = await WatermarkRenderer(cacheDir: tmp).overlayFor('非哥出品', 1920, 1080, style);
    File(first).setLastModifiedSync(DateTime.now().subtract(const Duration(days: 3)));
    // 第二天重新打开：先用到昨天那张，再画一张新的。
    final r = WatermarkRenderer(cacheDir: tmp);
    expect(await r.overlayFor('非哥出品', 1920, 1080, style), first);
    await r.overlayFor('非哥出品', 1080, 1920, style);
    expect(File(first).existsSync(), isTrue);
  });

  test('隔天的缓存图在下次画图前清掉，当天的留着', () async {
    final tmp = await Directory.systemTemp.createTemp('wm_renderer_test');
    addTearDown(() => tmp.delete(recursive: true));
    final old = File(p.join(tmp.path, 'wm_v1_old.png'))..writeAsStringSync('x');
    old.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 2)));
    final fresh = File(p.join(tmp.path, 'wm_v1_fresh.png'))..writeAsStringSync('x');
    final other = File(p.join(tmp.path, 'notes.txt'))..writeAsStringSync('x');
    other.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 2)));
    await WatermarkRenderer(cacheDir: tmp).overlayFor('水印', 640, 360, const WatermarkStyle());
    expect((old.existsSync(), fresh.existsSync(), other.existsSync()), (false, true, true));
  });
}

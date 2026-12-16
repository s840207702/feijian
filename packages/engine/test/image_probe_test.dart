import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 验证图片转换：读图片信息、转格式、缩小、压缩、透明垫白、去掉拍摄位置。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) {
      skip = '找不到 ffmpeg，跳过集成测试';
      return;
    }
    tmp = await Directory.systemTemp.createTemp('feijian_image_test');
  });

  tearDownAll(() async {
    if (skip == null && await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> run(List<String> args) async {
    final r = await executor.run(args);
    expect(r.ok, isTrue, reason: r.log);
  }

  String at(String name) => p.join(tmp.path, name);

  /// 一张彩条图；[filter] 接在后面（例如加透明）。
  Future<String> source(String name, {String size = '1600x1200', String filter = 'format=rgb24'}) async {
    final out = at(name);
    await run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=$size',
      '-vf',
      filter,
      '-frames:v',
      '1',
      out,
    ]);
    return out;
  }

  Future<List<int>> pixel(String image, int x, int y) async {
    final raw = at('px.rgba');
    await run(['-y', '-loglevel', 'error', '-i', image, '-vf', 'format=rgba,crop=1:1:$x:$y', '-f', 'rawvideo', raw]);
    return File(raw).readAsBytesSync().sublist(0, 4);
  }

  Future<PictureInfo> convert(
    String input,
    String output,
    ImageFormat format, {
    int? maxEdge,
    ImageQuality? quality,
  }) async {
    final info = await executor.probeImage(input);
    await run(
      imageArgs(
        input: input,
        output: output,
        format: format,
        tileGrid: info.tileGrid,
        hasAlpha: info.hasAlpha,
        displayP3: info.displayP3,
        maxEdge: maxEdge,
        quality: quality,
      ),
    );
    return executor.probeImage(output);
  }

  test('读图片信息：尺寸、透明', () async {
    final png = await source('a.png');
    final info = await executor.probeImage(png);
    expect((info.width, info.height, info.hasAlpha, info.tileGrid, info.displayP3), (1600, 1200, false, null, false));
    final alpha = await source('alpha.png', filter: 'format=rgba,colorchannelmixer=aa=0.5');
    expect((await executor.probeImage(alpha)).hasAlpha, isTrue);
    // 带透明通道、但每个点都是实心的（Mac 截图常这样）：不算透明。
    final opaque = await source('opaque.png', filter: 'format=rgba');
    expect((await executor.probeImage(opaque)).hasAlpha, isFalse);
  }, skip: skip);

  test('做成图标：一个 ICO 里放几种尺寸；长方形的图缩进正方形，四周透明', () async {
    final png = await source('icon.png', size: '400x200');
    final out = at('icon.ico');
    await run(imageArgs(input: png, output: out, format: ImageFormat.ico, iconSizes: icoSizesFor(400)));
    final head = File(out).readAsBytesSync();
    // ICO 文件头：0, 0, 1, 0, 图片张数。
    expect(head.sublist(0, 6), [0, 0, 1, 0, 6, 0]);
    final info = await executor.probeImage(out);
    expect((info.width, info.height, info.hasAlpha), (256, 256, true));
  }, skip: skip);

  test('转成 AVIF：照片、带透明的都能转，体积比 PNG 小', () async {
    final png = await source('av.png', size: '800x600', filter: 'scale=801:601,format=rgb24');
    final avif = await convert(png, at('av.avif'), ImageFormat.avif);
    expect((avif.width, avif.height), (801, 601));
    expect(File(at('av.avif')).lengthSync(), lessThan(File(png).lengthSync()));
    final alpha = await source('av_alpha.png', filter: 'format=rgba,colorchannelmixer=aa=0.5');
    final a = await convert(alpha, at('av_alpha.avif'), ImageFormat.avif);
    expect((a.width, a.height), (1600, 1200));
  }, skip: skip);

  test('PNG 转 JPG、WebP，尺寸不变、颜色基本不变', () async {
    final png = await source('b.png');
    final want = await pixel(png, 800, 100);
    for (final f in [ImageFormat.jpg, ImageFormat.webp, ImageFormat.png]) {
      final out = at('b_out${f.extension}');
      final info = await convert(png, out, f);
      expect((info.width, info.height), (1600, 1200), reason: f.label);
      final got = await pixel(out, 800, 100);
      for (var i = 0; i < 3; i++) {
        expect((got[i] - want[i]).abs(), lessThan(12), reason: '${f.label} 第 $i 个颜色分量');
      }
    }
  }, skip: skip);

  test('改尺寸：长边缩到 800，按比例；比目标小的不放大', () async {
    final png = await source('c.png');
    final small = await convert(png, at('c_800.jpg'), ImageFormat.jpg, maxEdge: 800);
    expect((small.width, small.height), (800, 600));
    final tall = await source('tall.png', size: '600x1500');
    final t = await convert(tall, at('tall_800.jpg'), ImageFormat.jpg, maxEdge: 800);
    expect((t.width, t.height), (320, 800));
    final keep = await convert(png, at('c_3840.jpg'), ImageFormat.jpg, maxEdge: 3840);
    expect((keep.width, keep.height), (1600, 1200));
  }, skip: skip);

  test('压缩：两档一档比一档小', () async {
    // 彩条太好压，加上噪点更像照片。
    final png = await source('d.png', filter: 'noise=alls=18:allf=t,format=rgb24');
    final sizes = <int>[];
    for (final q in ImageQuality.values) {
      final out = at('d_${q.name}.jpg');
      await convert(png, out, ImageFormat.jpg, quality: q);
      sizes.add(File(out).lengthSync());
    }
    expect(sizes[0], greaterThan(sizes[1]));
    expect(sizes[0], lessThan(File(png).lengthSync()));
  }, skip: skip);

  test('带透明的图：转 JPG 垫白底，转 WebP、PNG 保留透明', () async {
    // 左半边全透明、右半边不透明。
    final png = await source(
      'e.png',
      filter: "format=rgba,geq=r='r(X,Y)':g='g(X,Y)':b='b(X,Y)':a='if(lt(X,800),0,255)'",
    );
    await convert(png, at('e.jpg'), ImageFormat.jpg);
    final white = await pixel(at('e.jpg'), 100, 600);
    expect(white.sublist(0, 3).every((v) => v > 245), isTrue, reason: '透明的地方垫白：$white');
    for (final f in [ImageFormat.webp, ImageFormat.png]) {
      final info = await convert(png, at('e_out${f.extension}'), f);
      expect(info.hasAlpha, isTrue, reason: f.label);
      expect((await pixel(at('e_out${f.extension}'), 100, 600))[3], 0, reason: '${f.label} 左边仍然透明');
      expect((await pixel(at('e_out${f.extension}'), 1200, 600))[3], 255);
    }
  }, skip: skip);

  test('AVIF 能读', () async {
    final png = await source('f.png', size: '640x480');
    final avif = at('f.avif');
    await run(['-y', '-loglevel', 'error', '-i', png, '-c:v', 'libsvtav1', '-frames:v', '1', avif]);
    final info = await convert(avif, at('f.jpg'), ImageFormat.jpg);
    expect((info.width, info.height), (640, 480));
  }, skip: skip);

  test('竖拍的照片（EXIF 方向）自动转正，成品不带拍摄信息', () async {
    final jpg = at('g.jpg');
    await run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=800x600', '-frames:v', '1', '-q:v', '2', jpg, //
    ]);
    // 在 JPG 开头（FFD8 之后）插一段 EXIF：方向 = 6（顺时针转 90 度才是正的），再加一个厂商名。
    final exif = <int>[
      ...'Exif'.codeUnits, 0, 0, //
      ...'MM'.codeUnits, 0, 42, 0, 0, 0, 8,
      0, 2,
      0x01, 0x0F, 0, 2, 0, 0, 0, 6, 0, 0, 0, 38, // 厂商：偏移 38 处的 6 字节字符串
      0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, // 方向 6
      0, 0, 0, 0,
      ...'Apple'.codeUnits, 0,
    ];
    final bytes = File(jpg).readAsBytesSync();
    final tagged = at('g_exif.jpg');
    File(tagged).writeAsBytesSync([
      0xFF, 0xD8, 0xFF, 0xE1, (exif.length + 2) >> 8, (exif.length + 2) & 0xFF, ...exif, ...bytes.sublist(2), //
    ]);
    for (final f in ImageFormat.values.where((f) => f != ImageFormat.ico)) {
      final out = at('g_out${f.extension}');
      final info = await convert(tagged, out, f);
      expect((info.width, info.height), (600, 800), reason: '${f.label} 转正成竖的');
      expect(String.fromCharCodes(File(out).readAsBytesSync()).contains('Apple'), isFalse, reason: '${f.label} 不带拍摄信息');
    }
  }, skip: skip);

  test('iPhone 那样的 HEIC（切块存、Display P3）：拼成整张，颜色换算成 sRGB', () async {
    final png = await source('h.png', size: '2016x1512');
    final want = await pixel(png, 1000, 200);
    final heic = at('h.heic');
    final r = await Process.run('sips', [
      '-m', '/System/Library/ColorSync/Profiles/Display P3.icc', '-s', 'format', 'heic', png, '--out', heic, //
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final info = await executor.probeImage(heic);
    expect((info.width, info.height), (2016, 1512));
    expect(info.tileGrid, isNotNull, reason: '大图是切块存的');
    expect(info.displayP3, isTrue);
    final out = at('h.jpg');
    final done = await convert(heic, out, ImageFormat.jpg);
    expect((done.width, done.height), (2016, 1512));
    final got = await pixel(out, 1000, 200);
    for (var i = 0; i < 3; i++) {
      expect((got[i] - want[i]).abs(), lessThan(16), reason: '第 $i 个颜色分量：$got 应接近 $want');
    }
    // 不换算的话颜色明显变淡（这张彩条图上差几十）。
    final raw = at('h_raw.png');
    await run(['-y', '-loglevel', 'error', '-i', heic, '-frames:v', '1', '-update', '1', raw]);
    final naive = await pixel(raw, 1000, 200);
    expect([for (var i = 0; i < 3; i++) (naive[i] - want[i]).abs()].reduce((a, b) => a > b ? a : b), greaterThan(16));
  }, skip: skip ?? (Platform.isMacOS ? null : 'HEIC 样张用 macOS 的 sips 生成'));

  test('读不了的文件报错', () async {
    final bad = at('bad.jpg');
    File(bad).writeAsStringSync('这不是图片');
    expect(() => executor.probeImage(bad), throwsA(isA<ProcessException>()));
  }, skip: skip);
}

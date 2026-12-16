import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实的 PDFium 和 ffmpeg 验证 PDF：图片合成、数页数、转图片、拆页、合并、有密码和坏文件。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) {
      skip = '找不到 ffmpeg，跳过集成测试';
      return;
    }
    tmp = await Directory.systemTemp.createTemp('feijian_pdf_test');
  });

  tearDownAll(() async {
    if (skip == null && await tmp.exists()) await tmp.delete(recursive: true);
  });

  String at(String name) => p.join(tmp.path, name);

  /// 一张纯色 JPG。
  Future<String> jpg(String name, String color, String size) async {
    final out = at(name);
    final r = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=$color:s=$size', '-frames:v', '1', '-q:v', '2', out, //
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  /// 图片正中间那个像素的颜色（R, G, B）。
  Future<List<int>> centre(String image) async {
    final raw = at('pixel.rgb');
    final r = await executor.run([
      '-y', '-loglevel', 'error', '-i', image, '-vf', 'format=rgb24,crop=1:1:iw/2:ih/2', //
      '-frames:v', '1', '-f', 'rawvideo', raw,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return File(raw).readAsBytesSync().toList();
  }

  /// 红（竖）、绿（横）、蓝（竖）三页的 PDF。
  Future<String> threePages() async {
    final out = at('三页.pdf');
    if (File(out).existsSync()) return out;
    await PdfFile.fromJpegs([
      await jpg('红.jpg', 'red', '1240x1754'),
      await jpg('绿.jpg', 'lime', '1600x900'),
      await jpg('蓝.jpg', 'blue', '1240x1754'),
    ], out);
    return out;
  }

  test('图片合成 PDF：每张一页，JPG 原样放进去', () async {
    final pdf = await threePages();
    expect(await PdfFile.countPages(pdf), 3);
    final jpgs = ['红.jpg', '绿.jpg', '蓝.jpg'].map((n) => File(at(n)).lengthSync()).reduce((a, b) => a + b);
    // 没有重新压一遍：PDF 只比三张 JPG 多一点结构信息。
    expect(File(pdf).lengthSync(), inInclusiveRange(jpgs, jpgs + 20000));
  }, skip: skip);

  test('页面转 JPG / PNG：200 DPI，页面和图片同比例，颜色不串', () async {
    final file = await PdfFile.open(await threePages());
    addTearDown(file.close);
    final prober = executor as ImageProber;

    // 横图那页：842 × 473.6 点 → 2339 × 1316 像素。
    await file.renderPage(2, at('第2页.jpg'), png: false);
    final landscape = await prober.probeImage(at('第2页.jpg'));
    expect((landscape.width, landscape.height), pdfRenderSize(842, 842 * 900 / 1600));
    expect(landscape.width, 2339);
    final green = await centre(at('第2页.jpg'));
    expect(green[1], greaterThan(200));
    expect(green[0] + green[2], lessThan(60));

    // 红蓝两页分得清，说明像素的红蓝顺序没有反。
    await file.renderPage(1, at('第1页.png'), png: true);
    final red = await centre(at('第1页.png'));
    expect(red[0], greaterThan(200));
    expect(red[2], lessThan(40));
    final portrait = await prober.probeImage(at('第1页.png'));
    expect(portrait.height, 2339);
    expect(portrait.hasAlpha, isFalse);

    await file.renderPage(3, at('第3页.png'), png: true);
    final blue = await centre(at('第3页.png'));
    expect(blue[2], greaterThan(200));
    expect(blue[0], lessThan(40));
  }, skip: skip);

  test('拆页、合并', () async {
    final pdf = await threePages();
    final file = await PdfFile.open(pdf);
    await file.extractPage(2, at('只要第2页.pdf'));
    await file.close();
    expect(await PdfFile.countPages(at('只要第2页.pdf')), 1);

    // 拆出来的是第 2 页（绿）。
    final single = await PdfFile.open(at('只要第2页.pdf'));
    await single.renderPage(1, at('拆出来.jpg'), png: false);
    await single.close();
    expect((await centre(at('拆出来.jpg')))[1], greaterThan(200));

    expect(await PdfFile.merge([pdf, at('只要第2页.pdf'), pdf], at('合并.pdf')), (pages: 7, output: at('合并.pdf')));
    final merged = await PdfFile.open(at('合并.pdf'));
    addTearDown(merged.close);
    expect(merged.pageCount, 7);
    // 顺序：红绿蓝 绿 红绿蓝 → 第 4 页绿，第 5 页红。
    await merged.renderPage(4, at('合并4.jpg'), png: false);
    await merged.renderPage(5, at('合并5.jpg'), png: false);
    expect((await centre(at('合并4.jpg')))[1], greaterThan(200));
    expect((await centre(at('合并5.jpg')))[0], greaterThan(200));

    // 合并中途点了停止（打开第二份前、写文件前）：返回 null，不留文件、也不留临时文件（审查 R13）。
    var asked = 0;
    expect(await PdfFile.merge([pdf, pdf, pdf], at('停了.pdf'), cancelled: () => ++asked >= 2), isNull);
    expect(await PdfFile.merge([pdf, pdf], at('停了2.pdf'), cancelled: () => ++asked >= 6), isNull);
    expect(tmp.listSync().where((e) => e.path.contains('停了')), isEmpty);
  }, skip: skip);

  test('有打开密码的、不是 PDF 的：给出原因', () async {
    await expectLater(
      PdfFile.open(p.join('test', 'fixtures', 'locked.pdf')),
      throwsA(isA<PdfProblem>().having((e) => e.locked, 'locked', isTrue)),
    );
    final fake = at('假的.pdf');
    File(fake).writeAsStringSync('这不是 PDF');
    await expectLater(PdfFile.open(fake), throwsA(isA<PdfProblem>().having((e) => e.locked, 'locked', isFalse)));
    await expectLater(PdfFile.open(at('不存在.pdf')), throwsA(isA<PdfProblem>()));
    // 合并时有一个打不开：整体失败，原因里带文件名。
    await expectLater(
      PdfFile.merge([await threePages(), fake], at('合并失败.pdf')),
      throwsA(isA<PdfProblem>().having((e) => e.message, 'message', contains('假的.pdf'))),
    );
    expect(File(at('合并失败.pdf')).existsSync(), isFalse);
  }, skip: skip);
}

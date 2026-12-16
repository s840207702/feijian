import 'dart:io';

import 'package:feijian/src/features/convert/image_controller.dart';
import 'package:feijian/src/features/convert/pdf_controller.dart';
import 'package:feijian/src/services/app_progress.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/file_clipboard.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实的 PDFium 和 ffmpeg 跑 PDF：数页数、转图片、拆成单页、合并、图片合成，以及命名、输出位置、停止。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late String desktop;
  late PdfConvertController controller;
  late ImageConvertController images;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
    FileClipboard.enabled = false;
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pdf_controller_test');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create();
    final engine = EngineService.withExecutor(executor, concurrency: 3);
    controller = PdfConvertController(
      engine,
      outputBase: () => desktop,
      now: () => DateTime(2026, 12, 11, 23, 30, 5),
      workDir: Directory(p.join(tmp.path, 'work')),
    );
    images = ImageConvertController(engine, outputBase: () => desktop);
  });

  tearDown(() async {
    controller.dispose();
    images.dispose();
    await tmp.delete(recursive: true);
  });

  /// 一张图片（[color] 纯色）。
  Future<String> image(String rel, {String size = '1240x1754', String color = 'red'}) async {
    final out = p.join(tmp.path, 'in', rel);
    await Directory(p.dirname(out)).create(recursive: true);
    final r = await executor.run([
      '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=$color:s=$size', '-frames:v', '1', out, //
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  /// 一个 [pages] 页的 PDF。
  Future<String> pdf(String name, int pages) async {
    final out = p.join(tmp.path, 'in', name);
    final one = await image('页_$name.jpg');
    await PdfFile.fromJpegs(List.filled(pages, one), out);
    return out;
  }

  Future<PdfResult> run(List<PdfItem> pdfs, PdfAction action) async {
    PdfResult? result;
    final error = await controller.run(pdfs, action, onDone: (r) => result = r);
    expect(error, isNull);
    return result!;
  }

  List<String> names(String dir) => Directory(dir).listSync().map((e) => p.basename(e.path)).toList()..sort();

  test('数页数：有密码的、不是 PDF 的跳过并说明', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await pdf('a.pdf', 3);
    final locked = p.join(tmp.path, 'in', '保密.pdf');
    File(p.join('..', 'packages', 'engine', 'test', 'fixtures', 'locked.pdf')).copySync(locked);
    final bad = p.join(tmp.path, 'in', '坏的.pdf');
    File(bad).writeAsStringSync('不是 PDF');
    final drop = await controller.inspect([a, locked, bad]);
    expect(drop.pdfs.map((f) => (p.basename(f.path), f.pages)), [('a.pdf', 3)]);
    expect(drop.notes, ['保密.pdf有打开密码，已跳过', '坏的.pdf无法读取，已跳过']);
    expect(controller.inspecting, isFalse);
  });

  test('转图片：只有一页直接放桌面；多页放进文件夹，按页码命名', () async {
    if (skip != null) return markTestSkipped(skip!);
    final one = await pdf('封面.pdf', 1);
    final r1 = await run([PdfItem(one, 1)], PdfAction.toPng);
    expect(r1.kind, PdfJobKind.toImage);
    expect(r1.folder, isNull);
    expect(r1.outputs, [p.join(desktop, '封面.png')]);
    expect((await executor.probeImage(r1.outputs.single)).height, 2339);

    final many = await pdf('合同.pdf', 3);
    final r2 = await run([PdfItem(many, 3), PdfItem(one, 1)], PdfAction.toJpg);
    expect(p.basename(r2.folder!), '非丨PDF_20261211_233005');
    expect(names(r2.folder!), ['合同_第01页.jpg', '合同_第02页.jpg', '合同_第03页.jpg', '封面.jpg']);
    expect(r2.errors, isEmpty);
    expect(AppProgress.current.value?.percent, 100);
    expect(controller.busy, isFalse);
  });

  test('拆成单页：只有一页的跳过；全是一页时直接说不用拆', () async {
    if (skip != null) return markTestSkipped(skip!);
    final many = await pdf('合同.pdf', 12);
    final one = await pdf('封面.pdf', 1);
    final r = await run([PdfItem(many, 12), PdfItem(one, 1)], PdfAction.split);
    expect(r.kind, PdfJobKind.split);
    expect(r.skipped, 1);
    expect(names(r.folder!).length, 12);
    expect(names(r.folder!).first, '合同_第01页.pdf');
    expect(names(r.folder!).last, '合同_第12页.pdf');
    expect(await PdfFile.countPages(r.outputs.last), 1);

    expect(await controller.run([PdfItem(one, 1)], PdfAction.split, onDone: (_) => fail('不该开始')), contains('不用拆'));
  });

  test('合并：按给的顺序接起来，放桌面；只有一个时不做；有一个打不开整体失败', () async {
    if (skip != null) return markTestSkipped(skip!);
    final a = await pdf('a.pdf', 2), b = await pdf('b.pdf', 3);
    final r = await run([PdfItem(a, 2), PdfItem(b, 3)], PdfAction.merge);
    expect(r.outputs, [p.join(desktop, 'a_合并.pdf')]);
    expect(r.pages, 5);
    expect(await PdfFile.countPages(r.outputs.single), 5);
    // 再合一次不盖掉上一个。
    expect((await run([PdfItem(a, 2), PdfItem(b, 3)], PdfAction.merge)).outputs, [p.join(desktop, 'a_合并_1.pdf')]);

    expect(await controller.run([PdfItem(a, 2)], PdfAction.merge, onDone: (_) => fail('不该开始')), contains('两个以上'));

    final bad = p.join(tmp.path, 'in', '坏的.pdf');
    File(bad).writeAsStringSync('不是 PDF');
    final failed = await run([PdfItem(a, 2), PdfItem(bad, 1)], PdfAction.merge);
    expect(failed.outputs, isEmpty);
    expect(failed.errors.single.$2, contains('坏的.pdf'));
    expect(names(desktop), ['a_合并.pdf', 'a_合并_1.pdf']);
  });

  test('图片合成 PDF：每张一页、顺序不变、横竖都铺满；读不了的那张跳过并说明', () async {
    if (skip != null) return markTestSkipped(skip!);
    final red = await image('照片/1.png', color: 'red');
    final wide = await image('照片/2.webp', size: '4000x2250', color: 'lime');
    final blue = await image('照片/3.jpg', color: 'blue');
    final drop = await images.inspect([red, wide, blue]);
    expect(drop.images.length, 3);
    final broken = ImageItem(p.join(tmp.path, 'in', '没有这张.png'), const PictureInfo(width: 10, height: 10));

    PdfResult? result;
    expect(await controller.fromImages([...drop.images, broken], onDone: (r) => result = r), isNull);
    final r = result!;
    expect(r.kind, PdfJobKind.fromImages);
    expect(r.outputs, [p.join(desktop, '1_等3张.pdf')]);
    expect(r.pages, 3);
    expect(r.errors.single.$1, '没有这张.png');
    expect(Directory(p.join(tmp.path, 'work')).listSync(), isEmpty, reason: '中间文件要删掉');

    // 第 2 页是那张横图：页面是横的，转回图片是绿的；大图缩到了长边 2560 以内。
    final file = await PdfFile.open(r.outputs.single);
    addTearDown(file.close);
    final back = p.join(tmp.path, '第2页.png');
    await file.renderPage(2, back, png: true);
    final info = await executor.probeImage(back);
    expect(info.width, greaterThan(info.height));
    expect(File(r.outputs.single).lengthSync(), lessThan(400 * 1000));

    // 只有一张：跟图片同名。
    PdfResult? single;
    await controller.fromImages([drop.images.first], onDone: (r) => single = r);
    expect(single!.outputs, [p.join(desktop, '1.pdf')]);
  });

  test('停止：做完手上这一页就停，已经出来的留着', () async {
    if (skip != null) return markTestSkipped(skip!);
    final many = await pdf('长文档.pdf', 30);
    final sub = AppProgress.current;
    void stopAtThird() {
      if ((sub.value?.status ?? '').contains(' 3/30')) controller.cancel();
    }

    sub.addListener(stopAtThird);
    addTearDown(() => sub.removeListener(stopAtThird));
    final r = await run([PdfItem(many, 30)], PdfAction.toJpg);
    expect(r.cancelled, isTrue);
    expect(r.outputs.length, inInclusiveRange(2, 4));
    expect(names(r.folder!).length, r.outputs.length);
    expect(controller.busy, isFalse);
  });
}

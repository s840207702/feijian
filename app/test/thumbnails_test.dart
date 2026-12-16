import 'dart:async';
import 'dart:io';

import 'package:feijian/src/services/thumbnails.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// 拖入面板的缩略图：等待最多多久、做好的能马上拿到、缓存不重复做。
void main() {
  test('waitFor：慢的不拖住面板，到时间就往下走；传进来别的类型的 Future 也不出错', () async {
    final never = Completer<List<Object?>>().future;
    final watch = Stopwatch()..start();
    await Thumbnails.waitFor(never, const Duration(milliseconds: 50));
    expect(watch.elapsedMilliseconds, lessThan(1000));
    await Thumbnails.waitFor(Future<List<Object?>>.error(StateError('坏了')));
    await Thumbnails.waitFor(Future.wait([Future.value(1)]));
  });

  test('音频、不存在的文件没有缩略图', () async {
    final dir = Directory.systemTemp.createTempSync('fj_thumbs_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final thumbs = Thumbnails(dir: Directory('${dir.path}/cache'));
    final wav = File('${dir.path}/a.wav')..writeAsBytesSync([0, 1, 2]);
    expect(await thumbs.of(wav.path), isNull);
    expect(await thumbs.of('${dir.path}/没有这个.png'), isNull);
    expect(thumbs.ready(wav.path), isNull);
  });

  test('macOS：图片做出缩略图，做好后 ready 直接拿到，第二次不重做', () async {
    final dir = Directory.systemTemp.createTempSync('fj_thumbs_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final src = File('${dir.path}/a.bmp');
    // 2×2 的 24 位 BMP，sips 认得。
    src.writeAsBytesSync([
      0x42, 0x4D, 70, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, 1, 0, 24, 0, //
      0, 0, 0, 0, 16, 0, 0, 0, 0x13, 0x0B, 0, 0, 0x13, 0x0B, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 255, 0, 255, 0, 0, 0, 255, 0, 0, 255, 255, 255, 0, 0,
    ]);
    final thumbs = Thumbnails(dir: Directory('${dir.path}/cache'));
    expect(thumbs.ready(src.path), isNull);
    final first = thumbs.of(src.path);
    expect(identical(first, thumbs.of(src.path)), isTrue, reason: '同一个文件不重复做');
    final out = await first;
    expect(out, isNotNull);
    expect(out!.lengthSync(), greaterThan(0));
    expect(thumbs.ready(src.path)?.path, out.path);
  }, skip: !Platform.isMacOS);

  test('PDF 用第一页做缩略图；打不开的没有', () async {
    final dir = Directory.systemTemp.createTempSync('fj_thumbs_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final thumbs = Thumbnails(dir: Directory('${dir.path}/cache'));
    final jpg = File('${dir.path}/页.jpg')..writeAsBytesSync(img.encodeJpg(img.Image(width: 60, height: 80)));
    final pdf = '${dir.path}/合同.pdf';
    await PdfFile.fromJpegs([jpg.path, jpg.path], pdf);
    final out = await thumbs.of(pdf);
    expect(out, isNotNull);
    expect(img.decodePng(out!.readAsBytesSync())!.height, greaterThan(100));
    final bad = File('${dir.path}/坏的.pdf')..writeAsStringSync('不是 PDF');
    expect(await thumbs.of(bad.path), isNull);
  });
}

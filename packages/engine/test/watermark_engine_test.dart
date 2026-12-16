import 'dart:io';
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 验证水印命令：纯白视频上叠半透明黑块，检查“显示 2 秒、隐藏 3 秒、每个周期换位置”。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;
  late String white;
  late String overlay;

  setUpAll(() async {
    if (await executor.version() == null) {
      skip = '找不到 ffmpeg，跳过集成测试';
      return;
    }
    tmp = await Directory.systemTemp.createTemp('feijian_watermark_test');
    white = p.join(tmp.path, 'white.mp4');
    overlay = p.join(tmp.path, 'wm.png');
    final v = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=white:s=640x360:r=25:d=12',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=12',
      '-c:v',
      'libx264',
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      '-shortest',
      white,
    ]);
    final o = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'color=c=black@0.5:s=120x60,format=rgba',
      '-frames:v',
      '1',
      overlay,
    ]);
    expect(v.ok && o.ok, isTrue, reason: '${v.log}\n${o.log}');
  });

  tearDownAll(() async {
    if (skip == null && await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// 取 [seconds] 处的一帧，缩成 64×36 灰度。
  Future<Uint8List> grayFrame(String video, double seconds) async {
    final out = p.join(tmp.path, 'f_${seconds.toStringAsFixed(1)}_${p.basenameWithoutExtension(video)}.gray');
    final r = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-ss',
      '$seconds',
      '-i',
      video,
      '-frames:v',
      '1',
      '-vf',
      'scale=64:36',
      '-f',
      'rawvideo',
      '-pix_fmt',
      'gray',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return File(out).readAsBytes();
  }

  /// 比白色暗的像素的重心；没有暗像素时返回 null。
  (double, double)? darkCentroid(Uint8List gray) {
    var sx = 0.0, sy = 0.0, n = 0;
    for (var i = 0; i < gray.length; i++) {
      if (gray[i] < 200) {
        sx += i % 64;
        sy += i ~/ 64;
        n++;
      }
    }
    return n == 0 ? null : (sx / n, sy / n);
  }

  test('显示 2 秒、隐藏 3 秒、每个周期换位置，音频保留', () async {
    if (skip != null) return markTestSkipped(skip!);
    final out = p.join(tmp.path, 'out.mp4');
    final result = await executor.run(
      watermarkArgs(input: white, overlayPng: overlay, output: out, encoder: H264Encoder.x264, seed: 7),
      totalDuration: const Duration(seconds: 12),
    );
    expect(result.ok, isTrue, reason: result.log);

    final probe = await executor.probe(out);
    expect(probe.duration!.inMilliseconds, closeTo(12000, 150));
    expect(probe.hasAudio, isTrue);

    final c0 = darkCentroid(await grayFrame(out, 1.0));
    final hidden = darkCentroid(await grayFrame(out, 3.5));
    final c1 = darkCentroid(await grayFrame(out, 6.0));
    final c2 = darkCentroid(await grayFrame(out, 11.0));
    expect(c0, isNotNull, reason: '第 1 秒应该有水印');
    expect(hidden, isNull, reason: '第 3.5 秒应该没有水印');
    expect(c1, isNotNull, reason: '第 6 秒（下个周期）应该有水印');
    expect(c2, isNotNull);
    final moved = (c0!.$1 - c1!.$1).abs() + (c0.$2 - c1.$2).abs();
    expect(moved, greaterThan(2), reason: '换周期后位置应变化：$c0 → $c1');

    // 水印中心落在画面中间一半（64×36 缩略图里 x∈[16,48]、y∈[9,27]，留 3 像素容差）
    for (final c in [c0, c1, c2!]) {
      expect(c.$1, inInclusiveRange(13, 51));
      expect(c.$2, inInclusiveRange(6, 30));
    }
  });

  test('音频拷贝失败时可改为 AAC', () async {
    if (skip != null) return markTestSkipped(skip!);
    final out = p.join(tmp.path, 'aac.mkv');
    final result = await executor.run(
      watermarkArgs(
        input: white,
        overlayPng: overlay,
        output: out,
        encoder: H264Encoder.x264,
        seed: 1,
        copyAudio: false,
      ),
    );
    expect(result.ok, isTrue, reason: result.log);
    expect((await executor.probe(out)).hasAudio, isTrue);
  });

  test('预览截帧', () async {
    if (skip != null) return markTestSkipped(skip!);
    final frame = p.join(tmp.path, 'frame.png'), out = p.join(tmp.path, 'preview.png');
    final grabbed = await executor.run(watermarkPreviewFrameArgs(input: white, output: frame, seconds: 3.5));
    expect(grabbed.ok, isTrue, reason: grabbed.log);
    expect(pngSize(File(frame).readAsBytesSync()), (640, 360));
    final result = await executor.run(watermarkPreviewArgs(frame: frame, overlayPng: overlay, output: out, x: 0, y: 1));
    expect(result.ok, isTrue, reason: result.log);
    expect(File(out).lengthSync(), greaterThan(0));
    final probe = await executor.probe(out);
    expect((probe.width, probe.height), (640, 360));
  });
}

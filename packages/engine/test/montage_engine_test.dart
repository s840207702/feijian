import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 验证混剪命令：横竖屏混合、有的素材没有音轨，成片仍然尺寸统一、时长准确、音画都在。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;
  late String landscape;
  late String portraitSilent;

  setUpAll(() async {
    if (await executor.version() == null) {
      skip = '找不到 ffmpeg，跳过集成测试';
      return;
    }
    tmp = await Directory.systemTemp.createTemp('feijian_montage_test');
    landscape = p.join(tmp.path, 'A', 'landscape.mp4');
    portraitSilent = p.join(tmp.path, 'B', 'portrait_silent.mov');
    await Directory(p.dirname(landscape)).create();
    await Directory(p.dirname(portraitSilent)).create();
    final a = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc=duration=4:size=640x360:rate=25',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=4',
      '-c:v',
      'mpeg4',
      '-c:a',
      'aac',
      '-shortest',
      landscape,
    ]);
    final b = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'smptebars=duration=3:size=360x640:rate=30',
      '-c:v',
      'mpeg4',
      portraitSilent,
    ]);
    expect(a.ok && b.ok, isTrue, reason: '${a.log}\n${b.log}');
  });

  tearDownAll(() async {
    if (skip == null && await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<List<MontageClip>> clips() async => [
    for (final path in [landscape, portraitSilent])
      () async {
        final probe = await executor.probe(path);
        return MontageClip(
          path: path,
          relativePath: p.relative(path, from: tmp.path),
          duration: probe.duration!.inMicroseconds / 1e6,
          width: probe.width,
          height: probe.height,
          hasAudio: probe.hasAudio,
        );
      }(),
  ].wait;

  test('横竖屏混合、补静音：成片 5 秒、640×360、带音轨', () async {
    if (skip != null) return markTestSkipped(skip!);
    final material = await clips();
    expect(material[1].hasAudio, isFalse);
    final plan = planMontage(material, 5, order: MontageOrder.sequence);
    expect(plan, hasLength(1));
    expect(plan.single, hasLength(2), reason: '跨两个素材');
    final (w, h) = montageResolution(material);
    final out = p.join(tmp.path, montageFileName(1));
    final progress = <double>[];
    final result = await executor.run(
      montageArgs(pieces: plan.single, output: out, width: w, height: h, encoder: H264Encoder.x264),
      totalDuration: const Duration(seconds: 5),
      onProgress: progress.add,
    );
    expect(result.ok, isTrue, reason: result.log);
    final probe = await executor.probe(out);
    expect(probe.duration!.inMilliseconds, closeTo(5000, 120));
    expect((probe.width, probe.height), (640, 360));
    expect(parseFrameRate(probe.frameRate), 30);
    expect(probe.hasAudio, isTrue);
    expect(progress, isNotEmpty);
  });

  test('静音导出没有音轨', () async {
    if (skip != null) return markTestSkipped(skip!);
    final material = await clips();
    final plan = planMontage(material, 3, order: MontageOrder.sequence);
    expect(plan, hasLength(2));
    final out = p.join(tmp.path, 'mute.mp4');
    final result = await executor.run(
      montageArgs(pieces: plan[1], output: out, width: 640, height: 360, encoder: H264Encoder.x264, mute: true),
    );
    expect(result.ok, isTrue, reason: result.log);
    final probe = await executor.probe(out);
    expect(probe.hasAudio, isFalse);
    expect(probe.duration!.inMilliseconds, closeTo(3000, 120));
  });
}

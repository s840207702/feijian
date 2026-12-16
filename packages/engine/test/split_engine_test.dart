import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 验证分割用到的执行层能力：镜头检测、尺寸帧率探测、硬件编码探测、失败回退。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg，跳过集成测试';
    tmp = await Directory.systemTemp.createTemp('feijian_split_test');
  });

  tearDownAll(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// 三个镜头：测试图 3 秒 → 纯蓝 3 秒 → 彩条 3 秒，带 440Hz 音轨。
  Future<String> makeThreeShots() async {
    final out = p.join(tmp.path, 'three_shots.mp4');
    if (File(out).existsSync()) return out;
    final result = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc=duration=3:size=320x240:rate=25',
      '-f',
      'lavfi',
      '-i',
      'color=c=blue:size=320x240:duration=3:rate=25',
      '-f',
      'lavfi',
      '-i',
      'smptebars=duration=3:size=320x240:rate=25',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=9',
      '-filter_complex',
      '[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]',
      '-map',
      '[v]',
      '-map',
      '3:a',
      '-c:v',
      'mpeg4',
      '-q:v',
      '3',
      '-c:a',
      'aac',
      out,
    ]);
    expect(result.ok, isTrue, reason: result.log);
    return out;
  }

  test('镜头检测找到 3 秒和 6 秒两个切点', () async {
    if (skip != null) return markTestSkipped(skip!);
    final video = await makeThreeShots();
    final lines = <String>[];
    final result = await executor.run(sceneDetectArgs(video), onLog: lines.add);
    expect(result.ok, isTrue, reason: result.log);
    final times = parseSceneTimes(lines);
    expect(times, hasLength(2), reason: lines.where((l) => l.contains('metadata')).join('\n'));
    expect(times[0], closeTo(3, 0.1));
    expect(times[1], closeTo(6, 0.1));

    final segments = shotSegments(sceneTimes: times, duration: 9);
    expect(segments, hasLength(3));
  });

  test('探测尺寸和帧率', () async {
    if (skip != null) return markTestSkipped(skip!);
    final probe = await executor.probe(await makeThreeShots());
    expect(probe.width, 320);
    expect(probe.height, 240);
    expect(parseFrameRate(probe.frameRate), 25);
    expect(probe.hasAudio, isTrue);
  });

  test('探测硬件编码器，结果可用于剪切', () async {
    if (skip != null) return markTestSkipped(skip!);
    final probe = EncoderProbe(executor);
    final candidates = hardwareEncoderCandidates(isWindows: Platform.isWindows, isMacOS: Platform.isMacOS);
    final name = await probe.detect(
      candidates: [for (final e in candidates) e.ffmpegName],
      testArgs: (n) => encoderTestArgs(H264Encoder.values.firstWhere((e) => e.ffmpegName == n)),
    );
    final encoder = H264Encoder.values.firstWhere((e) => e.ffmpegName == name);
    final out = p.join(tmp.path, 'clip_${encoder.name}.mp4');
    final result = await executor.run(
      subclipArgs(
        input: await makeThreeShots(),
        segment: const Segment(1, 4),
        output: out,
        encoder: encoder,
        speed: 1.05,
      ),
    );
    expect(result.ok, isTrue, reason: '${encoder.ffmpegName}: ${result.log}');
    final clip = await executor.probe(out);
    // 3 秒 ÷ 1.05 ≈ 2.86 秒
    expect(clip.duration!.inMilliseconds, closeTo(2857, 120));
    expect(clip.hasAudio, isTrue);
  });

  test('首选参数失败时用回退参数重试', () async {
    if (skip != null) return markTestSkipped(skip!);
    final video = await makeThreeShots();
    final out = p.join(tmp.path, 'fallback.mp4');
    final queue = JobQueue(executor);
    queue.addAll([
      FfmpegJob(
        title: 'fallback',
        outputPath: out,
        // 不存在的编码器 → 失败 → 回退 libx264
        args: ['-y', '-i', video, '-t', '1', '-c:v', 'h264_does_not_exist', out],
        fallbackArgs: subclipArgs(input: video, segment: const Segment(0, 1), output: out, encoder: H264Encoder.x264),
      ),
    ]);
    final done = await queue.changes.firstWhere((jobs) => jobs.every((j) => j.isFinished));
    expect(done.single.status, JobStatus.succeeded, reason: done.single.error);
    expect(File(out).existsSync(), isTrue);
    await queue.dispose();
  });
}

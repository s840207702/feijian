import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 验证逐帧输出和 5.0 镜头检测：帧数、尺寸、取消，以及叠化转场能检出。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
    tmp = await Directory.systemTemp.createTemp('feijian_shot_test');
  });

  tearDownAll(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('逐帧输出：帧数与时长一致，可以中途取消', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = p.join(tmp.path, 'v.mp4');
    expect(
      (await executor.run(['-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=s=320x180:r=25:d=4', v])).ok,
      isTrue,
    );
    var count = 0;
    final r = await executor.streamFrames(
      shotFrameArgs(v, width: 64, height: 36, fps: 25),
      frameBytes: 64 * 36 * 3,
      onFrame: (_) => count++,
    );
    expect(r.ok, isTrue, reason: r.log);
    expect(count, 100);

    final cancel = CancelToken();
    var seen = 0;
    final c = await executor.streamFrames(
      shotFrameArgs(v, width: 64, height: 36, fps: 25),
      frameBytes: 64 * 36 * 3,
      cancel: cancel,
      onFrame: (_) {
        if (++seen == 10) cancel.cancel();
      },
    );
    expect(c.cancelled, isTrue);
  });

  test('叠化转场（旧的场景分数检测不到）能检出，切点在转场内', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = p.join(tmp.path, 'dissolve.mp4');
    final made = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'smptehdbars=s=320x180:r=30,trim=duration=4',
      '-f',
      'lavfi',
      '-i',
      'gradients=s=320x180:r=30:speed=0.01,trim=duration=4',
      '-filter_complex',
      '[0:v]format=yuv420p,setsar=1[a];[1:v]format=yuv420p,setsar=1[b];[a][b]xfade=transition=fade:duration=1:offset=3[v]',
      '-map',
      '[v]',
      v,
    ]);
    expect(made.ok, isTrue, reason: made.log);
    final probe = await executor.probe(v);
    final (w, h) = shotFrameSize(probe.width!, probe.height!);
    final fps = shotDetectFps(probe.frameRate);
    final d = ShotDetector(width: w, height: h, fps: fps);
    await executor.streamFrames(
      shotFrameArgs(v, width: w, height: h, fps: fps),
      frameBytes: w * h * 3,
      onFrame: d.addFrame,
    );
    final cuts = d.finish();
    expect(cuts, hasLength(1));
    // 转场 3~4 秒；xfade 第一帧有时有个小跳变会被当成突变切在 3.03，也在转场内。
    expect(cuts.single, inInclusiveRange(3.0, 4.0));

    final lines = <String>[];
    await executor.run(sceneDetectArgs(v), onLog: lines.add);
    expect(parseSceneTimes(lines), isEmpty, reason: '旧方法检测不到叠化');
  });
}

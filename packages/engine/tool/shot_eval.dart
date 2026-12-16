// 镜头检测对比：同一个视频分别跑 5.0 新算法（三档灵敏度）和旧的 FFmpeg 场景分数（阈值 0.3）。
//
// dart run tool/shot_eval.dart 视频路径
import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';

Future<void> main(List<String> args) async {
  final exec = ProcessMediaExecutor(FfmpegBinaries.locate());
  final input = args.single;
  final probe = await exec.probe(input);
  final (w, h) = shotFrameSize(probe.width ?? 0, probe.height ?? 0);
  final fps = shotDetectFps(probe.frameRate);
  final detectors = {for (final s in ShotSensitivity.values) s: ShotDetector(width: w, height: h, fps: fps, sensitivity: s)};
  final sw = Stopwatch()..start();
  final r = await exec.streamFrames(
    shotFrameArgs(input, width: w, height: h, fps: fps),
    frameBytes: w * h * 3,
    onFrame: (f) {
      for (final d in detectors.values) {
        d.addFrame(f);
      }
    },
  );
  if (!r.ok) {
    stderr.writeln(r.log);
    exit(1);
  }
  final newMs = sw.elapsedMilliseconds;
  String fmt(List<double> t) => t.map((x) => x.toStringAsFixed(2)).join(' ');
  for (final MapEntry(key: s, value: d) in detectors.entries) {
    print('新算法 ${s.label}：${fmt(d.finish())}');
  }
  print('（$w×$h，${fps.toStringAsFixed(2)} fps，${detectors.values.first.frameCount} 帧，三档一起 ${newMs}ms）');
  sw.reset();
  final lines = <String>[];
  await exec.run(sceneDetectArgs(input), onLog: lines.add);
  print('旧算法 scene>0.3：${fmt(parseSceneTimes(lines))}（${sw.elapsedMilliseconds}ms）');
}

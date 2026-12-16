import 'dart:io';
import 'dart:math';

import 'package:feijian/src/features/split/split_controller.dart';
import 'package:feijian/src/features/split/split_dialogs.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg 跑按镜头分割（5.0 检测）：硬切、快速运动切到静止、闪白不切、灵敏度记忆。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late SplitController controller;
  final finished = <SplitBatchResult>[];
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('split_shot_test');
    await Directory(p.join(tmp.path, 'Desktop')).create();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    finished.clear();
    controller = SplitController(
      EngineService.withExecutor(executor, concurrency: 3),
      defaultExport: () => p.join(tmp.path, 'Desktop'),
      now: () => DateTime(2026, 11, 30, 10),
      random: Random(1),
    )..onBatchFinished = finished.add;
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  /// 0~4 缓慢渐变，4~8 运动测试图，8~12 噪点（极快运动），12~16 静止色条，14.0 闪白两帧。
  Future<String> video() async {
    final out = p.join(tmp.path, '镜头.mp4');
    final r = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'gradients=s=320x180:r=30:speed=0.02,trim=duration=4',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=320x180:r=30,trim=duration=4',
      '-f',
      'lavfi',
      '-i',
      'cellauto=s=80x45:r=30:rule=30,scale=320:180:flags=neighbor,trim=duration=4',
      '-f',
      'lavfi',
      '-i',
      'smptehdbars=s=320x180:r=30,trim=duration=4',
      '-filter_complex',
      '[0:v]format=yuv420p,setsar=1,setpts=PTS-STARTPTS[a];[1:v]format=yuv420p,setsar=1,setpts=PTS-STARTPTS[b];'
          '[2:v]format=yuv420p,setsar=1,setpts=PTS-STARTPTS[c];'
          "[3:v]format=yuv420p,setsar=1,setpts=PTS-STARTPTS,drawbox=c=white:t=fill:enable='between(t,2.0,2.06)'[d];"
          '[a][b][c][d]concat=n=4:v=1:a=0,format=yuv420p[v]',
      '-map',
      '[v]',
      '-c:v',
      'libx264',
      '-preset',
      'veryfast',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  test('切在 4 / 8 / 12 秒，噪点段不被切碎，闪白不切', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video();
    expect(controller.setInput(v), isNull);
    expect(await controller.start(const SplitOptions.shot()), isNull);
    for (var i = 0; i < 6000 && finished.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final r = finished.single;
    expect(r.failed, 0);
    expect(r.outputs, hasLength(4));
    final durations = [for (final o in r.outputs) (await executor.probe(o)).duration!.inMilliseconds / 1000];
    for (final d in durations) {
      expect(d, closeTo(4, 0.15));
    }
  });

  test('灵敏度选择会被记住', () async {
    expect(loadShotSensitivity(), ShotSensitivity.medium);
    await AppSettings.instance.setString(kShotSensitivityKey, 'high');
    expect(loadShotSensitivity(), ShotSensitivity.high);
    await AppSettings.instance.setString(kShotSensitivityKey, '乱写');
    expect(loadShotSensitivity(), ShotSensitivity.medium);
  });
}

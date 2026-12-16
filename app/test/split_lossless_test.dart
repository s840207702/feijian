import 'dart:io';
import 'dart:math';

import 'package:feijian/src/features/split/split_controller.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 用真实 ffmpeg 跑分割的无损快切：不变速时拷贝、帧数不变；变速 / 关键帧太稀 / WMV 时照常重新编码。
void main() {
  final binaries = FfmpegBinaries.locate();
  final executor = ProcessMediaExecutor(binaries);
  late Directory tmp;
  late String desktop;
  late SplitController controller;
  final finished = <SplitBatchResult>[];
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('split_lossless_test');
    desktop = p.join(tmp.path, 'Desktop');
    await Directory(desktop).create();
    AppSettings.instance = AppSettings(File(p.join(tmp.path, 'settings.json')));
    finished.clear();
    controller = SplitController(
      EngineService.withExecutor(executor, concurrency: 3),
      defaultExport: () => desktop,
      now: () => DateTime(2026, 11, 30, 9, 0, 0),
      random: Random(7),
    )..onBatchFinished = finished.add;
  });

  tearDown(() async {
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  Future<String> video(String name, {int gop = 25, double seconds = 30, String? codec}) async {
    final out = p.join(tmp.path, 'in', name);
    await Directory(p.dirname(out)).create(recursive: true);
    final r = await executor.run([
      '-y',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc=s=320x240:r=25:d=$seconds',
      '-f',
      'lavfi',
      '-i',
      'sine=d=$seconds',
      if (codec != null) ...['-c:v', codec] else ...['-c:v', 'libx264', '-bf', '2', '-pix_fmt', 'yuv420p'],
      '-g',
      '$gop',
      '-keyint_min',
      '$gop',
      '-sc_threshold',
      '0',
      '-shortest',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  Future<int> frames(String path) async {
    final r = await Process.run(binaries.ffprobe, [
      '-v',
      'error',
      '-select_streams',
      'v:0',
      '-count_packets',
      '-show_entries',
      'stream=nb_read_packets',
      '-of',
      'csv=p=0',
      path,
    ]);
    return int.parse((r.stdout as String).trim());
  }

  Future<SplitBatchResult> run(String input, SplitOptions options) async {
    expect(controller.setInput(input), isNull);
    expect(await controller.start(options), isNull);
    for (var i = 0; i < 6000 && finished.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(finished, isNotEmpty, reason: '没有收到完成回调');
    return finished.single;
  }

  test('不变速：全部无损快切，片段从关键帧开始，总帧数与原片相同', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video('口播.mp4');
    final r = await run(v, const SplitOptions.duration(minSeconds: 3, maxSeconds: 6));
    expect(r.failed, 0);
    expect(r.losslessClips, r.outputs.length);
    expect(r.outputs.length, greaterThan(4));
    var sum = 0;
    for (final o in r.outputs) {
      final probe = await executor.probe(o);
      expect(probe.videoCodec, 'h264');
      expect(probe.hasAudio, isTrue);
      final seconds = probe.duration!.inMilliseconds / 1000;
      expect(seconds, inInclusiveRange(3 - 0.95, 8.5), reason: p.basename(o));
      sum += await frames(o);
    }
    expect(sum, await frames(v), reason: '首尾相接，不重叠也不丢帧');
  });

  test('开了随机变速：照常重新编码', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video('变速.mp4', seconds: 10);
    final r = await run(v, const SplitOptions.duration(minSeconds: 3, maxSeconds: 5, randomSpeed: true));
    expect(r.failed, 0);
    expect(r.losslessClips, 0);
  });

  test('关键帧 10 秒一个（录屏）而要求 3~5 秒：改回重新编码，片段长度仍符合设定', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video('录屏.mp4', gop: 250, seconds: 20);
    final r = await run(v, const SplitOptions.duration(minSeconds: 3, maxSeconds: 5));
    expect(r.losslessClips, 0);
    for (final o in r.outputs) {
      final seconds = (await executor.probe(o)).duration!.inMilliseconds / 1000;
      expect(seconds, lessThanOrEqualTo(10.2));
    }
  });

  test('WMV（编码放不进 MP4）：重新编码', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await video('老格式.wmv', seconds: 8, codec: 'wmv2');
    final r = await run(v, const SplitOptions.duration(minSeconds: 3, maxSeconds: 5));
    expect(r.failed, 0);
    expect(r.losslessClips, 0);
    expect(r.outputs, isNotEmpty);
  });
}

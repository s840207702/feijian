import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 跑一遍“生成视频 → 提取音频 → 转 MP3”。
/// 机器上找不到 ffmpeg 时跳过。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg，跳过集成测试';
    tmp = await Directory.systemTemp.createTemp('feijian_engine_test');
  });

  tearDownAll(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<String> makeVideo({required bool withAudio}) async {
    final out = p.join(tmp.path, withAudio ? 'with_audio.mp4' : 'silent.mp4');
    final result = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc=size=160x120:rate=10:duration=2',
      if (withAudio) ...['-f', 'lavfi', '-i', 'sine=frequency=440:duration=2'],
      '-c:v',
      'mpeg4',
      if (withAudio) ...['-c:a', 'aac'],
      '-shortest',
      out,
    ]);
    expect(result.ok, isTrue, reason: result.log);
    return out;
  }

  test('探测音频流和时长', () async {
    if (skip != null) return markTestSkipped(skip!);
    final withAudio = await executor.probe(await makeVideo(withAudio: true));
    final silent = await executor.probe(await makeVideo(withAudio: false));
    expect(withAudio.hasAudio, isTrue);
    expect(withAudio.duration!.inMilliseconds, closeTo(2000, 150));
    expect(silent.hasAudio, isFalse);
    expect(silent.hasVideo, isTrue);
  });

  test('提取音频并转换格式，进度单调递增', () async {
    if (skip != null) return markTestSkipped(skip!);
    final video = await makeVideo(withAudio: true);
    final probe = await executor.probe(video);
    final queue = JobQueue(executor);
    final wav = p.join(tmp.path, 'out', 'a.wav');
    final mp3 = p.join(tmp.path, 'out', 'a.mp3');

    final progress = <double>[];
    queue.changes.listen((jobs) {
      final value = jobs.first.progress;
      if (value != null) progress.add(value);
    });

    queue.addAll([
      FfmpegJob(
        title: 'a',
        args: extractAudioArgs(input: video, output: wav),
        outputPath: wav,
        duration: probe.duration,
      ),
    ]);
    final done = await queue.changes.firstWhere((jobs) => jobs.every((j) => j.isFinished));
    expect(done.single.status, JobStatus.succeeded, reason: done.single.error);
    expect((await executor.probe(wav)).hasAudio, isTrue);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
    }

    final convert = await executor.run(convertAudioArgs(input: wav, output: mp3, format: AudioFormat.mp3));
    expect(convert.ok, isTrue, reason: convert.log);
    expect(await File(mp3).length(), greaterThan(0));
    await queue.dispose();
  });

  test('失败时给出错误并删除残留文件', () async {
    if (skip != null) return markTestSkipped(skip!);
    final queue = JobQueue(executor);
    final out = p.join(tmp.path, 'bad.wav');
    queue.addAll([
      FfmpegJob(
        title: 'bad',
        args: extractAudioArgs(input: p.join(tmp.path, '不存在.mp4'), output: out),
        outputPath: out,
      ),
    ]);
    final done = await queue.changes.firstWhere((jobs) => jobs.every((j) => j.isFinished));
    expect(done.single.status, JobStatus.failed);
    expect(done.single.error, isNotEmpty);
    expect(File(out).existsSync(), isFalse);
    await queue.dispose();
  });

  test('取消排队中的任务', () async {
    if (skip != null) return markTestSkipped(skip!);
    final video = await makeVideo(withAudio: true);
    final queue = JobQueue(executor, concurrency: 1);
    final jobs = [
      for (var i = 0; i < 3; i++)
        FfmpegJob(
          title: '$i',
          args: extractAudioArgs(input: video, output: p.join(tmp.path, 'c$i.wav')),
          outputPath: p.join(tmp.path, 'c$i.wav'),
        ),
    ];
    queue.addAll(jobs);
    queue.cancel(jobs.last.id);
    final done = await queue.changes.firstWhere((states) => states.every((j) => j.isFinished));
    expect(done.last.status, JobStatus.cancelled);
    expect(done.first.status, JobStatus.succeeded);
    await queue.dispose();
  });

  test('任务开始前的准备：用准备出来的参数；准备出错用原来的；准备时取消就不跑', () async {
    if (skip != null) return markTestSkipped(skip!);
    final video = await makeVideo(withAudio: true);
    final queue = JobQueue(executor, concurrency: 1);
    String out(String n) => p.join(tmp.path, 'prep_$n.wav');
    final jobs = [
      // 原来的参数指向不存在的文件，准备后换成对的。
      FfmpegJob(
        title: 'a',
        args: extractAudioArgs(input: p.join(tmp.path, '不存在.mp4'), output: out('a')),
        outputPath: out('a'),
        prepare: (_) async => (args: extractAudioArgs(input: video, output: out('a')), fallbackArgs: null),
      ),
      FfmpegJob(
        title: 'b',
        args: extractAudioArgs(input: video, output: out('b')),
        outputPath: out('b'),
        prepare: (_) async => throw StateError('估不出来'),
      ),
    ];
    late final FfmpegJob slow;
    slow = FfmpegJob(
      title: 'c',
      args: extractAudioArgs(input: video, output: out('c')),
      outputPath: out('c'),
      prepare: (cancel) async {
        queue.cancel(slow.id);
        return (args: extractAudioArgs(input: video, output: out('c')), fallbackArgs: null);
      },
    );
    queue.addAll([...jobs, slow]);
    final done = await queue.changes.firstWhere((states) => states.every((j) => j.isFinished));
    expect(done.map((s) => s.status), [JobStatus.succeeded, JobStatus.succeeded, JobStatus.cancelled]);
    expect(File(out('c')).existsSync(), isFalse);
    await queue.dispose();
  });

  test('HDR：探测认得出，转成普通画面的滤镜能跑，转完是普通的 8 位画面', () async {
    if (skip != null) return markTestSkipped(skip!);
    final hdr = p.join(tmp.path, 'hlg.mov'), sdr = p.join(tmp.path, 'hlg_sdr.mp4');
    final made = await executor.run([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=160x120:r=10:d=1',
      // 色彩标记跟着画面走：在滤镜里打上，编码器照着写。只标传输特性，色域和矩阵故意不标（不少文件就是这样）。
      '-vf',
      'format=yuv420p10le,setparams=color_trc=arib-std-b67',
      '-c:v',
      'libx265',
      '-x265-params',
      'log-level=error',
      hdr,
    ]);
    if (!made.ok) return markTestSkipped('这个 ffmpeg 编不了 10 位 H.265');
    final probe = await executor.probe(hdr);
    expect(probe.isHdr, isTrue);
    expect(HdrTransfer.of(probe.colorTransfer), HdrTransfer.hlg);
    final usable = await executor.run(hdrToSdrTestArgs());
    if (!usable.ok) return markTestSkipped('这个 ffmpeg 没带 zscale');
    final converted = await executor.run([
      '-y',
      '-i',
      hdr,
      '-vf',
      hdrToSdrFilter(HdrTransfer.hlg),
      '-c:v',
      'libx264',
      sdr,
    ]);
    expect(converted.ok, isTrue, reason: converted.log);
    final out = await executor.probe(sdr);
    expect((out.isHdr, out.pixelFormat, out.colorTransfer), (false, 'yuv420p', 'bt709'));
  });
}

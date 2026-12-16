import 'dart:io';

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 验证觅音的音量统一和降噪前后的解码、存回。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) {
      skip = '找不到 ffmpeg，跳过集成测试';
      return;
    }
    tmp = await Directory.systemTemp.createTemp('feijian_sound_test');
  });

  tearDownAll(() async {
    if (skip == null && await tmp.exists()) await tmp.delete(recursive: true);
  });

  String at(String name) => p.join(tmp.path, name);

  Future<void> run(List<String> args) async {
    final r = await executor.run(args);
    expect(r.ok, isTrue, reason: r.log);
  }

  /// 一段像说话的声音（粉噪加起伏），[volume] 调大小；[video] 为 true 时带画面。
  Future<String> source(String name, {required double volume, bool video = false, int rate = 44100}) async {
    final out = at(name);
    await run([
      '-y', '-loglevel', 'error', //
      if (video) ...['-f', 'lavfi', '-i', 'testsrc2=s=320x240:r=25:d=6'],
      '-f', 'lavfi', '-i', 'anoisesrc=d=6:c=pink:r=$rate:a=0.5',
      '-af', 'tremolo=f=3:d=0.7,volume=$volume',
      if (video) ...['-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-shortest'],
      out,
    ]);
    return out;
  }

  Future<LoudnessStats> measure(String path) async {
    final r = await executor.run(loudnessMeasureArgs(path));
    expect(r.ok, isTrue, reason: r.log);
    return parseLoudness(r.log)!;
  }

  test('音量统一：很轻的和很响的都调到 -16 左右，峰值不超', () async {
    final quiet = await source('轻.wav', volume: 0.02);
    final loud = await source('响.mp3', volume: 8);
    final before = [await measure(quiet), await measure(loud)];
    expect(before[0].integrated, lessThan(-35));
    expect(before[1].integrated, greaterThan(-12));
    for (final (i, input) in [quiet, loud].indexed) {
      final format = soundOutputFor(input);
      final out = at('out_$i${format.extension}');
      await run(loudnessApplyArgs(input: input, output: out, stats: before[i], format: format, sampleRate: 44100));
      final after = await measure(out);
      expect(after.integrated, closeTo(loudnessTarget, 1.0), reason: p.basename(input));
      expect(after.truePeak, lessThanOrEqualTo(loudnessPeak + 1.0));
      expect((await executor.probe(out)).audioSampleRate, 44100);
    }
  }, skip: skip);

  test('音量统一：视频的画面原样搬过去，时长不变', () async {
    final input = await source('片子.mp4', volume: 0.05, video: true, rate: 48000);
    final stats = await measure(input);
    final format = soundOutputFor(input);
    final out = at('片子_音量统一.mp4');
    await run(loudnessApplyArgs(input: input, output: out, stats: stats, format: format, sampleRate: 48000));
    final a = await executor.probe(input), b = await executor.probe(out);
    expect((b.width, b.height, b.videoCodec), (a.width, a.height, a.videoCodec));
    expect(b.duration!.inMilliseconds, closeTo(a.duration!.inMilliseconds, 80));
    expect((await measure(out)).integrated, closeTo(loudnessTarget, 1.0));
    expect((b.audioChannels, b.audioSampleRate), (a.audioChannels, 48000));
  }, skip: skip);

  test('没有声音的量出来是静音', () async {
    final out = at('静音.wav');
    await run(['-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'anullsrc=r=44100:cl=stereo', '-t', '3', out]);
    expect((await measure(out)).silent, isTrue);
  }, skip: skip);

  test('降噪前后的解码、存回：数据量对得上，视频画面原样、声音换成处理过的', () async {
    final input = await source('录屏.mov', volume: 0.3, video: true, rate: 44100);
    final probe = await executor.probe(input);
    final channels = denoiseChannels(probe.audioChannels);
    final pcm = at('in.f32');
    await run(denoiseDecodeArgs(input: input, output: pcm, channels: channels));
    // 6 秒 × 48000 × 声道数 × 4 字节（允许差一两帧）。
    expect(File(pcm).lengthSync(), closeTo(6 * 48000 * channels * 4, 48000 * channels * 4 * 0.1));

    final format = soundOutputFor(input);
    final out = at('录屏_降噪.mov');
    await run(denoiseEncodeArgs(source: input, pcm: pcm, output: out, channels: channels, format: format));
    final b = await executor.probe(out);
    expect((b.width, b.videoCodec, b.hasAudio), (probe.width, probe.videoCodec, true));
    expect(b.duration!.inMilliseconds, closeTo(probe.duration!.inMilliseconds, 100));
    expect(b.audioSampleRate, 48000);

    // 音频：单声道 WAV 还是单声道 WAV。
    final mono = at('单声道.wav');
    await run(['-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'sine=f=440:d=2:r=22050', '-ac', '1', mono]);
    final monoProbe = await executor.probe(mono);
    expect(denoiseChannels(monoProbe.audioChannels), 1);
    await run(denoiseDecodeArgs(input: mono, output: at('m.f32'), channels: 1));
    final monoOut = at('单声道_降噪.wav');
    await run(
      denoiseEncodeArgs(source: mono, pcm: at('m.f32'), output: monoOut, channels: 1, format: soundOutputFor(mono)),
    );
    expect((await executor.probe(monoOut)).audioChannels, 1);
  }, skip: skip);
}

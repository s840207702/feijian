import 'dart:io';
import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 用真实 ffmpeg 验证无损快切：关键帧读取、拷贝切段首尾相接（帧数不多不少）、HEVC/编码信息。
void main() {
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  String? skip;

  setUpAll(() async {
    if (await executor.version() == null) skip = '找不到 ffmpeg';
    tmp = await Directory.systemTemp.createTemp('feijian_lossless_test');
  });

  tearDownAll(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<String> make(String name, {int gop = 25, String codec = 'libx264', double seconds = 12}) async {
    final out = p.join(tmp.path, name);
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
      '-c:v',
      codec,
      '-g',
      '$gop',
      '-keyint_min',
      '$gop',
      '-sc_threshold',
      '0',
      if (codec == 'libx264') ...['-bf', '2'],
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      '-shortest',
      out,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return out;
  }

  Future<int> frames(String path) async {
    final r = await Process.run(FfmpegBinaries.locate().ffprobe, [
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

  test('读出关键帧（每秒一个）和编码名', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await make('gop25.mp4');
    final k = await executor.keyframes(v);
    expect(k.times, [for (var i = 0; i < 12; i++) i.toDouble()]);
    expect(k.packetCount, 300);
    expect(k.framesBetween(1, 3), 50);
    final probe = await executor.probe(v);
    expect((probe.videoCodec, probe.audioCodec), ('h264', 'aac'));
    // 码率读得出来（重新编码时拿它封顶），普通视频不是 HDR。
    expect(probe.videoBitRate, greaterThan(10000));
    expect(probe.isHdr, isFalse);
  });

  test('画面时长：MKV、WebM、FLV 不写每条流的时长，声音比画面长时也量得出画面有多长', () async {
    if (skip != null) return markTestSkipped(skip!);
    for (final (name, codec) in [('a.mkv', 'libx264'), ('a.flv', 'libx264'), ('a.mp4', 'libx264')]) {
      final out = p.join(tmp.path, 'long_$name');
      final r = await executor.run([
        '-v', 'error', '-f', 'lavfi', '-i', 'testsrc=s=320x240:r=25:d=6', '-f', 'lavfi', '-i', 'sine=d=12', //
        '-c:v', codec, '-pix_fmt', 'yuv420p', '-c:a', 'aac', out,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      final probe = await executor.probe(out);
      expect(probe.videoDuration, closeTo(6, 0.05), reason: name);
      expect(probe.duration!.inMilliseconds / 1000, closeTo(12, 0.15), reason: name);
    }
  });

  test('拷贝切段：片段首尾相接，总帧数与原片相同，每段从关键帧开始', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await make('cut.mp4', seconds: 20);
    final kf = await executor.keyframes(v);
    final segs = randomKeyframeSegments(keyframes: kf.times, total: 20, min: 3, max: 5, rng: math.Random(4))!;
    var sum = 0;
    for (final (i, s) in segs.indexed) {
      final out = p.join(tmp.path, 'part$i.mp4');
      final r = await executor.run(
        copySubclipArgs(
          input: v,
          segment: s,
          output: out,
          hasAudio: true,
          frames: i == segs.length - 1 ? null : kf.framesBetween(s.start, s.end),
        ),
      );
      expect(r.ok, isTrue, reason: r.log);
      final n = await frames(out);
      expect(n, closeTo(s.duration * 25, 1), reason: '$s');
      expect((await executor.keyframes(out)).times.first, 0);
      expect((await executor.probe(out)).hasAudio, isTrue);
      sum += n;
    }
    expect(sum, await frames(v), reason: '不重叠也不丢帧');
  });

  /// 逐帧解码后的画面哈希（ffmpeg framemd5），用来比对“解码出来的画面”是否和原片一一对应。
  Future<List<String>> frameHashes(String path) async {
    final r = await Process.run(FfmpegBinaries.locate().ffmpeg, [
      '-v',
      'error',
      '-i',
      path,
      '-map',
      '0:v:0',
      '-fps_mode',
      'passthrough',
      '-f',
      'framemd5',
      '-',
    ]);
    return [
      for (final l in (r.stdout as String).split('\n'))
        if (l.isNotEmpty && !l.startsWith('#')) l.split(',').last.trim(),
    ];
  }

  /// 解码后的音频采样数（单声道 16 位）。
  Future<int> audioSamples(String path) async {
    final r = await Process.run(FfmpegBinaries.locate().ffmpeg, [
      '-v',
      'error',
      '-i',
      path,
      '-map',
      '0:a:0',
      '-ac',
      '1',
      '-ar',
      '44100',
      '-f',
      's16le',
      '-',
    ], stdoutEncoding: null);
    return (r.stdout as List<int>).length ~/ 2;
  }

  test('解码后逐帧比对：所有片段拼起来与原片画面完全一致；声音不重叠', () async {
    if (skip != null) return markTestSkipped(skip!);
    final v = await make('verify.mp4', seconds: 20);
    final kf = await executor.keyframes(v);
    final segs = randomKeyframeSegments(keyframes: kf.times, total: 20, min: 3, max: 5, rng: math.Random(9))!;
    final hashes = <String>[];
    for (final (i, s) in segs.indexed) {
      final out = p.join(tmp.path, 'v$i.mp4');
      final r = await executor.run(
        copySubclipArgs(
          input: v,
          segment: s,
          output: out,
          hasAudio: true,
          frames: i == segs.length - 1 ? null : kf.framesBetween(s.start, s.end),
        ),
      );
      expect(r.ok, isTrue, reason: r.log);
      hashes.addAll(await frameHashes(out));
      // 声音：重新编码后按时长截断。解码出的长度 = 片段时长 + 编码器补齐（最多约 2 个 AAC 帧 ≈ 46 毫秒）。
      // 旧做法直接拷贝 AAC 包，片段会多带下一段开头的 3 个包（约 64 毫秒的真实内容）。
      final seconds = await audioSamples(out) / 44100;
      expect(seconds, inInclusiveRange(s.duration - 0.01, s.duration + 0.047), reason: '$s');
    }
    expect(hashes, await frameHashes(v), reason: '画面不丢、不重复、顺序不变');
  });
}

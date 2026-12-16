import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:feijian_engine/feijian_engine.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('AAC 换编码算法', () {
    test('只给编码成 AAC 的声音加，别的不动', () {
      expect(avoidAacHang(['-i', 'a.mp4', '-c:a', 'aac', '-b:a', '192k', 'o.mp4']), [
        '-i', 'a.mp4', '-c:a', 'aac', '-aac_coder', 'fast', '-b:a', '192k', 'o.mp4', //
      ]);
      expect(avoidAacHang(['-acodec', 'aac', 'o.aac']), ['-acodec', 'aac', '-aac_coder', 'fast', 'o.aac']);
      const other = ['-i', 'aac', '-c:a', 'copy', '-f', 'aac', 'o.aac'];
      expect(avoidAacHang(other), other);
    });
  });

  test('Windows 和 Intel Mac 要换，Apple 芯片不用', () {
    expect([Abi.windowsX64, Abi.macosX64, Abi.macosArm64].map(aacHangs), [true, true, false]);
  });

  group('命令太长', () {
    test('不长的不动；长的指出滤镜在哪；没有滤镜的没办法', () {
      expect(oversizedFilterIndex(['-i', 'a', '-filter_complex', 'x' * 100]), isNull);
      expect(oversizedFilterIndex(['-i', 'a', '-filter_complex', 'x' * 40000, 'o']), 3);
      expect(oversizedFilterIndex(['-i', 'a' * 40000]), isNull);
    });
  });

  group('真跑 ffmpeg', () {
    final exec = ProcessMediaExecutor(FfmpegBinaries.locate());
    late Directory tmp;
    String? skip;
    setUpAll(() async {
      if (await exec.version() == null) skip = '找不到 ffmpeg';
    });
    setUp(() async => tmp = await Directory.systemTemp.createTemp('windows_args_test'));
    tearDown(() => tmp.delete(recursive: true));

    test('单声道按 192k 存成 AAC 能做完（Windows、Intel Mac 的 ffmpeg 不换算法会一直卡着）', () async {
      if (skip != null) return markTestSkipped(skip!);
      for (final gain in ['1', '0.354', '0.05']) {
        final out = p.join(tmp.path, 'mono_$gain.m4a');
        final r = await exec
            .run([
              '-y', '-loglevel', 'error', //
              '-f', 'lavfi', '-i', "aevalsrc='0.99*sin(2*PI*440*t)*gte(t,1)':d=8:s=44100",
              '-af', 'volume=$gain', '-c:a', 'aac', '-b:a', '192k', '-ar', '48000', out,
            ])
            .timeout(const Duration(seconds: 20));
        expect(r.ok, isTrue, reason: r.log);
      }
    });

    test('四万多字符的滤镜也能跑', () async {
      if (skip != null) return markTestSkipped(skip!);
      final out = p.join(tmp.path, '长 命令.mp4');
      final chain = List.filled(400, 'null').join(',') + List.filled(2500, ",setsar=sar='1/1'").join();
      expect(chain.length, greaterThan(40000));
      final r = await exec.run([
        '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=red:s=32x32:r=5:d=1', //
        '-filter_complex', '[0:v]$chain[v]', '-map', '[v]', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', out,
      ]);
      expect(r.ok, isTrue, reason: r.log);
      expect(File(out).lengthSync(), greaterThan(500));
    });
  });
}

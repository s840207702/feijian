import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

import 'native_path.dart';

void main() {
  group('输出格式', () {
    test('视频还是视频：常见容器不变，放不了 AAC 的改存 MKV', () {
      for (final ext in ['.mp4', '.mov', '.m4v']) {
        final o = soundOutputFor('/a/片子$ext');
        expect((o.extension, o.video), (ext, true));
        expect(o.audioArgs, containsAllInOrder(['-c:a', 'aac']));
      }
      expect(soundOutputFor('/a/x.MKV').extension, '.mkv');
      expect(soundOutputFor('/a/x.avi').extension, '.mkv');
      expect(soundOutputFor('/a/x.wmv').video, isTrue);
    });

    test('音频尽量还是原来的格式；无损的还是无损，高位深保留', () {
      expect(soundOutputFor('/a/x.mp3').extension, '.mp3');
      expect(soundOutputFor('/a/x.m4a').extension, '.m4a');
      expect(soundOutputFor('/a/x.aac').extension, '.m4a');
      expect(soundOutputFor('/a/x.opus').extension, '.opus');
      expect(soundOutputFor('/a/x.wav').audioArgs, contains('pcm_s16le'));
      expect(soundOutputFor('/a/x.wav', bits: 24).audioArgs, contains('pcm_s24le'));
      expect(soundOutputFor('/a/x.flac', bits: 24).audioArgs, contains('s32'));
      expect(soundOutputFor('/a/x.wma').extension, '.wav');
      expect(soundOutputFor('/a/x.wav').video, isFalse);
    });

    test('文件名：带后缀，重名加序号，不盖掉原文件', () {
      bool free(String _) => false;
      expect(
        soundOutputPath(
          native('/in/采访.mp4'),
          native('/out'),
          action: SoundAction.denoise,
          extension: '.mp4',
          taken: free,
        ),
        native('/out/采访_降噪.mp4'),
      );
      expect(
        soundOutputPath(
          native('/in/a.wav'),
          native('/out'),
          action: SoundAction.loudness,
          extension: '.wav',
          taken: (c) => c == native('/out/a_音量统一.wav'),
        ),
        native('/out/a_音量统一_1.wav'),
      );
      expect(isSoundFile('a.MP4'), isTrue);
      expect(isSoundFile('a.flac'), isTrue);
      expect(isSoundFile('a.png'), isFalse);
    });
  });

  group('音量统一', () {
    const log = '''
[Parsed_loudnorm_0 @ 0x600] 
{
	"input_i" : "-27.61",
	"input_tp" : "-9.04",
	"input_lra" : "5.30",
	"input_thresh" : "-38.10",
	"output_i" : "-16.58",
	"output_tp" : "-1.50",
	"output_lra" : "4.40",
	"output_thresh" : "-27.02",
	"normalization_type" : "dynamic",
	"target_offset" : "0.58"
}
''';

    test('从日志里读出响度', () {
      final s = parseLoudness(log)!;
      expect((s.integrated, s.truePeak, s.range, s.threshold, s.offset), (-27.61, -9.04, 5.30, -38.10, 0.58));
      expect(s.silent, isFalse);
      expect(s.alreadyThere, isFalse);
      expect(parseLoudness('没有结果'), isNull);
      expect(parseLoudness('{ "input_i" : "abc" }'), isNull);
    });

    test('全是静音：读得出来，标成没声音', () {
      final s = parseLoudness(log.replaceFirst('-27.61', '-inf').replaceFirst('-9.04', '-inf'))!;
      expect(s.silent, isTrue);
    });

    test('已经差不多的不用调', () {
      const near = LoudnessStats(integrated: -16.3, truePeak: -2, range: 5, threshold: -26, offset: 0);
      const loudPeak = LoudnessStats(integrated: -16.3, truePeak: -0.2, range: 5, threshold: -26, offset: 0);
      expect(near.alreadyThere, isTrue);
      expect(loudPeak.alreadyThere, isFalse, reason: '峰值超了还是要处理');
    });

    test('第二遍：整体调音量，动态范围不小于量出来的', () {
      final s = parseLoudness(log)!;
      expect(loudnessFilter(s), contains('measured_I=-27.61'));
      expect(loudnessFilter(s), contains('linear=true'));
      expect(loudnessFilter(s), contains('LRA=7.00'));
      const wide = LoudnessStats(integrated: -20, truePeak: -3, range: 18.4, threshold: -30, offset: 0);
      expect(loudnessFilter(wide), contains('LRA=18.40'));
    });

    test('第二遍的命令：视频画面原样搬，采样率转回原来的', () {
      final s = parseLoudness(log)!;
      final video = loudnessApplyArgs(
        input: '/in/a.mp4',
        output: '/out/a.mp4',
        stats: s,
        format: soundOutputFor('/in/a.mp4'),
        sampleRate: 44100,
      );
      expect(video, containsAllInOrder(['-map', '0:v:0', '-map', '0:a:0', '-c:v', 'copy']));
      expect(video, containsAllInOrder(['-ar', '44100']));
      final audio = loudnessApplyArgs(
        input: '/in/a.opus',
        output: '/out/a.opus',
        stats: s,
        format: soundOutputFor('/in/a.opus'),
        sampleRate: 44100,
      );
      expect(audio, contains('-vn'));
      expect(audio, containsAllInOrder(['-ar', '48000']), reason: 'OPUS 只有 48kHz');
      expect(loudnessMeasureArgs('/in/a.mp4').last, '-');
    });
  });

  group('人声分离', () {
    test('解码、存回去的命令', () {
      expect(
        separateDecodeArgs(input: '/in/a.mp4', output: '/tmp/a.f32'),
        containsAllInOrder(['-ac', '2', '-ar', '44100', '-f', 'f32le']),
      );
      final encode = separateEncodeArgs(pcm: '/tmp/v.f32', output: '/out/a_人声.wav');
      expect(encode, containsAllInOrder(['-f', 'f32le', '-ar', '44100', '-ac', '2', '-i', '/tmp/v.f32']));
      expect(encode, contains('pcm_s16le'));
    });

    test('成品成对命名，有一个重名就两个一起加序号', () {
      final free = separateOutputPaths(native('/in/歌.mp3'), native('/out'), taken: (_) => false);
      expect((free.vocals, free.music), (native('/out/歌_人声.wav'), native('/out/歌_伴奏.wav')));
      final clash = separateOutputPaths(
        native('/in/歌.mp3'),
        native('/out'),
        taken: (c) => c == native('/out/歌_伴奏.wav'),
      );
      expect((clash.vocals, clash.music), (native('/out/歌_1_人声.wav'), native('/out/歌_1_伴奏.wav')));
      // 原文件自己就叫 xx_人声.wav、输出又在同一个文件夹时不盖掉它。
      final self = separateOutputPaths(native('/out/歌_人声_人声.wav'), native('/out'), taken: (_) => false);
      expect(self.vocals, native('/out/歌_人声_人声_人声.wav'));
    });

    test('只留一份时只看留下的那个重不重名', () {
      bool music(String c) => c == native('/out/歌_伴奏.wav');
      expect(
        separateOutputPaths(native('/in/歌.mp3'), native('/out'), taken: music, keep: SeparateKeep.vocals).vocals,
        native('/out/歌_人声.wav'),
      );
      expect(
        separateOutputPaths(native('/in/歌.mp3'), native('/out'), taken: music, keep: SeparateKeep.music).music,
        native('/out/歌_1_伴奏.wav'),
      );
      expect(SeparateKeep.vocals.musicKept, isFalse);
      expect(SeparateKeep.both.vocalsKept && SeparateKeep.both.musicKept, isTrue);
    });
  });

  group('降噪', () {
    test('单声道处理一个声道，其余按双声道', () {
      expect(denoiseChannels(1), 1);
      expect(denoiseChannels(2), 2);
      expect(denoiseChannels(6), 2);
      expect(denoiseChannels(null), 2);
    });

    test('解码、存回去的命令', () {
      final decode = denoiseDecodeArgs(input: '/in/a.mp4', output: '/tmp/a.f32', channels: 2);
      expect(decode, containsAllInOrder(['-ac', '2', '-ar', '48000', '-f', 'f32le']));
      final video = denoiseEncodeArgs(
        source: '/in/a.mov',
        pcm: '/tmp/o.f32',
        output: '/out/a.mov',
        channels: 2,
        format: soundOutputFor('/in/a.mov'),
      );
      expect(
        video,
        containsAllInOrder(['-f', 'f32le', '-ar', '48000', '-ac', '2', '-i', '/tmp/o.f32', '-i', '/in/a.mov']),
      );
      expect(video, containsAllInOrder(['-map', '1:v:0', '-map', '0:a:0', '-c:v', 'copy']));
      final audio = denoiseEncodeArgs(
        source: '/in/a.wav',
        pcm: '/tmp/o.f32',
        output: '/out/a.wav',
        channels: 1,
        format: soundOutputFor('/in/a.wav'),
      );
      expect(audio.where((a) => a == '-i').length, 1);
    });
  });
}

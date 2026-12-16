import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('提取音频参数', () {
    test('与旧版一致：44.1kHz 双声道 16-bit WAV；按原片时间对齐、超 4GB 用 RF64', () {
      final args = extractAudioArgs(input: 'in.mp4', output: 'out.wav');
      expect(args, containsAllInOrder(['-i', 'in.mp4', '-vn', '-sn', '-dn']));
      expect(args, containsAllInOrder(['-af', 'aresample=async=1:first_pts=0']));
      expect(args, containsAllInOrder(['-acodec', 'pcm_s16le', '-ar', '44100', '-ac', '2', '-rf64', 'auto']));
      expect(args.last, 'out.wav');
    });

    test('5.33.0：可以存成 MP3 / M4A / FLAC，照样对齐；OPUS 自带的滤镜接在对齐后面', () {
      final mp3 = extractAudioArgs(input: 'in.mp4', output: 'out.mp3', format: AudioFormat.mp3);
      expect(mp3, containsAllInOrder(['-vn', '-af', 'aresample=async=1:first_pts=0', '-acodec', 'libmp3lame']));
      final flac = extractAudioArgs(input: 'in.mp4', output: 'o.flac', format: AudioFormat.flac, sourceBits: 24);
      expect(flac, containsAllInOrder(['-c:a', 'flac', '-sample_fmt', 's32']));
      final opus = extractAudioArgs(input: 'in.mp4', output: 'o.opus', format: AudioFormat.opus);
      expect(opus.where((a) => a == '-af').length, 1);
      expect(opus[opus.indexOf('-af') + 1], startsWith('aresample=async=1:first_pts=0,aformat='));
      expect(extractAudioArgs(input: 'in.mp4', output: 'o.wav', format: AudioFormat.wav), contains('pcm_s16le'));
      expect(miyinOutputExtension(MiyinMode.extractAudio, null), '.wav');
      expect(miyinOutputExtension(MiyinMode.extractAudio, AudioFormat.m4a), '.m4a');
    });
  });

  group('格式转换参数', () {
    test('MP3 走 libmp3lame 320k', () {
      final args = convertAudioArgs(input: 'a.wav', output: 'a.mp3', format: AudioFormat.mp3);
      expect(args, containsAllInOrder(['-acodec', 'libmp3lame', '-ar', '44100', '-ab', '320k', '-ac', '2']));
      expect(args.last, 'a.mp3');
    });

    test('M4A 走 aac 256k 并开启 faststart', () {
      final args = convertAudioArgs(input: 'a.wav', output: 'a.m4a', format: AudioFormat.m4a);
      expect(args, containsAllInOrder(['-c:a', 'aac', '-b:a', '256k', '-movflags', '+faststart']));
    });

    test('ALAC 用 iPod 容器，保留源采样率和声道', () {
      final args = convertAudioArgs(input: 'a.wav', output: 'a.m4a', format: AudioFormat.alac);
      expect(args, containsAllInOrder(['-c:a', 'alac', '-sample_fmt', 's16p', '-f', 'ipod']));
      expect(args, isNot(contains('-ar')));
      expect(args, isNot(contains('-ac')));
    });

    test('无损格式：源超过 16 位时保留 24 位', () {
      expect(
        convertAudioArgs(input: 'a.flac', output: 'a.wav', format: AudioFormat.wav, sourceBits: 24),
        containsAllInOrder(['-c:a', 'pcm_s24le', '-rf64', 'auto']),
      );
      expect(
        convertAudioArgs(input: 'a.mp3', output: 'a.wav', format: AudioFormat.wav),
        containsAllInOrder(['-c:a', 'pcm_s16le']),
      );
      expect(
        convertAudioArgs(input: 'a.wav', output: 'a.flac', format: AudioFormat.flac, sourceBits: 24),
        containsAllInOrder(['-c:a', 'flac', '-sample_fmt', 's32']),
      );
      expect(
        convertAudioArgs(input: 'a.wav', output: 'a.m4a', format: AudioFormat.alac, sourceBits: 24),
        containsAllInOrder(['-sample_fmt', 's32p']),
      );
      for (final f in [AudioFormat.flac, AudioFormat.wav, AudioFormat.alac]) {
        final args = convertAudioArgs(input: 'a.flac', output: 'x${f.extension}', format: f, sourceBits: 24);
        expect(args, isNot(contains('-ar')), reason: f.name);
        expect(args, isNot(contains('-ac')), reason: f.name);
      }
    });

    test('OPUS 先换成 libopus 支持的声道布局', () {
      final args = convertAudioArgs(input: 'a.flac', output: 'a.opus', format: AudioFormat.opus);
      expect(args, containsAllInOrder(['-af', 'aformat=channel_layouts=mono|stereo|3.0|quad|5.0|5.1|6.1|7.1']));
    });

    test('丢弃封面图视频流并保留元数据', () {
      for (final format in AudioFormat.values) {
        final args = convertAudioArgs(input: 'a.mp3', output: 'x${format.extension}', format: format);
        expect(args, containsAllInOrder(['-vn', '-sn', '-dn']), reason: format.name);
        expect(args, containsAllInOrder(['-map_metadata', '0']), reason: format.name);
      }
    });
  });

  group('输出文件名', () {
    test('提取模式保留原名', () {
      expect(miyinOutputBaseName(input: '/v/采访.mp4', mode: MiyinMode.extractAudio), '采访');
    });

    test('转换模式扩展名变化时标注原格式', () {
      expect(
        miyinOutputBaseName(input: '/v/采访.WAV', mode: MiyinMode.convertAudio, format: AudioFormat.mp3),
        '采访 (原格式_wav)',
      );
    });

    test('转换模式扩展名相同则不标注；m4a 转 ALAC 标注 (ALAC)', () {
      expect(miyinOutputBaseName(input: '/v/歌.mp3', mode: MiyinMode.convertAudio, format: AudioFormat.mp3), '歌');
      expect(
        miyinOutputBaseName(input: '/v/歌.m4a', mode: MiyinMode.convertAudio, format: AudioFormat.alac),
        '歌 (ALAC)',
      );
    });
  });

  test('文件类型识别不区分大小写', () {
    expect(isVideoFile('/a/B.MP4'), isTrue);
    expect(isAudioFile('/a/b.Flac'), isTrue);
    expect(isVideoFile('/a/b.txt'), isFalse);
  });

  test('批量导出目录名', () {
    expect(timestampedFolderName(miyinBatchFolderPrefix, DateTime(2026, 11, 29, 8, 5, 3)), '非丨觅音导出_20261129_080503');
  });

  group('OutputPlanner', () {
    final posix = p.Context(style: p.Style.posix);

    test('保留子目录结构', () {
      final planner = OutputPlanner(outputRoot: '/out', exists: (_) => false, context: posix);
      expect(planner.plan(input: '/in/A组/1.mp4', baseDir: '/in', baseName: '1', extension: '.wav'), '/out/A组/1.wav');
    });

    test('同一批内撞名也会编号，不依赖磁盘', () {
      final planner = OutputPlanner(outputRoot: '/out', exists: (_) => false, context: posix);
      String plan(String input) => planner.plan(input: input, baseDir: '/in', baseName: '1', extension: '.wav');
      expect(plan('/in/1.mp4'), '/out/1.wav');
      expect(plan('/in/1.mov'), '/out/1 [1].wav');
      expect(plan('/in/1.mkv'), '/out/1 [2].wav');
    });

    test('磁盘上已存在的文件会被跳过', () {
      final planner = OutputPlanner(outputRoot: '/out', exists: (path) => path == '/out/1.wav', context: posix);
      expect(planner.plan(input: '/in/1.mp4', baseDir: '/in', baseName: '1', extension: '.wav'), '/out/1 [1].wav');
    });

    test('Windows 路径', () {
      final win = p.Context(style: p.Style.windows);
      final planner = OutputPlanner(outputRoot: r'C:\Users\a\Desktop', exists: (_) => false, context: win);
      expect(
        planner.plan(input: r'E:\素材\子目录\x.mp4', baseDir: r'E:\素材', baseName: 'x', extension: '.wav'),
        r'C:\Users\a\Desktop\子目录\x.wav',
      );
    });
  });

  group('commonBaseDir', () {
    final posix = p.Context(style: p.Style.posix);
    bool isDir(String path) => !path.contains('.');

    test('单个文件取所在目录', () {
      expect(commonBaseDir(['/in/a/1.mp4'], isDirectory: isDir, context: posix), '/in/a');
    });

    test('单个文件夹就是它自己', () {
      expect(commonBaseDir(['/in/a'], isDirectory: isDir, context: posix), '/in/a');
    });

    test('多个路径取公共父目录', () {
      expect(commonBaseDir(['/in/a/1.mp4', '/in/b/2.mp4'], isDirectory: isDir, context: posix), '/in');
    });

    test('只有根目录相同时不保留整条路径', () {
      expect(commonBaseDir(['/Users/a/1.mp4', '/Volumes/SD/2.mp4'], isDirectory: isDir, context: posix), '');
      final planner = OutputPlanner(outputRoot: '/out', exists: (_) => false, context: posix);
      expect(planner.plan(input: '/Volumes/SD/x/2.mp4', baseDir: '', baseName: '2', extension: '.wav'), '/out/2.wav');
    });

    test('Windows 路径比较不区分大小写', () {
      final win = p.Context(style: p.Style.windows);
      expect(commonBaseDir([r'D:\素材\A\1.mp4', r'd:\素材\B\2.mp4'], isDirectory: isDir, context: win), r'D:\素材');
      expect(commonBaseDir([r'D:\a\1.mp4', r'E:\a\2.mp4'], isDirectory: isDir, context: win), '');
    });
  });
}

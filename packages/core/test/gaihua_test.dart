import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('输出位置与命名（移植 4.0 test_gaihua_output_paths）', () {
    test('一个直接放桌面（转格式、改尺寸都是），多个新建目录', () {
      expect(gaihuaUsesFolder(count: 1), isFalse);
      expect(gaihuaUsesFolder(count: 2), isTrue);
      final now = DateTime(2026, 4, 28, 9, 5, 3);
      expect(gaihuaFolderName(resize: true, now: now), '非丨尺寸_20260428_090503');
      expect(gaihuaFolderName(resize: false, now: now), '非丨格式_20260428_090503');
    });

    test('转格式 名字.gif，重名 名字_1.gif', () {
      final taken = {p.join('/d', 'demo.gif')};
      expect(gaihuaOutputPath('/x/demo.mp4', '/d', format: '.gif', taken: (_) => false), p.join('/d', 'demo.gif'));
      expect(gaihuaOutputPath('/x/demo.mp4', '/d', format: '.gif', taken: taken.contains), p.join('/d', 'demo_1.gif'));
    });

    test('改尺寸 名字_9x16.原扩展名，重名 名字_9x16_1；不会盖掉原视频', () {
      final taken = {p.join('/d', 'a_9x16.MOV'), p.join('/d', 'a_9x16_1.MOV')};
      expect(gaihuaOutputPath('/x/a.MOV', '/d', ratio: '9:16', taken: (_) => false), p.join('/d', 'a_9x16.MOV'));
      expect(gaihuaOutputPath('/x/a.MOV', '/d', ratio: '9:16', taken: taken.contains), p.join('/d', 'a_9x16_2.MOV'));
      expect(gaihuaOutputPath('/d/a_1x1.mp4', '/d', ratio: '1:1', taken: (_) => false), p.join('/d', 'a_1x1_1x1.mp4'));
      expect(gaihuaOutputPath('/d/a.mp4', '/d', format: '.mp4', taken: (_) => false), p.join('/d', 'a_1.mp4'));
    });

    test('支持的视频扩展名不区分大小写', () {
      expect(isGaihuaVideo('a.MP4'), isTrue);
      expect(isGaihuaVideo('a.webm'), isTrue);
      expect(isGaihuaVideo('a.rmvb'), isFalse);
      expect(isGaihuaVideo('a.png'), isFalse);
    });
  });

  group('FFmpeg 参数', () {
    test('改尺寸：还原像素比例后等比缩小加黑边，H.264 crf20 slow，音频拷贝，保留全部音轨', () {
      final args = resizeArgs(input: 'in.mp4', output: 'out.mp4', width: 1080, height: 1920);
      expect(
        args,
        containsAllInOrder([
          '-map', '0:V:0', '-map', '0:a?', '-sn', '-dn', //
          '-vf',
          'scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1,'
              'scale=1080:1920:force_original_aspect_ratio=decrease,pad=1080:1920:(ow-iw)/2:(oh-ih)/2,setsar=1',
          '-c:v', 'libx264', '-preset', 'slow', '-crf', '20',
        ]),
      );
      expect(args, isNot(contains('-level')), reason: '2560×1080 超出 Level 4.2，由编码器自己选');
      expect(args, containsAllInOrder(['-c:a', 'copy', '-movflags', '+faststart', 'out.mp4']));
      expect(
        resizeArgs(input: 'in.mp4', output: 'out.mp4', width: 2, height: 2, copyAudio: false),
        containsAllInOrder(['-c:a', 'aac']),
      );
    });

    test('WebM 改用 VP9', () {
      final args = resizeArgs(input: 'in.webm', output: 'out.webm', width: 1920, height: 1080);
      expect(args, contains('libvpx-vp9'));
      expect(args, isNot(contains('libx264')));
      expect(args, isNot(contains('-movflags')));
    });

    test('转格式按目标选编码器；奇数宽高、非方形像素先整理', () {
      for (final (ext, codec, audio) in [
        ('.mp4', 'libx264', 'aac'),
        ('.mkv', 'libx264', 'aac'),
        ('.mov', 'libx264', 'aac'),
        ('.flv', 'libx264', 'aac'),
        ('.avi', 'mpeg4', 'libmp3lame'),
      ]) {
        final args = convertArgs(input: 'in.webm', output: 'out$ext');
        expect(args[args.indexOf('-c:v') + 1], codec, reason: ext);
        expect(args, containsAllInOrder(['-c:a', audio, '-b:a', '192k']), reason: ext);
        expect(args, containsAllInOrder(['-vf', 'scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1']), reason: ext);
        expect(args.last, 'out$ext');
      }
      final wmv = convertArgs(input: 'in.mp4', output: 'out.wmv');
      expect(wmv, isNot(contains('-c:v')));
      expect(wmv, containsAllInOrder(['-c:a', 'wmav2']));
      // MP4/MKV/MOV 保留全部音轨，FLV/AVI/WMV 只放得下一条。
      expect(convertArgs(input: 'a', output: 'b.mkv'), containsAllInOrder(['-map', '0:a?']));
      expect(convertArgs(input: 'a', output: 'b.flv'), containsAllInOrder(['-map', '0:a:0?']));
    });
  });

  group('GIF（移植 4.0 test_gif_conversion）', () {
    String filter(List<String> args) => args[args.indexOf('-filter_complex') + 1];

    test('手机壳画布用白底遮罩', () {
      expect(shouldApplyPhoneMask(1530, 3036), isTrue);
      expect(shouldApplyPhoneMask(1532, 3034), isTrue);
      final f = filter(
        gifPaletteArgs(input: 'i', palette: 'p.png', width: 1530, height: 3036, profile: defaultGifProfiles[0]),
      );
      expect(f, contains('format=rgba,geq='));
      expect(f, contains('color=c=white:s=1530x3036:r=12'));
      expect(f, contains('overlay=shortest=1'));
      expect(f, contains('palettegen=max_colors=128:reserve_transparent=0'));
    });

    test('带透明通道的视频垫白底', () {
      final f = filter(
        gifArgs(
          input: 'i',
          palette: 'p.png',
          output: 'o.gif',
          width: 400,
          height: 600, //
          profile: defaultGifProfiles[0],
          alpha: true,
        ),
      );
      expect(f, isNot(contains('geq=')));
      expect(f, contains('color=c=white:s=400x600:r=12'));
    });

    test('普通视频不加遮罩：时间从 0 开始、还原像素比例、不放大', () {
      expect(shouldApplyPhoneMask(1920, 1080), isFalse);
      final f = filter(
        gifArgs(
          input: 'i',
          palette: 'p.png',
          output: 'o.gif',
          width: 1920,
          height: 1080,
          profile: defaultGifProfiles[0],
        ),
      );
      expect(f, isNot(contains('geq=')));
      expect(f, isNot(contains('color=c=white')));
      expect(
        f,
        startsWith(
          "[0:V:0]setpts=PTS-STARTPTS,scale=trunc(iw*sar/2)*2:ih,setsar=1,fps=12,scale='min(540,iw)':-1:flags=lanczos",
        ),
      );
      expect(f, endsWith('[x][1:v]paletteuse=dither=bayer:bayer_scale=5'));
    });

    test('大小严格小于 10MB（10,000,000 字节）', () {
      expect(gifSizeLimitBytes, 10000000);
      expect(isWithinGifSizeLimit(gifSizeLimitBytes - 1), isTrue);
      expect(isWithinGifSizeLimit(gifSizeLimitBytes), isFalse);
    });

    test('命令：两遍（调色板 + 成品）、循环播放、截短时长按画面计', () {
      final args = gifArgs(
        input: 'input.mp4',
        palette: 'p.png',
        output: 'output.gif',
        width: 1280,
        height: 720,
        profile: defaultGifProfiles[1],
        durationLimit: 8.25,
        startOffset: 2,
      );
      expect(args, containsAllInOrder(['-t', '11.250', '-i', 'input.mp4', '-i', 'p.png']));
      expect(filter(args), contains('setpts=PTS-STARTPTS,trim=duration=8.250'));
      expect(args[args.indexOf('-loop') + 1], '0');
      expect(args.last, 'output.gif');
      final pass1 = gifPaletteArgs(input: 'i', palette: 'p.png', width: 2, height: 2, profile: defaultGifProfiles[0]);
      expect(pass1, isNot(contains('-t')));
      expect(pass1, containsAllInOrder(['-frames:v', '1', '-update', '1', 'p.png']));
    });

    test('截短时长的估算', () {
      final cap = gifDurationCap(60, gifSizeLimitBytes * 2);
      expect(cap, closeTo(27.6, 0.05));
      expect(gifDurationCap(0, 100), 1.0);
      expect(gifDurationCap(2, gifSizeLimitBytes * 100), 1.0);
    });

    test('进度区间单调递增', () {
      expect(gifProfileProgressBounds(1), (5, 78));
      expect(gifProfileProgressBounds(2), (78, 80));
      expect(gifProfileProgressBounds(8), (92, 95));
      var last = 95;
      for (var i = 0; i < 9; i++) {
        final (a, b) = gifFallbackProgressBounds(i, 9);
        expect(a, greaterThanOrEqualTo(last));
        expect(b, greaterThanOrEqualTo(a));
        expect(b, lessThanOrEqualTo(99));
        last = a;
      }
      expect(formatMegabytes(9876543), '9.88MB');
    });
  });
}

import 'dart:math';

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

MontageClip clip(String rel, double duration, {int? w = 1080, int? h = 1920, bool audio = true}) =>
    MontageClip(path: '/m/$rel', relativePath: rel, duration: duration, width: w, height: h, hasAudio: audio);

void main() {
  test('素材收集：第一层和一级子目录，按相对路径自然排序（移植 4.0 测试）', () {
    final picked = selectMontageFiles([
      'root.mp4',
      'ignore.txt',
      'A/clip10.mov',
      'A/clip2.mp4',
      'A/deep/nested.mp4',
      'B/clip1.avi',
      '.hidden.mp4',
      'B/a.webm',
      'C/录屏.m4v',
    ]);
    // 与分割一致，5.0 补上 webm、m4v 等格式。
    expect(picked, ['A/clip2.mp4', 'A/clip10.mov', 'B/a.webm', 'B/clip1.avi', 'C/录屏.m4v', 'root.mp4']);
  });

  group('可合成数量', () {
    test('总时长 ÷ 单条时长向下取整', () {
      expect(montageCount(95, 30), 3);
      expect(montageCount(29, 30), 0);
      expect(montageCount(60, 0), 0);
      expect(montageCount(59.9999999, 20), 3, reason: '抹平浮点误差');
      expect(montageCount(100, double.nan), 0);
      expect(montageCount(100, double.infinity), 0);
    });
  });

  group('成片规划', () {
    test('顺序模式：连续取素材，跨素材接续，零头不用', () {
      final plan = planMontage(
        [clip('b.mp4', 7), clip('a.mp4', 10), clip('c.mp4', 9)],
        8,
        order: MontageOrder.sequence,
      );
      // 总长 26 → 3 条，每条 8 秒；顺序 a(10) b(7) c(9)
      expect(plan, hasLength(3));
      expect(plan[0], [const MontagePiece(input: '/m/a.mp4', start: 0, duration: 8)]);
      expect(plan[1], [
        const MontagePiece(input: '/m/a.mp4', start: 8, duration: 2),
        const MontagePiece(input: '/m/b.mp4', start: 0, duration: 6),
      ]);
      expect(plan[2], [
        const MontagePiece(input: '/m/b.mp4', start: 6, duration: 1),
        const MontagePiece(input: '/m/c.mp4', start: 0, duration: 7),
      ]);
      for (final pieces in plan) {
        expect(pieces.fold<double>(0, (s, p) => s + p.duration), closeTo(8, 1e-9));
      }
    });

    test('乱序模式打乱的是素材文件，每条仍然取满', () {
      final clips = [for (var i = 1; i <= 6; i++) clip('c$i.mp4', 5)];
      final plan = planMontage(clips, 7, order: MontageOrder.random, random: Random(9));
      expect(plan, hasLength(4));
      final firstInputs = plan.expand((p) => p).map((p) => p.input).toSet().toList();
      expect(firstInputs, isNot(equals(clips.map((c) => c.path).toList())), reason: '顺序应被打乱');
      for (final pieces in plan) {
        expect(pieces.fold<double>(0, (s, p) => s + p.duration), closeTo(7, 1e-9));
      }
    });

    test('素材总时长不足一条时返回空', () {
      expect(planMontage([clip('a.mp4', 5)], 8), isEmpty);
    });

    test('素材零头不丢：200 个 1.008 秒、每条 1 秒 → 201 条，与界面显示一致（4.0 只出 200 条）', () {
      final clips = [for (var i = 0; i < 200; i++) clip('c$i.mp4', 1.008)];
      final plan = planMontage(clips, 1, order: MontageOrder.sequence);
      expect(plan, hasLength(montageCount(200 * 1.008, 1)));
      expect(plan, hasLength(201));
      for (final pieces in plan) {
        expect(pieces.fold<double>(0, (s, p) => s + p.duration), closeTo(1, 1e-6));
      }
    });

    test('片段记录素材是否有音轨', () {
      final plan = planMontage([clip('a.mp4', 5, audio: false)], 5, order: MontageOrder.sequence);
      expect(plan.single.single.hasAudio, isFalse);
    });
  });

  group('成片尺寸', () {
    test('取总时长最长的尺寸，奇数取偶', () {
      expect(
        montageResolution([
          clip('a', 20, w: 1920, h: 1080),
          clip('b', 3, w: 1081, h: 1921),
          clip('c', 3, w: 1080, h: 1920),
          clip('d', 3, w: 1080, h: 1920),
        ]),
        (1920, 1080),
        reason: '横屏 20 秒 > 竖屏 9 秒，尽管竖屏文件更多',
      );
    });

    test('并列时取排序靠前的（与读取完成的先后无关），都未知时竖屏 1080×1920', () {
      expect(montageResolution([clip('a', 5, w: 1920, h: 1080), clip('b', 5)]), (1920, 1080));
      expect(montageResolution([clip('b', 5), clip('a', 5, w: 1920, h: 1080)]), (1920, 1080));
      expect(montageResolution([clip('a', 1, w: null, h: null)]), (1080, 1920));
    });
  });

  group('FFmpeg 参数', () {
    const pieces = [
      MontagePiece(input: '/m/a.mp4', start: 8, duration: 2),
      MontagePiece(input: '/m/b.mov', start: 0, duration: 6, hasAudio: false),
    ];

    String graph(List<String> args) => args[args.indexOf('-filter_complex') + 1];

    test('一次命令完成截取、统一尺寸、拼接；先粗跳再按时间精确截取', () {
      final args = montageArgs(
        pieces: pieces,
        output: '/o/montage_1.mp4',
        width: 1080,
        height: 1920,
        encoder: H264Encoder.x264,
      );
      // a.mp4 从 8 秒起：粗跳到 5 秒，trim 3~5 秒；b.mov 从头开始不跳。
      expect(args, containsAllInOrder(['-ss', '5', '-t', '6', '-i', '/m/a.mp4', '-t', '7', '-i', '/m/b.mov']));
      final filter = graph(args);
      expect(filter, contains('[0:v]trim=start=2.75:end=5,setpts=PTS-3/TB,scale=trunc(iw*sar/2)*2:ih,setsar=1,'));
      expect(
        filter,
        contains('scale=1080:1920:force_original_aspect_ratio=decrease:force_divisible_by=2,pad=1080:1920'),
      );
      expect(filter, contains('setsar=1,tpad=stop_mode=clone:stop_duration=2,trim=end_frame=60'));
      expect(filter, contains('[0:a]atrim=start=3:end=5,asetpts=PTS-3/TB,aresample=async=1:first_pts=0'));
      expect(filter, contains('atrim=end_sample=88200'));
      expect(
        filter,
        contains('anullsrc=channel_layout=stereo:sample_rate=44100,atrim=end_sample=264600[a1]'),
        reason: '无音轨素材补静音',
      );
      expect(filter, contains('[v0][v1]concat=n=2:v=1:a=0[v]'));
      expect(filter, endsWith('[a0][a1]concat=n=2:v=0:a=1[a]'));
      expect(
        args,
        containsAllInOrder(['-map', '[v]', '-map', '[a]', '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '18']),
      );
      expect(args, containsAllInOrder(['-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', '/o/montage_1.mp4']));
    });

    test('每段帧数、采样数按整条的累计时间分配：25 段各 0.12 秒 → 正好 90 帧、132300 个采样', () {
      final many = [for (var i = 0; i < 25; i++) MontagePiece(input: '/m/$i.mp4', start: 0, duration: 0.12)];
      final filter = graph(montageArgs(pieces: many, output: 'o.mp4', width: 2, height: 2, encoder: H264Encoder.x264));
      int sum(RegExp re) => re.allMatches(filter).fold(0, (s, m) => s + int.parse(m.group(1)!));
      expect(sum(RegExp(r'trim=end_frame=(\d+)')), 90, reason: '4.0 每段各自取整，实测出 100 帧');
      expect(sum(RegExp(r'atrim=end_sample=(\d+)')), 132300);
    });

    test('分到 0 帧的极短片段只留声音，不进画面拼接', () {
      const tiny = [
        MontagePiece(input: '/m/a.mp4', start: 0, duration: 0.99),
        MontagePiece(input: '/m/b.mp4', start: 0, duration: 0.008),
        MontagePiece(input: '/m/c.mp4', start: 0, duration: 0.002),
      ];
      final filter = graph(montageArgs(pieces: tiny, output: 'o.mp4', width: 2, height: 2, encoder: H264Encoder.x264));
      // 0.99 秒累计到第 29.7 帧 → 取整 30 帧；后两段累计到 29.94、30 帧 → 各分到 0 帧。
      expect(filter, contains('[v0]concat=n=1:v=1:a=0[v]'));
      expect(filter, isNot(contains('[1:v]')));
      expect(filter, isNot(contains('[2:v]')));
      expect(filter, contains('[a0][a1][a2]concat=n=3:v=0:a=1[a]'));
    });

    test('画面晚开始的素材（WMV 0.046 秒）：截取时间加上偏移', () {
      const piece = [MontagePiece(input: '/m/w.wmv', start: 10, duration: 2, startOffset: 0.046)];
      final args = montageArgs(pieces: piece, output: 'o.mp4', width: 2, height: 2, encoder: H264Encoder.x264);
      expect(args, containsAllInOrder(['-ss', '7.046']));
      expect(graph(args), contains('[0:v]trim=start=2.75:end=5,setpts=PTS-3/TB'));
    });

    test('静音导出不带音频', () {
      final args = montageArgs(
        pieces: pieces,
        output: 'o.mp4',
        width: 1080,
        height: 1920,
        encoder: H264Encoder.x264,
        mute: true,
      );
      final filter = graph(args);
      expect(filter, isNot(contains('[a')));
      expect(filter, endsWith('[v0][v1]concat=n=2:v=1:a=0[v]'));
      expect(args, contains('-an'));
      expect(args, isNot(contains('[a]')));
    });

    test('硬件编码参数与分割一致', () {
      final args = montageArgs(
        pieces: pieces,
        output: 'o.mp4',
        width: 1080,
        height: 1920,
        encoder: H264Encoder.videoToolbox,
      );
      expect(args.join(' '), contains('-c:v h264_videotoolbox -b:v 5M'));
    });

    test('没有片段时报错', () {
      expect(
        () => montageArgs(pieces: const [], output: 'o.mp4', width: 2, height: 2, encoder: H264Encoder.x264),
        throwsArgumentError,
      );
    });
  });

  test('目录名与文件名', () {
    expect(montageFolderName(DateTime(2026, 11, 29, 18, 3, 5)), '合成结果_20261129180305');
    expect(montageFileName(3), 'montage_3.mp4');
  });
}

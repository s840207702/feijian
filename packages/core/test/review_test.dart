import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

import 'native_path.dart';

/// 日志片段照真实 FFmpeg 8 的输出写（2026-12-12 拿 5 条真实视频跑出来的）。
const _soundLog = '''
[Parsed_silencedetect_1 @ 0x1] silence_start: 0
[Parsed_silencedetect_1 @ 0x1] silence_end: 1.408812 | silence_duration: 1.408812
[Parsed_silencedetect_1 @ 0x1] silence_start: 3.2
[Parsed_silencedetect_1 @ 0x1] silence_end: 3.65 | silence_duration: 0.45
[Parsed_silencedetect_1 @ 0x1] silence_start: 3.652
[Parsed_silencedetect_1 @ 0x1] silence_end: 6.307708 | silence_duration: 2.655
[Parsed_silencedetect_1 @ 0x1] silence_start: 58.3
[Parsed_ebur128_0 @ 0x2] Summary:

  Integrated loudness:
    I:          -9.7 LUFS
    Threshold: -19.9 LUFS

  Loudness range:
    LRA:         3.0 LU
    Threshold: -29.8 LUFS
    LRA low:   -11.9 LUFS
    LRA high:   -8.9 LUFS

  True peak:
    Peak:        0.2 dBFS
''';

ReviewMedia _media({
  double duration = 60,
  int w = 1080,
  int h = 1920,
  int? rate = 8000000,
  String? transfer,
  Map<String, String> tags = const {},
  bool audio = true,
}) => ReviewMedia(
  duration: duration,
  hasVideo: true,
  hasAudio: audio,
  width: w,
  height: h,
  fps: 30,
  videoBitRate: rate,
  videoCodec: 'h264',
  colorTransfer: transfer,
  tags: tags,
);

void main() {
  group('读检查日志', () {
    test('响度、峰值、没声音的段（挨着的连起来，结尾没写结束的到最后）', () {
      final s = parseReviewSound(_soundLog, duration: 60);
      expect(s.loudness, -9.7);
      expect(s.range, 3.0);
      expect(s.truePeak, 0.2);
      expect(s.silences.length, 3);
      expect(s.silences[0], (0.0, 1.408812));
      expect(s.silences[1], (3.2, 6.307708));
      expect(s.silences[2], (58.3, 60.0));
    });

    test('完全没声音时没有响度', () {
      const log = 'Summary:\n    I:         -70.0 LUFS\n    LRA:         0.0 LU\n    Peak:       -inf dBFS\n';
      final s = parseReviewSound(log, duration: 10);
      expect(s.loudness, isNull);
      expect(s.truePeak, isNull);
    });

    test('结尾那段的黑屏、定格加回起点，一直定到最后的算到最后', () {
      const log = '''
[blackdetect @ 0x1] black_start:11.766667 black_end:11.966667 black_duration:0.2
[freezedetect @ 0x2] lavfi.freezedetect.freeze_start: 2.0
[freezedetect @ 0x2] lavfi.freezedetect.freeze_duration: 1.6
[freezedetect @ 0x2] lavfi.freezedetect.freeze_end: 3.6
[freezedetect @ 0x2] lavfi.freezedetect.freeze_start: 9.5
''';
      final s = parseReviewPicture(log, offset: 275, end: 287);
      expect(s.blacks.single.$1, closeTo(286.766667, 1e-6));
      expect(s.freezes.length, 2);
      expect(s.freezes[0], (277.0, 278.6));
      expect(s.freezes[1], (284.5, 287.0));
    });
  });

  group('定出问题', () {
    test('声音太响：修，调到 -16', () {
      final issues = reviewIssues(_media(), sound: const ReviewSignals(loudness: -9.7, range: 3, truePeak: -0.9));
      final loud = issues.singleWhere((i) => i.kind == ReviewKind.loud);
      expect(loud.fixable, isTrue);
      expect(loud.gain, closeTo(-6.3, 1e-9));
    });

    test('声音偏小、爆音、忽大忽小', () {
      expect(
        reviewIssues(_media(), sound: const ReviewSignals(loudness: -19.9, range: 7, truePeak: -2)).first.kind,
        ReviewKind.quiet,
      );
      expect(
        reviewIssues(_media(), sound: const ReviewSignals(loudness: -15.5, range: 5, truePeak: 0.2)).first.kind,
        ReviewKind.peak,
      );
      expect(
        reviewIssues(_media(), sound: const ReviewSignals(loudness: -15.5, range: 18, truePeak: -3)).first.kind,
        ReviewKind.uneven,
      );
      // 正常的：-16、峰值 -1 不报。
      expect(reviewIssues(_media(), sound: const ReviewSignals(loudness: -16, range: 5, truePeak: -1)).clean, isTrue);
    });

    test('没有声音：要你看', () {
      final none = reviewIssues(_media(audio: false));
      expect(none.single.kind, ReviewKind.noSound);
      expect(none.single.level, ReviewLevel.look);
      expect(reviewIssues(_media()).single.kind, ReviewKind.noSound);
    });

    test('开头没声音、前几秒的长停顿：剪掉，两边留一点', () {
      final sound = parseReviewSound(_soundLog, duration: 60);
      final issues = reviewIssues(_media(), sound: sound);
      final head = issues.singleWhere((i) => i.kind == ReviewKind.headSilence);
      expect(head.cut!.$2, closeTo(1.258812, 1e-6));
      final pause = issues.singleWhere((i) => i.kind == ReviewKind.earlyPause);
      expect(pause.cut!.$1, closeTo(3.35, 1e-9));
      expect(pause.cut!.$2, closeTo(6.157708, 1e-6));
      // 结尾只是没声音（画面还在动）不报。
      expect(issues.where((i) => i.kind == ReviewKind.tailFreeze || i.kind == ReviewKind.tailBlack), isEmpty);
    });

    test('开头黑屏把没声音那段也剪了时，不再报开头没声音', () {
      final issues = reviewIssues(
        _media(),
        sound: const ReviewSignals(loudness: -16, silences: [(0, 1.0)]),
        head: const ReviewSignals(blacks: [(0, 1.2)]),
      );
      expect(issues.map((i) => i.kind), [ReviewKind.headBlack]);
    });

    test('结尾黑屏剪掉；结尾定住但还在说话不剪', () {
      final black = reviewIssues(
        _media(duration: 287),
        sound: const ReviewSignals(loudness: -16),
        tail: const ReviewSignals(blacks: [(286.77, 287)]),
      );
      expect(black.single.kind, ReviewKind.tailBlack);
      expect(black.single.cut, (286.77, 287.0));
      final talking = reviewIssues(
        _media(duration: 287),
        sound: const ReviewSignals(loudness: -16),
        tail: const ReviewSignals(freezes: [(280, 287)]),
      );
      expect(talking.clean, isTrue);
      final dead = reviewIssues(
        _media(duration: 287),
        sound: const ReviewSignals(loudness: -16, silences: [(280.1, 287)]),
        tail: const ReviewSignals(freezes: [(280, 287)]),
      );
      expect(dead.single.kind, ReviewKind.tailFreeze);
    });

    test('抖音编号、拍摄地点、HDR：修', () {
      final issues = reviewIssues(
        _media(
          transfer: 'arib-std-b67',
          tags: {
            'comment': 'vid:v0200fg10000dboi2onog65uu06p7li0',
            'com.apple.quicktime.location.ISO6709': '+31.2304+121.4737+005.000/',
            'com.apple.quicktime.location.accuracy.horizontal': '4.7',
          },
        ),
        sound: const ReviewSignals(loudness: -16),
      );
      expect(issues.map((i) => i.kind), [ReviewKind.platformMark, ReviewKind.location, ReviewKind.hdr]);
      expect(issues.first.title, '带着抖音的视频编号');
      expect(issues.every((i) => i.fixable), isTrue);
    });

    test('画质偏低、横屏', () {
      final issues = reviewIssues(_media(w: 1280, h: 720, rate: 536883), sound: const ReviewSignals(loudness: -16));
      expect(issues.map((i) => i.kind), [ReviewKind.lowQuality, ReviewKind.landscape]);
      expect(issues.first.detail, startsWith('1280×720 · 0.5 Mbps'));
      expect(issues.last.level, ReviewLevel.info);
      // H.265 码率低一些也不算低；1080p 8 Mbps 不算低。
      expect(
        reviewLowQuality(
          const ReviewMedia(
            duration: 1,
            hasVideo: true,
            hasAudio: true,
            width: 1080,
            height: 1920,
            videoBitRate: 2000000,
            videoCodec: 'hevc',
          ),
        ),
        isNull,
      );
      expect(reviewLowQuality(_media()), isNull);
      expect(reviewLowQuality(_media(w: 480, h: 854)), contains('尺寸太小'));
    });
  });

  group('口播里的敏感说法', () {
    test('极限用语、效果承诺、粗口；一句里几种分别报', () {
      final hits = findReviewWords([
        (1.1, '最好用的提词器软件，'),
        (12.8, '用它至少提高 50% 以上的效率。'),
        (140.7, '绝对是性价比最高的工具之一，'),
        (138.3, '利益捆绑的关系最他妈牢固。'),
      ]);
      expect(hits.map((h) => (h.at, h.kind, h.word)), [
        (1.1, ReviewWordKind.extreme, '最好'),
        (12.8, ReviewWordKind.promise, '提高 50% 以上'),
        (140.7, ReviewWordKind.extreme, '绝对'),
        (138.3, ReviewWordKind.swear, '他妈'),
      ]);
      expect(hits.first.sentence, '最好用的提词器软件，');
    });

    test('常见说法不误报：操作、实操、第一步、最好是、之一', () {
      final hits = findReviewWords([
        (1, '它能直接操作，'),
        (2, '和实操经验。'),
        (3, '发布上线只是第一步，'),
        (4, '最好是先拍一条试试'),
        (5, '这是我常用的工具之一'),
        (6, '第一句说什么用什么结构'),
      ]);
      expect(hits, isEmpty);
    });

    test('点过“不算”的词不再报', () {
      expect(findReviewWords([(1, '最好用的提词器')], ignored: {'最好'}), isEmpty);
      expect(findReviewWords([(1, '加 V X 领资料')]).single.word, '加 V');
    });

    test('有敏感说法时是“要你看”', () {
      final hits = findReviewWords([(1, '最好用的提词器')]);
      final issues = reviewIssues(_media(), sound: const ReviewSignals(loudness: -16), hits: hits);
      expect(issues.single.kind, ReviewKind.words);
      expect(issues.single.level, ReviewLevel.look);
      expect(issues.single.title, '口播里 1 处敏感说法');
    });
  });

  group('修', () {
    test('只清编号：画面声音原样拷，去掉说明信息，没有滤镜', () {
      final m = _media(tags: {'comment': 'vid:v0200fg10000dboi2onog65uu06p7li0'});
      final issues = reviewIssues(m, sound: const ReviewSignals(loudness: -16));
      final fix = ReviewFix('/in/a.mp4', m, issues, sourceCodec: 'h264');
      expect(fix.filterScript(), isNull);
      final args = fix.args('/out/a_审过.mp4');
      expect(args.join(' '), contains('-map 0:v:0 -map 0:a:0 -c:v copy -c:a copy -map_metadata -1'));
    });

    test('声音太响：画面原样拷，声音调小再限幅', () {
      final m = _media();
      final issues = reviewIssues(m, sound: const ReviewSignals(loudness: -9.7, truePeak: -0.9));
      final fix = ReviewFix('/in/a.mov', m, issues, sourceCodec: 'h264');
      expect(
        fix.filterScript(),
        '[0:a:0]volume=-6.30dB,alimiter=limit=0.841:attack=5:release=60:level=false:latency=true[aout]',
      );
      final args = fix.args('/out/a_审过.mov', script: '/tmp/s.txt').join(' ');
      expect(args, contains('-map 0:v:0 -map [aout] -c:v copy -c:a aac'));
      expect(args, contains('-map_metadata 0'));
    });

    test('剪开头：一段，画面声音都重新编码', () {
      final m = _media(duration: 15);
      final fix = ReviewFix('/in/a.mp4', m, [
        const ReviewIssue(kind: ReviewKind.headSilence, level: ReviewLevel.fix, title: '', cut: (0, 1.25)),
      ]);
      expect(fix.keep, [(1.25, 15.0)]);
      expect(fix.duration, closeTo(13.75, 1e-9));
      expect(
        fix.filterScript(),
        '[0:v:0]trim=start=1.250:end=15.000,setpts=PTS-STARTPTS,format=yuv420p[vout];\n'
        '[0:a:0]atrim=start=1.250:end=15.000,asetpts=PTS-STARTPTS[aout]',
      );
      expect(fix.args('/o.mp4', script: '/s').join(' '), contains('-map [vout] -map [aout] -c:v libx264'));
    });

    test('剪开头和前几秒的停顿、再调音量：几段接起来', () {
      final m = _media(duration: 15);
      final fix = ReviewFix('/in/a.mp4', m, [
        const ReviewIssue(kind: ReviewKind.headSilence, level: ReviewLevel.fix, title: '', cut: (0, 1)),
        const ReviewIssue(kind: ReviewKind.earlyPause, level: ReviewLevel.fix, title: '', cut: (3, 6)),
        const ReviewIssue(kind: ReviewKind.quiet, level: ReviewLevel.fix, title: '', gain: 3.9),
        const ReviewIssue(kind: ReviewKind.words, level: ReviewLevel.look, title: ''),
      ]);
      expect(fix.keep, [(1.0, 3.0), (6.0, 15.0)]);
      final s = fix.filterScript()!;
      expect(s, contains('[v0][a0][v1][a1]concat=n=2:v=1:a=1[vc][ac];'));
      expect(s, contains('[ac]volume=3.90dB,alimiter'));
      expect(s, contains('[vc]format=yuv420p[vout]'));
    });

    test('HDR：画面转成普通画面', () {
      final m = _media(transfer: 'arib-std-b67');
      final issues = reviewIssues(m, sound: const ReviewSignals(loudness: -16));
      final s = ReviewFix('/in/a.mov', m, issues).filterScript()!;
      expect(s, startsWith('[0:v:0]crop='));
      expect(s, contains('tonemap'));
    });

    test('MKV 存成 MP4：画面能拷就拷，声音重编码', () {
      final m = _media(tags: {'comment': 'vid:v0200fg10000dboi2onog65uu06p7li0'});
      final issues = reviewIssues(m, sound: const ReviewSignals(loudness: -16));
      final h264 = ReviewFix('/in/a.mkv', m, issues, sourceCodec: 'h264');
      expect(h264.encodeVideo, isFalse);
      expect(h264.encodeAudio, isTrue);
      final vp8 = ReviewFix('/in/a.mkv', m, issues, sourceCodec: 'vp8');
      expect(vp8.encodeVideo, isTrue);
    });
  });

  group('成品', () {
    test('名字_审过，重名加序号；认得出成品', () {
      final taken = {native('/o/a_审过.mp4')};
      expect(reviewOutputPath(native('/i/a.mp4'), native('/o'), taken: taken.contains), native('/o/a_审过_1.mp4'));
      expect(reviewOutputPath(native('/i/b.mkv'), native('/o'), taken: taken.contains), native('/o/b_审过.mp4'));
      expect(isReviewOutput(native('/o/a_审过.mp4')), isTrue);
      expect(isReviewOutput(native('/o/a_审过_3.mov')), isTrue);
      expect(isReviewOutput(native('/o/审过的素材.mp4')), isFalse);
    });
  });
}

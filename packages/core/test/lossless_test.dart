import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

void main() {
  group('在关键帧上随机规划', () {
    List<double> grid(double step, double total) => [for (var t = 0.0; t < total; t += step) t];

    void expectCovers(List<Segment> segs, double total) {
      expect(segs.first.start, 0);
      expect(segs.last.end, total);
      for (var i = 0; i + 1 < segs.length; i++) {
        expect(segs[i].end, segs[i + 1].start, reason: '首尾相接');
      }
    }

    test('关键帧 1 秒一个：每段都在 3~6 秒内、切在关键帧上，多次随机长度各不相同', () {
      final lengths = <double>{};
      for (var seed = 0; seed < 50; seed++) {
        final segs = randomKeyframeSegments(keyframes: grid(1, 60), total: 60, min: 3, max: 6, rng: math.Random(seed))!;
        expectCovers(segs, 60);
        for (final s in segs) {
          expect(s.duration, inInclusiveRange(3, 6), reason: '$segs');
          expect(s.start % 1, 0, reason: '切在关键帧上');
          lengths.add(s.duration);
        }
      }
      expect(lengths, containsAll([3.0, 4.0, 5.0, 6.0]), reason: '每段各自随机，不是一样长');
    });

    test('关键帧 2 秒一个、要求 3~6 秒（这份试用素材）：可以快切，每段 4 或 6 秒', () {
      for (var seed = 0; seed < 50; seed++) {
        final segs = randomKeyframeSegments(
          keyframes: grid(2, 180),
          total: 180,
          min: 3,
          max: 6,
          rng: math.Random(seed),
        );
        expect(segs, isNotNull, reason: 'seed $seed');
        expectCovers(segs!, 180);
        for (final s in segs) {
          expect(s.duration, anyOf(4, 6));
        }
      }
    });

    test('关键帧 10 秒一个（录屏常见）而要求 3~6 秒：返回 null，改回重新编码', () {
      expect(randomKeyframeSegments(keyframes: grid(10, 60), total: 60, min: 3, max: 6, rng: math.Random(2)), isNull);
    });

    test('片尾不短于最短时长；结尾不在关键帧上也行', () {
      for (var seed = 0; seed < 50; seed++) {
        final segs = randomKeyframeSegments(
          keyframes: grid(1, 12.2),
          total: 12.2,
          min: 4,
          max: 5,
          rng: math.Random(seed),
        )!;
        expectCovers(segs, 12.2);
        expect(segs.last.duration, greaterThanOrEqualTo(4 - 1e-9));
      }
    });

    test('只有一个关键帧：视频不超过上限时整段一段，超过时返回 null', () {
      expect(randomKeyframeSegments(keyframes: [0], total: 10, min: 4, max: 6, rng: math.Random(1)), isNull);
      expect(
        randomKeyframeSegments(keyframes: [0], total: 5, min: 4, max: 6, rng: math.Random(1))!.single,
        const Segment(0, 5),
      );
    });

    test('视频比最短时长还短：返回 null，与重新编码路径一致（跳过）', () {
      expect(randomKeyframeSegments(keyframes: grid(1, 4), total: 4, min: 5, max: 10, rng: math.Random(1)), isNull);
    });
  });

  group('拷贝参数', () {
    test('起点晚 1 毫秒；按帧数截视频、按时长截音频；画面拷贝、声音重新编码；最后一段不限', () {
      final args = copySubclipArgs(
        input: 'in.mov',
        segment: const Segment(4, 8),
        output: 'o.mp4',
        hasAudio: true,
        frames: 100,
      );
      expect(args, containsAllInOrder(['-ss', '4.001', '-i', 'in.mov', '-frames:v', '100', '-t', '3.998']));
      expect(args, containsAllInOrder(['-map', '0:v:0', '-map', '0:a:0', '-c:v', 'copy', '-c:a', 'aac']));
      final first = copySubclipArgs(
        input: 'in.mov',
        segment: const Segment(0, 4),
        output: 'o.mp4',
        hasAudio: true,
        frames: 100,
      );
      expect(first, isNot(contains('-ss')), reason: '第一段从头开始，不跳过开头的声音');
      expect(first, containsAllInOrder(['-frames:v', '100', '-t', '3.999']));
      final last = copySubclipArgs(
        input: 'in.mp4',
        segment: const Segment(8, 10),
        output: 'o.mp4',
        hasAudio: false,
        frames: null,
      );
      expect(last, isNot(contains('-t')));
      expect(last, isNot(contains('-frames:v')));
      expect(last, isNot(contains('0:a:0')));
      expect(last, isNot(contains('-c:a')));
    });

    test('只有 H.264 走无损快切（HEVC 开放 GOP 会丢帧）', () {
      expect(canLosslessCut(videoCodec: 'h264'), isTrue);
      expect(canLosslessCut(videoCodec: 'hevc'), isFalse);
      expect(canLosslessCut(videoCodec: 'wmv2'), isFalse);
      expect(canLosslessCut(videoCodec: null), isFalse);
    });
  });
}

import 'dart:math';
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

MontageClip clip(String name, double seconds, {int w = 1080, int h = 1920}) =>
    MontageClip(path: '/m/$name', relativePath: name, duration: seconds, width: w, height: h);

MontageSource whole(String name, double seconds) => MontageSource(clip(name, seconds), [Segment(0, seconds)]);

int us(double s) => (s * 1e6).round();

void main() {
  group('能用的范围', () {
    test('没检测到镜头：整个素材是一段，头尾不让', () {
      expect(usableRanges(duration: 10), [const Segment(0, 10)]);
    });

    test('镜头切换点两边各让出一点，素材自己的头尾不让', () {
      final r = usableRanges(duration: 10, shots: const [Segment(0, 4), Segment(4, 10)]);
      expect(r.length, 2);
      expect(r[0].start, 0);
      expect(r[0].end, closeTo(3.9, 1e-9));
      expect(r[1].start, closeTo(4.1, 1e-9));
      expect(r[1].end, 10);
    });

    test('去掉黑场和静止画面，太短的镜头不要', () {
      final r = usableRanges(
        duration: 20,
        shots: const [Segment(0, 8), Segment(8, 8.5), Segment(8.5, 20)],
        waste: const [Segment(0, 1), Segment(12, 15)],
      );
      expect(r.map((s) => (s.start.toStringAsFixed(1), s.end.toStringAsFixed(1))).toList(), [
        ('1.0', '7.9'),
        ('8.6', '12.0'),
        ('15.0', '20.0'),
      ]);
    });

    test('废片段正好压在切换点上：切换点两边照样让够', () {
      final r = usableRanges(
        duration: 20,
        shots: const [Segment(0, 10), Segment(10, 20)],
        waste: const [Segment(9.5, 10.02)],
      );
      expect(r.first.end, closeTo(9.5, 1e-9));
      expect(r.last.start, closeTo(10.1, 1e-9), reason: '10.02～10.1 这一截是切换瞬间，不能用');
    });

    test('正好够长的范围不因为浮点误差被丢掉', () {
      expect(usableRanges(duration: 10, waste: const [Segment(0, 2.0), Segment(2.8, 10)]), hasLength(1));
    });

    test('shotsFromCuts：每个切点都算，不合并挨得近的', () {
      expect(shotsFromCuts(const [3.0, 4.2, 4.2, 30], 10), const [
        Segment(0, 3.0),
        Segment(3.0, 4.2),
        Segment(4.2, 10),
      ]);
      expect(shotsFromCuts(const [], 10), const [Segment(0, 10)]);
    });

    test('subtractRanges：重叠、越界的区间', () {
      expect(subtractRanges(const Segment(0, 10), const [Segment(-1, 2), Segment(1, 3), Segment(9, 12)]), [
        const Segment(3, 9),
      ]);
      expect(subtractRanges(const Segment(0, 10), const [Segment(0, 10)]), isEmpty);
    });
  });

  group('穿插规划', () {
    final sources = [whole('a.mp4', 60), whole('b.mp4', 60), whole('c.mp4', 60)];

    test('每条正好是单条时长，同一段画面只用一次', () {
      for (final pace in MontagePace.values) {
        final plan = planSmartMontage(sources, 15, pace: pace, random: Random(7));
        expect(plan, isNotEmpty);
        final used = <String, List<(int, int)>>{};
        for (final pieces in plan) {
          expect(pieces.fold<int>(0, (s, p) => s + us(p.duration)), us(15), reason: pace.label);
          for (final p in pieces) {
            used.putIfAbsent(p.input, () => []).add((us(p.start), us(p.start) + us(p.duration)));
          }
        }
        for (final ranges in used.values) {
          ranges.sort((a, b) => a.$1.compareTo(b.$1));
          for (var i = 1; i < ranges.length; i++) {
            expect(ranges[i].$1, greaterThanOrEqualTo(ranges[i - 1].$2), reason: '画面重复了');
          }
        }
      }
    });

    test('相邻两段来自不同素材', () {
      final plan = planSmartMontage(sources, 20, random: Random(3));
      var same = 0, pairs = 0;
      for (final pieces in plan) {
        for (var i = 1; i < pieces.length; i++) {
          pairs++;
          if (pieces[i].input == pieces[i - 1].input) same++;
        }
      }
      expect(pairs, greaterThan(10));
      // 快用完时可能只剩一个素材有料，允许极少数相邻。
      expect(same / pairs, lessThan(0.1));
    });

    test('素材加起来超过 72 分钟也能规划（抽签不溢出）', () {
      final big = [for (var i = 0; i < 30; i++) whole('v$i.mp4', 180)];
      final plan = planSmartMontage(big, 30, random: Random(1), maxCount: 5);
      expect(plan.length, 5);
    });

    test('任何组合下，每段都不短于 0.4 秒（没有一闪而过的碎片）', () {
      for (var seed = 0; seed < 60; seed++) {
        final rnd = Random(seed);
        final src = [
          for (var i = 0; i < 2 + rnd.nextInt(5); i++)
            MontageSource(clip('s$i.mp4', 200), [
              for (var k = 0; k < 1 + rnd.nextInt(8); k++) Segment(k * 20.0, k * 20.0 + 0.8 + rnd.nextDouble() * 9),
            ]),
        ];
        final target = 3 + rnd.nextDouble() * 20;
        for (final pace in MontagePace.values) {
          for (final pieces in planSmartMontage(src, target, pace: pace, random: Random(seed))) {
            expect(pieces.fold<int>(0, (s, p) => s + us(p.duration)), us(target));
            for (final p in pieces) {
              expect(p.duration, greaterThanOrEqualTo(0.4 - 1e-6), reason: 'seed=$seed ${pace.label} $pieces');
            }
          }
        }
      }
    });

    test('快切素材（每个镜头不到节奏下限）也能用', () {
      final quick = [
        for (var i = 0; i < 3; i++)
          MontageSource(clip('q$i.mp4', 40), [for (var k = 0; k < 10; k++) Segment(k * 2.0, k * 2.0 + 1.6)]),
      ];
      final plan = planSmartMontage(quick, 10, pace: MontagePace.slow, random: Random(4));
      expect(plan.length, greaterThanOrEqualTo(3));
    });

    test('单条时长不是有限正数：不出片也不报错', () {
      expect(planSmartMontage(sources, double.nan), isEmpty);
      expect(planSmartMontage(sources, double.infinity), isEmpty);
      expect(planSmartMontage(sources, -1), isEmpty);
    });

    test('每段长度在节奏范围内（最后一段可以短一些）', () {
      final plan = planSmartMontage(sources, 30, pace: MontagePace.medium, random: Random(11));
      for (final pieces in plan) {
        for (final (i, p) in pieces.indexed) {
          expect(p.duration, lessThanOrEqualTo(MontagePace.medium.maxSeconds * 1.25 + 1e-6));
          if (i < pieces.length - 1) expect(p.duration, greaterThanOrEqualTo(kMontageMinPiece - 1e-6));
        }
      }
    });

    test('素材用掉大半：条数接近 总时长 ÷ 单条时长', () {
      final plan = planSmartMontage(sources, 15, random: Random(1));
      expect(plan.length, inInclusiveRange(10, 12));
      expect(smartMontageCount(sources, 15), 12);
    });

    test('只取能用的范围里的画面', () {
      final s = [
        MontageSource(clip('a.mp4', 100), const [Segment(10, 20), Segment(50, 60)]),
        MontageSource(clip('b.mp4', 100), const [Segment(0, 15)]),
      ];
      final plan = planSmartMontage(s, 8, random: Random(5));
      expect(plan, isNotEmpty);
      for (final p in plan.expand((x) => x)) {
        final ok = p.input.endsWith('a.mp4')
            ? (p.start >= 10 - 1e-6 && p.start + p.duration <= 20 + 1e-6) ||
                  (p.start >= 50 - 1e-6 && p.start + p.duration <= 60 + 1e-6)
            : p.start + p.duration <= 15 + 1e-6;
        expect(ok, isTrue, reason: '$p');
      }
    });

    test('只有一个素材也能出，且不是从头连着往后取', () {
      final plan = planSmartMontage([whole('a.mp4', 120)], 12, random: Random(2));
      expect(plan.length, greaterThanOrEqualTo(8));
      final first = plan.first;
      var contiguous = 0;
      for (var i = 1; i < first.length; i++) {
        if (us(first[i].start) == us(first[i - 1].start) + us(first[i - 1].duration)) contiguous++;
      }
      expect(contiguous, 0);
    });

    test('不够一条、单条时长很短、限制条数', () {
      expect(planSmartMontage([whole('a.mp4', 5)], 10, random: Random(1)), isEmpty);
      expect(planSmartMontage(const [], 10), isEmpty);
      final short = planSmartMontage(sources, 1, pace: MontagePace.slow, random: Random(1));
      expect(short, isNotEmpty);
      expect(short.every((x) => x.fold<int>(0, (s, p) => s + us(p.duration)) == us(1)), isTrue);
      expect(planSmartMontage(sources, 10, random: Random(1), maxCount: 3).length, 3);
    });

    test('同一个随机种子结果一样', () {
      expect(planSmartMontage(sources, 15, random: Random(9)), planSmartMontage(sources, 15, random: Random(9)));
    });
  });

  group('黑场和静止画面', () {
    Uint8List frame(int w, int h, int Function(int i) luma) {
      final f = Uint8List(w * h * 3);
      for (var i = 0; i < w * h; i++) {
        final v = luma(i);
        f[i * 3] = v;
        f[i * 3 + 1] = v;
        f[i * 3 + 2] = v;
      }
      return f;
    }

    test('黑场、定格、正常画面', () {
      const w = 16, h = 16;
      final d = WasteDetector(width: w, height: h, fps: 10);
      final rnd = Random(1);
      // 0～2 秒：正常（每帧都在变）
      for (var i = 0; i < 20; i++) {
        d.addFrame(frame(w, h, (_) => 60 + rnd.nextInt(120)));
      }
      // 2～3 秒：黑场
      for (var i = 0; i < 10; i++) {
        d.addFrame(frame(w, h, (_) => 2));
      }
      // 3～4 秒：正常
      for (var i = 0; i < 10; i++) {
        d.addFrame(frame(w, h, (_) => 60 + rnd.nextInt(120)));
      }
      // 4～7.5 秒：定格
      final still = frame(w, h, (i) => 40 + i % 100);
      for (var i = 0; i < 35; i++) {
        d.addFrame(still);
      }
      // 7.5～8.5 秒：正常
      for (var i = 0; i < 10; i++) {
        d.addFrame(frame(w, h, (_) => 60 + rnd.nextInt(120)));
      }
      final waste = d.finish();
      expect(waste.length, 2);
      expect(waste[0].start, closeTo(2.0, 0.11));
      expect(waste[0].end, closeTo(3.0, 0.11));
      expect(waste[1].start, closeTo(4.0, 0.11));
      expect(waste[1].end, closeTo(7.5, 0.11));
    });

    test('一两帧黑、不到 3 秒的定格不算', () {
      const w = 8, h = 8;
      final d = WasteDetector(width: w, height: h, fps: 10);
      final rnd = Random(2);
      Uint8List normal() => frame(w, h, (_) => 60 + rnd.nextInt(120));
      for (var i = 0; i < 10; i++) {
        d.addFrame(normal());
      }
      d.addFrame(frame(w, h, (_) => 0));
      d.addFrame(frame(w, h, (_) => 0));
      for (var i = 0; i < 5; i++) {
        d.addFrame(normal());
      }
      final still = normal();
      for (var i = 0; i < 25; i++) {
        d.addFrame(still);
      }
      d.addFrame(normal());
      expect(d.finish(), isEmpty);
    });

    test('画面里有一小块在动（角落人像、鼠标）不算定格；黑底上有字不算黑场', () {
      const w = 64, h = 36;
      final d = WasteDetector(width: w, height: h, fps: 10);
      // 5 秒：整幅不动，只有右下角 6×6 的一块每帧在变（占 1.5%）。
      for (var f = 0; f < 50; f++) {
        d.addFrame(frame(w, h, (i) => (i % w >= 58 && i ~/ w >= 30) ? 80 + (f * 37 + i) % 90 : 120));
      }
      // 5 秒：黑底，中间一行白字（占 2.8%），字在变（滚动字幕）。
      for (var f = 0; f < 50; f++) {
        d.addFrame(frame(w, h, (i) => i ~/ w == 18 ? ((i + f) % 3 == 0 ? 235 : 0) : 0));
      }
      expect(d.finish(), isEmpty);
    });
  });

  group('模糊背景', () {
    List<String> args(MontagePiece p, {bool blur = true}) => montageArgs(
      pieces: [p],
      output: '/o.mp4',
      width: 1080,
      height: 1920,
      encoder: H264Encoder.x264,
      blurFill: blur,
    );
    String filter(List<String> a) => a[a.indexOf('-filter_complex') + 1];

    test('比例一样：直接缩放，不垫背景也不加黑边', () {
      final f = filter(args(const MontagePiece(input: '/a.mp4', start: 0, duration: 2, width: 720, height: 1280)));
      expect(f, contains('scale=1080:1920,setsar=1'));
      expect(f, isNot(contains('gblur')));
      expect(f, isNot(contains(',pad=')));
    });

    test('比例不同：垫模糊背景；关掉就是黑边', () {
      const p = MontagePiece(input: '/a.mp4', start: 0, duration: 2, width: 1920, height: 1080);
      final blur = filter(args(p));
      expect(blur, contains('gblur'));
      expect(blur, contains('overlay=(W-w)/2:(H-h)/2'));
      expect(blur, contains('[fg0]scale=1080:608[fgs0]'), reason: '前景尺寸是偶数');
      expect(blur, isNot(contains(',pad=')));
      final black = filter(args(p, blur: false));
      expect(black, contains('pad=1080:1920'));
      expect(black, isNot(contains('gblur')));
    });

    test('极窄的画面不会缩成 0 宽', () {
      final f = filter(
        montageArgs(
          pieces: const [MontagePiece(input: '/a.mp4', start: 0, duration: 2, width: 2, height: 1920)],
          output: '/o.mp4',
          width: 640,
          height: 360,
          encoder: H264Encoder.x264,
          blurFill: true,
        ),
      );
      expect(f, contains('[fg0]scale=2:360[fgs0]'));
    });

    test('不知道素材尺寸：按比例可能不同处理', () {
      expect(filter(args(const MontagePiece(input: '/a.mp4', start: 0, duration: 2))), contains('gblur'));
    });
  });
}

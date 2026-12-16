import 'dart:math';

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

void main() {
  group('按时长随机分段', () {
    test('有可行切法时，每一段（包括最后一段）都在区间内，总长不变（多次随机）', () {
      final rng = Random(42);
      for (var run = 0; run < 500; run++) {
        final min = 1 + rng.nextInt(8).toDouble();
        final max = min + rng.nextInt(8);
        final total = min + rng.nextDouble() * 300;
        final durations = randomDurations(total, min, max, rng);
        expect(durations.fold<double>(0, (a, b) => a + b), closeTo(total, 1e-6));
        final n = durations.length;
        final feasible = n * min <= total + 1e-6 && total <= n * max + 1e-6;
        if (feasible) {
          for (final d in durations) {
            expect(d, inInclusiveRange(min - 1e-6, max + 1e-6), reason: '$total 秒，$min~$max：$durations');
          }
        }
      }
    });

    test('每段各自随机（与 4.0 相同），不是整批一样长', () {
      final d = randomDurations(180, 3, 6, Random(5));
      final spread = d.reduce(max) - d.reduce(min);
      expect(spread, greaterThan(2), reason: '$d');
      final avg = 180 / d.length;
      expect(avg, inInclusiveRange(3.8, 5.2), reason: '平均长度接近区间中间');
    });

    test('12 秒、4~5 秒：一定切成三段（4.0 可能切出 4.2 + 7.8）', () {
      for (var seed = 0; seed < 50; seed++) {
        final d = randomDurations(12, 4, 5, Random(seed));
        expect(d, hasLength(3));
        for (final x in d) {
          expect(x, inInclusiveRange(4 - 1e-9, 5 + 1e-9));
        }
      }
    });

    test('没有可行切法时均分，取超出区间最少的段数', () {
      // 11 秒、6~10：一段 11（超 1 秒）或两段 5.5（短 0.5 秒）→ 两段。
      expect(randomDurations(11, 6, 10, Random(1)), [5.5, 5.5]);
      // 9 秒、5~6：一段 9（超 3 秒）或两段 4.5（短 0.5 秒）→ 两段。
      expect(randomDurations(9, 5, 6, Random(1)), [4.5, 4.5]);
    });

    test('视频比最短时长还短时只有零段', () {
      expect(randomDurations(2, 3, 5, Random(1)), isEmpty);
    });

    test('无效区间报错', () {
      expect(() => randomDurations(10, 5, 3, Random(1)), throwsArgumentError);
      expect(() => randomDurations(10, 0, 3, Random(1)), throwsArgumentError);
    });

    test('时长转片段首尾相接', () {
      expect(segmentsFromDurations([2, 3, 4]), [const Segment(0, 2), const Segment(2, 5), const Segment(5, 9)]);
    });
  });

  group('按镜头分段', () {
    test('解析 metadata=print 日志', () {
      final times = parseSceneTimes([
        '[Parsed_metadata_1 @ 0x6000] frame:0    pts:51200   pts_time:4',
        '[Parsed_metadata_1 @ 0x6000] lavfi.scene_score=0.912345',
        '[Parsed_metadata_1 @ 0x6000] frame:1    pts:102912  pts_time:8.04',
        'frame=  250 fps=0.0 q=-0.0 size=N/A time=00:00:10.00',
        '[Parsed_metadata_1 @ 0x6000] frame:2    pts:102912  pts_time:8.04',
      ]);
      expect(times, [4.0, 8.04]);
    });

    test('合并 1.5 秒内的切点；片尾太短时并入上一段，不丢结尾', () {
      final segments = shotSegments(sceneTimes: [3, 3.8, 7, 12.6], duration: 13);
      // 3.8 距 3 不足 1.5 被并掉；12.6 离结尾只有 0.4 秒，去掉这一刀，片尾并入上一段（4.0 会丢掉这 0.4 秒）。
      expect(segments, [const Segment(0, 3), const Segment(3, 7), const Segment(7, 13)]);
    });

    test('没检测到切点时返回空，由调用方改用固定间隔；固定间隔片尾不足半个间隔时并入上一段', () {
      expect(shotSegments(sceneTimes: [], duration: 22), isEmpty);
      // 22 秒、间隔 5：20→22 只有 2 秒（不足 2.5）→ 并入上一段。
      expect(intervalSegments(22).map((s) => s.end), [5, 10, 15, 22]);
      // 23 秒：20→23 有 3 秒 → 单独成段。
      expect(intervalSegments(23).map((s) => s.end), [5, 10, 15, 20, 23]);
      // 11 秒（4.0 会丢掉最后 1 秒）：10→11 并入上一段。
      expect(intervalSegments(11).map((s) => s.end), [5, 11]);
      expect(intervalSegments(0.8), isEmpty);
    });

    test('所有片段首尾相接、覆盖整段视频（多次随机）', () {
      final rng = Random(7);
      for (var run = 0; run < 300; run++) {
        final duration = 2 + rng.nextDouble() * 120;
        final cuts = [for (var i = 0; i < rng.nextInt(30); i++) rng.nextDouble() * duration];
        final segs = shotSegments(sceneTimes: cuts, duration: duration);
        final all = segs.isEmpty ? intervalSegments(duration) : segs;
        expect(all.first.start, 0);
        expect(all.last.end, duration);
        for (var i = 0; i + 1 < all.length; i++) {
          expect(all[i].end, all[i + 1].start);
        }
        for (final s in all) {
          expect(s.duration, greaterThan(1.0), reason: '$duration $cuts');
        }
      }
    });

    test('长视频照样按检测结果切（不再有 10 分钟限制）', () {
      final segments = shotSegments(sceneTimes: [12, 40], duration: 700);
      expect(segments, [const Segment(0, 12), const Segment(12, 40), const Segment(40, 700)]);
    });

    test('切点数量不设上限（4.0 最多 50 个）', () {
      final cuts = [for (var i = 1; i <= 80; i++) i * 2.0];
      expect(shotSegments(sceneTimes: cuts, duration: 200).length, 81);
    });

    test('固定间隔随时长变化', () {
      expect(smartIntervals(30)[1], 5);
      expect(smartIntervals(60)[1], 10);
      expect(smartIntervals(180)[1], 15);
      expect(smartIntervals(600)[1], 20);
      expect(smartIntervals(601)[1], 30);
    });

    test('检测参数', () {
      expect(
        sceneDetectArgs('a.mp4'),
        containsAllInOrder(['-i', 'a.mp4', '-vf', "select='gt(scene,0.300)',metadata=print"]),
      );
    });
  });

  /// 按 FFmpeg 的规则模拟一段命令会保留原片的哪些帧：先跳到 -ss（之后时间轴以它为 0），
  /// 再由 trim 保留时间在 [start, end) 内的帧。[offset] 是画面比文件起点晚开始的秒数。
  List<int> keptFrames(List<String> args, {required double fps, required int frameCount, double offset = 0}) {
    final ssIndex = args.indexOf('-ss');
    final pre = ssIndex < 0 ? 0.0 : double.parse(args[ssIndex + 1]);
    final graph = args[args.indexOf('-filter_complex') + 1];
    final m = RegExp(r'\[0:v\]trim=start=([0-9.]+):end=([0-9.]+)').firstMatch(graph)!;
    final from = double.parse(m.group(1)!), to = double.parse(m.group(2)!);
    return [
      for (var i = 0; i < frameCount; i++)
        if (offset + i / fps - pre >= from - 1e-9 && offset + i / fps - pre < to - 1e-9) i,
    ];
  }

  test('切点对齐到帧：相邻片段不重叠、不丢帧（多种帧率、画面起点偏移，多次随机）', () {
    final rng = Random(11);
    for (final fps in [30.0, 25.0, 29.97, 60.0, 23.976]) {
      for (final offset in [0.0, 0.046]) {
        for (var run = 0; run < 20; run++) {
          final total = 20 + rng.nextDouble() * 200;
          final segs = segmentsFromDurations(randomDurations(total, 3, 6, rng));
          final frameCount = (total * fps).round();
          final seen = <int>[];
          for (final seg in segs) {
            final args = subclipArgs(
              input: 'i',
              segment: seg,
              output: 'o.mp4',
              encoder: H264Encoder.x264,
              fps: fps,
              startOffset: offset,
            );
            seen.addAll(keptFrames(args, fps: fps, frameCount: frameCount, offset: offset));
          }
          expect(seen, [for (var i = 0; i < frameCount; i++) i], reason: 'fps $fps，偏移 $offset，$total 秒');
        }
      }
    }
  });

  test('先跳到切点前 3 秒再精确截取（开放 GOP 不丢帧）；开头的片段不跳', () {
    final args = subclipArgs(
      input: 'in.mp4',
      segment: const Segment(26.9, 31),
      output: 'o.mp4',
      encoder: H264Encoder.x264,
      fps: 30,
    );
    // 第一帧 807（26.9 秒），粗跳到 23.9 秒；trim 从 3 秒前半帧开始。
    expect(args, containsAllInOrder(['-ss', '23.9', '-t']));
    expect(args.join(' '), contains('trim=start=2.983333:end=7.083333'));
    final head = subclipArgs(
      input: 'in.mp4',
      segment: const Segment(0, 2),
      output: 'o.mp4',
      encoder: H264Encoder.x264,
      fps: 30,
    );
    expect(head, isNot(contains('-ss')));
    expect(head.join(' '), contains('trim=start=0:end=1.983333'));
  });

  group('随机变速（移植 4.0 测试）', () {
    test('速度在 0.95~1.05 之间，保留 4 位小数', () {
      final rng = Random(7);
      for (var i = 0; i < 100; i++) {
        final s = randomSpeed(true, rng);
        expect(s, inInclusiveRange(kRandomSpeedMin, kRandomSpeedMax));
        expect(s.toString().split('.').last.length, lessThanOrEqualTo(4));
      }
      expect(randomSpeed(false, rng), 1.0);
    });

    test('有音轨时同时变速画面和声音', () {
      final args = subclipArgs(
        input: 'input.mp4',
        segment: const Segment(1, 6),
        output: 'output.mp4',
        encoder: H264Encoder.x264,
        speed: 1.05,
      );
      final text = args.join(' ');
      expect(args, contains('-filter_complex'));
      expect(text, contains('setpts=PTS-STARTPTS,crop=trunc(iw/2)*2:trunc(ih/2)*2,setpts=PTS/1.0500'));
      expect(text, contains('asetpts=PTS-STARTPTS,atempo=1.0500'));
      expect(text, contains('-map [v] -map [a]'));
    });

    test('无音轨时只变速画面', () {
      final args = subclipArgs(
        input: 'input.mp4',
        segment: const Segment(1, 6),
        output: 'output.mp4',
        encoder: H264Encoder.x264,
        speed: 0.95,
        hasAudio: false,
      );
      final text = args.join(' ');
      expect(text, contains('setpts=PTS/0.9500'));
      expect(args, contains('-an'));
      expect(text, isNot(contains('atempo')));
      expect(text, isNot(contains('[0:a]')));
    });

    test('不变速时不加变速滤镜，声音同样截取', () {
      final args = subclipArgs(
        input: 'input.mp4',
        segment: const Segment(1, 6),
        output: 'output.mp4',
        encoder: H264Encoder.x264,
      );
      final text = args.join(' ');
      expect(text, isNot(contains('PTS/')));
      expect(text, isNot(contains('atempo')));
      expect(text, contains('[0:a]atrim=start=1:end=6'));
      expect(args, contains('-c:a'));
    });

    test('硬件编码器参数', () {
      final nv = subclipArgs(
        input: 'i',
        segment: const Segment(0, 1),
        output: 'o',
        encoder: H264Encoder.nvenc,
      ).join(' ');
      expect(nv, contains('-c:v h264_nvenc -preset fast -b:v 5M'));
      final vt = subclipArgs(
        input: 'i',
        segment: const Segment(0, 1),
        output: 'o',
        encoder: H264Encoder.videoToolbox,
      ).join(' ');
      expect(vt, contains('-c:v h264_videotoolbox -b:v 5M'));
      expect(vt, isNot(contains('-preset')));
    });
  });

  test('文件名与目录名', () {
    expect(segmentBaseName('/a/采访.mov', SplitMode.duration, 3), '采访_part3');
    expect(segmentBaseName('/a/采访.mov', SplitMode.shot, 12), '采访_shot12');
    expect(splitFolderName(SplitMode.duration, DateTime(2026, 11, 29, 18, 3, 5)), '非丨按时长分割_20261129180305');
    expect(splitFolderName(SplitMode.shot, DateTime(2026, 1, 2, 3, 4, 5)), '非丨按镜头分割_20260102030405');
    expect(isSplitVideo('/a/b.MKV'), isTrue);
    expect(isSplitVideo('/a/b.webm'), isTrue, reason: '5.0 补上 webm、m4v、ts');
    expect(isSplitVideo('/a/b.M4V'), isTrue);
    expect(isSplitVideo('/a/b.ts'), isTrue);
    expect(isSplitVideo('/a/b.txt'), isFalse);
  });

  group('排序与帧率（移植 4.0 测试）', () {
    test('自然排序：part_2 在 part_10 前', () {
      final names = ['part_10.mp4', 'part_2.mp4', 'part_1.mp4']..sort(naturalCompare);
      expect(names, ['part_1.mp4', 'part_2.mp4', 'part_10.mp4']);
    });

    test('自然排序：超长数字不溢出，前导零不影响大小', () {
      final names = ['订单999999999999999999999999.mp4', '订单12.mp4', '订单0003.mp4', 'a.mp4'];
      expect(names..sort(naturalCompare), ['a.mp4', '订单0003.mp4', '订单12.mp4', '订单999999999999999999999999.mp4']);
    });

    test('帧率解析', () {
      expect(parseFrameRate('30000/1001'), closeTo(29.97, 0.01));
      expect(parseFrameRate('25'), 25);
      expect(parseFrameRate(null), 30);
      expect(parseFrameRate('0/0'), 30);
    });
  });
}

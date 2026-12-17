import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'native_path.dart';

/// 逐帧照 librosa 的定义直接算（两端各补 frame//2 个零）。
List<double> referenceRms(List<double> y, int sr) {
  final frame = filterFrameLength(sr), hop = filterHopLength(sr), h = frame ~/ 2;
  final padded = [...List.filled(h, 0.0), ...y, ...List.filled(h, 0.0)];
  if (padded.length < frame) return [];
  final n = 1 + (padded.length - frame) ~/ hop;
  return [
    for (var t = 0; t < n; t++)
      math.sqrt(padded.sublist(t * hop, t * hop + frame).fold(0.0, (s, v) => s + v * v) / frame),
  ];
}

/// [spans] 内是 0.5 幅度的 440Hz 正弦，其余为静音。
Int16List tone(double seconds, List<(double, double)> spans, {int sr = kFilterSampleRate}) {
  final n = (seconds * sr).round();
  final out = Int16List(n);
  for (var i = 0; i < n; i++) {
    final t = i / sr;
    if (spans.any((s) => t >= s.$1 && t < s.$2)) out[i] = (0.5 * 32767 * math.sin(2 * math.pi * 440 * t)).round();
  }
  return out;
}

(List<double>, int) analyze(Int16List samples, {int chunk = 4096}) {
  final a = RmsAnalyzer(kFilterSampleRate);
  for (var i = 0; i < samples.length; i += chunk) {
    a.addInt16(Int16List.sublistView(samples, i, math.min(samples.length, i + chunk)));
  }
  return (a.close(), a.samples);
}

void main() {
  group('RMS（与 librosa feature.rms 定义一致）', () {
    test('分块输入与整段直接计算相同', () {
      final rnd = math.Random(7);
      final samples = Int16List.fromList([for (var i = 0; i < 20000; i++) rnd.nextInt(65536) - 32768]);
      final ref = referenceRms([for (final s in samples) s / 32768.0], kFilterSampleRate);
      for (final chunk in [1, 333, 4096, 50000]) {
        final (rms, n) = analyze(samples, chunk: chunk);
        expect(n, 20000);
        expect(rms.length, ref.length, reason: 'chunk=$chunk');
        for (var i = 0; i < ref.length; i++) {
          expect(rms[i], closeTo(ref[i], 1e-9));
        }
      }
    });

    test('帧长 20ms、帧移 8ms（44.1kHz：882/352）', () {
      expect(filterFrameLength(44100), 882);
      expect(filterHopLength(44100), 352);
      expect(analyze(Int16List(100)).$1.length, 1 + (100 + 882 - 882) ~/ 352);
    });
  });

  group('有声段检测', () {
    test('两段语音中间 1 秒静音：精炼模式切成两段，带前后保护', () {
      final (rms, n) = analyze(tone(3, [(0.5, 1.0), (2.0, 2.5)]));
      final segs = detectVoiceSegments(rms, sampleRate: kFilterSampleRate, totalSamples: n, mode: FilterMode.refined);
      expect(segs, hasLength(2));
      expect(segs[0].$1, closeTo(0.5 - 0.04, 0.02));
      // 切口会往外挪到附近最安静的一帧（全是静音时只差一两帧）。
      expect(segs[0].$2, closeTo(1.0 + 0.12, 0.03));
      expect(segs[1].$1, closeTo(2.0 - 0.04, 0.02));
      expect(segs[1].$2, closeTo(2.5 + 0.12, 0.03));
    });

    test('静音线跟着说话音量走：同一段录音小 20 dB，切出来的段一样', () {
      final spans = [(0.5, 1.0), (1.3, 1.8), (2.6, 3.2)];
      final (loud, n) = analyze(tone(4, spans));
      final (quiet, _) = analyze(Int16List.fromList([for (final v in tone(4, spans)) (v * 0.1).round()]));
      for (final m in FilterMode.values) {
        List<VoiceSegment> detect(List<double> rms) =>
            detectVoiceSegments(rms, sampleRate: kFilterSampleRate, totalSamples: n, mode: m);
        final a = detect(loud), b = detect(quiet);
        expect(b.length, a.length, reason: m.label);
        for (var i = 0; i < a.length; i++) {
          expect(b[i].$1, closeTo(a[i].$1, 0.02));
          expect(b[i].$2, closeTo(a[i].$2, 0.02));
        }
      }
      expect(filterLevels(quiet).speechDb, closeTo(filterLevels(loud).speechDb - 20, 0.5));
    });

    test('说话和空白差不多响（配乐、风扇声）：分不出来；整段静音单独认出来', () {
      final rnd = math.Random(3);
      // 一直有底噪（约 -25 dB），中间偶尔响一点。
      final noisy = Int16List.fromList([
        for (var i = 0; i < 44100 * 3; i++) ((rnd.nextDouble() * 2 - 1) * (i % 30000 < 15000 ? 3000 : 6000)).round(),
      ]);
      expect(filterLevels(analyze(noisy).$1).separable, isFalse);
      expect(filterLevels(analyze(tone(3, [(0.5, 1.0), (2.0, 2.5)])).$1).separable, isTrue);
      expect(filterLevels(analyze(Int16List(44100)).$1).silent, isTrue);
    });

    test('切口往外挪到附近最安静的地方，不往说话里挪', () {
      // 说话后面 0.15 秒处有一下 30 毫秒的小杂音：结尾的切口不会停在杂音上，挪到它前面或后面安静的地方。
      final samples = tone(3, [(0.5, 1.0)]);
      for (var i = (1.15 * 44100).round(); i < (1.18 * 44100).round(); i++) {
        samples[i] = (0.01 * 32767 * math.sin(i / 3)).round();
      }
      final (rms, n) = analyze(samples);
      final seg = detectVoiceSegments(rms, sampleRate: kFilterSampleRate, totalSamples: n, mode: FilterMode.refined);
      expect(seg.single.$1, lessThanOrEqualTo(0.5 - 0.04 + 0.01), reason: '开头只往前挪');
      expect(seg.single.$2, greaterThanOrEqualTo(1.0 + 0.12 - 0.01), reason: '结尾只往后挪');
    });

    test('0.4 秒停顿：稳健模式（0.8 秒）合并，精炼（0.25 秒）不合并', () {
      final (rms, n) = analyze(tone(2.5, [(0.3, 1.0), (1.4, 2.0)]));
      List<VoiceSegment> detect(FilterMode m) =>
          detectVoiceSegments(rms, sampleRate: kFilterSampleRate, totalSamples: n, mode: m);
      expect(detect(FilterMode.steady), hasLength(1));
      expect(detect(FilterMode.refined), hasLength(2));
      expect(detect(FilterMode.compact), hasLength(2));
    });

    test('全是静音时没有有声段；有声段不会超出总时长', () {
      final (silent, n) = analyze(Int16List(44100));
      expect(
        detectVoiceSegments(silent, sampleRate: kFilterSampleRate, totalSamples: n, mode: FilterMode.refined),
        isEmpty,
      );
      final (rms, m) = analyze(tone(1, [(0, 1)]));
      final segs = detectVoiceSegments(rms, sampleRate: kFilterSampleRate, totalSamples: m, mode: FilterMode.steady);
      expect(segs.single.$1, 0);
      expect(segs.single.$2, 1.0);
    });
  });

  group('FFmpeg 滤镜', () {
    const segs = [(0.46, 1.12), (1.96, 2.62)];

    test('视频：固定帧率后 trim + tpad 段间隔，音频淡入淡出 + apad，最后 concat、整理成偶数宽高', () {
      final f = buildFilterComplex(segs, 3, FilterMode.refined, video: true, frameRate: 25)!;
      expect(
        f,
        '[0:V:0]fps=25:start_time=0,split=2[vs0][vs1];'
        '[vs0]trim=start=0.460000:end=1.120000,setpts=PTS-STARTPTS,tpad=stop_mode=clone:stop_duration=0.010000[v0];'
        '[vs1]trim=start=1.960000:end=2.620000,setpts=PTS-STARTPTS[v1];'
        '[0:a:0]aresample=async=1:first_pts=0,asplit=2[as0][as1];'
        '[as0]atrim=start=0.460000:end=1.120000,asetpts=PTS-STARTPTS,afade=t=in:st=0:d=0.0060,'
        'afade=t=out:st=0.654000:d=0.0060,apad=pad_dur=0.010000[a0];'
        '[as1]atrim=start=1.960000:end=2.620000,asetpts=PTS-STARTPTS,afade=t=in:st=0:d=0.0060,'
        'afade=t=out:st=0.654000:d=0.0060[a1];'
        '[v0][a0][v1][a1]concat=n=2:v=1:a=1[vcat][aout];'
        '[vcat]scale=trunc(iw*sar/2)*2:trunc(ih/2)*2,setsar=1[vout]',
      );
      // 读不准的帧率按 30；声音比画面长时最后一帧延长。
      expect(
        buildFilterComplex(segs, 3, FilterMode.refined, video: true, frameRate: 1000, videoTailPad: 1.5),
        startsWith('[0:V:0]fps=30:start_time=0,tpad=stop_mode=clone:stop_duration=1.500000,split=2'),
      );
      expect(countRemovedSegments(segs, 3), 3, reason: '开头、中间、结尾各一段');
      expect(estimateFilteredDuration(segs, 3, FilterMode.refined), closeTo(0.66 + 0.66 + 0.01, 1e-9));
    });

    test('音频：只有 [aout]；超出时长的段被裁掉', () {
      final f = buildFilterComplex([...segs, (3.5, 4.0)], 3, FilterMode.compact, video: false)!;
      expect(f, isNot(contains('[0:V:0]')));
      expect(f, endsWith('[a0][a1]concat=n=2:v=0:a=1[aout]'));
      expect(buildFilterComplex([(3.5, 4.0)], 3, FilterMode.compact, video: false), isNull);
      expect(estimateFilteredDuration([], 3, FilterMode.compact), 3);
    });

    test('参数：三个模式都是 veryfast crf20（又快又小）；音频按扩展名选编码器', () {
      expect(filterVideoArgs('i.mp4', 'o.mp4', 'F'), containsAllInOrder(['-preset', 'veryfast', '-crf', '20']));
      expect(filterAudioArgs('i.mp3', 'o.mp3', 'F'), containsAllInOrder(['libmp3lame', '-q:a', '2']));
      expect(filterAudioArgs('i.wav', 'o.wav', 'F'), contains('pcm_s16le'));
      expect(filterAudioArgs('i.wav', 'o.wav', 'F', sourceBits: 24), contains('pcm_s24le'));
      expect(filterAudioArgs('i.ape', 'o.m4a', 'F'), containsAllInOrder(['-c:a', 'aac']));
      // 滤镜从文件读（Windows 命令行长度有限）。
      expect(filterAudioArgs('i.mp3', 'o.mp3', 'script.txt'), containsAllInOrder(['-/filter_complex', 'script.txt']));
      // 检测用声音：第一条音轨、按原片时间轴对齐、双声道。
      expect(
        filterDetectAudioArgs('i.mp4', 'o.pcm'),
        containsAllInOrder(['-map', '0:a:0', '-af', 'aresample=async=1:first_pts=0', '-ac', '2']),
      );
    });

    test('写不出来的格式换成 mp4 / m4a', () {
      expect(filterOutputExtension('a.webm', video: true), '.mp4');
      expect(filterOutputExtension('a.MOV', video: true), '.mov');
      expect(filterOutputExtension('a.ac3', video: false), '.m4a');
      expect(filterOutputExtension('a.flac', video: false), '.flac');
      expect(isFilterOutput('/素材/已过滤_精炼_20261129/a.mp4', root: '/素材'), isTrue);
      expect(isFilterOutput('/已过滤_旧素材/a.mp4', root: '/已过滤_旧素材'), isFalse, reason: '只看拖入位置以下');
      expect(isFilterOutput('/素材/采访_精炼.mp4', root: '/素材'), isTrue);
      expect(isFilterOutput('/素材/采访_紧凑_2.mov', root: '/素材'), isTrue);
      expect(isFilterOutput('/素材/非丨过滤导出_20261212_101010/子/a.mp4', root: '/素材'), isTrue);
      expect(isFilterOutput('/素材/采访.mp4', root: '/素材'), isFalse);
      expect(isFilterOutput('/素材/精炼.mp4', root: '/素材'), isFalse);
      expect(isFilterOutput('/素材/采访_补录_01.wav', root: '/素材'), isTrue);
      expect(isFilterOutput('/素材/采访_已补录.mp4', root: '/素材'), isTrue);
      expect(isFilterOutput('/素材/采访_已补录.mp4'), isFalse, reason: '单独拖进来的接着剪停顿');
      expect(isFilterOutput('/素材/采访_补录.mp4', root: '/素材'), isFalse, reason: '可能是自己起的名字');
    });

    test('双声道按平均能量算：反相的声音不会抵消', () {
      final a = RmsAnalyzer(1000);
      a.addStereoInt16(
        Int16List.fromList([
          for (var i = 0; i < 200; i++) ...[16384, -16384],
        ]),
      );
      final rms = a.close();
      expect(rms.reduce((x, y) => x > y ? x : y), closeTo(0.5, 0.01));
    });
  });

  group('命名', () {
    test('成品叫“名字_模式”，重名或会盖掉原文件时加序号', () {
      bool none(String _) => false;
      expect(
        filterOutputPath(native('/a/采访.MP4'), native('/桌面'), FilterMode.refined, extension: '.MP4', taken: none),
        native('/桌面/采访_精炼.MP4'),
      );
      expect(
        filterOutputPath(
          native('/a/采访.mp4'),
          native('/桌面'),
          FilterMode.compact,
          extension: '.mp4',
          taken: (c) => c == native('/桌面/采访_紧凑.mp4'),
        ),
        native('/桌面/采访_紧凑_1.mp4'),
      );
      expect(
        filterOutputPath(native('/a/采访_精炼.mp4'), native('/a'), FilterMode.refined, extension: '.mp4', taken: none),
        native('/a/采访_精炼_精炼.mp4'),
      );
      expect(
        timestampedFolderName(filterBatchFolderPrefix, DateTime(2026, 11, 29, 18, 30, 5)),
        '非丨过滤导出_20261129_183005',
      );
    });
    test('共同目录', () {
      expect(filterBasePath(['/a/b/1.mp4', '/a/b/2.mp4']), '/a/b');
      expect(filterBasePath(['/a/b/1.mp4', '/a/c/d/2.mp4']), '/a');
      expect(p.relative(p.dirname('/a/c/d/2.mp4'), from: '/a'), p.join('c', 'd'));
    });
    test('支持的扩展名', () {
      expect(isFilterMedia('x.MOV'), isTrue);
      expect(isFilterMedia('x.flac'), isTrue);
      expect(isFilterMedia('x.txt'), isFalse);
      expect(isFilterVideo('x.rm'), isTrue);
      expect(isFilterVideo('x.mp3'), isFalse);
    });
  });
}

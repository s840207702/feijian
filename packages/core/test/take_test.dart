import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// 一段合成的声音：[loud] 里的时间段是 [db] 响的正弦，其余是 -70 dB 的底噪。
(List<double>, int) _rms(double seconds, List<(double, double)> loud, {double db = -18}) {
  final n = (seconds * takeSampleRate).round();
  final amp = math.pow(10, db / 20) * math.sqrt2 * 32767, floor = math.pow(10, -70 / 20) * 32767;
  final data = Int16List(n);
  for (var i = 0; i < n; i++) {
    final t = i / takeSampleRate;
    final on = loud.any((s) => t >= s.$1 && t < s.$2);
    data[i] = ((on ? amp : floor) * math.sin(2 * math.pi * 220 * t)).round();
  }
  final a = RmsAnalyzer(takeSampleRate)..addInt16(data);
  return (a.close(), n);
}

void main() {
  test('自由录音调到正常音量：录小了调大，最多 24 dB；没声音、差一点点的不动', () {
    LoudnessStats at(double i) => LoudnessStats(integrated: i, truePeak: -10, range: 3, threshold: i - 10, offset: 0);
    expect(evenGainDb(at(-30)), 14);
    expect(evenGainDb(at(-12)), -4);
    expect(evenGainDb(at(-50)), 24);
    expect(evenGainDb(at(-16.3)), 0);
    expect(evenGainDb(at(double.negativeInfinity)), 0);
    expect(evenGainDb(null), 0);
    expect(takeGainArgs(input: 'a', output: 'b', gainDb: 6).join(' '), contains('alimiter=limit=0.841'));
    expect(takeGainArgs(input: 'a', output: 'b', gainDb: -6).join(' '), isNot(contains('alimiter')));
  });

  test('电平提示：停顿时不报太小，到顶报爆音', () {
    expect(TakeLevel.of(-60), TakeLevel.silent);
    expect(TakeLevel.of(-30), TakeLevel.low);
    expect(TakeLevel.of(-12), TakeLevel.good);
    expect(TakeLevel.of(-0.3), TakeLevel.clip);
    expect(amplitudeDb(1), 0);
    expect(amplitudeDb(0), -120);
  });

  group('裁首尾', () {
    test('裁掉前后的空白，中间的停顿留着', () {
      final (rms, n) = _rms(6, [(1.5, 2.5), (3.4, 4.5)]);
      final t = trimTake(rms, samples: n);
      expect(t.start, closeTo(1.5 - 0.12, 0.05));
      expect(t.end, closeTo(4.5 + 0.22, 0.06));
    });

    test('开头按键“嗒”的一声不当成开口', () {
      final (rms, n) = _rms(5, [(0.1, 0.14), (2, 3.5)]);
      expect(trimTake(rms, samples: n).start, greaterThan(1.7));
    });

    test('说完马上停的最后一个短字不裁掉；停止时按键那一下照样裁', () {
      final (rms, n) = _rms(4, [(0.35, 2), (3.7, 4)]);
      expect(trimTake(rms, samples: n).end, closeTo(4, 0.01));
      final (click, m) = _rms(4, [(0.35, 2), (3.96, 4)]);
      expect(trimTake(click, samples: m).end, lessThan(2.5));
    });

    test('一直在说、全是静音、太短的都整条留着', () {
      final (talk, n) = _rms(2, [(0, 2)]);
      final t = trimTake(talk, samples: n);
      expect(t.start, 0);
      expect(t.end, closeTo(2, 0.01));
      final (quiet, m) = _rms(2, const []);
      expect(trimTake(quiet, samples: m).end, 2);
      final (short, k) = _rms(0.2, [(0.05, 0.15)]);
      expect(trimTake(short, samples: k).start, 0);
    });
  });

  group('对齐响度', () {
    test('差多少调多少，最多 24 dB；没声音的不调', () {
      expect(matchGainDb(referenceSpeechDb: -16, takeSpeechDb: -28.04), 12.0);
      expect(matchGainDb(referenceSpeechDb: -20, takeSpeechDb: -14), -6);
      expect(matchGainDb(referenceSpeechDb: -10, takeSpeechDb: -50), 24);
      expect(matchGainDb(referenceSpeechDb: -16, takeSpeechDb: -80), 0);
    });

    test('参照补录位置附近的音量，不是整条的', () {
      // 前 60 秒小声，后 60 秒大声（每帧 8 毫秒）。
      final hop = filterHopLength(kFilterSampleRate) / kFilterSampleRate;
      final rms = [for (var t = 0.0; t < 120; t += hop) (t % 2 < 1.6) ? (t < 60 ? 0.02 : 0.2) : 0.0005];
      expect(referenceLevels(rms, start: 20, end: 22).speechDb, closeTo(amplitudeDb(0.02), 0.1));
      expect(referenceLevels(rms, start: 100, end: 102).speechDb, closeTo(amplitudeDb(0.2), 0.1));
      expect(referenceLevels(rms, start: 119, end: 119).speechDb, closeTo(amplitudeDb(0.2), 0.1));
    });

    test('什么时候默认降噪', () {
      bool need(String f, double ref, double take, [double gain = 0]) =>
          takeNeedsDenoise(source: f, referenceFloorDb: ref, takeFloorDb: take, gainDb: gain);
      expect(need('/a/口播_降噪.mp4', -50, -80), isTrue, reason: '原片降过噪');
      expect(need('/a/口播.mp4', -55, -56), isFalse);
      expect(need('/a/口播.mp4', -55, -56, 10), isTrue, reason: '调大以后底噪比原片大');
      expect(need('/a/口播.mp4', -90, -75, 5), isFalse, reason: '本来就很安静');
    });
  });

  test('命名：补录放原片旁边、从 01 排；自由录音按时间', () {
    final dir = p.join('素材', '口播');
    final used = {p.join(dir, 'A机位_补录_01.wav')};
    expect(patchOutputPath(p.join(dir, 'A机位.mp4'), dir, taken: used.contains), p.join(dir, 'A机位_补录_02.wav'));
    final now = DateTime(2026, 12, 7, 9, 5);
    expect(recordingOutputPath('桌面', now, taken: (_) => false), p.join('桌面', '录音_1207_0905.wav'));
    expect(recordingOutputPath('桌面', now, taken: (f) => f.endsWith('0905.wav')), p.join('桌面', '录音_1207_0905_1.wav'));
  });

  test('时间点', () {
    expect(parseTimePoint('1:23.5'), 83.5);
    expect(parseTimePoint('83'), 83);
    expect(parseTimePoint('0：12'), 12);
    expect(parseTimePoint('1:02:03'), 3723);
    for (final bad in ['', 'abc', '1:75', '-3', '1:2:3:4']) {
      expect(parseTimePoint(bad), isNull, reason: bad);
    }
  });

  group('FFmpeg 参数', () {
    String graph(List<String> a) => a[a.indexOf('-filter_complex') + 1];

    test('调大才加限幅，不调就不动', () {
      List<String> args(double g) => takePrepareArgs(pcm: 'a', output: 'b', start: 0.5, end: 2, gainDb: g);
      expect(args(6).join(' '), allOf(contains('volume=6.0dB'), contains('alimiter')));
      expect(args(-6).join(' '), allOf(contains('volume=-6.0dB'), isNot(contains('alimiter'))));
      expect(args(0).join(' '), isNot(contains('volume')));
    });

    test('去停顿时几段相接，否则整条', () {
      expect(graph(takeEncodeArgs(input: 'a', output: 'b', seconds: 3)), isNot(contains('concat')));
      expect(
        graph(takeEncodeArgs(input: 'a', output: 'b', seconds: 3, keep: [(0, 1), (2, 3)])),
        contains('concat=n=2:v=0:a=1[out]'),
      );
    });

    test('连起来听：片头、片尾没有原片的那边不接', () {
      List<String> args(double s, double e) =>
          spliceAroundArgs(source: '原片.mp4', take: 't.wav', output: 'o.wav', cutStart: s, cutEnd: e, duration: 20);
      expect(graph(args(8, 10)), contains('concat=n=3'));
      expect(args(8, 10), containsAllInOrder(['-ss', '5.0000', '-t', '3.0000', '-ss', '10.0000']));
      expect(graph(args(0, 2)), contains('concat=n=2'));
      expect(graph(args(18, 20)), contains('concat=n=2'));
    });
  });

  test('补录按整句挑：逗号处并起来，停久了、没标点的不并', () {
    TranscriptLine l(int no, double s, double e, String t, [String? p]) =>
        TranscriptLine(no: no, start: s, end: e, text: t, punctuated: p);
    final out = patchSentences(
      Transcript([
        l(1, 0, 1, '大家好', '大家好。'),
        l(2, 2, 3, '以前说错一句', '以前说错一句，'),
        l(3, 3.2, 4, '整条都得重录', '整条都得重录。'),
        l(4, 5, 6, '然后呢', '然后呢，'),
        l(5, 8, 9, '再来', '再来。'),
        l(6, 9, 10, '没标点'),
        l(7, 10, 11, '下一句'),
      ], duration: 12),
    );
    expect([for (final x in out) x.fullText], ['大家好。', '以前说错一句，整条都得重录。', '然后呢', '再来。', '没标点', '下一句']);
    expect((out[1].start, out[1].end, out[1].no), (2, 4, 2));
  });
}

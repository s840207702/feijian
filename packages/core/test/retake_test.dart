import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

/// 每个字 0.2 秒；`|` 是停 0.8 秒。英文单词用空格隔开。
Transcript said(String text) {
  final words = <TranscriptWord>[];
  var t = 0.0;
  for (final m in RegExp(r'\||[A-Za-z]+|[一-鿿]').allMatches(text)) {
    if (m[0] == '|') {
      t += 0.8;
      continue;
    }
    words.add(TranscriptWord(t, t + 0.2, m[0]!));
    t += 0.2;
  }
  return Transcript([TranscriptLine(no: 1, start: 0, end: t, text: text, words: words)], duration: t);
}

void main() {
  List<String> dropped(String text) => [for (final r in findRetakes(said(text))) r.dropped];

  group('找说错重来的', () {
    test('停一下从头重说：剪前一遍，留后一遍', () {
      final r = findRetakes(said('大家好我是非哥|今天我们来聊一下这个剪辑|今天我们来聊一下这个剪辑软件怎么用')).single;
      expect(r.dropped, '今天我们来聊一下这个剪辑');
      expect(r.kept, '今天我们来聊一下这个剪辑');
      expect(r.start, closeTo(0.2 * 7 + 0.8, 1e-6));
      expect(r.end, closeTo(r.start + 0.2 * 12 + 0.8, 1e-6));
    });

    test('说到一半卡住，从前面某个字接着重说', () {
      expect(dropped('我们先打开这个设置然后|我们先打开这个设置页面找到第二项'), ['我们先打开这个设置然后']);
    });

    test('连着错两遍：前两遍都剪掉', () {
      final r = findRetakes(said('第一步先把视频拖进来|第一步先把视频拖进来|第一步先把视频拖进来就行了'));
      expect(r, hasLength(2));
      expect(r.first.end, closeTo(r.last.start, 1e-6));
    });

    test('识别把两遍写成不同的同音字、英文写法差一点，也认得出', () {
      expect(dropped('这个功能是在本地运行的|这个公能是再本地运行的不用联网'), hasLength(1));
      expect(dropped('打开 Claude Code 之后输入|打开 Cloude Code 之后输入这一句'), hasLength(1));
    });

    test('中间没停、但一连七个字以上都一样，也算', () {
      expect(dropped('我们把这个文件拖进去我们把这个文件拖进去就可以了'), hasLength(1));
    });

    test('正常说话的重复不动：叠词、排比、强调、相同的开头', () {
      for (final text in [
        '一步一步来|真的真的很好用|慢慢慢慢就会了',
        '一个管音频一个管视频一个管字幕',
        '你可以选快一点你可以选慢一点',
        '第一个功能是转换|第二个功能是分割|第三个功能是过滤',
        '我觉得很好用|我觉得非常的实在',
      ]) {
        expect(dropped(text), isEmpty, reason: text);
      }
    });

    test('没有逐字时间、太短的：返回空', () {
      expect(findRetakes(const Transcript([], duration: 0)), isEmpty);
      expect(findRetakes(said('你好')), isEmpty);
    });
  });

  group('从有声段里去掉', () {
    const rate = kFilterSampleRate;
    final hop = filterHopLength(rate) / rate;

    /// 说话声是 0.2，[quiet] 这些时段是 0.001。
    List<double> rms(double seconds, List<(double, double)> quiet) => [
      for (var t = 0.0; t < seconds; t += hop) quiet.any((q) => t >= q.$1 && t < q.$2) ? 0.001 : 0.2,
    ];

    const retake = Retake(start: 2, end: 5, before: 1.7, lastDropped: 4.2, dropped: '', kept: '');

    test('剪口落在附近最安静的地方，其余不变', () {
      final out = dropRetakes(
        [(0, 4.4), (4.8, 8)],
        [retake],
        rms: rms(8, [(1.88, 1.92), (4.4, 4.9)]),
        sampleRate: rate,
      );
      expect(out, hasLength(2));
      expect(out[0].$1, 0);
      expect(out[0].$2, inInclusiveRange(1.86, 1.93));
      expect(out[1].$1, inInclusiveRange(4.74, 4.92));
      expect(out[1].$2, 8);
    });

    test('整段都在口误里的去掉；剩下不到 0.12 秒的碎片也去掉', () {
      final out = dropRetakes(
        [(1.95, 2.9), (3.1, 4.4), (4.8, 8)],
        [retake],
        rms: rms(8, [(1.98, 2.0), (4.4, 4.9)]),
        sampleRate: rate,
      );
      expect(out, hasLength(1));
      expect(out.single.$2, 8);
    });

    test('一段话中间剪掉一块，变成两段；没有口误时原样返回', () {
      final quiet = rms(8, [(1.9, 1.95), (4.85, 4.9)]);
      expect(dropRetakes([(0, 8)], [retake], rms: quiet, sampleRate: rate), hasLength(2));
      const all = [(0.0, 8.0)];
      expect(dropRetakes(all, const [], rms: quiet, sampleRate: rate), same(all));
      expect(math.max(0, dropRetakes(const [], [retake], rms: quiet, sampleRate: rate).length), 0);
    });
  });
}

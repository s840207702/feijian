import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

String show(List<CutPiece> pieces) => [
  for (final x in pieces)
    switch (x) {
      SourcePiece(:final start, :final end) => '原$start-$end',
      PatchPiece(:final patch, :final seconds, :final from, :final still, :final to) =>
        '补$patch(${seconds}s ${still ? '停$from' : '$from-$to'})',
    },
].join(' ');

void main() {
  group('补录放进成片', () {
    PatchSpan replace(double a, double b, double s) => PatchSpan(start: a, end: b, seconds: s);
    PatchSpan insert(double at, double s) => PatchSpan(start: at, end: at, seconds: s);
    String go(List<VoiceSegment> segments, List<PatchSpan> patches) =>
        show(patchedPieces(segments, patches, duration: 10));

    test('替换：原来那句拿掉，前后留着，画面取原来那句', () {
      expect(go([(0, 10)], [replace(3, 5, 2.5)]), '原0.0-3.0 补0(2.5s 3.0-5.0) 原5.0-10.0');
    });
    test('那句跨着几段、剪剩的碎片不留', () {
      expect(go([(0, 3.1), (3.5, 4), (4.5, 7)], [replace(3, 5, 1)]), '原0.0-3.0 补0(1.0s 3.0-5.0) 原5.0-7.0');
      expect(go([(2.95, 7)], [replace(3, 5, 1)]), '补0(1.0s 3.0-5.0) 原5.0-7.0');
    });
    test('那句整个被去停顿、去口误剪掉了，补录照样放进去', () {
      expect(go([(0, 2), (6, 8)], [replace(3, 5, 1)]), '原0.0-2.0 补0(1.0s 3.0-5.0) 原6.0-8.0');
    });
    test('插入：一段中间切开；在空当里停在前一段收尾的那一帧；最前面用后一段开头', () {
      expect(go([(0, 10)], [insert(4, 1)]), '原0.0-4.0 补0(1.0s 停4.0) 原4.0-10.0');
      expect(go([(0, 3), (6, 8)], [insert(5, 1)]), '原0.0-3.0 补0(1.0s 停3.0) 原6.0-8.0');
      expect(go([(1, 3)], [insert(0, 1)]), '补0(1.0s 停1.0) 原1.0-3.0');
      expect(go([(1, 3)], [insert(9, 1)]), '原1.0-3.0 补0(1.0s 停3.0)');
    });
    test('几处一起：按时间排；插入点落在重录的那句里时挪到近的一头；同一处先插后录', () {
      expect(
        go([(0, 10)], [replace(5, 6, 2), insert(2, 1), insert(5.9, 1)]),
        '原0.0-2.0 补1(1.0s 停2.0) 原2.0-5.0 补0(2.0s 5.0-6.0) 补2(1.0s 停6.0) 原6.0-10.0',
      );
      expect(go([(0, 10)], [replace(5, 6, 2), insert(5, 1)]), '原0.0-5.0 补1(1.0s 停5.0) 补0(2.0s 5.0-6.0) 原6.0-10.0');
    });
    test('挨着的两句都重录', () {
      expect(
        go([(0, 10)], [replace(2, 4, 1), replace(4, 6, 1)]),
        '原0.0-2.0 补0(1.0s 2.0-4.0) 补1(1.0s 4.0-6.0) 原6.0-10.0',
      );
    });
    test('多长：只有真剪掉东西的地方才留间隔', () {
      final pieces = patchedPieces([(0, 4), (5, 10)], [replace(1, 2, 3), insert(7, 1)], duration: 10);
      expect(estimatePieces(pieces, FilterMode.steady), closeTo(1 + 3 + 2 + 0.02 + 5 + 1, 1e-9));
      expect(estimatePieces(pieces, null), closeTo(12, 1e-9));
    });
  });

  test('切口放在停顿里最安静的一帧，不越过停顿的一半，两句挨着时切口不交叉', () {
    // 0.008 秒一帧；2～2.4 秒是停顿，2.1 秒最安静。
    final hop = filterHopLength(kFilterSampleRate) / kFilterSampleRate;
    final rms = [
      for (var i = 0; i * hop < 6; i++)
        switch (i * hop) {
          > 2.09 && < 2.11 => 0.0001,
          > 2 && < 2.4 => 0.002,
          _ => 0.2,
        },
    ];
    final first = patchCut(rms, start: 0.5, end: 2, before: 0, after: 2.4);
    expect(first.end, closeTo(2.1, 0.02));
    final second = patchCut(rms, start: 2.4, end: 5, before: 2, after: 6);
    expect(second.start, inInclusiveRange(2.2 - 0.01, 2.4));
    expect(second.start, greaterThanOrEqualTo(first.end));
    expect(insertCut(rms, 2.2), closeTo(2.1, 0.02));
  });

  test('补录的 WAV 排在原片后面当输入', () {
    final args = withPatchInputs(filterVideoArgs('a.mp4', 'o.mp4', 'F'), ['1.wav', '2.wav']);
    expect(args.join(' '), contains('-i a.mp4 -i 1.wav -i 2.wav -/filter_complex F'));
  });

  test('参照音量：单声道的原片补回 3 dB', () {
    final rms = [for (var i = 0; i < 4000; i++) i % 10 == 0 ? 0.001 : 0.1];
    final two = referenceLevels(rms, start: 10, end: 12), one = referenceLevels(rms, start: 10, end: 12, channels: 1);
    expect(one.speechDb - two.speechDb, closeTo(3, 0.05));
  });
}

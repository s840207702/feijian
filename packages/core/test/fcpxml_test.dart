import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

/// `52/30s`、`0s` → 秒的分数。
(int, int) _time(String s) {
  final v = s.substring(0, s.length - 1).split('/');
  return (int.parse(v[0]), v.length > 1 ? int.parse(v[1]) : 1);
}

List<Map<String, String>> _titles(String xml) => [
  for (final m in RegExp('<title ([^>]*)>').allMatches(xml))
    {for (final a in RegExp('(\\w+)="([^"]*)"').allMatches(m[1]!)) a[1]!: a[2]!},
];

void main() {
  const lines = [
    SubtitleLine(0.12, 1.88, 'Grok Bot 正在帮我搞钱'),
    SubtitleLine(1.88, 3.64, '深度用了两个礼拜了'),
    SubtitleLine(5.04, 7.2, '它正在自己剪视频'),
  ];

  test('帧率：标准帧率照用，高低帧率换成倍数，读不出来按 30', () {
    String of(String? r) {
      final f = FcpFrameRate.of(r);
      return '${f.numerator}/${f.denominator}';
    }

    expect(of('24000/1001'), '24000/1001');
    expect(of('24/1'), '24/1');
    expect(of('25/1'), '25/1');
    expect(of('30000/1001'), '30000/1001');
    expect(of('2997/100'), '30000/1001');
    expect(of('30/1'), '30/1');
    expect(of('60000/1001'), '60000/1001');
    expect(of('120/1'), '60/1');
    expect(of('240/1'), '60/1');
    expect(of('100/1'), '50/1');
    expect(of('15/1'), '30/1');
    expect(of('25/2'), '25/1');
    for (final bad in [null, '', '0/0', '30/0', '90000/1', 'abc']) {
      expect(of(bad), '30/1', reason: '$bad');
    }
  });

  test('每句一条标题：时间落在整帧上、误差不超过半帧、前后不重叠', () {
    for (final rate in FcpFrameRate.standard) {
      final xml = buildFcpxml(lines, title: 't', duration: 8, width: 1920, height: 1080, rate: rate);
      final titles = _titles(xml);
      expect(titles, hasLength(3));
      var end = 0.0;
      for (final (i, t) in titles.indexed) {
        for (final key in ['offset', 'start', 'duration']) {
          final (n, d) = _time(t[key]!);
          expect(n * rate.numerator % (d * rate.denominator), 0, reason: '${rate.value} $key ${t[key]}');
        }
        final (on, od) = _time(t['offset']!);
        final (dn, dd) = _time(t['duration']!);
        final from = on / od, to = from + dn / dd;
        expect(from, closeTo(lines[i].start, 0.5 / rate.value + 1e-9));
        expect(to, closeTo(lines[i].end, 0.5 / rate.value + 1e-9));
        expect(from, greaterThanOrEqualTo(end - 1e-9));
        end = to;
      }
    }
  });

  test('时间重叠、长度为零的句子也各占至少一帧', () {
    final titles = _titles(
      buildFcpxml(
        const [SubtitleLine(0, 2, 'a'), SubtitleLine(1, 1, 'b'), SubtitleLine(1, 3, 'c')],
        title: 't',
        duration: 1,
      ),
    );
    expect([for (final t in titles) t['offset']], ['0s', '60/30s', '61/30s']);
    expect([for (final t in titles) t['duration']], ['60/30s', '1/30s', '29/30s']);
  });

  test('位置和字号按高 1080 的画布算：竖屏不放大，4K 和 1080 一样', () {
    String style(int w, int h) {
      final xml = buildFcpxml(lines, title: 't', duration: 8, width: w, height: h);
      return '${RegExp('value="0 (-?\\d+)"').firstMatch(xml)![1]} ${RegExp('fontSize="([^"]*)"').firstMatch(xml)![1]}';
    }

    expect(style(1920, 1080), '-464 60');
    expect(style(3840, 2160), '-464 60');
    expect(style(1080, 1080), '-464 60');
    expect(style(1080, 1920), '-313 36');
    expect(style(2160, 3840), '-313 36');
    expect(style(1080, 1440), '-313 48');
  });

  test('没有画面的按横屏 1080、30 帧；总长不短于最后一句', () {
    final xml = buildFcpxml(lines, title: '录音', duration: 0);
    expect(xml, contains('frameDuration="1/30s" width="1920" height="1080"'));
    expect(xml, contains('<sequence format="r1" duration="216/30s"'));
    expect(xml, contains('<project name="录音">'));
  });

  test('特殊字符转义，控制字符去掉', () {
    final xml = buildFcpxml(const [SubtitleLine(0, 1, 'A&B <"对">\u0007')], title: 'Q&A "1"', duration: 1);
    expect(xml, contains('<text-style ref="ts1">A&amp;B &lt;&quot;对&quot;&gt;</text-style>'));
    expect(xml, contains('<project name="Q&amp;A &quot;1&quot;">'));
    expect(xml, isNot(contains('\u0007')));
  });
}

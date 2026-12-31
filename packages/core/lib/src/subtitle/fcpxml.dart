import 'dart:math' as math;

import 'subtitle.dart';

/// Final Cut Pro 字幕（FCPXML）：每句一条能改字、改样式的“基本字幕”标题，按时间排在一个空项目里。
///
/// Final Cut 导入 SRT 只能当隐藏式字幕，字体、描边、位置基本调不了，所以要另出这一份。
/// 格式版本用 1.7：新旧版本的 Final Cut 都认。在 Final Cut Pro 13.0.1 里实测过横屏、竖屏、方形、4K 和各种帧率。

/// 项目的帧率，写成分数（29.97 是 30000/1001）。
class FcpFrameRate {
  const FcpFrameRate(this.numerator, this.denominator);

  final int numerator;
  final int denominator;

  double get value => numerator / denominator;

  static const fps30 = FcpFrameRate(30, 1);

  /// Final Cut 各个版本都认的帧率。
  static const standard = [
    FcpFrameRate(24000, 1001),
    FcpFrameRate(24, 1),
    FcpFrameRate(25, 1),
    FcpFrameRate(30000, 1001),
    fps30,
    FcpFrameRate(50, 1),
    FcpFrameRate(60000, 1001),
    FcpFrameRate(60, 1),
  ];

  /// 从 ffprobe 的帧率（`30000/1001`）找最接近的标准帧率；读不出来按 30。
  ///
  /// 高帧率（120、240）逐次减半，低帧率（12.5、15）翻倍，落到标准帧率里：字幕按秒对时间，换成倍数帧率不会错位。
  static FcpFrameRate of(String? rate) {
    final parts = (rate ?? '').split('/');
    final top = double.tryParse(parts.first), bottom = parts.length > 1 ? double.tryParse(parts[1]) : 1.0;
    if (top == null || bottom == null || top <= 0 || bottom <= 0) return fps30;
    var v = top / bottom;
    // 有的文件写的是时间刻度（90000/1）而不是帧率。
    if (!v.isFinite || v > 1000 || v < 1) return fps30;
    while (v > 61) {
      v /= 2;
    }
    while (v < 23) {
      v *= 2;
    }
    return standard.reduce((a, b) => (b.value - v).abs() < (a.value - v).abs() ? b : a);
  }

  /// [seconds] 最近的整帧。
  int frames(double seconds) => (seconds * numerator / denominator).round();

  /// 第 [frame] 帧的时间，写成 FCPXML 的分数秒：时间必须落在整帧上，不然 Final Cut 会报“不在编辑帧边界”。
  String time(int frame) => frame == 0 ? '0s' : '${frame * denominator}/${numerator}s';
}

String _xml(String s) => s
    // XML 里不能有控制字符（换行、制表除外）。
    .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]'), '')
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

/// FCPXML 内容。[width]、[height]、[rate] 跟原片走，[duration] 是原片的秒数；没有画面的（纯音频）按横屏 1080、30 帧。
String buildFcpxml(
  List<SubtitleLine> lines, {
  required String title,
  required double duration,
  int? width,
  int? height,
  FcpFrameRate rate = FcpFrameRate.fps30,
}) {
  final known = width != null && height != null && width > 0 && height > 0;
  final w = known ? width : 1920, h = known ? height : 1080;
  final portrait = h > w;
  // Final Cut 的标题模板按高 1080 的画布算，再整体放大到项目的高度：位置和字号都用这个画布的单位，
  // 不然竖屏的字会大 1.8 倍、掉出画面。字号跟着短边走，竖屏才不会撑满。
  final y = -(1080 * (portrait ? 0.29 : 0.43)).round();
  final size = ((portrait ? 64 : 60) * math.min(w, h) / h * 10).round() / 10;
  final fontSize = size == size.roundToDouble() ? '${size.round()}' : '$size';

  final titles = StringBuffer();
  var end = 0;
  for (final (i, line) in lines.indexed) {
    // 前后两句不重叠，每句至少一帧。
    final from = math.max(end, rate.frames(line.start));
    end = math.max(from + 1, rate.frames(line.end));
    final id = 'ts${i + 1}', text = _xml(line.text);
    titles
      ..writeln(
        '                        <title ref="r2" lane="1" offset="${rate.time(from)}" name="${text.replaceAll('\n', ' ')}" '
        'start="${rate.time(rate.frames(3600))}" duration="${rate.time(end - from)}">',
      )
      ..writeln(
        '                            <param name="Position" key="9999/999166631/999166633/1/100/101" value="0 $y"/>',
      )
      ..writeln('                            <text><text-style ref="$id">$text</text-style></text>')
      ..writeln(
        '                            <text-style-def id="$id"><text-style font="PingFang SC" fontFace="Semibold" '
        'fontSize="$fontSize" fontColor="1 1 1 1" strokeColor="0 0 0 1" strokeWidth="-3" alignment="center"/></text-style-def>',
      )
      ..writeln('                        </title>');
  }
  final total = rate.time(math.max(1, math.max(end, rate.frames(duration))));
  final name = _xml(title);
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>

<fcpxml version="1.7">
    <resources>
        <format id="r1" frameDuration="${rate.time(1)}" width="$w" height="$h"/>
        <effect id="r2" name="Basic Title" uid=".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"/>
    </resources>
    <event name="非剪字幕">
        <project name="$name">
            <sequence format="r1" duration="$total" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
                <spine>
                    <gap name="Gap" offset="0s" start="0s" duration="$total">
$titles                    </gap>
                </spine>
            </sequence>
        </project>
    </event>
</fcpxml>
''';
}

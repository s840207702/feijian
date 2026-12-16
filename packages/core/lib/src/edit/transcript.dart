/// 逐字稿：语音识别交回的句子，每句带每个字（英文是每个词）的时间。剪辑页拿它给模型看、算剪切点、重建字幕。

/// 一个字或一个英文词，单位秒。
class TranscriptWord {
  const TranscriptWord(this.start, this.end, this.text);

  final double start;
  final double end;
  final String text;

  Map<String, Object> toJson() => {'s': _round(start), 'e': _round(end), 't': text};

  static TranscriptWord? fromJson(Object? json) {
    if (json is! Map) return null;
    final s = _num(json['s']), e = _num(json['e']), t = json['t'];
    if (s == null || e == null || t is! String || t.trim().isEmpty || e < s) return null;
    return TranscriptWord(s, e, t.trim());
  }
}

/// 一句，[no] 从 1 开始（给模型看的编号）。
class TranscriptLine {
  const TranscriptLine({
    required this.no,
    required this.start,
    required this.end,
    required this.text,
    this.words = const [],
    this.punctuated,
  });

  final int no;
  final double start;
  final double end;

  /// 字幕样式的文字：标点换成空格、句末不带标点（字幕页、剪辑页用）。
  final String text;

  /// 带标点的原文（“……但是很稳定。”），拆解写文档用；没有标点模型或旧的存档里为空。
  final String? punctuated;

  /// 有标点就用带标点的，没有就用 [text]。
  String get fullText => punctuated ?? text;

  /// 识别结果没有逐字时间时为空：这时只能整句剪。
  final List<TranscriptWord> words;

  Map<String, Object> toJson() => {
    's': _round(start),
    'e': _round(end),
    't': text,
    if (punctuated != null && punctuated != text) 'p': punctuated!,
    if (words.isNotEmpty) 'w': [for (final w in words) w.toJson()],
  };
}

class Transcript {
  const Transcript(this.lines, {required this.duration});

  final List<TranscriptLine> lines;

  /// 原片时长（秒）。
  final double duration;

  TranscriptLine? line(int no) => no >= 1 && no <= lines.length ? lines[no - 1] : null;

  /// 有没有逐字时间（决定能不能只剪半句）。
  bool get hasWords => lines.any((l) => l.words.isNotEmpty);

  Map<String, Object> toJson() => {
    'format': 'feijian-transcript/0.1',
    'duration': _round(duration),
    'lines': [for (final l in lines) l.toJson()],
  };

  /// 读回 [toJson] 存的文件；格式不对返回 null。
  static Transcript? fromJson(Object? json) {
    if (json is! Map || json['format'] != 'feijian-transcript/0.1' || json['lines'] is! List) return null;
    final duration = _num(json['duration']) ?? 0;
    final lines = <TranscriptLine>[];
    for (final l in (json['lines'] as List).whereType<Map>()) {
      final s = _num(l['s']), e = _num(l['e']), t = l['t'];
      if (s == null || e == null || t is! String || t.trim().isEmpty) continue;
      lines.add(
        TranscriptLine(
          no: lines.length + 1,
          start: s,
          end: e,
          text: t.trim(),
          punctuated: l['p'] is String && (l['p'] as String).trim().isNotEmpty ? (l['p'] as String).trim() : null,
          words: [
            if (l['w'] is List)
              for (final w in l['w'] as List) ?TranscriptWord.fromJson(w),
          ],
        ),
      );
    }
    return Transcript(lines, duration: duration);
  }

  /// 给模型看的逐字稿：每句一行 `[编号] 分:秒 文字`，句间停顿超过 [pauseMark] 秒时单独标一行。
  String toPrompt({double pauseMark = 1.0}) {
    final b = StringBuffer();
    for (final (i, l) in lines.indexed) {
      if (i > 0) {
        final gap = l.start - lines[i - 1].end;
        if (gap >= pauseMark) b.writeln('（停顿 ${gap.toStringAsFixed(1)} 秒）');
      }
      b.writeln('[${l.no}] ${clock(l.start)} ${l.text}');
    }
    return b.toString().trimRight();
  }

  /// 文字总字数（不算空格）。
  int get charCount => lines.fold(0, (n, l) => n + l.text.replaceAll(RegExp(r'\s'), '').length);
}

/// `分:秒.十分之一秒`，超过一小时写成 `时:分:秒.x`。
String clock(double seconds) {
  final tenths = (seconds * 10).round().clamp(0, 1 << 40);
  final h = tenths ~/ 36000, m = tenths % 36000 ~/ 600, s = tenths % 600 ~/ 10, t = tenths % 10;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}.$t' : '${two(m)}:${two(s)}.$t';
}

/// 时长写成 `4:22`（四舍五入到秒）。
String durationLabel(double seconds) {
  final total = seconds.round().clamp(0, 1 << 40);
  final h = total ~/ 3600, m = total % 3600 ~/ 60, s = total % 60;
  return h > 0
      ? '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
      : '$m:${s.toString().padLeft(2, '0')}';
}

double? _num(Object? v) {
  final n = v is num ? v.toDouble() : null;
  return n == null || !n.isFinite || n < 0 ? null : n;
}

double _round(double v) => (v * 1000).round() / 1000;

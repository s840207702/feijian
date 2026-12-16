/// 解析 `ffmpeg -progress pipe:1` 的输出。
///
/// 输出是一行一个 `key=value`，每个块以 `progress=continue` 或 `progress=end` 结尾。
/// 旧版只读 `out_time_ms`（名字叫毫秒，实际是微秒）；这里优先读 `out_time_us`。
class ProgressParser {
  ProgressParser({this.totalDuration});

  final Duration? totalDuration;
  Duration _outTime = Duration.zero;
  bool _ended = false;

  Duration get outTime => _outTime;
  bool get ended => _ended;

  /// 喂入一行，返回 0~1 的进度；这一行不足以更新进度时返回 null。
  double? addLine(String rawLine) {
    final line = rawLine.trim();
    final eq = line.indexOf('=');
    if (eq <= 0) return null;
    final key = line.substring(0, eq);
    final value = line.substring(eq + 1);

    switch (key) {
      case 'out_time_us' || 'out_time_ms':
        final micros = int.tryParse(value);
        if (micros == null || micros < 0) return null;
        _outTime = Duration(microseconds: micros);
        return _fraction();
      case 'progress' when value == 'end':
        _ended = true;
        return 1;
      default:
        return null;
    }
  }

  double? _fraction() {
    final total = totalDuration;
    if (total == null || total <= Duration.zero) return null;
    final f = _outTime.inMicroseconds / total.inMicroseconds;
    return f.clamp(0, 0.999).toDouble();
  }
}

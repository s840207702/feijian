import 'dart:math' as math;

/// 关键帧读取（无损快切用）。

/// 读取视频关键帧的 ffprobe 参数：只解封装、不解码，很快。
/// 输出每个视频包一行 `pts_time,flags`（按解码顺序，关键帧的 flags 含 `K`），最后一行是 `format.start_time`。
List<String> keyframeProbeArgs(String input) => [
  '-v',
  'error',
  '-select_streams',
  'v:0',
  '-show_entries',
  'packet=pts_time,flags:format=start_time',
  '-of',
  'csv=p=0',
  input,
];

/// 一条视频流的关键帧：时间（秒，相对文件开头，升序）和它在解码顺序里是第几个包。
///
/// 有 B 帧时包按解码时间排列，按时长截断会把下一个关键帧带进来；
/// 用包序号算出每段正好多少帧（`-frames:v`），就能准确切在下一个关键帧之前。
class Keyframes {
  const Keyframes(this.times, this.packetIndex, this.packetCount);

  final List<double> times;
  final List<int> packetIndex;

  /// 视频包总数。
  final int packetCount;

  bool get isEmpty => times.isEmpty;

  /// 从关键帧 [from] 到关键帧 [to]（不含）之间的帧数；[to] 为 null 表示到结尾。
  int framesBetween(double from, double? to) {
    int idx(double t) {
      final i = times.indexOf(t);
      if (i < 0) throw ArgumentError('$t 不是关键帧');
      return packetIndex[i];
    }

    return (to == null ? packetCount : idx(to)) - idx(from);
  }
}

/// 解析 [keyframeProbeArgs] 的输出。没有关键帧时 [Keyframes.isEmpty]。
Keyframes parseKeyframes(Iterable<String> lines) {
  double? start;
  final raw = <(double, int)>[];
  var count = 0;
  for (final line in lines) {
    final parts = line.trim().split(',');
    if (parts.length == 1) {
      if (parts.single.isNotEmpty) start = double.tryParse(parts.single) ?? start;
      continue;
    }
    final index = count++;
    if (parts[1].contains('K')) {
      final t = double.tryParse(parts[0]);
      if (t != null) raw.add((t, index));
    }
  }
  if (raw.isEmpty) return Keyframes(const [], const [], count);
  final origin = start ?? raw.map((e) => e.$1).reduce(math.min);
  final byTime = <double, int>{};
  for (final (t, i) in raw) {
    final rel = _round(math.max(0.0, t - origin));
    byTime[rel] = math.min(byTime[rel] ?? i, i);
  }
  final times = byTime.keys.toList()..sort();
  final index = [for (final t in times) byTime[t]!];
  // 第一个关键帧当作 0（容器起始时间与第一帧之间的小偏差）。
  times[0] = 0;
  return Keyframes(times, index, count);
}

double _round(double v) => (v * 1e6).round() / 1e6;

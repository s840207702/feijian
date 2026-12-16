import 'dart:math' as math;

import 'split.dart';

/// 无损快切：不重新编码，直接拷贝原视频的画面，切点对齐关键帧。
///
/// 只能在关键帧处下刀（关键帧之间的画面依赖前面的帧），所以直接在关键帧里随机挑切点：
/// 每一刀都挑离上一刀 [min]~[max] 秒的关键帧，并保证剩下的部分不短于 [min]。
/// 关键帧太稀（例如录屏 10 秒一个）挑不出来时，放宽一点（tol = 0.3×min，至少 0.5 秒、至多 2 秒）；
/// 还是不行就返回 null，改回重新编码。

/// 在关键帧上随机规划片段。[keyframes] 升序、第一个为 0。视频比 [min] 还短、或关键帧太稀时返回 null。
///
/// 先从结尾往前算出“从这个关键帧出发，能每段都在 [min]~[max] 内走到结尾”的关键帧，随机挑切点时只挑这些，
/// 就不会走到最后剩一截太短的片尾。整条路都走不通时才放宽到 tol。
List<Segment>? randomKeyframeSegments({
  required List<double> keyframes,
  required double total,
  required double min,
  required double max,
  required math.Random rng,
}) {
  const eps = 1e-9;
  if (keyframes.isEmpty || total <= 0 || total + eps < min) return null;
  final ks = [
    for (final k in keyframes)
      if (k < total) k,
  ];
  if (ks.isEmpty) return null;
  final tol = (0.3 * min).clamp(0.5, 2.0);

  // 第一个 >= x 的下标。
  int lowerBound(double x) {
    var lo = 0, hi = ks.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (ks[mid] < x) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  // ok[i]：从 ks[i] 出发能按 [lo, hi] 的段长走到结尾。用后缀计数在 O(1) 内判断区间里有没有可达点。
  List<bool> reachable(double lo, double hi) {
    final ok = List.filled(ks.length, false);
    final suffix = List.filled(ks.length + 1, 0); // suffix[i] = ok[i..] 的个数
    for (var i = ks.length - 1; i >= 0; i--) {
      final tail = total - ks[i];
      var r = tail >= lo - eps && tail <= hi + eps;
      if (!r) {
        final a = lowerBound(ks[i] + lo - eps), b = lowerBound(ks[i] + hi + eps);
        r = a < b && suffix[a] - suffix[b] > 0;
      }
      ok[i] = r;
      suffix[i] = suffix[i + 1] + (r ? 1 : 0);
    }
    return ok;
  }

  for (final (lo, hi) in [(min, max), (min - tol, max + tol)]) {
    final ok = reachable(lo, hi);
    if (!ok[0]) continue;
    final cuts = <double>[0];
    var i = 0;
    while (total - cuts.last > hi + eps || !(total - cuts.last >= lo - eps)) {
      final a = lowerBound(cuts.last + lo - eps), b = lowerBound(cuts.last + hi + eps);
      final pool = [
        for (var j = a; j < b; j++)
          if (ok[j]) j,
      ];
      if (pool.isEmpty) break; // 不会发生：ok[i] 保证有下一步
      i = pool[rng.nextInt(pool.length)];
      cuts.add(ks[i]);
    }
    // 剩余在区间内时也可以继续切：上面只在“必须切”时才切，和按时长规划一致（剩余 ≤ max 就作为最后一段）。
    cuts.add(total);
    return [for (var j = 0; j + 1 < cuts.length; j++) Segment(cuts[j], cuts[j + 1])];
  }
  return null;
}

/// 能无损快切的视频编码。
///
/// 只认 H.264：HEVC（手机常见）常用开放 GOP，关键帧之后还存着属于切点之前的画面，
/// 直接拷贝每个切点会丢约 4 帧，所以 HEVC 和其余格式都改回重新编码。
/// 音频总是重新编码成 AAC（见 [copySubclipArgs]），不限制音频格式。
bool canLosslessCut({required String? videoCodec}) => videoCodec == 'h264';

String _fmt(double v) => v.toStringAsFixed(3);

/// 快切一段：画面直接拷贝（无损），声音重新编码成 AAC。
///
/// 起点比关键帧晚 1 毫秒，保证画面从这个关键帧开始（第一段从头开始，不加 `-ss`）；
/// [frames] 是到下一个关键帧之前的帧数（由包序号算出，有 B 帧时按时长截断会多带两帧），最后一段传 null，画面拷到结尾，
/// 声音单独截到画面结束的地方（音轨常比画面长，不截会拖出一段只有声音的尾巴，复审 B01）。
/// 声音如果也直接拷贝，只能按 AAC 包（约 21 毫秒一个）截断，相邻片段会重复几个包（实测约 64 毫秒）；
/// 重新编码后按采样点精确截断，相邻片段首尾相接、不重叠。
List<String> copySubclipArgs({
  required String input,
  required Segment segment,
  required String output,
  required bool hasAudio,
  required int? frames,
}) => [
  '-y',
  '-loglevel',
  'error',
  if (segment.start > 0) ...['-ss', _fmt(segment.start + 0.001)],
  '-i',
  input,
  if (frames != null) ...['-frames:v', '$frames', '-t', _fmt(segment.duration - (segment.start > 0 ? 0.002 : 0.001))],
  '-map',
  '0:v:0',
  if (hasAudio) ...['-map', '0:a:0'],
  '-c:v',
  'copy',
  if (hasAudio && frames == null) ...['-af', 'atrim=end=${_fmt(segment.duration)}'],
  if (hasAudio) ...['-c:a', 'aac', '-b:a', '192k'],
  '-avoid_negative_ts',
  'make_zero',
  '-movflags',
  '+faststart',
  output,
];

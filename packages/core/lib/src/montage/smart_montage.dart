import 'dart:math' as math;
import 'dart:typed_data';

import '../sorting.dart';
import '../split/split.dart' show Segment;
import 'montage.dart';

/// 穿插混剪（5.13）：按镜头取段、跨素材穿插、同一段画面只用一次。
///
/// 和“首尾相接”（[planMontage]，4.0 的规则）的区别：
///
/// * 先把每个素材按镜头切开、去掉黑场和静止画面，得到“能用的范围”（[usableRanges]）；
/// * 每个范围再切成 [MontagePace] 规定长度的小段，镜头两头各让出一点，不带上切换瞬间的画面；
/// * 每条成片从这些小段里挑：相邻两段尽量来自不同素材，取满单条时长为止；
/// * 一小段只用一次，多条成片之间画面不重复；剩下的不够一条就不出。

/// 混剪方式。
enum MontageMode {
  smart('穿插'),
  classic('首尾相接');

  const MontageMode(this.label);
  final String label;
}

/// 节奏：每一小段的长度范围（秒）。
enum MontagePace {
  fast('快', 1.0, 2.0),
  medium('适中', 2.0, 4.0),
  slow('舒缓', 4.0, 7.0);

  const MontagePace(this.label, this.minSeconds, this.maxSeconds);
  final String label;
  final double minSeconds;
  final double maxSeconds;
}

/// 画面和成片尺寸不一样时怎么填满。
enum MontageFill {
  blur('模糊背景'),
  black('黑边');

  const MontageFill(this.label);
  final String label;
}

/// 镜头两头各让出的秒数（切换瞬间常有半帧混合的画面）。
const double kMontageShotInset = 0.1;

/// 一段至少这么长才用（秒）。
const double kMontageMinPiece = 0.8;

int _us(double seconds) => (seconds * 1e6).round();

/// 从一段时间里去掉若干区间，返回剩下的部分（按时间排序）。
List<Segment> subtractRanges(Segment range, List<Segment> remove) {
  final sorted = [...remove]..sort((a, b) => a.start.compareTo(b.start));
  final out = <Segment>[];
  var cursor = range.start;
  for (final r in sorted) {
    if (r.end <= cursor) continue;
    if (r.start >= range.end) break;
    if (r.start > cursor) out.add(Segment(cursor, math.min(r.start, range.end)));
    cursor = math.max(cursor, r.end);
    if (cursor >= range.end) break;
  }
  if (cursor < range.end) out.add(Segment(cursor, range.end));
  return out;
}

/// 把检测到的切换点（秒）变成一个个镜头。每个切点都算（分割页会合并 1.5 秒内的切点，混剪不合并：
/// 合并了的话取出来的一段里可能夹着一次切换）。
List<Segment> shotsFromCuts(List<double> cuts, double duration) {
  if (duration <= 0) return const [];
  final times = cuts.where((t) => t > 0 && t < duration).toSet().toList()..sort();
  final points = [0.0, ...times, duration];
  return [for (var i = 0; i + 1 < points.length; i++) Segment(points[i], points[i + 1])];
}

/// 一个素材里能用的范围：每个镜头在切换点那一头让出 [inset] 秒，再去掉废片段（[waste]），短于 [minSeconds] 的不要。
///
/// [shots] 为空表示没检测到镜头切换，整个素材算一个镜头；素材自己的开头、结尾不用让。
List<Segment> usableRanges({
  required double duration,
  List<Segment> shots = const [],
  List<Segment> waste = const [],
  double inset = kMontageShotInset,
  double minSeconds = kMontageMinPiece,
}) {
  if (duration <= 0) return const [];
  final all = shots.isEmpty ? [Segment(0, duration)] : shots;
  final out = <Segment>[];
  for (final shot in all) {
    final start = math.max(0.0, shot.start), end = math.min(duration, shot.end);
    // 先让出切换点，再去废片段：废片段正好压在切换点上时，让出的距离也不会少。
    final s = start + (start > 0 ? inset : 0), e = end - (end < duration ? inset : 0);
    if (e <= s) continue;
    for (final part in subtractRanges(Segment(s, e), waste)) {
      // 按微秒比较，2.8 - 2.0 这种浮点误差不会把正好够长的范围丢掉。
      if (_us(part.end) - _us(part.start) >= _us(minSeconds)) out.add(part);
    }
  }
  return out;
}

/// 一个素材和它能用的范围。
class MontageSource {
  const MontageSource(this.clip, this.ranges);

  final MontageClip clip;
  final List<Segment> ranges;

  double get usableSeconds => ranges.fold<double>(0, (s, r) => s + r.duration);
}

/// 穿插混剪大约能出几条（切小段时会有零头用不上，实际可能少一两条）。
int smartMontageCount(List<MontageSource> sources, double target) =>
    montageCount(sources.fold<double>(0, (s, x) => s + x.usableSeconds), target);

class _Slice {
  _Slice(this.clipIndex, this.startUs, this.lengthUs);

  final int clipIndex;
  int startUs;
  int lengthUs;

  int get endUs => startUs + lengthUs;
}

/// 把一个范围切成长度在 [minUs]～[maxUs] 之间的小段；最后剩下的零头并进最后一段（不超过 1.25 倍上限），再多的不用。
///
/// 范围本身比 [minUs] 短、但不短于 [floorUs] 时整段留作一小段：节奏是偏好，不能因为它把快切素材全扔掉。
List<_Slice> _slice(int clipIndex, Segment range, int minUs, int maxUs, int floorUs, math.Random random) {
  final out = <_Slice>[];
  var cursor = _us(range.start);
  final end = _us(range.end);
  if (end - cursor < minUs) {
    if (end - cursor >= floorUs) out.add(_Slice(clipIndex, cursor, end - cursor));
    return out;
  }
  while (end - cursor >= minUs) {
    var length = minUs + (maxUs > minUs ? random.nextInt(maxUs - minUs + 1) : 0);
    final left = end - cursor - length;
    if (left < 0) {
      length = end - cursor;
    } else if (left < minUs && length + left <= maxUs * 5 ~/ 4) {
      length += left;
    }
    out.add(_Slice(clipIndex, cursor, length));
    cursor += length;
  }
  return out;
}

/// 规划穿插混剪：返回每条成片由哪些片段组成；一条都凑不出来时返回空列表。
///
/// [maxCount] 不为空时最多出这么多条。成片时长正好是 [target] 秒（按微秒整数分配）。
List<List<MontagePiece>> planSmartMontage(
  List<MontageSource> sources,
  double target, {
  MontagePace pace = MontagePace.medium,
  math.Random? random,
  int? maxCount,
}) {
  final rnd = random ?? math.Random();
  if (!target.isFinite || target <= 0) return const [];
  final targetUs = _us(target);
  if (targetUs <= 0) return const [];
  // 单条时长比一小段还短时，小段跟着缩短。
  final floorUs = math.min(_us(kMontageMinPiece), targetUs);
  final minUs = math.min(_us(pace.minSeconds), math.max(floorUs, targetUs ~/ 2));
  final maxUs = math.max(minUs, math.min(_us(pace.maxSeconds), targetUs));

  final ordered = [...sources]..sort((a, b) => naturalCompare(a.clip.relativePath, b.clip.relativePath));
  final pools = <List<_Slice>>[
    for (final (i, s) in ordered.indexed) [for (final r in s.ranges) ..._slice(i, r, minUs, maxUs, floorUs, rnd)],
  ];
  int left(int i) => pools[i].fold<int>(0, (s, x) => s + x.lengthUs);

  final result = <List<MontagePiece>>[];
  while (maxCount == null || result.length < maxCount) {
    final taken = <_Slice>[];
    var remaining = targetUs;
    _Slice? last;
    while (remaining > 0) {
      // 候选素材：还有小段的；有别的可选时不连着用同一个素材。
      final candidates = [
        for (var i = 0; i < pools.length; i++)
          if (pools[i].isNotEmpty) i,
      ];
      if (candidates.isEmpty) break;
      final others = last == null ? candidates : candidates.where((i) => i != last!.clipIndex).toList();
      final pick = others.isEmpty ? candidates : others;
      // 按剩余时长加权：剩得多的素材多出镜，各个素材差不多同时用完。
      // 用小数抽签：剩余微秒数加起来会超过 Random.nextInt 的上限（2^32，约 71 分钟）。
      final weights = [for (final i in pick) left(i)];
      var roll = rnd.nextDouble() * weights.fold<int>(0, (a, b) => a + b);
      var clipIndex = pick.last;
      for (final (k, w) in weights.indexed) {
        if (roll < w) {
          clipIndex = pick[k];
          break;
        }
        roll -= w;
      }
      var pool = pools[clipIndex];
      // 还是同一个素材时，尽量不接着上一段往后取（否则看起来没有剪）。
      final previous = last;
      final apart = previous != null && previous.clipIndex == clipIndex
          ? pool.where((s) => s.startUs != previous.endUs).toList()
          : pool;
      final from = apart.isEmpty ? pool : apart;
      var slice = from[rnd.nextInt(from.length)];

      // 这一段取多长：不让成片结尾留下一闪而过的碎片（每段至少 floorUs，实在凑不出时对半分）。
      int use;
      if (slice.lengthUs >= remaining) {
        use = remaining;
      } else if (remaining - slice.lengthUs >= floorUs) {
        use = slice.lengthUs;
      } else if (remaining - floorUs >= floorUs) {
        // 这段用完只剩一点点：这段少用一些，给最后一段留够最短长度。
        use = remaining - floorUs;
      } else {
        // 剩下的不到两段最短长度，这一小段又不够一次凑满：换一段够长的一次凑满，没有就对半分。
        _Slice? enough;
        for (final i in candidates) {
          for (final s in pools[i]) {
            if (s.lengthUs < remaining) continue;
            // 有得选时优先换一个素材。
            if (enough == null || (enough.clipIndex == previous?.clipIndex && i != previous?.clipIndex)) enough = s;
          }
        }
        if (enough != null) {
          slice = enough;
          clipIndex = enough.clipIndex;
          pool = pools[clipIndex];
          use = remaining;
        } else {
          use = math.min(slice.lengthUs, remaining ~/ 2);
        }
      }
      pool.remove(slice);
      // 没用完的部分够长就放回去，以后还能用。
      if (slice.lengthUs - use >= floorUs) pool.add(_Slice(clipIndex, slice.startUs + use, slice.lengthUs - use));
      final piece = _Slice(clipIndex, slice.startUs, use);
      taken.add(piece);
      last = piece;
      remaining -= use;
    }
    if (remaining > 0) break; // 剩下的凑不满一条
    result.add([
      for (final s in taken)
        MontagePiece(
          input: ordered[s.clipIndex].clip.path,
          start: s.startUs / 1e6,
          duration: s.lengthUs / 1e6,
          hasAudio: ordered[s.clipIndex].clip.hasAudio,
          startOffset: ordered[s.clipIndex].clip.startOffset,
          width: ordered[s.clipIndex].clip.width,
          height: ordered[s.clipIndex].clip.height,
        ),
    ]);
  }
  return result;
}

/// 找黑场和定格画面（5.13）：和镜头检测共用同一批小图，逐帧看亮度、和上一帧差多少。
///
/// 判得很保守，宁可漏掉也不误删：
///
/// * 黑场：平均亮度低于 [blackLuma]（0～255），而且几乎没有亮的像素（黑底上有字幕、标题的不算）；
/// * 定格：整幅画面几乎没有一个像素在变，连续 [minStillSeconds] 秒以上（片尾静帧、卡住的录屏）。
///   画面里只要有一小块在动（角落的人像、鼠标、打字）就不算；全程不动的幻灯片讲解会被算进去，
///   所以界面上这是一个可以关掉的开关。
///
/// 连续不到 [minBlackSeconds] 的黑帧不算（转场里的一两帧黑）。
class WasteDetector {
  WasteDetector({
    required this.width,
    required this.height,
    required this.fps,
    this.blackLuma = 16,
    this.brightLuma = 48,
    this.maxBrightFraction = 0.003,
    this.changedLuma = 4,
    this.maxChangedFraction = 0.002,
    this.minBlackSeconds = 0.3,
    this.minStillSeconds = 3.0,
  }) : _prev = Uint8List(width * height);

  final int width;
  final int height;
  final double fps;
  final double blackLuma;

  /// 亮度到这个值算“亮的像素”；黑场里亮的像素不能超过 [maxBrightFraction]。
  final int brightLuma;
  final double maxBrightFraction;

  /// 一个像素和上一帧差到这个值算“变了”；定格时变了的像素不能超过 [maxChangedFraction]。
  final int changedLuma;
  final double maxChangedFraction;
  final double minBlackSeconds;
  final double minStillSeconds;

  final Uint8List _prev;
  final List<bool> _black = [];
  final List<bool> _still = [];

  int get frameCount => _black.length;

  /// 加入一帧 RGB24（长度 width×height×3）。
  void addFrame(Uint8List rgb) {
    final pixels = width * height;
    var sum = 0, bright = 0, changed = 0;
    for (var i = 0, j = 0; i < pixels; i++, j += 3) {
      // 整数近似的亮度（BT.601）。
      final y = (rgb[j] * 77 + rgb[j + 1] * 150 + rgb[j + 2] * 29) >> 8;
      sum += y;
      if (y >= brightLuma) bright++;
      if ((y - _prev[i]).abs() >= changedLuma) changed++;
      _prev[i] = y;
    }
    _black.add(sum / pixels < blackLuma && bright <= pixels * maxBrightFraction);
    _still.add(_black.length > 1 && changed <= pixels * maxChangedFraction);
  }

  /// 所有该去掉的区间（秒），按时间排序、相连的合并。
  List<Segment> finish() {
    final out = <Segment>[];
    void runs(List<bool> flags, double minSeconds, {required bool includePrevious}) {
      var start = -1;
      for (var i = 0; i <= flags.length; i++) {
        final on = i < flags.length && flags[i];
        if (on && start < 0) start = i;
        if (!on && start >= 0) {
          // 静止标在“和上一帧一样”的那一帧上，区间要从上一帧算起。
          final from = includePrevious ? start - 1 : start;
          if ((i - from) / fps >= minSeconds) out.add(Segment(from / fps, i / fps));
          start = -1;
        }
      }
    }

    runs(_black, minBlackSeconds, includePrevious: false);
    runs(_still, minStillSeconds, includePrevious: true);
    out.sort((a, b) => a.start.compareTo(b.start));
    final merged = <Segment>[];
    for (final s in out) {
      if (merged.isNotEmpty && s.start <= merged.last.end) {
        merged[merged.length - 1] = Segment(merged.last.start, math.max(merged.last.end, s.end));
      } else {
        merged.add(s);
      }
    }
    return merged;
  }
}

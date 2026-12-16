import 'dart:math' as math;
import 'dart:typed_data';

/// 镜头检测（5.0）：在 FFmpeg 解出的小图（长边 64）上逐帧计算三种特征，再按规则判断切点。
///
/// 1. **内容变化**（PySceneDetect ContentDetector 的指标）：相邻两帧 HSV 三个通道平均绝对差的平均值；
///    再用 AdaptiveDetector 的做法和前后各 2 帧的平均值比较——快速运动时每帧都变化大，
///    只有明显高出周围的那一帧才算切换，避免运动镜头被切碎。
/// 2. **颜色分布变化**：相邻两帧颜色直方图的距离。快速运动切到静止画面时逐像素差不突出，
///    但颜色分布整个变了，靠它补上。
/// 3. **隔 0.5 秒对比**（16×9 彩色缩略图）：
///    * 闪光、闪白：切点前后很短时间内画面又回到原样 → 不算切换；
///    * 叠化转场：每帧变化都小，但隔 0.5 秒前后差别大、两边各自稳定 → 在转场中间切一刀；
///      持续平移的镜头两边都不稳定，不会误判。
///
/// 最后去掉距上一刀不足 0.5 秒的切点（PySceneDetect 默认最短镜头 15 帧）。

/// 灵敏度：越高切得越细。
enum ShotSensitivity {
  low('低', 4.0, 20, 0.55, 0.40),
  medium('中', 3.0, 15, 0.45, 0.32),
  high('高', 2.2, 10, 0.35, 0.25);

  const ShotSensitivity(this.label, this.adaptiveThreshold, this.minContent, this.histogramCut, this.gradualHistogram);

  final String label;

  /// 本帧内容变化 ÷ 前后各 2 帧平均值，达到这个倍数才算突变（AdaptiveDetector 默认 3.0）。
  final double adaptiveThreshold;

  /// 内容变化至少要到这个值（AdaptiveDetector 默认 15）。
  final double minContent;

  /// 相邻两帧颜色分布距离（0~1）达到这个值也算切换。
  final double histogramCut;

  /// 叠化：隔 0.5 秒前后的颜色分布距离至少要到这个值。
  final double gradualHistogram;
}

/// 检测用小图尺寸：长边 64，短边按比例取偶数（至少 16）。
(int, int) shotFrameSize(int width, int height) {
  if (width <= 0 || height <= 0) return (64, 36);
  int even(double v) => math.max(16, (v / 2).round() * 2);
  return width >= height ? (64, even(64 * height / width)) : (even(64 * width / height), 64);
}

/// 检测用帧率：源帧率不超过 30 时照用，否则按整数倍抽帧到 30 以下；读不到时用 30。
double shotDetectFps(String? rFrameRate) {
  final parts = (rFrameRate ?? '').split('/');
  final num = double.tryParse(parts.first) ?? 0;
  final den = parts.length > 1 ? (double.tryParse(parts[1]) ?? 1) : 1;
  final double rate = den == 0 ? 0 : num / den;
  if (rate <= 0 || rate > 120) return 30;
  if (rate <= 30.5) return rate;
  return rate / (rate / 30).ceil();
}

/// 让 FFmpeg 解出检测用小图的参数（输入 + 滤镜，输出由执行层补上 rawvideo）。
List<String> shotFrameArgs(String input, {required int width, required int height, required double fps}) => [
  '-i',
  input,
  '-an',
  '-sn',
  '-dn',
  '-vf',
  'fps=${fps.toStringAsFixed(4)},scale=$width:$height:flags=area,format=rgb24',
  '-pix_fmt',
  'rgb24',
];

const int _hueBins = 12, _satBins = 8, _valBins = 16;
const int _histLength = _hueBins + 1 + _satBins + _valBins;
const int _thumbW = 16, _thumbH = 9;

class ShotDetector {
  ShotDetector({
    required this.width,
    required this.height,
    required this.fps,
    this.sensitivity = ShotSensitivity.medium,
  }) : _pixels = width * height,
       _h = Uint8List(width * height),
       _s = Uint8List(width * height),
       _v = Uint8List(width * height),
       _ph = Uint8List(width * height),
       _ps = Uint8List(width * height),
       _pv = Uint8List(width * height);

  final int width;
  final int height;
  final double fps;
  final ShotSensitivity sensitivity;

  final int _pixels;
  Uint8List _h, _s, _v, _ph, _ps, _pv;
  final List<double> _content = [];
  final List<Float32List> _hist = [];
  final List<Uint8List> _thumb = [];

  int get frameCount => _content.length;

  /// 每一帧的内容变化值（第一帧为 0），调试和测试用。
  List<double> get contentValues => List.unmodifiable(_content);

  /// 加入一帧 RGB24（长度 width×height×3）。
  void addFrame(Uint8List rgb) {
    final hist = Float32List(_histLength);
    final thumbSum = Int32List(_thumbW * _thumbH * 3);
    final thumbCount = Int32List(_thumbW * _thumbH);
    for (var i = 0, j = 0; i < _pixels; i++, j += 3) {
      final r = rgb[j], g = rgb[j + 1], b = rgb[j + 2];
      final mx = math.max(r, math.max(g, b));
      final mn = math.min(r, math.min(g, b));
      final d = mx - mn;
      // OpenCV 的 HSV：H 0~179，S、V 0~255。
      var hue = 0.0;
      if (d > 0) {
        if (mx == r) {
          hue = 60.0 * (g - b) / d;
        } else if (mx == g) {
          hue = 120.0 + 60.0 * (b - r) / d;
        } else {
          hue = 240.0 + 60.0 * (r - g) / d;
        }
        if (hue < 0) hue += 360;
      }
      final h = (hue / 2).round().clamp(0, 179);
      final s = mx == 0 ? 0 : (255 * d / mx).round();
      _h[i] = h;
      _s[i] = s;
      _v[i] = mx;
      if (s > 40 && mx > 30) {
        hist[(h * _hueBins ~/ 180).clamp(0, _hueBins - 1)] += 1;
      } else {
        hist[_hueBins] += 1; // 灰色
      }
      hist[_hueBins + 1 + (s * _satBins >> 8)] += 1;
      hist[_hueBins + 1 + _satBins + (mx * _valBins >> 8)] += 1;
      final cell = ((i ~/ width) * _thumbH ~/ height) * _thumbW + (i % width) * _thumbW ~/ width;
      thumbSum[cell * 3] += r;
      thumbSum[cell * 3 + 1] += g;
      thumbSum[cell * 3 + 2] += b;
      thumbCount[cell] += 1;
    }
    for (var k = 0; k < _histLength; k++) {
      hist[k] /= _pixels;
    }
    final thumb = Uint8List(_thumbW * _thumbH * 3);
    for (var k = 0; k < thumb.length; k++) {
      final n = thumbCount[k ~/ 3];
      thumb[k] = n == 0 ? 0 : thumbSum[k] ~/ n;
    }

    if (_content.isEmpty) {
      _content.add(0);
    } else {
      var dh = 0, ds = 0, dv = 0;
      for (var i = 0; i < _pixels; i++) {
        dh += (_h[i] - _ph[i]).abs();
        ds += (_s[i] - _ps[i]).abs();
        dv += (_v[i] - _pv[i]).abs();
      }
      _content.add((dh + ds + dv) / (3 * _pixels));
    }
    _hist.add(hist);
    _thumb.add(thumb);
    final th = _h, ts = _s, tv = _v;
    _h = _ph;
    _s = _ps;
    _v = _pv;
    _ph = th;
    _ps = ts;
    _pv = tv;
  }

  /// 两帧颜色分布的距离（0~1）：色相、饱和度、亮度三组直方图各自的 L1/2 再平均。
  double histogramDistance(int a, int b) {
    final x = _hist[a], y = _hist[b];
    double part(int from, int to) {
      var sum = 0.0;
      for (var k = from; k < to; k++) {
        sum += (x[k] - y[k]).abs();
      }
      return sum / 2;
    }

    return (part(0, _hueBins + 1) +
            part(_hueBins + 1, _hueBins + 1 + _satBins) +
            part(_hueBins + 1 + _satBins, _histLength)) /
        3;
  }

  /// 两帧 16×9 彩色缩略图的平均绝对差（RGB 各通道，0~255）。
  double thumbDistance(int a, int b) {
    final x = _thumb[a], y = _thumb[b];
    var sum = 0;
    for (var k = 0; k < x.length; k++) {
      sum += (x[k] - y[k]).abs();
    }
    return sum / x.length;
  }

  bool _similar(int a, int b) => thumbDistance(a, b) < 12 && histogramDistance(a, b) < 0.2;

  /// 输入结束，返回切点时间（秒，升序）。
  List<double> finish() {
    final n = _content.length;
    if (n < 3) return const [];
    final cfg = sensitivity;
    const window = 2;

    // 1. 突变（硬切）
    final hard = <int>[];
    for (var i = 1; i < n; i++) {
      final c = _content[i];
      if (c < cfg.minContent) continue;
      var sum = 0.0, count = 0;
      for (var k = math.max(1, i - window); k <= math.min(n - 1, i + window); k++) {
        if (k == i) continue;
        sum += _content[k];
        count++;
      }
      final avg = count == 0 ? 0.0 : sum / count;
      final ratio = avg < 0.5 ? double.infinity : c / avg;
      if (ratio >= cfg.adaptiveThreshold || histogramDistance(i - 1, i) >= cfg.histogramCut) hard.add(i);
    }

    // 2. 闪光过滤：切点前后 8 帧内画面又回到原样，说明只是一闪而过。
    const flashSpan = 8;
    bool isFlash(int i) {
      for (var a = i - 1; a >= math.max(0, i - flashSpan); a--) {
        for (var b = i + 1; b <= math.min(n - 1, a + flashSpan + 2); b++) {
          if (b - a >= 3 && _similar(a, b)) return true;
        }
      }
      return false;
    }

    final cuts = <int>[
      for (final i in hard)
        if (!isFlash(i)) i,
    ];

    // 3. 叠化：隔 0.5 秒前后差别大、两边各自稳定，取差别最大处（并列最大时取中间）。
    final k = math.max(5, (fps * 0.5).round());
    final across = List<double>.filled(n, 0);
    for (var i = k; i < n - k; i++) {
      across[i] = thumbDistance(i - k, i + k);
    }
    final qualified = <int>[];
    for (var i = 2 * k; i < n - 2 * k; i++) {
      if (cuts.any((c) => (c - i).abs() <= 2 * k)) continue;
      final d = across[i];
      if (d < 20 || histogramDistance(i - k, i + k) < cfg.gradualHistogram) continue;
      if (thumbDistance(i - 2 * k, i - k) > d * 0.35 || thumbDistance(i + k, i + 2 * k) > d * 0.35) continue;
      var peak = true;
      for (var j = math.max(k, i - k); j <= math.min(n - k - 1, i + k) && peak; j++) {
        if (across[j] > d + 1e-9) peak = false;
      }
      if (peak) qualified.add(i);
    }
    final gradual = <int>[];
    for (var g = 0; g < qualified.length;) {
      var end = g;
      while (end + 1 < qualified.length && qualified[end + 1] - qualified[end] <= 1) {
        end++;
      }
      final mid = qualified[(g + end + 1) ~/ 2]; // 突变时平台是 [s-k, s+k-1]，向上取整正好落在 s
      if (gradual.isEmpty || mid - gradual.last > 2 * k) gradual.add(mid);
      g = end + 1;
    }

    // 4. 合并，去掉距上一刀不足 0.5 秒的切点。
    final all = [...cuts, ...gradual]..sort();
    final minGap = math.max(1, (fps * 0.5).round());
    final kept = <int>[];
    for (final i in all) {
      if (kept.isEmpty ? i >= minGap : i - kept.last >= minGap) kept.add(i);
    }
    return [for (final i in kept) i / fps];
  }
}

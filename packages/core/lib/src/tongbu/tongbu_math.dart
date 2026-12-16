import 'dart:math' as math;
import 'dart:typed_data';

/// 机位对齐用到的数学：FFT、声音起伏曲线、允许只重叠一部分的相似度、只看相位的细对。都是纯计算，不读文件。

/// 读声音用的采样率：8000 Hz 单声道，说话的起伏都在里面，数据量小。
const int kSyncSampleRate = 8000;

/// 声音起伏曲线每格 80 个采样点（10 毫秒）。
const int kSyncHop = 80;

/// 起伏曲线每秒几格。
const double kSyncEnvRate = kSyncSampleRate / kSyncHop;

final Map<int, (Float64List, Float64List)> _twiddles = {};

(Float64List, Float64List) _twiddle(int n) => _twiddles.putIfAbsent(n, () {
  final c = Float64List(n ~/ 2), s = Float64List(n ~/ 2);
  for (var k = 0; k < n ~/ 2; k++) {
    c[k] = math.cos(2 * math.pi * k / n);
    s[k] = math.sin(2 * math.pi * k / n);
  }
  return (c, s);
});

/// 原地 FFT，长度必须是 2 的幂。[inverse] 时不除以长度。
void syncFft(Float64List re, Float64List im, {bool inverse = false}) {
  final n = re.length;
  if (n <= 1) return;
  for (var i = 1, j = 0; i < n; i++) {
    var bit = n >> 1;
    for (; j & bit != 0; bit >>= 1) {
      j ^= bit;
    }
    j ^= bit;
    if (i < j) {
      final tr = re[i], ti = im[i];
      re[i] = re[j];
      im[i] = im[j];
      re[j] = tr;
      im[j] = ti;
    }
  }
  final (cos, sin) = _twiddle(n);
  final sign = inverse ? 1.0 : -1.0;
  for (var len = 2; len <= n; len <<= 1) {
    final half = len >> 1, step = n ~/ len;
    for (var i = 0; i < n; i += len) {
      for (var k = 0, t = 0; k < half; k++, t += step) {
        final c = cos[t], s = sign * sin[t];
        final a = i + k, b = a + half;
        final xr = re[b] * c - im[b] * s, xi = re[b] * s + im[b] * c;
        re[b] = re[a] - xr;
        im[b] = im[a] - xi;
        re[a] += xr;
        im[a] += xi;
      }
    }
  }
}

int _pow2(int n) {
  var s = 1;
  while (s < n) {
    s <<= 1;
  }
  return s;
}

/// 一条声音的“起伏曲线”：每 10 毫秒一格，300~3400 Hz 分 24 个频带，看能量往上冲了多少，再减去附近半秒的平均，
/// 只留起伏（说话的字头、拍手、关门）。不同设备录同一场，音色、远近、回声都不一样，但起伏的节奏是一样的。
///
/// 一段一段喂 8000 Hz 单声道（-1~1），最后 [close] 拿结果；长录音不用整条放进内存。
class SyncEnvelope {
  static const _n = 512;
  static final Float64List _window = Float64List.fromList([
    for (var i = 0; i < _n; i++) 0.5 - 0.5 * math.cos(2 * math.pi * i / (_n - 1)),
  ]);
  static final List<(int, int)> _bands = () {
    final edges = [for (var i = 0; i <= 24; i++) 300 * math.pow(3400 / 300, i / 24)];
    final bins = <(int, int)>[];
    for (var b = 0; b < 24; b++) {
      var lo = -1, hi = -1;
      for (var k = 0; k <= _n ~/ 2; k++) {
        final f = k * kSyncSampleRate / _n;
        if (f >= edges[b] && f < edges[b + 1]) {
          if (lo < 0) lo = k;
          hi = k;
        }
      }
      bins.add((lo, hi));
    }
    return bins;
  }();

  final _pending = <double>[];
  final _flux = <double>[];
  Float64List? _last;
  final _re = Float64List(_n), _im = Float64List(_n);
  final _magA = Float64List(_n ~/ 2 + 1), _magB = Float64List(_n ~/ 2 + 1);

  /// 已经喂了多少个采样点。
  int samples = 0;

  void add(List<double> chunk) {
    samples += chunk.length;
    _pending.addAll(chunk);
    var start = 0;
    // 两帧装进一次复数 FFT（一帧当实部、一帧当虚部），快一倍。
    while (start + kSyncHop + _n <= _pending.length) {
      for (var i = 0; i < _n; i++) {
        _re[i] = _pending[start + i] * _window[i];
        _im[i] = _pending[start + kSyncHop + i] * _window[i];
      }
      syncFft(_re, _im);
      final a = _magA, b = _magB;
      for (var k = 0; k <= _n ~/ 2; k++) {
        final j = (_n - k) % _n;
        final xr = _re[k], xi = _im[k], yr = _re[j], yi = -_im[j];
        final p = xr + yr, q = xi + yi, u = xi - yi, v = xr - yr;
        a[k] = 0.5 * math.sqrt(p * p + q * q);
        b[k] = 0.5 * math.sqrt(u * u + v * v);
      }
      _frame(a);
      _frame(b);
      start += 2 * kSyncHop;
    }
    if (start > 0) _pending.removeRange(0, start);
  }

  void _frame(Float64List mag) {
    final bands = Float64List(24);
    for (var b = 0; b < 24; b++) {
      final (lo, hi) = _bands[b];
      var sum = 0.0;
      if (lo >= 0) {
        for (var k = lo; k <= hi; k++) {
          sum += mag[k];
        }
      }
      bands[b] = math.log(1 + sum * 50);
    }
    final last = _last;
    var flux = 0.0;
    if (last != null) {
      for (var b = 0; b < 24; b++) {
        final d = bands[b] - last[b];
        if (d > 0) flux += d;
      }
    }
    _flux.add(flux);
    _last = bands;
  }

  /// 剩下还能凑一帧的，补零和下一帧一起算（只补一次）。
  Float32List close() {
    if (_pending.length >= _n) {
      add(List.filled(kSyncHop, 0.0));
      samples -= kSyncHop;
    }
    _pending.clear();
    final n = _flux.length;
    final out = Float32List(n);
    final cum = Float64List(n + 1);
    for (var i = 0; i < n; i++) {
      cum[i + 1] = cum[i] + _flux[i];
    }
    for (var i = 0; i < n; i++) {
      final lo = math.max(0, i - 25), hi = math.min(n, i + 25);
      out[i] = _flux[i] - (cum[hi] - cum[lo]) / 50;
    }
    return out;
  }
}

/// 两条起伏曲线比出来的结果：[offset] 秒是 b 的开头在 a 的第几秒（可以是负的），[r] 是重叠部分的相关系数，
/// [score] 是 r × √重叠格数（重叠越长越可信），[second] 是隔开 2 秒以外第二像的位置的分数，[overlap] 是重叠多少秒。
/// [alternative] 不为 null 时说明两处差不多像（同一句话说了两遍），那是第二处的 offset。
typedef SyncMatch = ({double offset, double r, double score, double second, double overlap, double? alternative});

/// 至少重叠 3 秒才比。
const int kSyncMinOverlap = 300;

/// 最像的位置分数至少比第二像的高这么多倍，才算有把握；两处差不多时，这两处要比第三像的高这么多倍，才算“拿不准”（否则没对上）。
const double kSyncSure = 1.5;

/// 缓存一条曲线在某个长度下的频谱，同一个长文件跟很多段比时不重复算。
class SyncSpectra {
  final Map<(int, int), (Float64List, Float64List)> _cache = {};

  (Float64List, Float64List) of(int id, Float32List x, int size) => _cache.putIfAbsent((id, size), () {
    final re = Float64List(size), im = Float64List(size);
    for (var i = 0; i < x.length; i++) {
      re[i] = x[i];
    }
    syncFft(re, im);
    return (re, im);
  });
}

/// b 在 a 上每种错位下，只看重叠部分的相似度，找最像的。不够可信返回 null。
/// [ida]、[idb] 和 [spectra] 一起用来缓存频谱（不给就不缓存）。
SyncMatch? syncMatch(Float32List a, Float32List b, {SyncSpectra? spectra, int ida = -1, int idb = -1}) {
  final n = a.length, m = b.length;
  if (n < kSyncMinOverlap || m < kSyncMinOverlap) return null;
  final size = _pow2(n + m);
  final shared = spectra != null && ida >= 0 && idb >= 0;
  final cache = shared ? spectra : SyncSpectra();
  final (ar, ai) = cache.of(shared ? ida : 0, a, size);
  final (br, bi) = cache.of(shared ? idb : 1, b, size);
  final re = Float64List(size), im = Float64List(size);
  for (var k = 0; k < size; k++) {
    // A × conj(B)
    re[k] = ar[k] * br[k] + ai[k] * bi[k];
    im[k] = ai[k] * br[k] - ar[k] * bi[k];
  }
  syncFft(re, im, inverse: true);
  final ca = Float64List(n + 1), ca2 = Float64List(n + 1), cb = Float64List(m + 1), cb2 = Float64List(m + 1);
  for (var i = 0; i < n; i++) {
    ca[i + 1] = ca[i] + a[i];
    ca2[i + 1] = ca2[i] + a[i] * a[i];
  }
  for (var i = 0; i < m; i++) {
    cb[i + 1] = cb[i] + b[i];
    cb2[i + 1] = cb2[i] + b[i] * b[i];
  }
  // 每个错位 L（b[j] 对着 a[j+L]）的分数。
  final count = n + m - 1;
  final score = Float64List(count), rs = Float64List(count), ks = Int32List(count);
  for (var idx = 0; idx < count; idx++) {
    final lag = idx - (m - 1);
    final j0 = math.max(0, -lag), j1 = math.min(m, n - lag);
    final k = j1 - j0;
    if (k < kSyncMinOverlap) continue;
    final sab = re[(lag % size + size) % size] / size;
    final sa = ca[j1 + lag] - ca[j0 + lag], sa2 = ca2[j1 + lag] - ca2[j0 + lag];
    final sb = cb[j1] - cb[j0], sb2 = cb2[j1] - cb2[j0];
    final va = sa2 - sa * sa / k, vb = sb2 - sb * sb / k;
    if (va <= 1e-9 || vb <= 1e-9) continue;
    final r = (sab - sa * sb / k) / math.sqrt(va * vb);
    rs[idx] = r;
    ks[idx] = k;
    score[idx] = r * math.sqrt(k);
  }
  var best = 0;
  for (var i = 1; i < count; i++) {
    if (score[i] > score[best]) best = i;
  }
  // 第二像、第三像的位置（都隔开 2 秒以外）。
  var second = -1, third = -1;
  for (var i = 0; i < count; i++) {
    if ((i - best).abs() > 200 && (second < 0 || score[i] > score[second])) second = i;
  }
  for (var i = 0; i < count; i++) {
    if ((i - best).abs() > 200 && (i - second).abs() > 200 && (third < 0 || score[i] > score[third])) third = i;
  }
  double at(int i) => i < 0 ? 0.0 : math.max(0.0, score[i]);
  final z = score[best], z2 = at(second), z3 = at(third);
  if (rs[best] < 0.2 || z < 8) return null;
  // 最像的明显高出第二像的：有把握。两处差不多、但都明显高出其余的（同一句话说了两遍）：拿不准，两处都给。
  // 都差不多（分不出在哪）：没对上。
  final sure = z >= kSyncSure * z2;
  if (!sure && !(z2 >= kSyncSure * z3 && z2 >= 8)) return null;
  double sec(int idx) => (idx - (m - 1)) / kSyncEnvRate;
  return (
    offset: sec(best),
    r: rs[best],
    score: z,
    second: z2,
    overlap: ks[best] / kSyncEnvRate,
    alternative: sure ? null : sec(second),
  );
}

/// GCC-PHAT：只看相位、不管音色和回声，算 b 相对 a 晚了几个采样点（a[t] ≈ b[t − d]），精确到零点几个采样点。
/// 只在 ±[maxShift] 里找。
double syncGccPhat(Float64List a, Float64List b, int maxShift) {
  final size = _pow2(a.length + b.length);
  final ar = Float64List(size), ai = Float64List(size), br = Float64List(size), bi = Float64List(size);
  ar.setRange(0, a.length, a);
  br.setRange(0, b.length, b);
  syncFft(ar, ai);
  syncFft(br, bi);
  for (var k = 0; k < size; k++) {
    final re = ar[k] * br[k] + ai[k] * bi[k], im = ai[k] * br[k] - ar[k] * bi[k];
    final mag = math.sqrt(re * re + im * im) + 1e-12;
    ar[k] = re / mag;
    ai[k] = im / mag;
  }
  syncFft(ar, ai, inverse: true);
  double at(int d) => ar[(d % size + size) % size];
  var bestD = -maxShift;
  for (var d = -maxShift; d <= maxShift; d++) {
    if (at(d) > at(bestD)) bestD = d;
  }
  var frac = 0.0;
  if (bestD > -maxShift && bestD < maxShift) {
    final y0 = at(bestD - 1), y1 = at(bestD), y2 = at(bestD + 1);
    final den = y0 - 2 * y1 + y2;
    if (den.abs() > 1e-12) frac = 0.5 * (y0 - y2) / den;
  }
  return bestD + frac;
}

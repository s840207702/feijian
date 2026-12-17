import 'dart:math' as math;

import 'package:feijian_core/feijian_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme.dart';
import '../../widgets/fj_dialog.dart';

/// 幅度换成柱子高度（0～1）：按分贝画，说话轻重看得出差别，底噪贴着底。
/// 再压一压中间的，不然说话时一排都差不多高。
double waveHeight(double peak) => math.pow(((amplitudeDb(peak) + 46) / 46).clamp(0.0, 1.0), 1.8).toDouble();

/// 爆音的柱子画红的。
Color _barColor(double peak, Color normal) => TakeLevel.of(amplitudeDb(peak)) == TakeLevel.clip ? FjInk.danger : normal;

void _bar(Canvas canvas, double x, double width, double height, Size size, Paint paint) {
  final h = math.max(width, height * size.height);
  canvas.drawRRect(
    RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(x + width / 2, size.height / 2), width: width, height: h),
      Radius.circular(width / 2),
    ),
    paint,
  );
}

/// 正在录的波形：新的从右边进来，往左走；还没录到的地方是一排小点。
class LiveWavePainter extends CustomPainter {
  LiveWavePainter(this.peaks, {required this.count, this.faded = false});

  final List<double> peaks;

  /// 画的时候有几根：列表一直在长，靠它判断要不要重画。
  final int count;

  /// 暂停了：颜色变淡。
  final bool faded;

  static const _width = 3.0, _gap = 2.6;

  @override
  void paint(Canvas canvas, Size size) {
    final slots = (size.width / (_width + _gap)).floor();
    final dot = Paint()..color = const Color(0xFFE4DFF0);
    final live = Paint();
    final color = faded ? FjColors.purple.withValues(alpha: 0.35) : FjColors.purple;
    for (var i = 0; i < slots; i++) {
      final x = size.width - (i + 1) * (_width + _gap) + _gap;
      final at = count - 1 - i;
      if (at < 0) {
        _bar(canvas, x, _width, 0, size, dot);
      } else {
        _bar(canvas, x, _width, waveHeight(peaks[at]), size, live..color = _barColor(peaks[at], color));
      }
    }
  }

  @override
  bool shouldRepaint(LiveWavePainter old) => old.count != count || old.peaks != peaks || old.faded != faded;
}

/// 录好的一条：裁掉的首尾是灰的；放的时候播过的部分深、没播的浅。
class TakeWavePainter extends CustomPainter {
  TakeWavePainter(this.peaks, {required this.from, required this.to, this.playhead, this.strong = false});

  final List<double> peaks;

  /// 留下的这一段（0～1）。
  final double from;
  final double to;

  /// 放到留下那一段的哪里（0～1）。
  final double? playhead;
  final bool strong;

  static const _width = 2.4, _gap = 2.0;

  @override
  void paint(Canvas canvas, Size size) {
    if (peaks.isEmpty) return;
    final slots = (size.width / (_width + _gap)).floor();
    final paint = Paint();
    final head = playhead == null ? null : from + (to - from) * playhead!;
    final color = strong ? FjColors.purple : const Color(0xFFA68BD6);
    for (var i = 0; i < slots; i++) {
      final a = i * peaks.length ~/ slots, b = math.max(a + 1, (i + 1) * peaks.length ~/ slots);
      var top = 0.0;
      for (var k = a; k < b && k < peaks.length; k++) {
        top = math.max(top, peaks[k]);
      }
      final at = (i + 0.5) / slots;
      final kept = at >= from && at <= to;
      paint.color = !kept
          ? const Color(0xFFDEDBE6)
          : _barColor(top, head == null || at <= head ? color : color.withValues(alpha: 0.3));
      _bar(canvas, i * (_width + _gap), _width, waveHeight(top), size, paint);
    }
  }

  @override
  bool shouldRepaint(TakeWavePainter old) =>
      old.peaks != peaks || old.from != from || old.to != to || old.playhead != playhead || old.strong != strong;
}

/// 电平条：-48～0 dB，底子上分三段（太小、合适、爆音），亮到现在的音量；亮的部分整条一个颜色，到了哪段就是哪段的颜色。
class LevelPainter extends CustomPainter {
  LevelPainter(this.db);

  final double db;

  static double _x(double db) => ((db + 48) / 48).clamp(0.0, 1.0);

  @override
  void paint(Canvas canvas, Size size) {
    // 爆音那一段按真实比例只有一线宽，放宽到看得见。
    const clipFrom = -3.0;
    final zones = [
      (0.0, _x(TakeLevel.lowDb), FjInk.warning),
      (_x(TakeLevel.lowDb), _x(clipFrom), FjInk.success),
      (_x(clipFrom), 1.0, FjInk.danger),
    ];
    final level = _x(db);
    final now = zones.lastWhere((z) => level >= z.$1).$3;
    final paint = Paint();
    const gap = 3.0;
    for (final (from, to, color) in zones) {
      final left = from == 0 ? 0.0 : from * size.width + gap / 2;
      final right = to == 1 ? size.width : to * size.width - gap / 2;
      final rect = RRect.fromLTRBR(left, 0, right, size.height, Radius.circular(size.height / 2));
      canvas.drawRRect(rect, paint..color = color.withValues(alpha: 0.14));
      final lit = math.min(right, level * size.width);
      if (lit <= left) continue;
      canvas
        ..save()
        ..clipRRect(rect)
        ..drawRect(Rect.fromLTRB(left, 0, lit, size.height), paint..color = now)
        ..restore();
    }
  }

  @override
  bool shouldRepaint(LevelPainter old) => old.db != db;
}

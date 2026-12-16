import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart' show Ticker;
import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// 欢迎页底部翻涌的浪（5.36.2）：`shaders/welcome_waves.frag` 由显卡每帧实时画，不放视频文件，
/// 动起来不会一圈一圈重复。系统设置了“减弱动态效果”时浪停住不动；着色器加载不了时什么都不画。
class WelcomeWaves extends StatefulWidget {
  const WelcomeWaves({super.key});

  /// 测试里设成 true：浪停在固定的一刻（动着的浪会让 pumpAndSettle 一直等下去）。
  static bool still = false;

  /// 停住时画哪一刻（秒），挑了一个浪头比较好看的时候；测试里也用它一帧一帧截动图。
  static final stillTime = ValueNotifier<double>(6);

  @override
  State<WelcomeWaves> createState() => _WelcomeWavesState();
}

class _WelcomeWavesState extends State<WelcomeWaves> with SingleTickerProviderStateMixin {
  static Future<ui.FragmentProgram?>? _program;

  final _time = ValueNotifier<double>(WelcomeWaves.stillTime.value);
  late final Ticker _ticker = createTicker((elapsed) {
    _time.value = WelcomeWaves.stillTime.value + elapsed.inMicroseconds / 1e6;
  });
  ui.FragmentShader? _shader;

  @override
  void initState() {
    super.initState();
    (_program ??= ui.FragmentProgram.fromAsset(
      'shaders/welcome_waves.frag',
    ).then<ui.FragmentProgram?>((p) => p, onError: (_) => null)).then((p) {
      if (!mounted || p == null) return;
      setState(() => _shader = p.fragmentShader());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final moving = !WelcomeWaves.still && !underTest && !MediaQuery.disableAnimationsOf(context);
    if (moving && !_ticker.isActive) {
      _ticker.start();
    } else if (!moving && _ticker.isActive) {
      _ticker.stop();
      _time.value = WelcomeWaves.stillTime.value;
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _time.dispose();
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    if (shader == null) return const SizedBox.expand();
    return RepaintBoundary(
      child: CustomPaint(size: Size.infinite, painter: _WavesPainter(shader, _time)),
    );
  }
}

class _WavesPainter extends CustomPainter {
  _WavesPainter(this.shader, this.time) : super(repaint: Listenable.merge([time, WelcomeWaves.stillTime]));

  final ui.FragmentShader shader;
  final ValueNotifier<double> time;

  @override
  void paint(Canvas canvas, Size size) {
    shader
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, WelcomeWaves.still || underTest ? WelcomeWaves.stillTime.value : time.value);
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(_WavesPainter old) => old.shader != shader;
}

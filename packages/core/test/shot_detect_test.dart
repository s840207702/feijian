import 'dart:math' as math;
import 'dart:typed_data';

import 'package:feijian_core/feijian_core.dart';
import 'package:test/test.dart';

const w = 64, h = 36, fps = 30.0;

Uint8List solid(int r, int g, int b) {
  final f = Uint8List(w * h * 3);
  for (var i = 0; i < w * h; i++) {
    f[i * 3] = r;
    f[i * 3 + 1] = g;
    f[i * 3 + 2] = b;
  }
  return f;
}

/// 左右两块颜色（让画面有结构），[shift] 让分界线移动（模拟运动）。
Uint8List split(List<int> left, List<int> right, {int shift = 32}) {
  final f = Uint8List(w * h * 3);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final c = x < shift ? left : right;
      final i = (y * w + x) * 3;
      f[i] = c[0];
      f[i + 1] = c[1];
      f[i + 2] = c[2];
    }
  }
  return f;
}

/// 每帧都完全不同的黑白噪点（极端的快速运动），颜色分布保持一致。
Uint8List noise(math.Random rng) {
  final f = Uint8List(w * h * 3);
  for (var i = 0; i < w * h; i++) {
    final v = rng.nextBool() ? 255 : 0;
    f[i * 3] = v;
    f[i * 3 + 1] = v;
    f[i * 3 + 2] = v;
  }
  return f;
}

Uint8List blend(Uint8List a, Uint8List b, double t) =>
    Uint8List.fromList([for (var i = 0; i < a.length; i++) (a[i] * (1 - t) + b[i] * t).round()]);

List<double> detect(Iterable<Uint8List> frames, {ShotSensitivity s = ShotSensitivity.medium}) {
  final d = ShotDetector(width: w, height: h, fps: fps, sensitivity: s);
  frames.forEach(d.addFrame);
  return d.finish();
}

void main() {
  final red = [220, 40, 40], blue = [30, 60, 200], green = [40, 180, 60], yellow = [230, 210, 40];

  test('硬切：切在新画面的第一帧', () {
    final frames = [
      for (var i = 0; i < 45; i++) split(red, blue, shift: 20 + i % 3),
      for (var i = 0; i < 45; i++) split(green, yellow, shift: 40 - i % 3),
    ];
    expect(detect(frames), [45 / fps]);
  });

  test('快速运动不被切碎；运动切到静止画面（逐像素差不突出）也能切出来', () {
    final rng = math.Random(1);
    final frames = [for (var i = 0; i < 60; i++) noise(rng), for (var i = 0; i < 45; i++) split(red, blue)];
    expect(detect(frames), [60 / fps]);
  });

  test('闪白两帧后回到原画面：不算切换', () {
    final frames = [
      for (var i = 0; i < 40; i++) split(red, blue),
      solid(255, 255, 255),
      solid(255, 255, 255),
      for (var i = 0; i < 40; i++) split(red, blue),
    ];
    expect(detect(frames), isEmpty);
  });

  test('1 秒叠化：在转场中间切一刀', () {
    final a = split(red, blue), b = split(yellow, green, shift: 10);
    final frames = [
      for (var i = 0; i < 45; i++) a,
      for (var i = 0; i < 30; i++) blend(a, b, (i + 1) / 31),
      for (var i = 0; i < 45; i++) b,
    ];
    final cuts = detect(frames);
    expect(cuts, hasLength(1));
    expect(cuts.single, closeTo(60 / fps, 0.35));
  });

  test('缓慢平移（画面持续变化、两边都不稳定）：不当成叠化', () {
    final frames = [for (var i = 0; i < 150; i++) split(red, blue, shift: (i * 64 / 150).round())];
    expect(detect(frames), isEmpty);
  });

  test('距上一刀不足 0.5 秒的切点去掉', () {
    final frames = [
      for (var i = 0; i < 30; i++) split(red, blue),
      for (var i = 0; i < 6; i++) split(green, yellow),
      for (var i = 0; i < 30; i++) solid(250, 250, 250),
    ];
    expect(detect(frames), [30 / fps]);
  });

  test('灵敏度：亮度小幅跳变，“低”档不切，“高”档切在跳变处', () {
    // 亮度 120→150：内容变化 10，只达到“高”档的突变门槛；“中”档由叠化规则在同一位置切开。
    final frames = [
      for (var i = 0; i < 45; i++) solid(120, 120, 120),
      for (var i = 0; i < 45; i++) solid(150, 150, 150),
    ];
    expect(detect(frames, s: ShotSensitivity.low), isEmpty);
    expect(detect(frames, s: ShotSensitivity.medium), [45 / fps]);
    expect(detect(frames, s: ShotSensitivity.high), [45 / fps]);
  });

  test('检测用尺寸和帧率', () {
    expect(shotFrameSize(1920, 1080), (64, 36));
    expect(shotFrameSize(1080, 1920), (36, 64));
    expect(shotFrameSize(0, 0), (64, 36));
    expect(shotDetectFps('30000/1001'), closeTo(29.97, 0.01));
    expect(shotDetectFps('25/1'), 25);
    expect(shotDetectFps('60/1'), 30);
    expect(shotDetectFps('50'), 25);
    expect(shotDetectFps('120/1'), 30);
    expect(shotDetectFps(null), 30);
    expect(shotDetectFps('0/0'), 30);
  });
}

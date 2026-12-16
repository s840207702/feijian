import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feijian_core/feijian_core.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

/// 给 FFmpeg 用的壳图文件，存在 [dir] 里。每次启动后第一次用到时重画（不到一秒），同一次运行里再用直接拿文件：
/// 画法或机型尺寸改了，不会用到上次运行留下的旧图。同一个壳同时要两次，只画一次。
/// 先写临时文件再改名，画到一半退出不会留下坏图。
Future<String> phoneFrameFile(PhoneModel model, Directory dir) {
  final index = model.spec.finishes.indexOf(model.finish);
  final path = p.join(dir.path, 'frames', '${model.spec.id}_$index${model.landscape ? '_横' : ''}.png');
  return _drawn[path] ??= _draw(model, path)
    ..catchError((_) {
      _drawn.remove(path);
      return path;
    });
}

final Map<String, Future<String>> _drawn = {};

Future<String> _draw(PhoneModel model, String path) async {
  final png = await renderPhoneFrame(model.spec, model.finish, landscape: model.landscape);
  final file = File(path);
  await file.parent.create(recursive: true);
  final tmp = File('$path.${DateTime.now().microsecondsSinceEpoch}.tmp');
  await tmp.writeAsBytes(png, flush: true);
  await tmp.rename(path);
  return path;
}

/// 按 [PhoneSpec] 画手机壳，返回 PNG：屏幕位置透明，其余是金属边框、黑边、开孔和按键。
///
/// [landscape]：横放，竖着画好的壳逆时针转 90°（摄像头在左），和 [PhoneModel] 横放时的屏幕位置一一对上。
Future<Uint8List> renderPhoneFrame(PhoneSpec spec, PhoneFinish finish, {bool landscape = false}) async {
  final l = spec.layout;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  if (landscape) {
    // 竖放图上的点 (x, y) → (y, 竖放宽 - x)。
    canvas
      ..translate(0, l.frameWidth.toDouble())
      ..rotate(-math.pi / 2);
  }
  paintPhoneFrame(canvas, spec, finish);
  final picture = recorder.endRecording();
  final image = landscape
      ? await picture.toImage(l.frameHeight, l.frameWidth)
      : await picture.toImage(l.frameWidth, l.frameHeight);
  picture.dispose();
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return bytes!.buffer.asUint8List();
}

/// 画法（从下往上）：按键 → 金属边框（底色 + 外沿暗线 + 一道反光 + 内沿接缝）→ 黑边（玻璃下的黑色边框）→ 开孔。
/// 光从左上方来：左上亮、右下暗，反光在两个对角最强。
void paintPhoneFrame(Canvas c, PhoneSpec spec, PhoneFinish finish) {
  final l = spec.layout;
  final metal = Color(finish.metal), hi = Color(finish.highlight), sh = Color(finish.shadow);
  final body = Rect.fromLTWH(l.bodyX, l.bodyY, l.bodyWidth, l.bodyHeight);
  final outer = RRect.fromRectAndRadius(body, Radius.circular(l.bodyRadius));
  final inner = outer.deflate(l.metal);
  final screen = RRect.fromRectAndRadius(
    Rect.fromLTWH(l.screenX, l.screenY, l.screenWidth, l.screenHeight),
    Radius.circular(l.screenRadius),
  );
  final light = Paint()..isAntiAlias = true;

  // 1. 按键：凸出机身的部分。伸进机身的那段被边框盖住。
  final depth = spec.buttonDepth * l.pxPerMm;
  for (final b in spec.buttons.where((b) => !b.flush)) {
    final top = l.bodyY + b.top * l.pxPerMm, len = b.length * l.pxPerMm;
    final x = b.right ? body.right - depth : body.left - depth;
    final r = Rect.fromLTWH(x, top, depth * 2, len);
    final rr = RRect.fromRectAndRadius(r, Radius.circular(depth * 0.9));
    // 横向：外侧暗、中间亮，像一根圆柱。
    c.drawRRect(
      rr,
      Paint()
        ..shader = ui.Gradient.linear(
          b.right ? r.centerRight : r.centerLeft,
          b.right ? r.centerLeft : r.centerRight,
          [sh, metal, hi, metal],
          [0, 0.3, 0.55, 1],
        ),
    );
    c.drawRRect(
      rr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = sh.withValues(alpha: 0.7),
    );
  }

  // 2. 金属边框。
  final band = Path()
    ..fillType = PathFillType.evenOdd
    ..addRRect(outer)
    ..addRRect(inner);
  c.drawPath(
    band,
    Paint()
      ..shader = ui.Gradient.linear(
        body.topLeft,
        body.bottomRight,
        [Color.lerp(metal, hi, 0.35)!, metal, Color.lerp(metal, sh, 0.25)!, metal, Color.lerp(metal, hi, 0.2)!],
        [0, 0.3, 0.55, 0.8, 1],
      ),
  );
  // 一道反光：直边中框是窄而亮的一条，曲面中框宽而柔。
  final shineWidth = l.metal * (!spec.curved ? 0.22 : 0.4);
  c.drawRRect(
    outer.deflate(l.metal * (!spec.curved ? 0.32 : 0.4)),
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = shineWidth
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, shineWidth * (!spec.curved ? 0.25 : 0.6))
      ..shader = ui.Gradient.linear(
        body.topLeft,
        body.bottomRight,
        [
          hi.withValues(alpha: 0.95),
          hi.withValues(alpha: 0.35),
          hi.withValues(alpha: 0.75),
          hi.withValues(alpha: 0.3),
          hi.withValues(alpha: 0.85),
        ],
        [0, 0.25, 0.5, 0.75, 1],
      ),
  );
  // 第二道反光：靠近玻璃的内沿，细而淡，边框看起来有倒角、不是一块平面。
  c.drawRRect(
    outer.deflate(l.metal * 0.78),
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = l.metal * 0.1
      ..shader = ui.Gradient.linear(
        body.topLeft,
        body.bottomRight,
        [hi.withValues(alpha: 0.7), hi.withValues(alpha: 0.15), hi.withValues(alpha: 0.5), hi.withValues(alpha: 0.12)],
        [0, 0.35, 0.65, 1],
      ),
  );
  // 外沿：一圈暗线，轮廓清楚。
  c.drawRRect(
    outer.deflate(0.75),
    light
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = sh.withValues(alpha: 0.9),
  );
  // 天线隔断：横穿边框的细条。
  if (spec.antennaLines) {
    final w = 0.55 * l.pxPerMm;
    final paint = Paint()..color = Color.lerp(metal, sh, 0.55)!.withValues(alpha: 0.85);
    // 上下边各一道，左右两边靠近圆角各一道。
    for (final x in [body.left + body.width * 0.74, body.left + body.width * 0.26]) {
      c.drawRect(Rect.fromLTWH(x, body.top, w, l.metal), paint);
      c.drawRect(Rect.fromLTWH(x, body.bottom - l.metal, w, l.metal), paint);
    }
    for (final y in [body.top + l.bodyRadius * 1.05, body.bottom - l.bodyRadius * 1.05]) {
      c.drawRect(Rect.fromLTWH(body.left, y, l.metal, w), paint);
      c.drawRect(Rect.fromLTWH(body.right - l.metal, y, l.metal, w), paint);
    }
  }
  // 和边框齐平的按键（相机控制）：一道嵌在边框里的深色玻璃面。
  for (final b in spec.buttons.where((b) => b.flush)) {
    final top = l.bodyY + b.top * l.pxPerMm, len = b.length * l.pxPerMm;
    final w = l.metal * 0.55;
    final x = b.right ? body.right - l.metal * 0.78 : body.left + l.metal * 0.23;
    final rr = RRect.fromRectAndRadius(Rect.fromLTWH(x, top, w, len), Radius.circular(w / 2));
    c.drawRRect(rr, Paint()..color = Color.lerp(metal, sh, 0.6)!);
    c.drawRRect(
      rr,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = hi.withValues(alpha: 0.5),
    );
  }

  // 3. 黑边：边框内沿到屏幕之间。
  final glass = Path()
    ..fillType = PathFillType.evenOdd
    ..addRRect(inner)
    ..addRRect(screen);
  c.drawPath(glass, Paint()..color = const Color(0xFF050506));
  // 金属和玻璃的接缝：一道很暗的线，再往里一点玻璃边缘的微弱反光。
  c.drawRRect(
    inner,
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..color = const Color(0xE6000000),
  );
  c.drawRRect(
    inner.deflate(2.5),
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..color = const Color(0x1AFFFFFF),
  );

  // 4. 开孔：画在屏幕上面（加壳时壳叠在画面上）。
  // 开孔中心：默认居中，一加这类在左上角。
  final cx = spec.cutoutLeft == null
      ? l.screenX + l.screenWidth / 2
      : l.screenX + spec.cutoutLeft! + spec.cutoutWidth / 2;
  switch (spec.cutout) {
    case PhoneCutout.pill:
      final island = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx, l.screenY + spec.cutoutTop + spec.cutoutHeight / 2),
          width: spec.cutoutWidth,
          height: spec.cutoutHeight,
        ),
        Radius.circular(spec.cutoutHeight / 2),
      );
      c.drawRRect(island, Paint()..color = const Color(0xFF000000));
      _lens(c, Offset(island.right - spec.cutoutHeight / 2, island.center.dy), spec.cutoutHeight * 0.26);
    case PhoneCutout.punchHole:
      final r = spec.cutoutWidth / 2;
      final center = Offset(cx, l.screenY + spec.cutoutTop + r);
      c.drawCircle(center, r, Paint()..color = const Color(0xFF000000));
      c.drawCircle(
        center,
        r - 1,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = const Color(0xFF1A1A1C),
      );
      _lens(c, center, r * 0.55);
  }
}

/// 摄像头镜片：深蓝黑色，左上一点反光。
void _lens(Canvas c, Offset center, double r) {
  c.drawCircle(
    center,
    r,
    Paint()..shader = ui.Gradient.radial(center, r, [const Color(0xFF1E2638), const Color(0xFF07090E)], [0, 1]),
  );
  c.drawCircle(
    center,
    r,
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = r * 0.18
      ..color = const Color(0xFF121317),
  );
  c.drawCircle(center + Offset(-r * 0.32, -r * 0.32), r * 0.22, Paint()..color = const Color(0x40FFFFFF));
}

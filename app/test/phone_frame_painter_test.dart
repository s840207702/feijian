import 'dart:io';
import 'dart:ui' as ui;

import 'package:feijian/src/features/protect/phone_frame_painter.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 画出来的壳（竖放、横放）：屏幕位置透明、边框不透明、机身外面透明。
/// 设了环境变量 FEIJIAN_FRAME_OUT 时把每种机型、每种配色的壳图存到那个目录（看样稿用）。
void main() {
  final out = Platform.environment['FEIJIAN_FRAME_OUT'];

  for (final spec in phoneSpecs) {
    testWidgets('${spec.label}：屏幕透明、边框不透明', (tester) async {
      await tester.runAsync(() async {
        final l = spec.layout;
        for (final (finish, landscape) in [for (final f in spec.finishes) (f, false), (spec.finishes.first, true)]) {
          final png = await renderPhoneFrame(spec, finish, landscape: landscape);
          if (out != null) {
            File(p.join(out, '${spec.id}_${finish.name}${landscape ? '_横' : ''}.png'))
              ..createSync(recursive: true)
              ..writeAsBytesSync(png);
          }
          final codec = await ui.instantiateImageCodec(png);
          final image = (await codec.getNextFrame()).image;
          expect((
            image.width,
            image.height,
          ), landscape ? (l.frameHeight, l.frameWidth) : (l.frameWidth, l.frameHeight));
          final rgba = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
          // 坐标都按竖放写；横放时竖放的像素 (x, y) 在 (y, 竖放宽 - 1 - x)。
          int alpha(double x, double y) {
            final (px, py) = landscape ? (y.round(), l.frameWidth - 1 - x.round()) : (x.round(), y.round());
            return rgba.getUint8((py * image.width + px) * 4 + 3);
          }

          // 屏幕中间、屏幕下半部靠边处都透明。
          expect(alpha(l.screenX + l.screenWidth / 2, l.screenY + l.screenHeight / 2), 0);
          expect(alpha(l.screenX + 4, l.screenY + l.screenHeight * 0.6), 0);
          // 左边框中间、黑边中间不透明。
          expect(alpha(l.bodyX + l.metal / 2, l.bodyY + l.bodyHeight * 0.8), 255);
          expect(alpha(l.bodyX + l.metal + (l.border - l.metal) / 2, l.bodyY + l.bodyHeight * 0.8), 255);
          // 左上角机身外面透明。
          expect(alpha(1, 1), 0);
          image.dispose();
        }
      });
    });
  }
}

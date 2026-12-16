import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:feijian/src/features/protect/phone_frame_painter.dart';
import 'package:feijian/src/features/protect/protect_controller.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian_core/feijian_core.dart';
import 'package:feijian_engine/feijian_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 每个机型、每种配色真的加壳一遍（图片），每个机型再加壳一段视频、一张横图、一段横屏视频（横放的手机），逐点检查：
/// 壳外透明、边框不透明、画面铺满屏幕开口（直边和圆角都不漏缝）、开孔是黑的。
///
/// 跑一遍要几分钟，平时不跑：加了新机型或改了画法时，设环境变量 FEIJIAN_ALL_PHONES=<目录> 再跑，
/// 成品会存到那个目录里，方便看图。
void main() {
  final out = Platform.environment['FEIJIAN_ALL_PHONES'];
  final executor = ProcessMediaExecutor(FfmpegBinaries.locate());
  late Directory tmp;
  late ProtectController controller;
  late String still;
  late String clip;
  late String wideStill;
  late String wideClip;

  setUpAll(() async {
    if (out == null) return;
    tmp = await Directory.systemTemp.createTemp('protect_all_phones');
    controller = ProtectController(
      EngineService.withExecutor(executor),
      frameFor: (m) => phoneFrameFile(m, Directory(p.join(tmp.path, 'frames'))),
      outputBase: () => out,
      workDir: Directory(p.join(tmp.path, 'work')),
    );
    still = p.join(tmp.path, '竖图.png');
    clip = p.join(tmp.path, '竖屏.mp4');
    wideStill = p.join(tmp.path, '横图.png');
    wideClip = p.join(tmp.path, '横屏.mp4');
    for (final args in [
      ['-f', 'lavfi', '-i', 'testsrc2=s=1920x1080:d=1', '-frames:v', '1', wideStill],
      [
        '-f', 'lavfi', '-i', 'testsrc2=s=1920x1080:r=30:d=1', //
        '-f', 'lavfi', '-i', 'sine=d=1', '-c:a', 'aac', '-shortest', '-pix_fmt', 'yuv420p', wideClip,
      ],
      ['-f', 'lavfi', '-i', 'testsrc2=s=1080x1920:d=1', '-frames:v', '1', still],
      [
        '-f', 'lavfi', '-i', 'testsrc2=s=1080x1920:r=30:d=1', //
        '-f', 'lavfi', '-i', 'sine=d=1', '-c:a', 'aac', '-shortest', '-pix_fmt', 'yuv420p', clip,
      ],
    ]) {
      final r = await executor.run(['-y', '-loglevel', 'error', ...args]);
      expect(r.ok, isTrue, reason: r.log);
    }
  });

  tearDownAll(() async {
    if (out == null) return;
    controller.dispose();
    await tmp.delete(recursive: true);
  });

  /// 解出第一帧的 RGBA。
  Future<(Uint8List, int, int)> rgba(String file) async {
    final probe = await executor.probe(file);
    final raw = p.join(tmp.path, 'frame.rgba');
    final r = await executor.run([
      '-y', '-loglevel', 'error', '-i', file, '-frames:v', '1', //
      '-vf', 'format=rgba', '-f', 'rawvideo', '-pix_fmt', 'rgba', raw,
    ]);
    expect(r.ok, isTrue, reason: r.log);
    return (File(raw).readAsBytesSync(), probe.width!, probe.height!);
  }

  /// 逐点检查。成品可能被等比缩小过（图片超过 1.95 MB），坐标按比例换算。
  void check(String what, PhoneModel m, (Uint8List, int, int) frame) {
    final (px, w, h) = frame;
    expect(h / w, closeTo(m.frameHeight / m.frameWidth, 0.01), reason: '$what 比例');
    final k = w / m.frameWidth;
    final l = m.spec.layout;
    // 坐标都按竖放写；横放时竖放的点 (x, y) 在 (y, 竖放宽 - 1 - x)。
    List<int> at(double ax, double ay) {
      final (x, y) = m.landscape ? (ay, l.frameWidth - 1 - ax) : (ax, ay);
      final i = ((y * k).round().clamp(0, h - 1) * w + (x * k).round().clamp(0, w - 1)) * 4;
      return px.sublist(i, i + 4);
    }

    void alpha(String where, double x, double y, Matcher m) =>
        expect(at(x, y)[3], m, reason: '$what：$where ($x, $y) 的透明度');

    final midY = l.frameHeight / 2;
    alpha('左上角壳外', 2, 2, lessThan(15));
    alpha('右下角壳外', l.frameWidth - 3, l.frameHeight - 3, lessThan(15));
    // 机身中间高度两侧没有按键。
    alpha('左侧壳外', 1, midY, lessThan(15));
    alpha('右侧壳外', l.frameWidth - 2, midY, lessThan(15));
    alpha('左边金属边框', l.bodyX + l.metal / 2, midY, greaterThan(240));
    alpha('右边金属边框', l.bodyX + l.bodyWidth - l.metal / 2, midY, greaterThan(240));
    alpha('屏幕中间', l.frameWidth / 2, midY, greaterThan(240));
    // 屏幕开口边缘往里 1.5 像素：画面要铺到这里，不能露出透明缝。
    alpha('屏幕左边缘', l.screenX + 1.5, midY, greaterThan(240));
    alpha('屏幕右边缘', l.screenX + l.screenWidth - 1.5, midY, greaterThan(240));
    alpha('屏幕底边缘', l.frameWidth / 2, l.screenY + l.screenHeight - 1.5, greaterThan(240));
    // 圆角：沿 45° 对角线，开口圆弧往里 3 像素。
    final r = l.screenRadius, d = r * (1 - 0.7071) + 3;
    alpha('屏幕左下圆角', l.screenX + d, l.screenY + l.screenHeight - d, greaterThan(240));
    alpha('屏幕右下圆角', l.screenX + l.screenWidth - d, l.screenY + l.screenHeight - d, greaterThan(240));
    // 开孔中心是黑的（镜片是深色）。
    final s = m.spec;
    final cx = s.cutoutLeft == null ? l.screenX + l.screenWidth / 2 : l.screenX + s.cutoutLeft! + s.cutoutWidth / 2;
    final hole = at(
      s.cutout == PhoneCutout.pill ? cx - s.cutoutWidth / 4 : cx,
      l.screenY + s.cutoutTop + s.cutoutHeight / 2,
    );
    expect(hole[3], greaterThan(240), reason: '$what：开孔不透明');
    expect(hole.take(3).every((c) => c < 70), isTrue, reason: '$what：开孔是黑的 $hole');
  }

  for (final spec in phoneSpecs) {
    test('${spec.label}：每种配色的图片、一段视频', () async {
      if (out == null) return markTestSkipped('设 FEIJIAN_ALL_PHONES=<目录> 才跑');
      for (final finish in spec.finishes) {
        final m = PhoneModel(spec, finish);
        controller.setModel(m);
        final r = await controller.handleImages([still], chooseCompress: () async => false);
        final named = p.join(out, '${spec.id}_${finish.name}.png');
        File(r!.outputs.single).renameSync(named);
        check('${m.key} 图片', m, await rgba(named));
      }
      final m = PhoneModel(spec);
      controller.setModel(m);
      final done = Completer<ProtectResult>();
      expect(await controller.handleVideos([clip], onDone: done.complete), isNull);
      final r = await done.future.timeout(const Duration(minutes: 2));
      final named = p.join(out, '${spec.id}.mov');
      File(r.outputs.single).renameSync(named);
      final probe = await executor.probe(named);
      expect(probe.hasAudio, isTrue);
      check('${m.key} 视频', m, await rgba(named));

      // 横图、横屏视频：横放的手机。
      final wide = m.orientedFor(2, 1);
      final ri = await controller.handleImages([wideStill], chooseCompress: () async => false);
      final wideImage = p.join(out, '${spec.id}_横.png');
      File(ri!.outputs.single).renameSync(wideImage);
      check('${m.key} 横图', wide, await rgba(wideImage));
      final wideDone = Completer<ProtectResult>();
      expect(await controller.handleVideos([wideClip], onDone: wideDone.complete), isNull);
      final rv = await wideDone.future.timeout(const Duration(minutes: 2));
      final wideVideo = p.join(out, '${spec.id}_横.mov');
      File(rv.outputs.single).renameSync(wideVideo);
      check('${m.key} 横屏视频', wide, await rgba(wideVideo));
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}

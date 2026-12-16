import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:feijian/src/app.dart';
import 'package:feijian/src/features/protect/protect_page.dart';
import 'package:feijian/src/services/app_settings.dart';
import 'package:feijian/src/services/desktop_paths.dart';
import 'package:feijian/src/services/desktop_window.dart';
import 'package:feijian/src/services/engine_service.dart';
import 'package:feijian/src/services/file_clipboard.dart';
import 'package:feijian_core/feijian_core.dart'
    show PhoneModel, kFramedImageTargetBytes, kTransparentMaxEdge, phoneSpecById;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show SizedBox, ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;

/// 在真实桌面 App 里跑加壳（展台）：壳图现画，单张图片、横图、换机型颜色后“再出一张”、Android 壳、单个视频、
/// 图片和视频拼贴、批量、图片视频一起拖，并截图成品。
///
/// flutter test integration_test/protect_e2e_test.dart -d macos \
///   --dart-define=FEIJIAN_E2E_VIDEO=/path/to/video.mp4 --dart-define=FEIJIAN_E2E_OUT=/path/to/output_dir
const _video = String.fromEnvironment('FEIJIAN_E2E_VIDEO');
const _out = String.fromEnvironment('FEIJIAN_E2E_OUT');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('加壳：图片、视频、拼贴', (tester) async {
    expect(_video, isNotEmpty);
    expect(_out, isNotEmpty);
    final outDir = Directory(_out);
    if (outDir.existsSync()) outDir.deleteSync(recursive: true);
    outDir.createSync(recursive: true);
    final desktop = Directory(p.join(outDir.path, 'Desktop'))..createSync();
    DesktopPaths.debugDesktopOverride = desktop.path;
    DesktopPaths.suppressAutoReveal = true;
    FileClipboard.enabled = false;

    // [busy]：页面上有一直在转的东西（处理中），只等几帧，不等动画停。
    Future<void> shot(String name, {bool busy = false}) async {
      if (busy) {
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      } else {
        await tester.pumpAndSettle(
          const Duration(milliseconds: 100),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 20),
        );
      }
      final view = binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.flutterView.physicalSize);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(p.join(outDir.path, '$name.png')).writeAsBytes(png!.buffer.asUint8List());
    }

    Future<void> settle(Future<void> f) async {
      var done = false;
      unawaited(f.whenComplete(() => done = true));
      for (var i = 0; i < 1200 && !done; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(done, isTrue, reason: '处理超时');
    }

    // 设置写到输出目录里的新文件：不动本机真实的设置，每次都从默认机型开始。
    final settingsFile = File(p.join(outDir.path, 'settings.json'));
    if (settingsFile.existsSync()) settingsFile.deleteSync();
    AppSettings.instance = AppSettings(settingsFile);
    await DesktopWindow.setUp();
    final engine = await EngineService.create();
    expect(engine.isAvailable, isTrue, reason: engine.unavailableReason);
    final executor = engine.executor!;

    // 素材：从样例视频截一张图
    final still = p.join(outDir.path, '样例截图.png');
    final grab = await executor.run(['-y', '-loglevel', 'error', '-ss', '3', '-i', _video, '-frames:v', '1', still]);
    expect(grab.ok, isTrue, reason: grab.log);

    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('加壳'));
    await tester.pumpAndSettle();
    // 默认是清单里第一个机型。
    final standard = PhoneModel.standard();
    expect(find.text(standard.label), findsOneWidget);
    await shot('protect_1_idle');

    final page = tester.state<ProtectPageState>(find.byType(ProtectPage));
    final c = page.debugController;

    // 1. 单张图片（iOS）：出成片
    await settle(page.debugDrop([still]));
    expect(c.canRedo, isFalse);
    final iosPng = desktop.listSync().whereType<File>().singleWhere((f) => f.path.endsWith('.png'));
    expect(p.basename(iosPng.path), startsWith('已加壳_样例截图_'));
    // 按壳的原尺寸出图；超过 1.95 MB 的（细节多的实拍画面）会按 4.0 的规则等比缩小到达标。
    final ios = await executor.probe(iosPng.path);
    expect(iosPng.lengthSync(), lessThan(kFramedImageTargetBytes));
    // 样例视频横的竖的都有：按截图方向选横放、竖放的壳来比
    final stillProbe = await executor.probe(still);
    final o = standard.orientedFor(stillProbe.displayWidth, stillProbe.displayHeight);
    if ((ios.width, ios.height) != (o.frameWidth, o.frameHeight)) {
      expect(ios.width!, lessThan(o.frameWidth));
      expect(ios.height! / ios.width!, closeTo(o.frameHeight / o.frameWidth, 0.01));
    }

    // 1b. 横图：用横放的手机。
    final wideStill = p.join(outDir.path, '横图.png');
    final cut = await executor.run(['-y', '-loglevel', 'error', '-i', still, '-vf', 'crop=iw:iw*9/16', wideStill]);
    expect(cut.ok, isTrue, reason: cut.log);
    await settle(page.debugDrop([wideStill]));
    final widePng = desktop.listSync().whereType<File>().singleWhere((f) => p.basename(f.path).startsWith('已加壳_横图_'));
    final wide = await executor.probe(widePng.path);
    final wideModel = standard.orientedFor(2, 1);
    expect(wide.height! / wide.width!, closeTo(wideModel.frameHeight / wideModel.frameWidth, 0.01));
    await widePng.copy(p.join(outDir.path, 'protect_result_wide.png'));

    await shot('protect_1a_stage_wide');

    // 2. 换成小米 15、浅绿色：点品牌跳到小米 17，点旁边那台到小米 15，点颜色圆点。
    await tester.tap(find.bySemanticsLabel('品牌小米'));
    await tester.pumpAndSettle();
    expect(c.model.spec.id, 'xiaomi17');
    await shot('protect_1b_brand');
    await tester.tap(find.bySemanticsLabel('小米 15'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('颜色浅绿色'));
    await tester.pumpAndSettle();
    final xiaomi = PhoneModel(phoneSpecById('xiaomi15')!, phoneSpecById('xiaomi15')!.finishes[2]);
    expect(c.model, xiaomi);
    // 记住了选择（下次打开还是它）。
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(settingsFile.readAsStringSync(), contains(xiaomi.key));
    // 换过机型颜色：出现“按这个再出一张”，点了把上一次的横图按小米 15 再出一张
    expect(c.canRedo, isTrue);
    expect(find.text('按这个再出一张'), findsOneWidget);
    await shot('protect_1d_xiaomi');
    await tester.tap(find.bySemanticsLabel('按这个再出一张'));
    for (var i = 0; i < 300 && c.canRedo; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    for (var i = 0; i < 300 && c.imagesBusy; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final wides = desktop.listSync().whereType<File>().where((f) => p.basename(f.path).startsWith('已加壳_横图_'));
    expect(wides, hasLength(2));
    await settle(page.debugDrop([_video]));
    // 视频交给队列以后展台底下能停（审查 R12）。
    if (engine.queue!.isBusy) {
      expect(find.byKey(const ValueKey('protect-stop')), findsOneWidget);
      await shot('protect_1e_video_stop', busy: true);
    }
    for (var i = 0; i < 1800 && (engine.queue!.isBusy || engine.queue!.jobs.isEmpty); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final mov = desktop.listSync().whereType<File>().singleWhere((f) => f.path.endsWith('.mov'));
    final movProbe = await executor.probe(mov.path);
    // Mac 上是 HEVC 带透明、壳原尺寸；没有 VideoToolbox 的机器是 ProRes、压到 1280。
    final encoding = await engine.transparentEncoding();
    final xv = xiaomi.orientedFor(movProbe.width, movProbe.height);
    expect(
      math.max(movProbe.width!, movProbe.height!),
      encoding.hevc ? math.max(xv.frameWidth, xv.frameHeight) : kTransparentMaxEdge,
    );
    // 原片有声音成片就带声音（样例录屏可能没有声音）
    final srcAudio = (await executor.probe(_video)).hasAudio;
    expect(movProbe.hasAudio, srcAudio);
    await shot('protect_2_after_video');

    // 3. 点展台顶上的开关切到拼贴
    await tester.tap(find.text('拼贴'));
    await tester.pumpAndSettle();
    expect(c.imageCollage && c.videoCollage, isTrue);
    await shot('protect_3_collage_mode');

    // 等队列做完、桌面上出现想要的东西。
    Future<T> waitFor<T>(T? Function() found) async {
      for (var i = 0; i < 1800; i++) {
        final v = found();
        if (v != null && !engine.queue!.isBusy) return v;
        await tester.pump(const Duration(milliseconds: 100));
      }
      fail('等了 3 分钟还没出结果');
    }

    File? onDesktop(String prefix, String ext) => desktop
        .listSync()
        .whereType<File>()
        .where((f) => p.basename(f.path).startsWith(prefix) && f.path.endsWith(ext))
        .firstOrNull;

    Future<int> alphaAt(String file, int x, int y) async {
      final raw = p.join(outDir.path, 'alpha.gray');
      final g = await executor.run([
        '-y', '-loglevel', 'error', '-i', file, '-frames:v', '1', //
        '-vf', 'format=rgba,alphaextract,crop=1:1:$x:$y', '-f', 'rawvideo', '-pix_fmt', 'gray', raw,
      ]);
      expect(g.ok, isTrue, reason: g.log);
      return File(raw).readAsBytesSync().single;
    }

    // 两段 2 秒的短视频，拼贴和批量用。
    final clips = <String>[];
    for (final (i, start) in [(1, '0'), (2, '3')]) {
      final clip = p.join(outDir.path, 'in', '片段$i.mov');
      Directory(p.dirname(clip)).createSync(recursive: true);
      final cut = await executor.run([
        '-y',
        '-loglevel',
        'error',
        '-ss',
        start,
        '-t',
        '2',
        '-i',
        _video,
        '-c',
        'copy',
        clip,
      ]);
      expect(cut.ok, isTrue, reason: cut.log);
      clips.add(clip);
    }

    // 4. 图片拼贴：3 张（同一个文件拖几次算一张，所以复制成 3 个） → 问压缩不压缩 → 选“不压缩”，3 个壳横排、间隔 50。
    final three = [
      for (final n in ['一', '二', '三']) File(still).copySync(p.join(outDir.path, 'in', '拼贴$n.png')).path,
    ];
    final pending = page.debugDrop(three);
    for (var i = 0; i < 100 && find.text('压缩组合图片？').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('压缩组合图片？'), findsOneWidget);
    await shot('protect_4_compress_dialog', busy: true);
    await tester.tap(find.text('不压缩'));
    await settle(pending);
    final combo = onDesktop('已加壳_组合_', '.png')!;
    final comboProbe = await executor.probe(combo.path);
    // 竖图横排；全是横图时用横放的手机、上下排
    final xc = xiaomi.orientedFor(stillProbe.displayWidth, stillProbe.displayHeight);
    expect((
      comboProbe.width,
      comboProbe.height,
    ), xc.landscape ? (xc.frameWidth, 3 * xc.frameHeight + 100) : (3 * xc.frameWidth + 100, xc.frameHeight));

    // 5. 视频拼贴：2 个放进同一个壳里，没有声音。
    await settle(page.debugDrop(clips));
    final collage = await waitFor(() => onDesktop('视频拼贴_', '.mov'));
    final collageProbe = await executor.probe(collage.path);
    if (encoding.hevc) expect((collageProbe.width, collageProbe.height), (xiaomi.frameWidth, xiaomi.frameHeight));
    expect(collageProbe.hasAudio, isFalse);
    expect(await alphaAt(collage.path, 0, 0), 0);
    // 上面那段视频的正中（横的竖的视频都在画面里）
    final tileY = xiaomi.screenY + xiaomi.screenHeight ~/ 4;
    expect(
      await alphaAt(collage.path, collageProbe.width! ~/ 2, tileY * collageProbe.height! ~/ xiaomi.frameHeight),
      greaterThan(240),
    );
    await shot('protect_5_after_collage');

    // 6. 拖进不能加壳的文件：提示支持哪些，不处理。
    final txt = File(p.join(outDir.path, 'in', '说明.txt'))..writeAsStringSync('x');
    final wrong = page.debugDrop([txt.path]);
    await tester.pumpAndSettle();
    expect(find.textContaining('没有能加壳的文件'), findsOneWidget);
    await shot('protect_6_unsupported');
    await tester.tap(find.text('确定'));
    await settle(wrong);

    // 7. 回到单个模式，批量：一个文件夹里 2 张图 → 非丨已处理完毕_时间 文件夹。
    await tester.tap(find.text('单个'));
    await tester.pumpAndSettle();
    expect(c.imageCollage || c.videoCollage, isFalse);
    final folder = Directory(p.join(outDir.path, 'in', '一批图'))..createSync(recursive: true);
    File(still).copySync(p.join(folder.path, 'a.png'));
    File(still).copySync(p.join(folder.path, 'b.png'));
    await settle(page.debugDrop([folder.path]));
    final imageDir = desktop.listSync().whereType<Directory>().singleWhere(
      (d) => p.basename(d.path).startsWith('非丨已处理完毕_'),
    );
    expect(imageDir.listSync().where((f) => f.path.endsWith('.png')), hasLength(2));

    // 8. 批量视频：2 个 → 视频丨已处理完毕_时间 文件夹，各自带声音。
    await settle(page.debugDrop(clips));
    final videoDir = await waitFor(() {
      final d = desktop.listSync().whereType<Directory>().where((d) => p.basename(d.path).startsWith('视频丨已处理完毕_'));
      return d.isNotEmpty && d.first.listSync().where((f) => f.path.endsWith('.mov')).length == 2 ? d.first : null;
    });
    for (final mov in videoDir.listSync().whereType<File>()) {
      expect((await executor.probe(mov.path)).hasAudio, srcAudio, reason: mov.path);
    }
    await shot('protect_8_after_batch');

    // 8b. 图片和视频一起拖：各出各的（一张图到桌面，一个视频到桌面）。
    final mixImage = File(still).copySync(p.join(outDir.path, 'in', '一起图.png')).path;
    final mixVideo = File(clips.first).copySync(p.join(outDir.path, 'in', '一起视频.mov')).path;
    await settle(page.debugDrop([mixImage, mixVideo]));
    expect(onDesktop('已加壳_一起图_', '.png'), isNotNull);
    await waitFor(() => onDesktop('已加壳_一起视频_', '.mov'));

    // 9. 重新打开 App：还是小米 15、浅绿色。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(FeijianApp(engine: engine, showWelcome: false));
    await tester.tap(find.text('加壳'));
    await tester.pumpAndSettle();
    expect(find.text('小米 15'), findsOneWidget);
    expect(find.text('浅绿色'), findsOneWidget);
    await shot('protect_9_reopened');

    // 成品预览图：iOS 图片、Android 视频第 2 秒
    final frameShot = p.join(outDir.path, 'protect_result_video.png');
    final r = await executor.run(['-y', '-loglevel', 'error', '-ss', '2', '-i', mov.path, '-frames:v', '1', frameShot]);
    expect(r.ok, isTrue, reason: r.log);
    await iosPng.copy(p.join(outDir.path, 'protect_result_image.png'));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
